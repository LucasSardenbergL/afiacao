import { validarHistorico } from "./historico.ts";
import { createClient, type SupabaseClient } from "npm:@supabase/supabase-js@2";
import { authorizeCronOrStaff } from "../_shared/auth.ts";
import { classificarSonda, EFEITO, erroSondaAmbigua, respostaSonda, VERSAO } from "./versao.ts";
import { chamarOmie } from "../_shared/omie-cliente.ts";
import { ehEscritaIndeterminada } from "../_shared/omie-chamada-relogio.ts";
import { escritaCritica } from "../_shared/escrita-critica.ts";
import { type DepsEfetivacao, efetivarNfe, TETO_SINCRONO_MS, type LinhaLedger, type NfeRow, type OmieCallResult, type RegistroLedger, type RepoEfetivacao } from "./fluxo.ts";
import { classificarRespostaOmie, credenciaisDoArmazem, type ItemApp, maxTentativasDoMetodo } from "./regras.ts";

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers":
    "authorization, x-client-info, apikey, content-type",
};

const RECEB_URL = "https://app.omie.com.br/api/v1/produtos/recebimentonfe/";
/** Cadastro de produto (ConsultarProduto) — política de lote do 1.5. */
const PRODUTOS_URL = "https://app.omie.com.br/api/v1/geral/produtos/";

interface WarehouseJoin { code?: string | null; }

function jsonRes(body: Record<string, unknown>, status = 200) {
  // `versao` em TODA resposta (sucesso, parcial e erro), não só na da sonda: a pergunta "essa
  // correção subiu?" quase sempre é feita sobre uma efetivação que JÁ aconteceu.
  return new Response(JSON.stringify({ ...body, versao: VERSAO }), {
    status,
    headers: { ...corsHeaders, "Content-Type": "application/json" },
  });
}

const credenciais = (armazem: string | null) => credenciaisDoArmazem(armazem, (n) => Deno.env.get(n));

// ── Chamada ao Omie: núcleo compartilhado (_shared/omie-cliente.ts, M-48) + adaptador legado ──
// O wrapper antigo REENVIAVA em 5xx/rede qualquer método — inclusive o `ConcluirRecebimento`, que
// não é escrita de SET: um 5xx com o recebimento já concluído no Omie virava segundo envio. Agora
// a política é a do núcleo: leitura repete transitório; `Alterar*` (SET) repete; `Concluir*` sai
// INDETERMINADA na hora, sem reenvio. A indeterminada volta como falha do passo (a flag `_ok` não
// é marcada) com a mensagem de vocabulário fixo — e a próxima efetivação CONSULTA antes de
// escrever: se o Omie já concluiu, a bifurcação reconcilia em vez de reenviar.
async function chamadaOmie(
  url: string,
  call: string,
  param: Record<string, unknown>,
  creds: { appKey: string; appSecret: string },
  conta: string,
  deadline?: number,
): Promise<OmieCallResult> {
  try {
    const res = await chamarOmie(
      { url, metodo: call, param, credenciais: creds },
      {
        conta,
        ...(deadline !== undefined ? { deadline } : {}),
        maxTentativas: maxTentativasDoMetodo(call),
        aoRepetir: ({ tentativa, atrasoMs }) =>
          console.warn(`[omie-nfe-recebimento] ${call} transitório, retry ${tentativa} in ${atrasoMs}ms`),
      },
    );
    const data: unknown = res.corpo ?? { raw: res.texto };
    // 2xx ilegível (já repetido pelo núcleo) é FALHA: como sucesso, a lista ausente virava fim.
    return res.ok && res.corpo !== null ? { error: false, data } : { error: true, status: res.status, data };
  } catch (err) {
    if (ehEscritaIndeterminada(err)) return { error: true, indeterminada: true, data: { message: err.message } };
    // Numa escrita, a única exceção que não é indeterminada é a recusa por falta de tempo ANTES do fetch
    // (`_shared/omie-chamada-relogio.ts`): a chamada não foi feita (Codex 1.5-B P1.6 2ª rodada).
    const msg = String(err);
    if (msg.includes("a chamada NÃO foi feita")) return { error: true, naoEnviado: true, data: { message: msg } };
    return { error: true, data: { message: msg } };
  }
}

Deno.serve(async (req) => {
  // Os prazos da efetivação contam da ENTRADA da requisição, não do lock (Codex 1.5-B P1.6).
  const inicioRequisicao = Date.now();
  if (req.method === "OPTIONS") {
    return new Response("ok", { headers: corsHeaders });
  }
  if (req.method !== "POST") {
    return jsonRes({ error: "Method not allowed" }, 405);
  }

  // ⚠️ SONDA DE VERSÃO — antes de tudo, porque daqui pra frente a edge EFETIVA a NF-e no Omie
  // (AlterarRecebimento → AlterarEtapaRecebimento etapa 40 → ConcluirRecebimento): entrada de
  // estoque e fiscal no ERP, mais o lock e uma tentativa consumida.
  //
  // Duas diferenças em relação às outras edges instrumentadas, ambas deliberadas:
  //  1. o corpo é consumido AQUI (req.json() é one-shot) e reaproveitado no fluxo real abaixo;
  //  2. a sonda tem gate PRÓPRIO (`authorizeCronOrStaff`) em vez de esperar o gate staff desta
  //     edge. O gate daqui exige JWT de usuário staff e não aceita x-cron-secret — mas é pelo SQL
  //     Editor, com cron-secret, que a sonda é invocada em produção; atrás dele, seria inalcançável
  //     para quem precisa dela. Nenhum caminho fica sem auth, e o FLUXO REAL continua exigindo o
  //     gate staff completo logo abaixo — o desvio vale só para a resposta sem efeito.
  // O custo é pago só quando `probe` vem no corpo: sem a chave, nada disto executa.
  // Ver versao.ts / _shared/sonda-versao.ts.
  let corpoBruto: unknown = {};
  try {
    corpoBruto = await req.json();
  } catch {
    corpoBruto = {};
  }
  const decisaoSonda = classificarSonda(corpoBruto);
  if (decisaoSonda.tipo !== "disparo") {
    const authSonda = await authorizeCronOrStaff(req);
    if (!authSonda.ok) return authSonda.response;
    if (decisaoSonda.tipo === "sonda") return jsonRes(respostaSonda(VERSAO), 200);
    return jsonRes({ error: erroSondaAmbigua(decisaoSonda.valor, EFEITO), versao: VERSAO }, 400);
  }

  const supabase = createClient(
    Deno.env.get("SUPABASE_URL")!,
    Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!,
  );
  const corpo: Record<string, unknown> =
    typeof corpoBruto === "object" && corpoBruto !== null && !Array.isArray(corpoBruto)
      ? corpoBruto as Record<string, unknown>
      : {};

  // ── Cron `recebimento-confirmacao` (PR C) ── x-cron-secret: SÓ `reconciliar`, nunca diagnóstico, sem autor.
  // A RPC da intenção recusa `executado_por` nulo: por construção o cron nunca escreve no Omie.
  if (req.headers.get("x-cron-secret") !== null) {
    const authCron = await authorizeCronOrStaff(req);
    if (!authCron.ok || authCron.via !== "cron") return jsonRes({ error: "Unauthorized" }, 401);
    const nfeCron = typeof corpo.nfe_recebimento_id === "string" ? corpo.nfe_recebimento_id : "";
    if (!nfeCron || corpo.acao !== "reconciliar" || corpo.diagnostico !== undefined) {
      return jsonRes({ error: "o cron só reconcilia uma NF (acao=reconciliar, sem diagnóstico)" }, 400);
    }
    try {
      const execucaoId = crypto.randomUUID();
      console.log(`[omie-nfe-recebimento] cron reconciliar ${nfeCron} execucao=${execucaoId}`);
      const r = await efetivarNfe(corpo, nfeCron, depsReais(supabase, nfeCron, execucaoId, null, inicioRequisicao, true));
      return jsonRes({ ...r.body, execucao_id: execucaoId }, r.http);
    } catch (err) {
      console.error("[omie-nfe-recebimento] Erro inesperado (cron):", err);
      return jsonRes({ error: "Erro interno", details: String(err) }, 500);
    }
  }

  // ── Auth check ──
  const authHeader = req.headers.get("Authorization");
  if (!authHeader?.startsWith("Bearer ")) {
    return jsonRes({ error: "Unauthorized" }, 401);
  }

  const supabaseAuth = createClient(
    Deno.env.get("SUPABASE_URL")!,
    Deno.env.get("SUPABASE_ANON_KEY")!,
    { global: { headers: { Authorization: authHeader } } },
  );

  const token = authHeader.replace("Bearer ", "");
  const { data: claimsData, error: claimsErr } = await supabaseAuth.auth.getClaims(token);
  if (claimsErr || !claimsData?.claims) {
    return jsonRes({ error: "Unauthorized" }, 401);
  }

  // SECURITY: staff-only — o recebimento fica atribuído a quem o executa (ledger `executado_por`).
  const callerUserId = (claimsData.claims as { sub?: string }).sub;
  if (!callerUserId) return jsonRes({ error: "Unauthorized" }, 401);
  const { data: callerRoles, error: rolesErr } = await supabase
    .from("user_roles")
    .select("role")
    .eq("user_id", callerUserId);
  if (rolesErr) return jsonRes({ error: "Não consegui verificar o papel do usuário" }, 500);
  const allowed = new Set(["employee", "master"]);
  if (!(callerRoles ?? []).some((r: { role: string }) => allowed.has(r.role))) {
    return jsonRes({ error: "Forbidden" }, 403);
  }

  try {
    // Corpo já consumido no bloco da sonda acima (req.json() é one-shot).
    const body = corpo;
    const nfeRecebimentoId = typeof body.nfe_recebimento_id === "string" ? body.nfe_recebimento_id : "";
    if (!nfeRecebimentoId) {
      return jsonRes({ error: "nfe_recebimento_id obrigatório" }, 400);
    }
    // Armazém de quem chama (PR C): a MESMA regra da RLS do recebimento, avaliada com o JWT do usuário.
    // Só `true` libera — erro, nulo ou qualquer outra coisa recusa (fail-closed). Vale também no diagnóstico.
    const { data: podeNfe, error: podeErr } = await supabaseAuth.rpc("recebimento_pode_nfe", { p_nfe_id: nfeRecebimentoId });
    if (podeErr) return jsonRes({ error: "Não consegui verificar o armazém do usuário" }, 500);
    if (podeNfe !== true) return jsonRes({ error: "Forbidden — NF de armazém fora do seu acesso" }, 403);

    // ── A0: modo DIAGNÓSTICO read-only (ConsultarRecebimento, nada escrito no Omie) ──
    if (body.diagnostico === true) {
      const { data: nfeDiag, error: nfeDiagErr } = await supabase
        .from("nfe_recebimentos")
        .select("omie_id_receb, numero_nfe, status, efetivacao_tentativas, warehouses(code)")
        .eq("id", nfeRecebimentoId)
        .single();
      if (nfeDiagErr || !nfeDiag) return jsonRes({ error: "NF-e não encontrada" }, 404);
      if (!nfeDiag.omie_id_receb) return jsonRes({ error: "omie_id_receb ausente — NF-e não importada pelo Omie" }, 400);
      const whCode = (nfeDiag.warehouses as WarehouseJoin | null)?.code ?? null;
      const credD = credenciais(whCode);
      if (!credD) return jsonRes({ error: `Sem credencial Omie para o armazém "${whCode ?? "?"}"` }, 500);
      console.log(`[omie-nfe-recebimento] DIAGNÓSTICO read-only nIdReceb=${nfeDiag.omie_id_receb}`);
      // O diagnóstico também é uma ConsultarRecebimento: entra na trégua coordenada no banco (PR C).
      const contaDiag = (whCode ?? "").toUpperCase();
      const execDiag = crypto.randomUUID();
      const { data: esperaDiag, error: treguaErr } = await supabase.rpc("omie_tregua_reservar", { p_conta: contaDiag, p_metodo: "ConsultarRecebimento", p_execucao_id: execDiag });
      if (treguaErr) return jsonRes({ error: `trégua do Omie não reservada: ${treguaErr.message}` }, 500);
      if (esperaDiag !== 0) {
        return jsonRes({ ok: false, modo: "throttle", erro: "Omie em trégua de consulta nesta conta (~60s) — tente de novo em instantes", espera_ms: esperaDiag }, 429);
      }
      let consultaRes: OmieCallResult;
      try {
        consultaRes = await chamadaOmie(RECEB_URL, "ConsultarRecebimento", { nIdReceb: nfeDiag.omie_id_receb }, credD, whCode ?? "", inicioRequisicao + TETO_SINCRONO_MS);
      } finally {
        const { error: libErr } = await supabase.rpc("omie_tregua_liberar", { p_conta: contaDiag, p_metodo: "ConsultarRecebimento", p_execucao_id: execDiag });
        if (libErr) console.error("[omie-nfe-recebimento] trégua do diagnóstico não liberada (vence sozinha):", libErr.message);
      }
      const cls = classificarRespostaOmie({ httpOk: !consultaRes.error, status: consultaRes.error ? consultaRes.status : 200, body: consultaRes.data });
      const { error: diagLedgerErr } = await supabase.from("nfe_efetivacao_tentativas").insert({
        nfe_recebimento_id: nfeRecebimentoId,
        tentativa: (nfeDiag.efetivacao_tentativas as number | null) ?? 0,
        operacao: "diagnostico",
        sucesso: cls.sucesso,
        erro: cls.erro,
        omie_status: cls.omieStatus,
        fase: "resultado",
        executado_por: callerUserId,
        versao: VERSAO,
      });
      if (diagLedgerErr) console.error("[omie-nfe-recebimento] ledger do diagnóstico não gravou:", diagLedgerErr.message);
      return jsonRes({
        ok: cls.sucesso,
        modo: "diagnostico",
        nfe_recebimento_id: nfeRecebimentoId,
        numero_nfe: nfeDiag.numero_nfe,
        status_app: nfeDiag.status,
        warehouse: whCode,
        omie_id_receb: nfeDiag.omie_id_receb,
        classificacao: cls,
        ...(diagLedgerErr ? { ledger_incompleto: true } : {}),
        consultar_recebimento: consultaRes.data, // JSON CRU do Omie (campos reais)
      });
    }

    const execucaoId = crypto.randomUUID();
    console.log(`[omie-nfe-recebimento] ${String(body.acao ?? "reconciliar")} ${nfeRecebimentoId} execucao=${execucaoId}`);
    const r = await efetivarNfe(body, nfeRecebimentoId, depsReais(supabase, nfeRecebimentoId, execucaoId, callerUserId, inicioRequisicao, false));
    return jsonRes({ ...r.body, execucao_id: execucaoId }, r.http);
  } catch (err) {
    console.error("[omie-nfe-recebimento] Erro inesperado:", err);
    return jsonRes({ error: "Erro interno", details: String(err) }, 500);
  }
});

function depsReais(supabase: SupabaseClient, nfeId: string, execucaoId: string, executadoPor: string | null, inicio: number, viaCron: boolean): DepsEfetivacao {
  return {
    execucaoId,
    repo: criarRepo(supabase, nfeId, { execucaoId, executadoPor }),
    omie: (metodo, param, cred, conta, deadline) => chamadaOmie(RECEB_URL, metodo, param, cred, conta, deadline),
    omieProduto: (param, cred, conta, deadline) => chamadaOmie(PRODUTOS_URL, "ConsultarProduto", param, cred, conta, deadline),
    credenciais,
    inicio,
    agora: () => new Date(),
    dormir: (ms) => new Promise((res) => setTimeout(res, ms)),
    viaCron,
  };
}

// `reconciliado`/`omie_recebida_vista` entram como EVIDÊNCIA de que o Omie já mostrou a NF recebida (Codex 1.5-B P1.8/P0);
// o fluxo a separa do histórico de escrita.
const ESCRITA_LEDGER = ["alterar_recebimento", "alterar_etapa", "concluir_recebimento", "reconciliado", "omie_recebida_vista", "consulta_pendente", "consulta_resolvida"];

/** Repositório real: cada método LANÇA se o banco recusou (o fluxo decide o que fazer). */
function criarRepo(
  supabase: SupabaseClient,
  nfeId: string,
  execucao: { execucaoId: string; executadoPor: string | null },
): RepoEfetivacao {
  let contexto: Promise<{ conta: string | null; cnpj: string | null; emissao: string | null }> | undefined;
  /** Época desta execução (fencing token, PR C) — vai em toda linha do ledger. */
  let epocaAtual: number | null = null;
  return {
    async reservarLock(lockTs, cutoff) {
      // RPC SQL-pura (reservar_efetivacao_nfe, PR C): lock + época nova numa transação. O PostgREST QUEBRA .or()
      // em UPDATE com 42703.
      const { data, error } = await supabase.rpc("reservar_efetivacao_nfe", { p_nfe_id: nfeId, p_lock_ts: lockTs, p_cutoff: cutoff });
      if (error) throw new Error(`reservar_efetivacao_nfe: ${error.message}`);
      if (data === null) return null;
      if (typeof data !== "number" || !Number.isInteger(data) || data < 1) throw new Error("reservar_efetivacao_nfe: resposta fora do contrato (época inteira ≥ 1 ou null)");
      epocaAtual = data;
      return data;
    },
    async reservarTregua(conta, metodo) {
      const { data, error } = await supabase.rpc("omie_tregua_reservar", { p_conta: conta, p_metodo: metodo, p_execucao_id: execucao.execucaoId });
      if (error) throw new Error(`omie_tregua_reservar: ${error.message}`);
      if (typeof data !== "number" || !Number.isInteger(data) || data < 0) throw new Error("omie_tregua_reservar: resposta fora do contrato");
      return data;
    },
    async liberarTregua(conta, metodo) {
      const { error } = await supabase.rpc("omie_tregua_liberar", { p_conta: conta, p_metodo: metodo, p_execucao_id: execucao.execucaoId });
      if (error) throw new Error(`omie_tregua_liberar: ${error.message}`);
    },
    async liberarLock(lockTs) {
      await escritaCritica(
        "nfe_recebimentos.liberar_lock",
        supabase.from("nfe_recebimentos").update({ efetivacao_lock_at: null }).eq("id", nfeId).eq("efetivacao_lock_at", lockTs),
      );
    },
    async registrarIntencao(lockTs, epoca, linha) {
      // Posse + época + armazém + itens + conversão + trégua + intenção numa transação
      // (db/2026-12-20-recebimento-c-coordenacao-duravel.sql).
      const { data, error } = await supabase.rpc("registrar_intencao_escrita_nfe", {
        p_nfe_id: nfeId,
        p_lock_ts: lockTs,
        p_epoca: epoca,
        p_tentativa: linha.tentativa,
        p_operacao: linha.operacao,
        p_detalhe: linha.detalhe ?? {},
        p_execucao_id: execucao.execucaoId,
        p_executado_por: execucao.executadoPor,
        p_versao: VERSAO,
      });
      if (error) throw new Error(`registrar_intencao_escrita_nfe: ${error.message}`);
      const d = (data && typeof data === "object" && !Array.isArray(data)) ? data as Record<string, unknown> : null;
      // Só `ok === true` autoriza o envio; qualquer outra forma é recusa ou erro (fail-closed).
      if (d?.ok === true) return { ok: true };
      if (d?.ok === false && typeof d.motivo === "string") {
        return {
          ok: false,
          motivo: d.motivo,
          ...(typeof d.espera_ms === "number" ? { esperaMs: d.espera_ms } : {}),
          ...(typeof d.erro === "string" ? { erro: d.erro } : {}),
        };
      }
      throw new Error("registrar_intencao_escrita_nfe: resposta fora do contrato");
    },
    async lerNfe() {
      const { data, error } = await supabase
        .from("nfe_recebimentos")
        .select("id, numero_nfe, status, omie_id_receb, chave_acesso, efetivacao_tentativas, alterar_recebimento_ok, alterar_etapa_ok, concluir_recebimento_ok, efetivacao_erro, aguardando_confirmacao_desde, warehouses(code)")
        .eq("id", nfeId)
        .maybeSingle();
      if (error) throw new Error(`nfe_recebimentos: ${error.message}`);
      if (!data) return null;
      const { warehouses, ...resto } = data as Record<string, unknown>;
      return { ...(resto as Omit<NfeRow, "armazem">), armazem: (warehouses as WarehouseJoin | null)?.code ?? null };
    },
    async lerItens() {
      const { data, error } = await supabase
        .from("nfe_recebimento_itens")
        .select("id, sequencia, produto_omie_id, quantidade_nfe, quantidade_conferida, quantidade_esperada, status_item, unidade_estoque, unidade_nfe, conversao_status, conversao_id, conversao_evidencia")
        .eq("nfe_recebimento_id", nfeId)
        .order("sequencia")
        .range(0, 999);
      if (error) throw new Error(`nfe_recebimento_itens: ${error.message}`);
      if (!Array.isArray(data)) throw new Error("nfe_recebimento_itens: resposta sem linhas");
      if (data.length >= 1000) throw new Error("nfe_recebimento_itens: 1.000+ itens — fora do teto desta edge");
      return data as ItemApp[];
    },
    async atualizarNfe(lockTs, patch, statusEsperado) {
      let q = supabase
        .from("nfe_recebimentos")
        .update(patch)
        .eq("id", nfeId)
        .eq("efetivacao_lock_at", lockTs);
      if (statusEsperado !== undefined) q = q.eq("status", statusEsperado);
      const { data, error } = await q.select("id");
      if (error) throw new Error(`nfe_recebimentos.update: ${error.message}`);
      if (!Array.isArray(data) || data.length !== 1) throw new Error(`nfe_recebimentos.update alterou ${Array.isArray(data) ? data.length : "?"} linhas (lock perdido?)`);
    },
    async registrar(linha: LinhaLedger) {
      await escritaCritica(
        "nfe_efetivacao_tentativas.insert",
        supabase.from("nfe_efetivacao_tentativas").insert({
          nfe_recebimento_id: nfeId,
          tentativa: linha.tentativa,
          operacao: linha.operacao,
          sucesso: linha.sucesso,
          erro: linha.erro ?? null,
          omie_status: linha.omie_status ?? null,
          fase: linha.fase,
          detalhe: linha.detalhe ?? null,
          execucao_id: execucao.execucaoId,
          executado_por: execucao.executadoPor,
          versao: VERSAO,
          epoca: epocaAtual,
        }),
      );
    },
    async historicoEscrita() {
      // UMA consulta, com contagem exata na mesma resposta (Content-Range): independe de offset e de max-rows.
      const r = await supabase
        .from("nfe_efetivacao_tentativas")
        .select("operacao, fase, sucesso, detalhe, created_at, id", { count: "exact" })
        .eq("nfe_recebimento_id", nfeId)
        .in("operacao", ESCRITA_LEDGER)
        .order("created_at", { ascending: false })
        .order("id", { ascending: false })
        .range(0, 999);
      return validarHistorico<RegistroLedger>(r);
    },
    async redecidirConversao(item, evidenciaOmie) {
      // Os MESMOS argumentos do importador (importar_nfe_recebimento, db/2026-12-14-…-conversao-versionada.sql):
      // conta = warehouses.code; CNPJ do emitente só com dígitos; emissão da NF; a evidência gravada.
      contexto ??= (async () => {
        const { data, error } = await supabase
          .from("nfe_recebimentos")
          .select("cnpj_emitente, data_emissao, warehouses(code)")
          .eq("id", nfeId)
          .maybeSingle();
        if (error) throw new Error(`nfe_recebimentos (contexto da conversão): ${error.message}`);
        if (!data) throw new Error("nfe_recebimentos (contexto da conversão): NF sumiu");
        const cnpj = String(data.cnpj_emitente ?? "").replace(/[^0-9]/g, "");
        return {
          conta: (data.warehouses as WarehouseJoin | null)?.code ?? null,
          cnpj: cnpj === "" ? null : cnpj,
          emissao: (data.data_emissao as string | null) ?? null,
        };
      })();
      const ctx = await contexto;
      const { data, error } = await supabase.rpc("recebimento_resolver_conversao", {
        p_conta: ctx.conta,
        p_produto_omie_id: item.produto_omie_id,
        p_cnpj: ctx.cnpj,
        p_quantidade_nfe: item.quantidade_nfe,
        p_data_emissao: ctx.emissao,
        p_evidencia: evidenciaOmie,
      });
      if (error) throw new Error(`recebimento_resolver_conversao: ${error.message}`);
      if (!Array.isArray(data)) throw new Error("recebimento_resolver_conversao: resposta sem linhas");
      if (data.length > 1) throw new Error(`recebimento_resolver_conversao: ${data.length} linhas (esperada 1)`);
      if (data.length === 0) return null;
      const l = data[0] as Record<string, unknown>;
      // Fora do contrato SQL = erro, nunca `null` (Codex 1.5-B P2.10): um `r_conversao_id` ausente ou
      // malformado viraria "sem regra" e casaria com o `null` de um item `mesma_unidade`.
      const campos = ["r_status", "r_conversao_id", "r_quantidade_esperada", "r_unidade_estoque"];
      for (const c of campos) if (!(c in l)) throw new Error(`recebimento_resolver_conversao: resposta sem ${c}`);
      const uuidOuNulo = (v: unknown) => {
        if (v === null) return null;
        if (typeof v === "string" && /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(v)) return v.toLowerCase();
        throw new Error("recebimento_resolver_conversao: r_conversao_id fora do contrato (uuid ou null)");
      };
      const textoOuNulo = (v: unknown, c: string) => {
        if (v === null || typeof v === "string") return v as string | null;
        throw new Error(`recebimento_resolver_conversao: ${c} fora do contrato`);
      };
      const q = l.r_quantidade_esperada;
      if (q !== null && !(typeof q === "number" && Number.isInteger(q))) {
        throw new Error("recebimento_resolver_conversao: r_quantidade_esperada fora do contrato (inteiro ou null)");
      }
      return {
        status: textoOuNulo(l.r_status, "r_status"),
        conversaoId: uuidOuNulo(l.r_conversao_id),
        quantidadeEsperada: q as number | null,
        unidadeEstoque: textoOuNulo(l.r_unidade_estoque, "r_unidade_estoque"),
      };
    },
  };
}
