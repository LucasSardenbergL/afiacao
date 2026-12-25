// ─────────────────────────────────────────────────────────────────────────────
// cmc-snapshot-backfill — Fase 2b (defasagem por cliente).
//
// Popula public.cmc_snapshot com o CMC histórico do Omie (ListarPosEstoque por
// dDataPosicao). Uma RPC Postgres não chama o Omie → este edge é a ponte: lê o
// Omie e ESCREVE no banco (SERVICE_ROLE_KEY + upsert idempotente).
//
// DOIS modos (body.modo):
//  (a) "exato"  — { account, itens:[{ omie_codigo_produto, data_posicao }] }
//      Pra cada item, chama ListarPosEstoque com dDataPosicao = a data EXATA da
//      âncora e grava o nCMC daquele produto naquela data. É a defesa contra o
//      falso-positivo crítico (Codex #1): a grade mensal poderia ver o CMC de uma
//      data distante e fabricar alta-fantasma; o exato-por-âncora elimina isso.
//  (b) "grade"  — { account, dataInicio, dataFim }
//      Pra cada mês no range, pega o CMC de TODOS os produtos numa data-âncora do
//      mês (dia 15) e grava. Cobertura barata de fallback (paginado, bulk).
//
// Espelha cmc-snapshot-smoke (callOmie serializado+retry pro lock do Omie,
// getCredentials, normalizaDataPosicao, auth) + o write do omie-analytics-sync.
// Idempotente: upsert on conflict (account, omie_codigo_produto, data_posicao).
//
// Invocar (exemplos):
//   POST /functions/v1/cmc-snapshot-backfill
//   Authorization: Bearer <JWT staff ou SERVICE_ROLE_KEY>   (ou x-cron-secret)
//   { "modo":"exato", "account":"colacor_vendas",
//     "itens":[{"omie_codigo_produto":1234567890,"data_posicao":"2026-03-20"}] }
//   { "modo":"grade", "account":"vendas", "dataInicio":"2025-01-01", "dataFim":"2026-06-01" }
//   (datas aceitam ISO YYYY-MM-DD ou DD/MM/YYYY; o Omie recebe DD/MM/YYYY)
//
// ── Cron mensal (colar no SQL Editor do Lovable — migration custom NÃO auto-aplica) ──
// Roda dia 1 de cada mês 04:00 UTC, grade do mês anterior nas 3 contas. O
// timeout_milliseconds EXPLÍCITO é OBRIGATÓRIO (default 5s mata o backfill silencioso;
// cron.job_run_details=succeeded só prova o ENQUEUE — a verdade HTTP está em net._http_response).
//
//   SELECT cron.schedule(
//     'cmc-snapshot-backfill-grade-mensal',
//     '0 4 1 * *',
//     $cron$
//     SELECT net.http_post(
//       url := 'https://fzvklzpomgnyikkfkzai.supabase.co/functions/v1/cmc-snapshot-backfill',
//       headers := jsonb_build_object(
//         'Content-Type','application/json',
//         'x-cron-secret',(SELECT decrypted_secret FROM vault.decrypted_secrets WHERE name='CRON_SECRET' LIMIT 1)
//       ),
//       body := jsonb_build_object(
//         'modo','grade','account','vendas',
//         'dataInicio', to_char(date_trunc('month', now() - interval '1 month'),'YYYY-MM-DD'),
//         'dataFim',    to_char(date_trunc('month', now() - interval '1 month'),'YYYY-MM-DD')
//       ),
//       timeout_milliseconds := 600000
//     );
//     $cron$
//   );
//   -- repetir o bloco trocando account p/ 'colacor_vendas' e 'servicos' (nomes de job distintos).
// ─────────────────────────────────────────────────────────────────────────────
import { createClient } from "npm:@supabase/supabase-js@2";
import { authorizeCronOrStaff, corsHeaders } from "../_shared/auth.ts";
import { recusarHumanoNaoMaster } from "../_shared/gate-master.ts";
import {
  decidirRetentativaCmcSnapshot,
  MAX_TENTATIVAS_CMC_SNAPSHOT,
  mensagemFaultstringOmie,
  mensagemHttpOmie,
} from "../_shared/cmc-snapshot-retry.ts";
import { avaliarPagina, proximoTotalPaginas } from "../_shared/omie-paginacao.ts";
import { classificarSonda, EFEITO, erroSondaAmbigua, respostaSonda, VERSAO } from "./versao.ts";

const OMIE_API_URL = "https://app.omie.com.br/api/v1";

type OmieAccount = "vendas" | "servicos" | "colacor_vendas";
const CONTAS_VALIDAS: OmieAccount[] = ["vendas", "servicos", "colacor_vendas"];

interface OmieEstoqueProduto {
  nCodProd?: number;
  nSaldo?: number;
  nCMC?: number;
  nPrecoMedio?: number;
}
interface OmieListarPosEstoqueResponse {
  produtos?: OmieEstoqueProduto[];
  nTotPaginas?: number;
  faultstring?: string;
}

interface PosicaoCmc { cmc: number; saldo: number | null }
interface LinhaSnapshot {
  account: string; omie_codigo_produto: number; data_posicao: string; cmc: number; saldo: number | null;
}

// nSaldo presente e finito vira número (0 de verdade inclusive); ausente/não-numérico ⇒ null.
function saldoOuNull(v: unknown): number | null {
  return typeof v === "number" && Number.isFinite(v) ? v : null;
}

// Mesmas credenciais por conta que o omie-analytics-sync / cmc-snapshot-smoke
// (vendas=Oben, colacor_vendas=Colacor, servicos=Colacor SC).
function getCredentials(account: OmieAccount) {
  if (account === "vendas") {
    return { key: Deno.env.get("OMIE_OBEN_APP_KEY"), secret: Deno.env.get("OMIE_OBEN_APP_SECRET") };
  }
  if (account === "colacor_vendas") {
    return { key: Deno.env.get("OMIE_COLACOR_APP_KEY"), secret: Deno.env.get("OMIE_COLACOR_APP_SECRET") };
  }
  return { key: Deno.env.get("OMIE_COLACOR_SC_APP_KEY"), secret: Deno.env.get("OMIE_COLACOR_SC_APP_SECRET") };
}

// Chamada Omie com retry curto p/ flakiness transitória — INCLUI o lock de concorrência do Omie
// ("Já existe uma requisição desse método sendo executada"). Por isso TODAS as chamadas deste edge
// são serializadas (await sequencial), nunca Promise.all.
//
// A classificação da falha e a redação da credencial ecoada vivem em `_shared/cmc-snapshot-retry.ts`
// (lógica pura, testada) — este arquivo é só o transporte. O bloco ad-hoc que morava aqui tinha dois
// defeitos: casava código HTTP por DÍGITO CRU (`includes("503")`, que casa dentro da app_key ecoada
// pela faultstring de credencial) e comparava marcadores ACENTUADOS contra texto só `.toLowerCase()`
// — o próprio lock acima deixava de ser reconhecido quando o Omie o emitia sem acento.
async function callOmie(
  account: OmieAccount,
  endpoint: string,
  call: string,
  params: Record<string, unknown>,
): Promise<OmieListarPosEstoqueResponse> {
  const creds = getCredentials(account);
  if (!creds.key || !creds.secret) throw new Error(`Credenciais Omie (${account}) não configuradas`);
  const body = { call, app_key: creds.key, app_secret: creds.secret, param: [params] };

  let lastErr: Error | null = null;
  for (let attempt = 1; attempt <= MAX_TENTATIVAS_CMC_SNAPSHOT; attempt++) {
    try {
      const res = await fetch(`${OMIE_API_URL}/${endpoint}`, {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify(body),
      });
      // HTTP não-2xx LANÇA antes de o corpo virar payload — cai no catch abaixo, que já
      // classifica 5xx como transitório e retenta com backoff, e no fim propaga. Sem isto, um
      // 429/5xx cujo corpo parseia SEM `faultstring` devolvia objeto sem nTotPaginas e sem
      // produtos, que o laço lê como página vazia no fim declarado (EOF) — e o snapshot de CMC
      // é GRAVADO truncado. Os guards de paginação não alcançam o que o wrapper já aprovou.
      if (!res.ok) {
        throw new Error(mensagemHttpOmie(account, res.status, await res.text()));
      }
      const result = (await res.json()) as OmieListarPosEstoqueResponse;
      if (result.faultstring) throw new Error(mensagemFaultstringOmie(account, result.faultstring));
      return result;
    } catch (e) {
      lastErr = e instanceof Error ? e : new Error(String(e));
      const decisao = decidirRetentativaCmcSnapshot(lastErr.message, attempt);
      if (!decisao.retentar) throw lastErr;
      await new Promise((r) => setTimeout(r, decisao.atrasoMs));
    }
  }
  throw lastErr ?? new Error(`Omie (${account}): falha após ${MAX_TENTATIVAS_CMC_SNAPSHOT} tentativas`);
}

// Aceita ISO (YYYY-MM-DD) ou pt-BR (DD/MM/YYYY) e devolve o que o Omie espera (DD/MM/YYYY).
function normalizaDataPosicao(s: string): string {
  const iso = /^(\d{4})-(\d{2})-(\d{2})$/.exec(s);
  if (iso) return `${iso[3]}/${iso[2]}/${iso[1]}`;
  if (/^\d{2}\/\d{2}\/\d{4}$/.test(s)) return s;
  throw new Error(`Data inválida "${s}" — use YYYY-MM-DD ou DD/MM/YYYY`);
}

// DD/MM/YYYY → "YYYY-MM-DD" (a coluna data_posicao é date; o upsert grava ISO).
function brParaIso(ddmmyyyy: string): string {
  const m = /^(\d{2})\/(\d{2})\/(\d{4})$/.exec(ddmmyyyy);
  if (!m) throw new Error(`Data BR inválida "${ddmmyyyy}"`);
  return `${m[3]}-${m[2]}-${m[1]}`;
}

// Pagina ListarPosEstoque numa data e devolve mapa nCodProd -> { cmc, saldo } (só CMC > 0).
// v1.1: o nSaldo da MESMA chamada vai junto (cmc_snapshot.saldo); não-numérico ⇒ null, nunca 0.
// Guards de _shared/omie-paginacao.ts: o `|| 1` por resposta encolhia o teto e o teto
// esgotado RETORNAVA o parcial — que era GRAVADO em cmc_snapshot como se fosse o catálogo
// da data. Agora: piso monotônico, página vazia antes do fim declarado LANÇA, e declarado
// acima de maxPaginas LANÇA fail-fast (suba body.maxPaginas se o catálogo crescer — nunca
// gravar parcial).
async function cmcPorData(
  account: OmieAccount,
  dDataPosicao: string,
  maxPaginas: number,
): Promise<{ mapa: Map<number, PosicaoCmc>; paginasLidas: number; totalPaginas: number }> {
  const mapa = new Map<number, PosicaoCmc>();
  let pagina = 1;
  let totalPaginas = 1;
  let paginasLidas = 0;

  while (pagina <= totalPaginas) {
    const result = await callOmie(account, "estoque/consulta/", "ListarPosEstoque", {
      nPagina: pagina,
      nRegPorPagina: 100,
      cExibeTodos: "S", // catálogo inteiro (inclui saldo 0) — queremos o CMC, não só itens com saldo.
      dDataPosicao,
    });
    totalPaginas = proximoTotalPaginas(totalPaginas, result.nTotPaginas, maxPaginas);
    const produtos = result.produtos || [];
    const veredicto = avaliarPagina(produtos.length, pagina, totalPaginas);
    if (veredicto === "anomalia") {
      throw new Error(`página ${pagina}/${totalPaginas} do ListarPosEstoque (${dDataPosicao}) veio vazia antes do fim declarado — abortando (parcial NÃO gravado)`);
    }
    if (veredicto === "fim") break;
    paginasLidas++;
    for (const prod of produtos) {
      const cod = Number(prod.nCodProd);
      if (!Number.isSafeInteger(cod) || cod <= 0) continue;
      // "Ausente ≠ zero": só guardamos CMC presente e > 0.
      if (typeof prod.nCMC === "number" && prod.nCMC > 0) {
        mapa.set(cod, { cmc: prod.nCMC, saldo: saldoOuNull(prod.nSaldo) });
      }
    }
    pagina++;
  }
  return { mapa, paginasLidas, totalPaginas };
}

// Upsert em lote no cmc_snapshot (idempotente: on conflict do update do cmc/synced_at).
async function upsertSnapshot(
  // O client Deno não carrega os tipos do Database (sem geração de types no edge),
  // então `db` é any de propósito — tipar com SupabaseClient estrito quebra o `.upsert`.
  // eslint-disable-next-line @typescript-eslint/no-explicit-any
  db: any,
  rows: LinhaSnapshot[],
): Promise<number> {
  let gravados = 0;
  for (let i = 0; i < rows.length; i += 500) {
    const slice = rows.slice(i, i + 500);
    const { error } = await db
      .from("cmc_snapshot")
      .upsert(slice.map((r) => ({ ...r, synced_at: new Date().toISOString() })), {
        onConflict: "account,omie_codigo_produto,data_posicao",
      });
    if (error) {
      console.error("[cmc-snapshot-backfill] upsert:", error);
      throw new Error(`upsert cmc_snapshot falhou: ${error.message ?? error}`);
    }
    gravados += slice.length;
  }
  return gravados;
}

// Datas-âncora mensais (dia 15) entre dataInicio e dataFim (inclusive), em DD/MM/YYYY.
function datasMensais(dataInicioIso: string, dataFimIso: string): string[] {
  const ini = new Date(`${dataInicioIso.slice(0, 7)}-01T00:00:00Z`);
  const fim = new Date(`${dataFimIso.slice(0, 7)}-01T00:00:00Z`);
  if (isNaN(ini.getTime()) || isNaN(fim.getTime()) || ini > fim) {
    throw new Error("dataInicio/dataFim inválidas ou invertidas");
  }
  const out: string[] = [];
  const cur = new Date(ini);
  let guard = 0;
  while (cur <= fim && guard < 60) { // guard: no máx 60 meses (5 anos)
    const dd = "15";
    const mm = String(cur.getUTCMonth() + 1).padStart(2, "0");
    const yyyy = cur.getUTCFullYear();
    out.push(`${dd}/${mm}/${yyyy}`);
    cur.setUTCMonth(cur.getUTCMonth() + 1);
    guard++;
  }
  return out;
}

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: corsHeaders });

  const auth = await authorizeCronOrStaff(req);
  if (!auth.ok) return auth.response;
  // Humano só master (lote 11 do scanner, 24/12/2026): nenhuma tela chama; o cron segue passando.
  const recusa = await recusarHumanoNaoMaster(req, auth, "regravar o histórico de custo (CMC)");
  if (recusa) return recusa;

  const json = (payload: unknown, status = 200) =>
    new Response(JSON.stringify(payload, null, 2), {
      status,
      headers: { ...corsHeaders, "Content-Type": "application/json" },
    });

  // ⚠️ SONDA DE VERSÃO ({"probe":true}) — ANTES do createClient, para seguir sendo o único caminho
  // sem custo. O `authorizeCronOrStaff` acima aceita o `x-cron-secret` do SQL Editor ⇒ sem gate
  // próprio. Corpo lido UMA vez e reaproveitado abaixo (req.json() não se consome duas). Daqui pra
  // frente a edge varre o Omie serializado e reescreve `cmc_snapshot`, a base de custo do motor de
  // reposição e do DRE. Ver versao.ts / _shared/sonda-versao.ts.
  const corpoBruto = await req.json().catch(() => ({}));
  const decisaoSonda = classificarSonda(corpoBruto);
  if (decisaoSonda.tipo === "sonda") return json(respostaSonda(VERSAO), 200);
  if (decisaoSonda.tipo === "ambiguo") {
    return json({ versao: VERSAO, error: erroSondaAmbigua(decisaoSonda.valor, EFEITO) }, 400);
  }

  try {
    const db = createClient(
      Deno.env.get("SUPABASE_URL")!,
      Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!,
    );

    // Já parseado acima (para a sonda) — o `.catch(() => ({}))` subiu junto.
    const body = corpoBruto;
    const modo = body.modo as string;
    const account = body.account as OmieAccount;
    const maxPaginas = Math.min(Math.max(Number(body.maxPaginas) || 200, 1), 500);

    if (!CONTAS_VALIDAS.includes(account)) {
      return json({ ok: false, erro: `account inválida — use uma de ${CONTAS_VALIDAS.join(", ")}` }, 400);
    }

    // ── Modo EXATO: CMC as-of a data REAL de cada âncora ──
    if (modo === "exato") {
      const itens = Array.isArray(body.itens) ? body.itens : [];
      if (itens.length === 0) {
        return json({ ok: false, erro: "modo exato requer itens:[{omie_codigo_produto, data_posicao}]" }, 400);
      }
      // Agrupa por data (1 chamada Omie por data distinta cobre todos os produtos dela).
      const codsPorData = new Map<string, Set<number>>(); // dDataPosicao(BR) -> set de cods
      for (const it of itens) {
        const cod = Number(it.omie_codigo_produto);
        if (!Number.isSafeInteger(cod) || cod <= 0) continue;
        const dBR = normalizaDataPosicao(String(it.data_posicao));
        if (!codsPorData.has(dBR)) codsPorData.set(dBR, new Set());
        codsPorData.get(dBR)!.add(cod);
      }
      const rows: LinhaSnapshot[] = [];
      const porData: Array<{ data: string; pedidos: number; achados: number }> = [];
      // Serializado de propósito (lock do Omie).
      for (const [dBR, cods] of codsPorData) {
        const { mapa } = await cmcPorData(account, dBR, maxPaginas);
        const dataIso = brParaIso(dBR);
        let achados = 0;
        for (const cod of cods) {
          const pos = mapa.get(cod);
          if (pos && pos.cmc > 0) {
            rows.push({ account, omie_codigo_produto: cod, data_posicao: dataIso, cmc: pos.cmc, saldo: pos.saldo });
            achados++;
          }
        }
        porData.push({ data: dBR, pedidos: cods.size, achados });
      }
      const gravados = rows.length > 0 ? await upsertSnapshot(db, rows) : 0;
      return json({
        ok: true,
        modo: "exato",
        account,
        datasDistintas: codsPorData.size,
        itensPedidos: itens.length,
        snapshotsGravados: gravados,
        porData,
      });
    }

    // ── Modo GRADE: CMC de todos os produtos numa data-âncora mensal (dia 15) ──
    if (modo === "grade") {
      if (!body.dataInicio || !body.dataFim) {
        return json({ ok: false, erro: "modo grade requer dataInicio e dataFim (YYYY-MM-DD ou DD/MM/YYYY)" }, 400);
      }
      const iniIso = brParaIso(normalizaDataPosicao(String(body.dataInicio)));
      const fimIso = brParaIso(normalizaDataPosicao(String(body.dataFim)));
      const datas = datasMensais(iniIso, fimIso);
      let gravadosTotal = 0;
      const porMes: Array<{ data: string; produtos: number; gravados: number; paginas: string }> = [];
      // Serializado (lock do Omie). 1 mês por vez, bulk upsert.
      for (const dBR of datas) {
        const { mapa, paginasLidas, totalPaginas } = await cmcPorData(account, dBR, maxPaginas);
        const dataIso = brParaIso(dBR);
        const rows: LinhaSnapshot[] = [...mapa.entries()].map(([cod, pos]) => ({
          account, omie_codigo_produto: cod, data_posicao: dataIso, cmc: pos.cmc, saldo: pos.saldo,
        }));
        const g = rows.length > 0 ? await upsertSnapshot(db, rows) : 0;
        gravadosTotal += g;
        porMes.push({ data: dBR, produtos: mapa.size, gravados: g, paginas: `${paginasLidas}/${totalPaginas}` });
      }
      return json({
        ok: true,
        modo: "grade",
        account,
        meses: datas.length,
        snapshotsGravados: gravadosTotal,
        porMes,
      });
    }

    return json({ ok: false, erro: 'modo inválido — use "exato" ou "grade"' }, 400);
  } catch (e) {
    const msg = e instanceof Error ? e.message : String(e);
    return json({ ok: false, erro: msg }, 500);
  }
});
