// omie-sync-lotes — snapshot diário do saldo por lote do Omie (K5 opção A; fundação do F2).
// Desenho: docs/superpowers/specs/2026-12-14-picking-k5-integridade-lote-design.md §4.
//
// Fluxo por empresa (Oben = "vendas", Colacor = "colacor_vendas"):
//   1. `produtos/produtoslote` → `ListarLotes`, página a página, até a página de FIM (cCodStatus 1010 ou
//      lista vazia). `nTotPaginas` não decide nada. Na Colacor a página 1 já é 1010 = zero lotes (válido).
//   2. `montarSnapshot` valida o contrato (nucleo.ts). Qualquer anomalia LANÇA antes de gravar.
//   3. `omie_lote_snapshot_substituir` troca o snapshot da empresa numa transação só e lê, na MESMA
//      transação, o estoque do produto e o carimbo do último sync de estoque (frescor do L1).
// Uma empresa que falha não impede a outra; o snapshot dela fica como estava. Nenhuma escrita no Omie.
import { createClient, type SupabaseClient } from "npm:@supabase/supabase-js@2";
import { authorizeCron, corsHeaders } from "../_shared/auth.ts";
import { mensagemDeErro } from "../_shared/erro-mensagem.ts";
import { chamarOmie } from "../_shared/omie-cliente.ts";
import { redigirSegredo } from "../_shared/omie-falha.ts";
import { comRegistro, type DbRegistro } from "../_shared/registro-execucao.ts";
import {
  classificarPagina,
  type ContaPedida,
  decidirContas,
  desfechoRpc,
  type ItemListaLotes,
  ListagemLotesInvalida,
  MAX_PAGINAS_LOTES,
  montarSnapshot,
  REGISTROS_POR_PAGINA,
} from "./nucleo.ts";
import { classificarSonda, EFEITO, erroSondaAmbigua, respostaSonda, VERSAO } from "./versao.ts";

const OMIE_API_URL = "https://app.omie.com.br/api/v1";
const ACAO_REGISTRO = "estoque.sincronizar_lotes";

type OmieAccount = ContaPedida;

// Relógio da INVOCAÇÃO, abaixo do timeout do cron (120 s): todas as páginas, as duas empresas, as
// retentativas e a gravação cabem nele. Sem isto, cada página ganhava 140 s próprios e o cron desistia com
// o run ainda gravando (Codex, rodada 1). A gravação só começa com folga mínima.
const ORCAMENTO_INVOCACAO_MS = 100_000;
const FOLGA_GRAVACAO_MS = 15_000;
// Teto da RPC e da leitura de reconciliação (as chamadas ao Supabase também vivem dentro do relógio).
const TETO_RPC_MS = 25_000;
const RESERVA_RECONCILIAR_MS = 5_000;

// Teto de TODA chamada HTTP ao Supabase desta invocação (inclusive o registro de execução, que abre e fecha
// fora do orçamento do sync): orçamento 100 s + 12 s < timeout de 120 s do cron. O registro é fail-open.
const FOLGA_REGISTRO_MS = 12_000;

/** fetch que respeita o sinal da chamada E o teto da invocação (o que vencer primeiro). */
function fetchComTeto(tetoMs: number): typeof fetch {
  return (input, init) => {
    const teto = AbortSignal.timeout(Math.max(1, tetoMs - Date.now()));
    const signal = init?.signal ? AbortSignal.any([init.signal, teto]) : teto;
    return fetch(input, { ...init, signal });
  };
}

/** Sinal que aborta quando o tempo útil acaba (nunca menos de 1 s, para o abort ser determinístico). */
function sinalAte(fimMs: number): AbortSignal {
  return AbortSignal.timeout(Math.max(1_000, fimMs - Date.now()));
}

function getCredentials(account: OmieAccount) {
  if (account === "vendas") {
    return { key: Deno.env.get("OMIE_OBEN_APP_KEY"), secret: Deno.env.get("OMIE_OBEN_APP_SECRET"), label: "oben" };
  }
  return { key: Deno.env.get("OMIE_COLACOR_APP_KEY"), secret: Deno.env.get("OMIE_COLACOR_APP_SECRET"), label: "colacor" };
}

// Chamada pelo cliente compartilhado (`_shared/omie-cliente.ts`, gate M-48): teto de relógio por
// tentativa, UM deadline para a chamada lógica, e retentativa só do transitório (5xx/429/rede/estouro).
// É leitura: repetir não tem efeito colateral. O que voltar fora de 2xx, com fault ou ilegível LANÇA
// aqui — nunca chega ao classificarPagina como se fosse página.
const MAX_TENTATIVAS_OMIE = 3;
const TETO_TENTATIVA_OMIE_MS = 30_000;

async function listarLotesPagina(account: OmieAccount, pagina: number, deadline: number): Promise<unknown> {
  const creds = getCredentials(account);
  if (!creds.key || !creds.secret) throw new Error(`Credenciais Omie (${account}) não configuradas`);
  const r = await chamarOmie(
    {
      url: `${OMIE_API_URL}/produtos/produtoslote/`,
      metodo: "ListarLotes",
      param: { nPagina: pagina, nRegPorPagina: REGISTROS_POR_PAGINA },
      credenciais: { appKey: creds.key, appSecret: creds.secret },
    },
    {
      conta: account,
      deadline,
      maxTentativas: MAX_TENTATIVAS_OMIE,
      tetoPorRequestMs: TETO_TENTATIVA_OMIE_MS,
      aoRepetir: ({ tentativa, atrasoMs, motivo }) =>
        console.warn(`[lotes ${account}] ListarLotes p${pagina} tentativa ${tentativa} falhou (transitória) — repetindo em ${atrasoMs}ms: ${redigirSegredo(motivo)}`),
    },
  );
  // `faultcode` sozinho também é falha: um corpo com faultcode e status 1010 não pode virar "zero lotes".
  if (r.faultstring || r.faultcode) {
    throw new Error(`Omie (${account}) ListarLotes p${pagina}: ${redigirSegredo(r.faultstring ?? `faultcode ${r.faultcode}`)}`);
  }
  if (!r.ok) throw new Error(`Omie (${account}) ListarLotes p${pagina}: HTTP ${r.status}`);
  if (r.corpo === null) throw new Error(`Omie (${account}) ListarLotes p${pagina}: corpo ilegível`);
  return r.corpo;
}

async function sincronizarConta(db: SupabaseClient, account: OmieAccount, deadline: number) {
  const label = getCredentials(account).label;
  const t0 = Date.now();
  // A guarda monotônica da função compara ESTE carimbo: o INÍCIO da coleta. Um run mais velho que termina
  // depois de um mais novo é recusado (55000), em vez de sobrescrever o saldo mais recente com o dele.
  const capturadoEm = new Date(t0).toISOString();
  // Identidade da execução: é por ele que um desfecho de transporte ambíguo é reconciliado (o carimbo não
  // basta — duas execuções podem começar no mesmo milissegundo).
  const idCaptura = crypto.randomUUID();
  const paginasDados: Array<{ itens: ItemListaLotes[]; totalDeclarado: number }> = [];
  let fechou = false;
  for (let pagina = 1; pagina <= MAX_PAGINAS_LOTES; pagina++) {
    const veredicto = classificarPagina(await listarLotesPagina(account, pagina, deadline), pagina);
    if (veredicto.tipo === "fim") {
      fechou = true;
      break;
    }
    paginasDados.push({ itens: veredicto.itens, totalDeclarado: veredicto.totalDeclarado });
  }
  if (!fechou) {
    throw new ListagemLotesInvalida(`ListarLotes não chegou à página de fim em ${MAX_PAGINAS_LOTES} páginas — teto anti-runaway`);
  }
  const snapshot = montarSnapshot(paginasDados, paginasDados.length + 1);
  if (deadline - Date.now() < FOLGA_GRAVACAO_MS) {
    throw new ListagemLotesInvalida(`sem tempo para gravar com folga (${deadline - Date.now()}ms) — snapshot anterior mantido`);
  }

  const fimRpc = Math.min(Date.now() + TETO_RPC_MS, deadline - RESERVA_RECONCILIAR_MS);
  let data: unknown = null;
  let error: { code?: string | null; message?: string } | null = null;
  try {
    const r = await db.rpc("omie_lote_snapshot_substituir", {
      p_account: label,
      p_id_captura: idCaptura,
      p_capturado_em: capturadoEm,
      p_paginas: snapshot.paginas,
      p_produtos: snapshot.produtos,
      p_lotes: snapshot.lotes,
      p_versao_edge: VERSAO,
    }).abortSignal(sinalAte(fimRpc));
    data = r.data;
    error = r.error;
  } catch (e) {
    // Aborto pelo relógio ou exceção de transporte: desfecho desconhecido — reconcilia abaixo.
    error = { code: null, message: mensagemDeErro(e) ?? "exceção sem mensagem" };
  }
  const esperado = { account: label, idCaptura, produtos: snapshot.produtos.length, lotes: snapshot.lotes.length };
  let desfecho = desfechoRpc({ erro: error, retorno: data, esperado, idNoCabecalho: undefined });
  const reconciliado = desfecho === "indeterminado";
  if (reconciliado) {
    const { data: cab, error: erroCab } = await db.from("omie_lote_captura").select("id_captura").eq("account", label)
      .abortSignal(sinalAte(deadline)).maybeSingle();
    desfecho = erroCab ? "indeterminado" : desfechoRpc({ erro: error, retorno: data, esperado, idNoCabecalho: cab?.id_captura ?? null });
  }
  if (desfecho !== "gravado") {
    const detalhe = error ? `${error.code || "sem SQLSTATE"} ${error.message ?? ""}` : `retorno não confere: ${JSON.stringify(data)?.slice(0, 200)}`;
    throw new Error(`omie_lote_snapshot_substituir (${label}) ${desfecho === "nao_gravado" ? "recusou — snapshot anterior mantido" : "com desfecho INDETERMINADO"}: ${detalhe}`);
  }
  if (reconciliado) {
    // O retorno da RPC não serviu (erro de transporte, nulo ou divergente): só o UUID no cabeçalho é dado
    // confirmado. O retorno vai para o log como diagnóstico, nunca para o resumo como se fosse o gravado.
    console.warn(`[lotes ${label}] RPC sem confirmação (${error ? `${error.code || "sem SQLSTATE"} ${error.message ?? ""}` : `retorno ${JSON.stringify(data)?.slice(0, 200)}`}); o cabeçalho tem o nosso id_captura — troca confirmada`);
  }

  const resumo = {
    account: label,
    paginas: snapshot.paginas,
    produtos: snapshot.produtos.length,
    lotes: snapshot.lotes.length,
    datas_ilegiveis: snapshot.datasIlegiveis,
    id_captura: idCaptura,
    // Confirmado pelo retorno idêntico ao esperado, ou só pelo UUID (reconciliado): nunca o retorno divergente.
    confirmacao: reconciliado ? "id_captura_no_cabecalho" : "retorno_da_rpc",
    gravado: reconciliado ? null : data,
    tempo_ms: Date.now() - t0,
  };
  console.log(`[lotes ${label}] snapshot trocado: ${resumo.produtos} produtos, ${resumo.lotes} lotes, ${resumo.paginas} página(s)`);
  return resumo;
}

function json(corpo: unknown, status: number) {
  return new Response(JSON.stringify(corpo), { status, headers: { ...corsHeaders, "Content-Type": "application/json" } });
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response(null, { headers: corsHeaders });

  const auth = authorizeCron(req);
  if (!auth.ok) return auth.response;

  // Sonda de versão ANTES do createClient e de qualquer chamada ao Omie (custo zero). Corpo vazio = {};
  // corpo presente e ilegível é recusa (não cai no padrão das duas empresas).
  let corpo: unknown = {};
  const texto = await req.text();
  if (texto.trim() !== "") {
    try {
      corpo = JSON.parse(texto);
    } catch (_e) {
      return json({ versao: VERSAO, error: "corpo não é JSON válido" }, 400);
    }
  }
  const decisaoSonda = classificarSonda(corpo);
  if (decisaoSonda.tipo === "sonda") return json(respostaSonda(VERSAO), 200);
  if (decisaoSonda.tipo === "ambiguo") {
    return json({ versao: VERSAO, error: erroSondaAmbigua(decisaoSonda.valor, EFEITO) }, 400);
  }

  const pedido = decidirContas(corpo);
  if (!pedido.ok) return json({ versao: VERSAO, error: pedido.erro }, 400);
  const accounts = pedido.contas;
  const deadline = Date.now() + ORCAMENTO_INVOCACAO_MS;

  const db = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, {
    global: { fetch: fetchComTeto(deadline + FOLGA_REGISTRO_MS) },
  });
  const resultados: Array<Record<string, unknown>> = [];
  try {
    await comRegistro(db as unknown as DbRegistro, ACAO_REGISTRO, { via: auth.via }, async () => {
      for (const acct of accounts) {
        try {
          resultados.push(await sincronizarConta(db, acct, deadline));
        } catch (err) {
          const motivo = redigirSegredo(mensagemDeErro(err) ?? "erro sem mensagem utilizável");
          console.error(`[lotes ${acct}] snapshot não trocado (ou desfecho indeterminado, se dito): ${motivo}`);
          resultados.push({ account: getCredentials(acct).label, error: motivo });
        }
      }
      // Conta que falhou faz o run inteiro sair como erro: o registro de execução e o net._http_response
      // mostram o vermelho, em vez de um 200 que esconde a empresa sem snapshot novo.
      const falhas = resultados.filter((r) => "error" in r);
      if (falhas.length > 0) throw new Error(`${falhas.length} de ${accounts.length} empresa(s) sem snapshot novo`);
      return resultados;
    }, (r) => ({ versao: VERSAO, resultados: r }));
    return json({ success: true, versao: VERSAO, resultados }, 200);
  } catch (err) {
    return json({ success: false, versao: VERSAO, error: mensagemDeErro(err) ?? "erro sem mensagem utilizável", resultados }, 500);
  }
});
