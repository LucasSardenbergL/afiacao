// omie-sync-vendas-items
// Lista NF-es emitidas (vendas) via Omie produtos/nfconsultar/ ListarNF
// e popula venda_items_history com 1 linha por item válido (CFOP de venda).
//
// Body: { empresa: "OBEN" | "COLACOR", dias?: number, data_inicial?: "YYYY-MM-DD", data_final?: "YYYY-MM-DD" }
// Defaults: empresa = "OBEN", dias = 180. `data_inicial`+`data_final` (juntas, ≤ 31 dias) trocam a
// janela móvel por um intervalo explícito — o backfill de dias perdidos (ver janela.ts).

import { createClient } from "npm:@supabase/supabase-js@2";
import { avaliarPagina, proximoTotalPaginas } from "../_shared/omie-paginacao.ts";
import { chamarOmie, classificarResposta } from "../_shared/omie-cliente.ts";
import { mensagemDeErro } from "../_shared/erro-mensagem.ts";
import { classificarSonda, EDGE, EFEITO, erroSondaAmbigua, FONTE, respostaSonda, VERSAO } from "./versao.ts";
import { authorizeCronOrStaff } from "../_shared/auth.ts";
import { recusarHumanoNaoMaster } from "../_shared/gate-master.ts";
import { fetchAll } from "../_shared/paginate.ts";
import { isoParaOmie, resolverJanela } from "./janela.ts";

// ─── Type definitions ───

/** Resposta genérica de uma chamada à API Omie nfconsultar */
interface OmieNfResponseData {
  faultstring?: string;
  faultcode?: string;
  total_de_paginas?: number;
  nfCadastro?: OmieNfRecord[];
  [k: string]: unknown;
}

/** Bloco prod (produto) dentro de det */
interface OmieNfProd {
  CFOP?: string | number;
  cfop?: string | number;
  cProd?: string;
  xProd?: string;
  NCM?: string;
  uCom?: string;
  qCom?: string | number;
  vUnCom?: string | number;
  vProd?: string | number;
}

/** Bloco nfProdInt (chaves internas Omie do produto) */
interface OmieNfProdInt {
  nCodProd?: number | string;
  cCodProdInt?: string;
}

/** Item det (detalhe) de uma NF-e */
interface OmieNfDetItem {
  prod?: OmieNfProd;
  nfProdInt?: OmieNfProdInt;
  [k: string]: unknown;
}

/** Bloco ide (identificação) da NF-e */
interface OmieNfIde {
  nNF?: string | number;
  serie?: string | number;
  dEmi?: string;
  [k: string]: unknown;
}

/** Bloco compl (complementares) da NF-e */
interface OmieNfCompl {
  cChaveNFe?: string;
  [k: string]: unknown;
}

/** Bloco destinatário (nfDestInt ou dest) */
interface OmieNfDest {
  nCodCli?: number | string;
  cRazao?: string;
  cnpj_cpf?: string;
  [k: string]: unknown;
}

/** Registro de NF-e retornado por ListarNF */
interface OmieNfRecord {
  ide?: OmieNfIde;
  compl?: OmieNfCompl;
  nfDestInt?: OmieNfDest;
  dest?: OmieNfDest;
  det?: OmieNfDetItem[];
  [k: string]: unknown;
}

/** Linha pronta para inserir em venda_items_history */
interface VendaItemHistoryRow {
  empresa: string;
  nfe_chave_acesso: string;
  nfe_numero: string | null;
  nfe_serie: string | null;
  data_emissao: string;
  cliente_codigo_omie: number | null;
  cliente_razao_social: string | null;
  cliente_cnpj_cpf: string | null;
  cliente_uf: string | null;
  cliente_cidade: string | null;
  sku_codigo_omie: number;
  sku_codigo: string | null;
  sku_descricao: string | null;
  sku_ncm: string | null;
  sku_unidade: string | null;
  quantidade: number;
  valor_unitario: number | null;
  valor_total: number | null;
  cfop: string | null;
  raw_data: unknown;
}

/** Linha já existente em venda_items_history (apenas chave usada no incremental) */
interface VendaItemKeyRow {
  nfe_chave_acesso: string | null;
}

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers":
    "authorization, x-client-info, apikey, content-type",
};

const OMIE_NF_URL = "https://app.omie.com.br/api/v1/produtos/nfconsultar/";
const RATE_LIMIT_MS = 1100;
const TIMEOUT_GUARD_MS = 25_000; // retornar antes do gateway cortar (~30s)
// Teto de RELÓGIO por request (#2017). O guard acima é do RUN inteiro; sem teto por request um
// socket pendurado consome os 25s sozinho e o isolate morre sem passar pelo catch. Fica abaixo do
// guard de propósito: request algum do Omie leva 20s em operação normal.
const FETCH_TIMEOUT_MS = 20_000;
const MAX_RETRIES = 3;
// Teto anti-runaway do ListarNF: 500 × 50 = 25k NF-es numa janela >> volume real de 180d.
const MAX_PAGINAS_NF = 500;

// CFOPs de operações que NÃO são venda → pular item
const CFOPS_NAO_VENDA = new Set<string>([
  // Devoluções de compra
  "1202", "2202",
  // Lançamentos simbólicos
  "5920", "6920",
  // Transferências entre estabelecimentos
  "5151", "5152", "5153", "6151", "6152", "6153",
  // Bonificações / amostras / brindes
  "5910", "6910", "5911", "6911",
  // Perdas, roubos, deterioração / quebra
  "5927", "6927", "5928", "6928",
  // Outras saídas não-venda
  "5949", "6949",
]);

function normalizeCfop(raw: unknown): string {
  if (raw === null || raw === undefined) return "";
  return String(raw).replace(/\D/g, "");
}

function preenchido(v: unknown): boolean {
  return v !== undefined && v !== null && String(v).trim() !== "";
}

function sleep(ms: number) {
  return new Promise((r) => setTimeout(r, ms));
}

function getOmieCreds(empresa: string): { app_key: string; app_secret: string } | null {
  const e = empresa.toUpperCase();
  if (e === "OBEN") {
    return {
      app_key: Deno.env.get("OMIE_OBEN_APP_KEY") ?? "",
      app_secret: Deno.env.get("OMIE_OBEN_APP_SECRET") ?? "",
    };
  }
  if (e === "COLACOR") {
    return {
      app_key: Deno.env.get("OMIE_COLACOR_APP_KEY") ?? "",
      app_secret: Deno.env.get("OMIE_COLACOR_APP_SECRET") ?? "",
    };
  }
  return null;
}

interface OmieCallResult {
  ok: boolean;
  status: number;
  data?: OmieNfResponseData;
  error?: string;
  apiBlocked?: boolean;
}

// Transporte, teto de relógio e retentativa: núcleo compartilhado (_shared/omie-cliente.ts, M-48),
// sob o deadline do RUN — o teto do request ENCOLHE conforme o run se aproxima dele, e sem tempo
// viável nem abrimos socket. Toda falha volta `ok:false`: o caller LANÇA em `!result.ok`
// (fail-closed), nunca lê isto como fim da fonte. 425 e o "processo bloqueado" do Omie são
// definitivos (apiBlocked); 429 recua 2s×tentativa; rede 1s×tentativa.
async function chamadaOmie(
  app_key: string,
  app_secret: string,
  call: string,
  param: Record<string, unknown>,
  deadline: number,
  conta: string,
): Promise<OmieCallResult> {
  const processoBloqueado = (fs: string | null) => !!fs && /processo/i.test(fs) && /bloqueado|aguard/i.test(fs);
  let res;
  try {
    res = await chamarOmie(
      { url: OMIE_NF_URL, metodo: call, param, credenciais: { appKey: app_key, appSecret: app_secret } },
      {
        conta,
        deadline,
        tetoPorRequestMs: FETCH_TIMEOUT_MS,
        maxTentativas: MAX_RETRIES,
        classificar: (r) => (r.status === 425 || processoBloqueado(r.faultstring) ? "final" : classificarResposta(r)),
        atrasoMs: (tentativa, m) => (m.resposta?.status === 429 ? 2000 : 1000) * tentativa,
        aoRepetir: ({ tentativa, atrasoMs, motivo }) =>
          console.warn(`chamadaOmie transitório (${motivo}), aguardando ${atrasoMs}ms (tentativa ${tentativa})`),
      },
    );
  } catch (err) {
    // mensagemDeErro, não String(err): o erro do supabase-js é objeto PLANO e String() nele
    // rende "[object Object]" — o motivo vai para log e para o resumo do run (gate #1642).
    const detalhe = mensagemDeErro(err) ?? "erro de rede sem mensagem";
    console.error(`chamadaOmie sem resposta:`, detalhe);
    return { ok: false, status: 0, error: `erro de rede ou sem tempo antes do deadline do run: ${detalhe}` };
  }

  if (res.status === 425) {
    return { ok: false, status: 425, error: "MISUSE_API_PROCESS", apiBlocked: true };
  }
  if (res.status === 429) {
    return { ok: false, status: 429, error: "rate limit Omie persistiu (retentativas ou deadline do run)" };
  }
  if (res.corpo === null) {
    return { ok: false, status: res.status, error: `invalid JSON: ${res.texto.slice(0, 200)}` };
  }
  if (res.faultstring || res.faultcode) {
    const fs = res.faultstring ?? "";
    // Soft-throttle messages from Omie
    if (processoBloqueado(fs)) {
      return { ok: false, status: 425, error: fs, apiBlocked: true };
    }
    return { ok: false, status: res.status, error: fs || "Omie fault" };
  }
  // Qualquer status não-2xx sem `faultstring` (500/502/503 com corpo `{}` de proxy) é FALHA —
  // lido como `ok:true` com `data` vazio, lista e total ausentes viravam fim da fonte pelo
  // `avaliarPagina`. O guard de paginação não alcança o que o wrapper já aprovou.
  if (!res.ok) {
    return { ok: false, status: res.status, error: `HTTP ${res.status}: ${res.texto.slice(0, 200)}` };
  }
  return { ok: true, status: res.status, data: res.corpo as OmieNfResponseData };
}

// `versao` em TODA resposta (sucesso e erro), não só na da sonda — é a metade da prova que
// dispensa invocação. O `omie-cron-diario` faz `JSON.parse` do corpo deste step e o devolve
// inteiro em `resultados.vendas.body`, então o marcador viaja para `net._http_response` no tick de
// 2h do jobid 52 e o deploy se prova sem ninguém chamar nada, sem cron secret e sem pagar efeito.
function jsonRes(body: Record<string, unknown>, status = 200) {
  return new Response(JSON.stringify({ ...body, versao: VERSAO, edge: EDGE, fonte: FONTE }), {
    status,
    headers: { ...corsHeaders, "Content-Type": "application/json" },
  });
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") {
    return new Response("ok", { headers: corsHeaders });
  }
  const auth = await authorizeCronOrStaff(req);
  if (!auth.ok) {
    return jsonRes({ error: "Unauthorized" }, 401);
  }

  // ⚠️ SONDA DE VERSÃO — logo após o gate (que já aceita x-cron-secret) e ANTES do createClient,
  // da varredura no Omie e de qualquer escrita. O parse do corpo SUBIU para cá de propósito: no
  // desenho anterior ele vinha depois do gate de credenciais, e a sonda ali já teria custo.
  // Daqui pra frente a edge reescreve `venda_items_history`, a série de demanda por SKU.
  // req.json() é one-shot: o corpo lido aqui é reaproveitado no fluxo real abaixo.
  // Ver versao.ts / _shared/sonda-versao.ts.
  const body = await req.json().catch(() => ({}));

  const decisaoSonda = classificarSonda(body);
  if (decisaoSonda.tipo === "sonda") return jsonRes(respostaSonda(VERSAO), 200);
  // Fail-CLOSED: `probe` com valor não reconhecido NUNCA cai no fluxo real por omissão.
  if (decisaoSonda.tipo === "ambiguo") {
    return jsonRes({ error: erroSondaAmbigua(decisaoSonda.valor, EFEITO) }, 400);
  }
  // Humano só master (decisão do founder, 24/12/2026): nenhuma tela chama, e o corpo escolhe a empresa.
  const recusa = await recusarHumanoNaoMaster(req, auth, "sincronizar os itens de venda do Omie");
  if (recusa) return recusa;

  const startedAt = Date.now();
  // Relógio ÚNICO do run: todo request e todo backoff do chamadaOmie se medem contra ESTE instante,
  // o mesmo que o TIMEOUT_GUARD_MS do laço de paginação usa. Teto por request isolado não bastaria
  // — a última tentativa poderia COMEÇAR faltando 1s para o guard e morrer no meio, sem catch.
  const deadline = startedAt + TIMEOUT_GUARD_MS;

  try {
    // Corpo já consumido no bloco da sonda acima (req.json() é one-shot) — uma segunda leitura
    // devolveria vazio e `empresa`/`dias` do chamador seriam descartados em SILÊNCIO.
    const empresa = String(body.empresa ?? "OBEN").toUpperCase();
    // Janela: `data_inicial`/`data_final` (backfill cirúrgico, ver janela.ts) ou `dias` até hoje.
    const resJanela = resolverJanela(body as Record<string, unknown>, new Date());
    if (!resJanela.ok) return jsonRes({ ok: false, error: resJanela.erro }, 400);
    const janela = resJanela.janela;

    const creds = getOmieCreds(empresa);
    if (!creds || !creds.app_key || !creds.app_secret) {
      return jsonRes({ ok: false, error: `Credenciais Omie ausentes para ${empresa}` }, 400);
    }

    const supabase = createClient(
      Deno.env.get("SUPABASE_URL")!,
      Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!,
    );

    const dEmiInicial = isoParaOmie(janela.inicio);
    const dEmiFinal = isoParaOmie(janela.fim);

    console.log(`[${empresa}] Período: ${dEmiInicial} → ${dEmiFinal} (${janela.origem})`);

    // Pré-carregar chaves já processadas (modo incremental). PAGINADO: o single-shot antigo parava
    // na capa de 1.000 linhas do PostgREST (linhas = ITENS, não NFs) e, numa janela larga como a
    // revisita de 30 dias ou um backfill, as chaves além da capa voltavam a ser "novas". E a falha de
    // leitura LANÇA (fetchAll): seguir com o conjunto vazio regravaria a janela inteira em silêncio.
    const existingRows = await fetchAll<VendaItemKeyRow>(
      (de, ate) =>
        supabase
          .from("venda_items_history")
          .select("nfe_chave_acesso")
          .eq("empresa", empresa)
          .gte("data_emissao", janela.inicio)
          .lte("data_emissao", janela.fim)
          // (chave, sku) é o UNIQUE do upsert abaixo → ordem estável entre as páginas.
          .order("nfe_chave_acesso", { ascending: true })
          .order("sku_codigo_omie", { ascending: true })
          .range(de, ate),
      "venda_items_history (chaves da janela)",
    );
    const chavesExistentes = new Set<string>(
      existingRows
        .map((r) => r.nfe_chave_acesso)
        .filter((k): k is string => !!k),
    );
    console.log(`[${empresa}] Chaves já processadas: ${chavesExistentes.size}`);

    // Contadores
    let nfes_listadas = 0;
    let nfes_processadas = 0;
    let nfes_puladas_ja_existentes = 0;
    let nfes_fora_da_janela = 0;
    let nfes_rejeitadas_status = 0;
    let consultas_detalhadas = 0;
    let itens_processados = 0;
    let itens_pulados_cfop = 0;
    let erros = 0;
    let interrompido_por_timeout = false;
    let interrompido_por_api_block = false;

    const skusDistintos = new Set<number>();
    const clientesDistintos = new Set<number>();

    // Loop de páginas
    let pagina = 1;
    let totalPaginas = 1;
    // 100 (máximo do ListarNF): a revisita de 30 dias e o backfill pagam a LISTAGEM mesmo quando
    // pulam toda NF já gravada — metade das páginas é metade das pausas de rate limit no guard de 25s.
    const registrosPorPagina = 100;

    pageLoop: while (pagina <= totalPaginas) {
      // Timeout guard
      if (Date.now() - startedAt > TIMEOUT_GUARD_MS) {
        interrompido_por_timeout = true;
        console.warn("Timeout guard: interrompendo loop de páginas");
        break;
      }

      const param = {
        pagina,
        registros_por_pagina: registrosPorPagina,
        apenas_importado_api: "N",
        dEmiInicial,
        dEmiFinal,
        tpNF: "1", // 1 = saída/venda
        filtrar_por_status: "N",
        ordenar_por: "CODIGO",
      };

      const result = await chamadaOmie(creds.app_key, creds.app_secret, "ListarNF", param, deadline, empresa);
      consultas_detalhadas++;

      if (result.apiBlocked) {
        interrompido_por_api_block = true;
        console.error("API block (425) detectado, interrompendo");
        break;
      }
      // Página que falha após os retries LANÇA: o erros++/continue antigo PULAVA a página
      // pra sempre (pagina++) e as NF-es dela sumiam do venda_items_history com o run
      // devolvendo ok:true. A retomada é o incremental por chave (próximo run re-cobre).
      if (!result.ok) {
        throw new Error(`ListarNF página ${pagina} falhou após retries: ${result.error}`);
      }

      const data: OmieNfResponseData = result.data ?? {};
      // Piso monotônico + teto fail-fast (_shared/omie-paginacao.ts): o `?? 1` por resposta
      // encolhia o teto numa intermediária sem o campo e a cauda da janela era perdida.
      totalPaginas = proximoTotalPaginas(totalPaginas, data.total_de_paginas, MAX_PAGINAS_NF);
      const nfes: OmieNfRecord[] = Array.isArray(data.nfCadastro) ? data.nfCadastro : [];
      const veredicto = avaliarPagina(nfes.length, pagina, totalPaginas);
      if (veredicto === "anomalia") {
        throw new Error(`página ${pagina}/${totalPaginas} do ListarNF veio vazia antes do fim declarado — abortando (retrato parcial)`);
      }
      if (veredicto === "fim") break;
      nfes_listadas += nfes.length;

      // Diagnóstico do primeiro payload (apenas página 1)
      if (pagina === 1 && nfes.length > 0) {
        const sample = nfes[0];
        console.log(
          `[${empresa}] SAMPLE keys=${Object.keys(sample).join(",")} det_len=${
            Array.isArray(sample?.det) ? sample.det.length : "no_det"
          } compl_keys=${Object.keys(sample?.compl ?? {}).join(",")} ide_keys=${
            Object.keys(sample?.ide ?? {}).join(",")
          }`,
        );
        if (Array.isArray(sample?.det) && sample.det[0]) {
          console.log(
            `[${empresa}] SAMPLE det[0] keys=${Object.keys(sample.det[0]).join(",")} prod_keys=${
              Object.keys(sample.det[0]?.prod ?? {}).join(",")
            } nfProdInt_keys=${Object.keys(sample.det[0]?.nfProdInt ?? {}).join(",")}`,
          );
          console.log(
            `[${empresa}] SAMPLE nfDestInt_keys=${Object.keys(sample?.nfDestInt ?? {}).join(",")} dest_keys=${Object.keys(sample?.dest ?? {}).join(",")}`,
          );
        }
      }

      console.log(
        `[${empresa}] Página ${pagina}/${totalPaginas} → ${nfes.length} NF-es listadas`,
      );

      // Processar cada NF-e
      for (const nf of nfes) {
        // Timeout guard interno
        if (Date.now() - startedAt > TIMEOUT_GUARD_MS) {
          interrompido_por_timeout = true;
          break pageLoop;
        }

        try {
          const ide: OmieNfIde = nf?.ide ?? {};
          const compl: OmieNfCompl = nf?.compl ?? {};
          const dest: OmieNfDest = nf?.nfDestInt ?? nf?.dest ?? {};
          const det: OmieNfDetItem[] = Array.isArray(nf?.det) ? nf.det : [];

          const chave: string = String(compl?.cChaveNFe ?? "").trim();
          const numero: string = String(ide?.nNF ?? "").trim();
          const serie: string = String(ide?.serie ?? "").trim();

          // Data de emissão DD/MM/AAAA → YYYY-MM-DD
          const dEmiRaw: string = String(ide?.dEmi ?? "").trim();
          let dataEmissao: string | null = null;
          if (/^\d{2}\/\d{2}\/\d{4}$/.test(dEmiRaw)) {
            const [d, m, y] = dEmiRaw.split("/");
            dataEmissao = `${y}-${m}-${d}`;
          } else if (/^\d{4}-\d{2}-\d{2}$/.test(dEmiRaw)) {
            dataEmissao = dEmiRaw;
          }

          if (!chave || !dataEmissao) {
            console.warn(`NF sem chave/data, pulando (numero=${numero})`);
            continue;
          }

          // A janela delimita a ESCRITA, não só a leitura das chaves: NF que o Omie devolver fora de
          // [inicio, fim] não é gravada (um backfill de 11–20/05 não pode regravar 10 ou 21/05).
          if (dataEmissao < janela.inicio || dataEmissao > janela.fim) {
            nfes_fora_da_janela++;
            continue;
          }

          // Documento que não é venda VÁLIDA não entra na série de demanda. A Fase 0 fiscal achou
          // números inutilizados que o ListarNF lista como válidos (docs/historico/fiscal-fase0-medicao.md
          // §PR0.2); rejeitar quando o próprio ListarNF já marca inutilização, cancelamento ou
          // homologação é a defesa barata (campo ausente = sem efeito; o caso só visível no
          // ObterNfe segue fora deste PR).
          if (preenchido(ide.dInut) || preenchido(ide.dCan) || String(ide.tpAmb ?? "") === "2") {
            nfes_rejeitadas_status++;
            continue;
          }

          if (chavesExistentes.has(chave)) {
            nfes_puladas_ja_existentes++;
            continue;
          }

          const clienteCodigo = dest?.nCodCli != null ? Number(dest.nCodCli) : null;
          const clienteRazao = dest?.cRazao ?? null;
          const clienteDoc = dest?.cnpj_cpf ?? null;

          if (clienteCodigo) clientesDistintos.add(clienteCodigo);

          const rows: VendaItemHistoryRow[] = [];
          let itensValidosNesta = 0;

          for (const it of det) {
            const prod = it?.prod ?? {};
            const prodInt = it?.nfProdInt ?? {};
            const cfop = normalizeCfop(prod?.CFOP ?? prod?.cfop);

            if (cfop && CFOPS_NAO_VENDA.has(cfop)) {
              itens_pulados_cfop++;
              continue;
            }

            // ID interno Omie do produto (bigint)
            const skuOmie = prodInt?.nCodProd != null ? Number(prodInt.nCodProd) : null;
            if (!skuOmie || !Number.isFinite(skuOmie)) {
              continue;
            }

            const qtde = Number(prod?.qCom ?? 0);
            const valorTotal = prod?.vProd != null ? Number(prod.vProd) : null;
            const valorUnitario = prod?.vUnCom != null
              ? Number(prod.vUnCom)
              : (qtde > 0 && valorTotal != null ? valorTotal / qtde : null);

            skusDistintos.add(skuOmie);

            rows.push({
              empresa,
              nfe_chave_acesso: chave,
              nfe_numero: numero || null,
              nfe_serie: serie || null,
              data_emissao: dataEmissao,
              cliente_codigo_omie: clienteCodigo,
              cliente_razao_social: clienteRazao,
              cliente_cnpj_cpf: clienteDoc,
              cliente_uf: null,
              cliente_cidade: null,
              sku_codigo_omie: skuOmie,
              sku_codigo: prod?.cProd ?? prodInt?.cCodProdInt ?? null,
              sku_descricao: prod?.xProd ?? null,
              sku_ncm: prod?.NCM ?? null,
              sku_unidade: prod?.uCom ?? null,
              quantidade: qtde,
              valor_unitario: Number.isFinite(valorUnitario as number) ? valorUnitario : null,
              valor_total: Number.isFinite(valorTotal as number) ? valorTotal : null,
              cfop: cfop || null,
              raw_data: it,
            });
            itensValidosNesta++;
          }

          if (rows.length > 0) {
            // Consolidar duplicatas (mesmo SKU 2x na mesma NF) somando qtd e valor_total
            const dedup = new Map<number, VendaItemHistoryRow>();
            for (const r of rows) {
              const key = r.sku_codigo_omie;
              const existing = dedup.get(key);
              if (!existing) {
                dedup.set(key, { ...r });
              } else {
                existing.quantidade = Number(existing.quantidade) + Number(r.quantidade);
                existing.valor_total = Number(existing.valor_total ?? 0) + Number(r.valor_total ?? 0);
                existing.valor_unitario = existing.quantidade > 0
                  ? existing.valor_total / existing.quantidade
                  : existing.valor_unitario;
              }
            }
            const dedupedRows = Array.from(dedup.values());

            const { error: upErr } = await supabase
              .from("venda_items_history")
              .upsert(dedupedRows, { onConflict: "nfe_chave_acesso,sku_codigo_omie" });

            if (upErr) {
              erros++;
              console.error(`Upsert erro NF ${numero}:`, upErr.message);
            } else {
              itens_processados += dedupedRows.length;
              chavesExistentes.add(chave);
              nfes_processadas++;
            }
          } else {
            nfes_processadas++;
            chavesExistentes.add(chave);
          }
        } catch (err) {
          erros++;
          const msg = err instanceof Error ? err.message : String(err);
          console.error("Erro processando NF:", msg);
        }
      }

      pagina++;
      // Sem pausa depois da última página: ela só gastava guard de 25s.
      if (pagina <= totalPaginas) await sleep(RATE_LIMIT_MS);
    }

    const summary = {
      empresa,
      nfes_listadas,
      nfes_processadas,
      nfes_puladas_ja_existentes,
      nfes_fora_da_janela,
      nfes_rejeitadas_status,
      consultas_detalhadas,
      itens_processados,
      itens_pulados_cfop,
      skus_distintos: skusDistintos.size,
      clientes_distintos: clientesDistintos.size,
      erros,
      interrompido_por_timeout,
      interrompido_por_api_block,
    };

    // `completo` separa "cobri a janela inteira" de "parei no meio" (timeout de 25s ou bloqueio
    // 425 da API). Os dois são retomada legítima — o incremental por chave re-cobre no próximo
    // run —, mas o caller (omie-cron-diario) só via `ok:true` e não tinha COMO distinguir uma
    // janela coberta de uma janela pela metade. Sinal explícito > silêncio otimista.
    // `erros === 0` entra (Codex 2026-12-12): upsert recusado contava `erros:1` com `completo:true`,
    // e quem dispara um backfill lia a janela como coberta.
    const completo = !interrompido_por_timeout && !interrompido_por_api_block && erros === 0;
    return jsonRes({
      ok: true,
      completo,
      // Eco da janela efetivamente varrida: quem dispara um backfill confere o intervalo aqui.
      janela,
      duracao_ms: Date.now() - startedAt,
      summary: [summary],
    }, 200);
  } catch (err) {
    console.error("Fatal error:", err);
    const msg = err instanceof Error ? err.message : String(err);
    return jsonRes({ ok: false, error: msg }, 500);
  }
});
