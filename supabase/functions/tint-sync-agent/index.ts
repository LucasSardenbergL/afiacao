import { createClient } from "npm:@supabase/supabase-js@2";
import { authorizeCronOrStaff } from "../_shared/auth.ts";
import { classificarSonda, EFEITO, erroSondaAmbigua, respostaSonda, VERSAO } from "./versao.ts";
// FASE 1d: builders PUROS payload→staging (testáveis com deno test --no-remote).
// O contrato (expected_item_count, is_base_pura, id pré-gerado, preservação de
// item inválido) vive em staging-rows.ts — NÃO reimplementar inline aqui.
import {
  montarStagingFormulaRow,
  montarStagingItemRows,
  type TintFormulaItem,
  type TintFormulaPayload,
} from "./staging-rows.ts";
// Promoção ASSÍNCRONA (migration 20260925210000): decisões puras da fila, testáveis com
// deno test --no-remote (promocao-fila_test.ts) — NÃO reimplementar inline aqui.
import {
  camposDeEnfileiramento,
  chunksRecebidos,
  corpoDeConclusao,
  respostaDeConclusao,
  snapshotEnfileirado,
  updateConfirmou,
} from "./promocao-fila.ts";
// Lote de /catalogs sem entidade gravável: ack sem run (catalogo-vazio_test.ts) — NÃO reimplementar inline.
import { ackSemRun, ENTIDADES_CATALOGO, itensGravaveis } from "./catalogo-vazio.ts";
// Linha de staging de /catalogs: lista FECHADA de colunas por entidade (catalogo-rows_test.ts).
// Colunas do servidor (`created_at`, `id`, `matched_id`) nunca saem do item, e item com campo fora
// da lista é recusado inteiro — NÃO reimplementar inline.
import {
  comLimite,
  ENTIDADES_STAGING_CATALOGO,
  erroDeFormaDoLote,
  MAX_CAMPOS_NA_RECUSA,
  mensagemDeRecusa,
  separarLoteDeCatalogo,
  STAGING_CATALOGO,
} from "./catalogo-rows.ts";
// `generated_at` do /keys-snapshot: legível e não à frente do servidor (snapshot-relogio_test.ts).
import { validarGeneratedAt } from "./snapshot-relogio.ts";
// Giro de corante (Fase 1, PR B): /preparations com manifesto, saneado (sem `cliente`) e tudo-ou-nada,
// e /preparations/plano (preparacoes_test.ts) — NÃO reimplementar inline.
import { type DepsPreparacoes, modoPromove, processarPreparacoes, respostaDoPlano } from "./preparacoes.ts";
import { linhaDoToken, respostaForaDoModo, type RotaDoAgente, rotaPermitida, umaLojaEscreveFormulas } from "./modo-rotas.ts";
import { escritaCritica } from "../_shared/escrita-critica.ts";
// Lote de /formulas que só reenvia fórmula idêntica à última staging: mesmo ack, sem run
// (formula-identica_test.ts) — NÃO reimplementar inline.
import {
  CAPA_POSTGREST,
  type ItemOficial,
  type ItemStaging,
  JANELA_ULTIMAS,
  type LinhaOficial,
  type LinhaStaging,
  loteElegivel,
  reenvioDescartavel,
  SELECT_ULTIMA,
  ultimaDaChave,
} from "./formula-identica.ts";

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type, x-sync-token, x-store-code, x-idempotency-key, x-agent-version",
};

// ─── Type definitions ───

// TintCatalogItem (item bruto de catálogo) migrou para ./catalogo-rows.ts (scanner lote 6).

/** Preço de base por embalagem (de PRECO_BASEEMB) */
interface TintPrecosBaseItem {
  cod_produto?: string;
  id_base?: string;
  id_embalagem?: string;
  custo?: number;
  imposto_pct?: number;
  margem_pct?: number;
  [k: string]: unknown;
}

// TintFormulaItem / TintFormulaPayload migraram para ./staging-rows.ts (Fase 1d).

/** Linha resultante do join tint_formulas + tint_produtos/bases/embalagens (modo simulate/real_data) */
interface TintFormulaJoinRow {
  cor_id: string;
  nome_cor: string | null;
  volume_final_ml: number | null;
  preco_final_sayersystem: number | null;
  produto_id: string;
  base_id: string;
  embalagem_id: string;
  tint_produtos?: { cod_produto?: string } | null;
  tint_bases?: { id_base_sayersystem?: string } | null;
  tint_embalagens?: { id_embalagem_sayersystem?: string } | null;
}

function json(data: unknown, status = 200) {
  return new Response(JSON.stringify(data), { status, headers: { ...corsHeaders, "Content-Type": "application/json" } });
}

/** Max items per batch per entity type */
const MAX_BATCH_ITEMS = 1000;
/** Teto de espera pelo registro da recusa de catálogo em tint_sync_errors (auxiliar: não segura a resposta). */
const LIMITE_DO_REGISTRO_DE_RECUSA_MS = 3000;
/** Max total payload size (5 MB) */
const MAX_PAYLOAD_BYTES = 5 * 1024 * 1024;

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response(null, { headers: corsHeaders });

  // Sonda de versão (M-26; docs/agent/deploy.md) — só na ROTA RAIZ (`/tint-sync-agent`): é onde o
  // gerador da sonda bate, e nenhuma rota do agente/staff mora ali (o bundle pré-sensor responde o
  // `404 Unknown endpoint`). As rotas nomeadas seguem intactas — o corpo delas não é lido aqui.
  // GATE PRÓPRIO: os gates desta edge (token do agente, JWT staff) não aceitam `x-cron-secret`,
  // então só um corpo de SONDA desvia para `authorizeCronOrStaff`. Raiz sem sonda cai no 404 de antes.
  if ((new URL(req.url).pathname.split("/").pop() || "") === "tint-sync-agent") {
    const decisaoSonda = classificarSonda(await req.json().catch(() => null));
    if (decisaoSonda.tipo !== "disparo") {
      const authSonda = await authorizeCronOrStaff(req);
      if (!authSonda.ok) return authSonda.response;
      if (decisaoSonda.tipo === "sonda") return json(respostaSonda(VERSAO));
      return json({ versao: VERSAO, error: erroSondaAmbigua(decisaoSonda.valor, EFEITO) }, 400);
    }
  }

  const url = new URL(req.url);
  const path = url.pathname.split("/").pop() || "";
  const supabaseUrl = Deno.env.get("SUPABASE_URL")!;
  const serviceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
  const sb = createClient(supabaseUrl, serviceKey);
  const anonKey = Deno.env.get("SUPABASE_ANON_KEY")!;

  async function authorizeMaster(): Promise<{ ok: true } | { ok: false; resp: Response }> {
    const authHeader = req.headers.get("Authorization") || req.headers.get("authorization");
    if (!authHeader) return { ok: false, resp: json({ ok: false, error: "Unauthorized" }, 401) };
    const userClient = createClient(supabaseUrl, anonKey, { global: { headers: { Authorization: authHeader } } });
    const { data: userData, error: userErr } = await userClient.auth.getUser();
    if (userErr || !userData?.user) return { ok: false, resp: json({ ok: false, error: "Unauthorized" }, 401) };
    const { data: roles } = await sb.from("user_roles").select("role").eq("user_id", userData.user.id);
    // Só master: `tint_integration_settings` é master-only na RLS e estas rotas leem com service_role.
    if (!roles?.some((r: { role: string }) => r.role === "master")) {
      return { ok: false, resp: json({ ok: false, error: "Forbidden" }, 403) };
    }
    return { ok: true };
  }

  const syncToken = req.headers.get("x-sync-token");
  const storeCode = req.headers.get("x-store-code");
  const idempotencyKey = req.headers.get("x-idempotency-key");

  // ─── helpers ───

  type Agente = { settingId: string; account: string; storeCode: string; integrationMode: string };

  /** O UNIQUE é (account, store_code): duas contas podem repetir a loja. Busca TODAS as linhas da loja
   *  (o token nunca vai à URL do PostgREST) e casa o token em tempo constante — exatamente uma linha
   *  (modo-rotas.ts `linhaDoToken`; o índice único parcial em sync_token garante no banco). O antigo
   *  `.single()` trancava as duas contas quando a loja se repetia (giro de corante, Fase 2 PR 6). */
  async function validateAgent(): Promise<Agente | null> {
    if (!syncToken || !storeCode) return null;
    const { data, error } = await sb.from("tint_integration_settings")
      .select("id, account, store_code, sync_enabled, integration_mode, sync_token")
      .eq("store_code", storeCode)
      .limit(10);
    if (error || !Array.isArray(data)) return null;
    const linha = linhaDoToken(data, syncToken);
    if (!linha || !linha.sync_enabled) return null;
    return {
      settingId: linha.id,
      account: linha.account,
      storeCode: linha.store_code,
      integrationMode: linha.integration_mode as string,
    };
  }

  /** validateAgent + o gate do modo (modo-rotas.ts): 401 sem agente; 422 quando o modo da loja não
   *  aceita a rota — ANTES de qualquer efeito (sem run, sem staging, sem fila). */
  async function agenteNaRota(rota: RotaDoAgente): Promise<{ agent: Agente } | { resp: Response }> {
    const agent = await validateAgent();
    if (!agent) return { resp: json({ ok: false, error: "Invalid token or store" }, 401) };
    if (!rotaPermitida(agent.integrationMode, rota)) {
      const r = respostaForaDoModo(agent.integrationMode);
      return { resp: json(r.corpo, r.status) };
    }
    return { agent };
  }

  // ─── Change 2: checkIdempotency returns 409 for incomplete/running runs ───
  /** Check if a sync_run with this idempotency_key already exists. Returns its saved response or null. */
  async function checkIdempotency(agent: { settingId: string }, syncType: string): Promise<Response | null> {
    const r = await consultarIdempotencia(agent, syncType, idempotencyKey);
    return r ? json(r.body, r.status) : null;
  }

  /** Núcleo do checkIdempotency com a chave explícita: /preparations usa a chave EFETIVA
   *  (`<cabeçalho>:<sha256 do lote saneado>`), não o cabeçalho cru. */
  async function consultarIdempotencia(
    agent: { settingId: string },
    syncType: string,
    chave: string | null,
  ): Promise<{ status: number; body: Record<string, unknown> } | null> {
    if (!chave) return null;
    const { data } = await sb.from("tint_sync_runs")
      .select("id, status, total_records, inserts, updates, errors, idempotency_response")
      .eq("setting_id", agent.settingId)
      .eq("idempotency_key", chave)
      .eq("sync_type", syncType)
      .maybeSingle();
    if (!data) return null;
    // Fix (S5/codex P1-3): if the previous attempt was incomplete (running), FAILED (error), or has
    // no stored response → 409 retry. An error run with a stored success response would otherwise
    // replay fake success and the connector would advance its high-water mark past the failed batch.
    if (data.status === "running" || data.status === "error" || data.idempotency_response == null) {
      return { status: 409, body: { ok: false, error: "previous attempt incomplete, retry later", retry: true } };
    }
    // Return the stored response deterministically
    const stored = data.idempotency_response as Record<string, unknown>;
    return { status: 200, body: {
      ok: true,
      sync_run_id: data.id,
      idempotent_replay: true,
      batch_id: idempotencyKey,
      received_count: data.total_records || 0,
      inserted_count: data.inserts || 0,
      updated_count: data.updates || 0,
      ignored_count: 0,
      error_count: data.errors || 0,
      errors: [],
      ...stored,
    } };
  }

  async function createSyncRun(
    agent: { settingId: string; account: string; storeCode: string },
    syncType: string,
    chave: string | null = idempotencyKey,
  ) {
    const row: Record<string, unknown> = {
      setting_id: agent.settingId,
      account: agent.account,
      store_code: agent.storeCode,
      sync_type: syncType,
      source: "agent",
      status: "running",
    };
    if (chave) row.idempotency_key = chave;
    // Fase 1d: versão do binário do conector (header x-agent-version) fica no rastro do
    // run — auditoria do estado misto do rollout (binário velho filtra inválidos antes
    // do POST; sem a versão não dá para saber QUEM alimentou cada run).
    const agentVersion = req.headers.get("x-agent-version");
    if (agentVersion) row.metadata = { agent_version: agentVersion };
    const { data } = await sb.from("tint_sync_runs").insert(row).select("id").single();
    return data?.id;
  }

  /** Fecha o run. Devolve true só se o UPDATE CONFIRMOU a linha — quem responde 200 ao conector
   *  depende disso (o conector cacheia o hash no 200 e não re-envia). `extra` entra no MESMO UPDATE. */
  async function completeSyncRun(
    runId: string,
    stats: Record<string, number>,
    status = "complete",
    responseObj?: unknown,
    extra?: Record<string, unknown>,
  ): Promise<boolean> {
    const upd: Record<string, unknown> = {
      status,
      completed_at: new Date().toISOString(),
      duration_ms: stats.duration_ms || 0,
      total_records: stats.total || 0,
      inserts: stats.inserts || 0,
      updates: stats.updates || 0,
      errors: stats.errors || 0,
    };
    if (responseObj) upd.idempotency_response = responseObj;
    if (extra) Object.assign(upd, extra);
    const { data, error } = await sb.from("tint_sync_runs").update(upd).eq("id", runId).select("id");
    return updateConfirmou(data, error);
  }

  /** PROMOÇÃO ASSÍNCRONA (migration 20260925210000): em automatic_primary o run NÃO é mais promovido
   *  dentro do HTTP — o promote de lote grande passava dos ~128s do gateway (500 + reenvio diário +
   *  lock timeout nos requests seguintes). O MESMO UPDATE que marca `complete` enfileira
   *  (`promocao_status='pendente'`); o cron `tint-promocao-tick` promove. Só responde 200 se o
   *  enfileiramento CONFIRMOU a linha: senão o conector cachearia o hash de um lote que nunca entra. */
  async function concluirEEnfileirar(
    agent: { integrationMode: string },
    syncType: string,
    runId: string,
    stats: Record<string, number>,
    resp: Record<string, unknown>,
  ): Promise<Response> {
    const { status, body } = await concluirEEnfileirarCorpo(agent, syncType, runId, stats, resp);
    return json(body, status);
  }

  async function concluirEEnfileirarCorpo(
    agent: { integrationMode: string },
    syncType: string,
    runId: string,
    stats: Record<string, number>,
    resp: Record<string, unknown>,
  ): Promise<{ status: number; body: Record<string, unknown> }> {
    const extra = camposDeEnfileiramento(agent.integrationMode, syncType);
    const corpo = corpoDeConclusao(resp, extra !== undefined);
    const gravou = await completeSyncRun(runId, stats, "complete", corpo, extra);
    if (!gravou) {
      await logError(runId, "promotion", null, "falha ao concluir/enfileirar o run — lote NÃO confirmado ao conector").catch(() => {});
    }
    return respostaDeConclusao(gravou, corpo);
  }

  /** true só se TODA fórmula do lote é idêntica à última staging da chave E o oficial já a reflete
   *  (formula-identica.ts). Qualquer erro de consulta ou ausência → false, e o lote segue o caminho normal. */
  async function reenvioIdentico(agent: { account: string; storeCode: string }, formulas: unknown): Promise<boolean> {
    if (!loteElegivel(formulas)) return false;
    // O oficial é por conta e a staging por loja: com 2+ lojas, outra poderia ter sobrescrito a chave.
    // Loja `preparations_only` (2ª máquina) não escreve fórmula (modo-rotas.ts → 422): não conta —
    // senão ligar a M02 desligaria este atalho e a M01 voltaria a re-promover o lote inteiro todo dia.
    // Filtro em TS, NÃO `.neq` no PostgREST: o literal do enum antes da migration 20261205200000 seria
    // 22P02 e desligaria o atalho calado se a edge fosse publicada antes do banco.
    const { data: lojas, error: errLojas } = await sb.from("tint_integration_settings")
      .select("id, integration_mode")
      .eq("account", agent.account)
      .limit(10);
    if (errLojas || !lojas || lojas.length >= 10 || !umaLojaEscreveFormulas(lojas)) return false;
    const { data: snaps, error: errSnaps } = await sb.from("tint_keys_snapshots")
      .select("created_at")
      .eq("account", agent.account)
      .eq("entity", "formulas")
      .order("created_at", { ascending: false })
      .limit(1);
    if (errSnaps || !snaps) return false;
    const snapshotRecebidoEm = snaps.length > 0 ? snaps[0].created_at : null;

    for (const f of formulas) {
      const { data: linhas, error: errLinhas } = await sb.from("tint_staging_formulas")
        .select(SELECT_ULTIMA)
        .eq("account", agent.account)
        .eq("store_code", agent.storeCode)
        .eq("cor_id", f.cor_id)
        .eq("cod_produto", f.cod_produto)
        .eq("id_base", f.id_base)
        .eq("personalizada", f.personalizada || false)
        .order("created_at", { ascending: false })
        .order("id", { ascending: false })
        .limit(JANELA_ULTIMAS);
      if (errLinhas || !linhas) return false;
      const ultima = ultimaDaChave(linhas as unknown as LinhaStaging[], f);
      if (!ultima) return false;
      const { data: itens, error: errItens } = await sb.from("tint_staging_formula_itens")
        .select("id_corante, ordem, qtd_ml")
        .eq("staging_formula_id", ultima.id);
      if (errItens || !itens) return false;
      const { data: run, error: errRun } = await sb.from("tint_sync_runs")
        .select("promocao_status")
        .eq("id", ultima.sync_run_id)
        .maybeSingle();
      if (errRun || !run) return false;
      // Chave oficial: produto e base resolvidos como na promoção (account + código Sayersystem).
      const { data: produtos, error: errProd } = await sb.from("tint_produtos")
        .select("id")
        .eq("account", agent.account)
        .eq("cod_produto", f.cod_produto)
        .limit(2);
      if (errProd || !produtos || produtos.length !== 1) return false;
      const { data: bases, error: errBase } = await sb.from("tint_bases")
        .select("id")
        .eq("account", agent.account)
        .eq("id_base_sayersystem", f.id_base)
        .limit(2);
      if (errBase || !bases || bases.length !== 1) return false;
      const { data: oficiais, error: errOf } = await sb.from("tint_formulas")
        .select("id, updated_at, desativada_em")
        .eq("account", agent.account)
        .eq("cor_id", f.cor_id)
        .eq("produto_id", produtos[0].id)
        .eq("base_id", bases[0].id)
        .eq("personalizada", f.personalizada || false)
        .is("subcolecao_id", null)
        .limit(CAPA_POSTGREST);
      if (errOf || !oficiais || oficiais.length === 0) return false;
      // Receita oficial: a promoção reinsere os itens de cada fórmula aceita; o recálculo de preço não.
      const { data: itensOficiais, error: errItOf } = await sb.from("tint_formula_itens")
        .select("formula_id, created_at")
        .in("formula_id", oficiais.map((o) => o.id))
        .limit(CAPA_POSTGREST);
      if (errItOf || !itensOficiais) return false;
      const ctx = {
        ultima,
        itens: itens as ItemStaging[],
        promocaoStatus: run.promocao_status,
        oficiais: oficiais as LinhaOficial[],
        itensOficiais: itensOficiais as ItemOficial[],
        snapshotRecebidoEm,
      };
      if (!reenvioDescartavel(f, agent.account, agent.storeCode, ctx)) return false;
    }
    return true;
  }

  /** Devolve true só se o insert CONFIRMOU: o supabase-js não lança em erro de banco, resolve com `error`. */
  async function logError(runId: string, entityType: string, entityId: string | null, msg: string, details?: unknown, raw?: unknown): Promise<boolean> {
    const { error } = await sb.from("tint_sync_errors").insert({
      sync_run_id: runId,
      entity_type: entityType,
      entity_id: entityId,
      error_message: msg,
      error_details: details ? JSON.parse(JSON.stringify(details)) : null,
      raw_data: raw ? JSON.parse(JSON.stringify(raw)) : null,
    });
    return !error;
  }

  function buildResponse(runId: string, stats: { received: number; inserts: number; updates: number; ignored: number; errors: number; errorDetails: { entity_type: string; entity_id: string | null; message: string }[] }) {
    return {
      ok: true,
      sync_run_id: runId,
      batch_id: idempotencyKey || null,
      idempotent_replay: false,
      received_count: stats.received,
      inserted_count: stats.inserts,
      updated_count: stats.updates,
      ignored_count: stats.ignored,
      error_count: stats.errors,
      errors: stats.errorDetails.slice(0, 50), // cap at 50
    };
  }

  function validateBatchSize(body: Record<string, unknown>, keys: string[]): string | null {
    for (const k of keys) {
      const arr = body[k];
      if (Array.isArray(arr) && arr.length > MAX_BATCH_ITEMS) {
        return `${k}: max ${MAX_BATCH_ITEMS} items per batch, received ${arr.length}`;
      }
    }
    return null;
  }

  /** Bulk insert helper: splits rows into chunks and inserts each chunk. */
  async function bulkInsert(
    table: string,
    rows: Record<string, unknown>[],
    chunkSize: number,
    onError: (chunk: Record<string, unknown>[], err: { message: string }) => void,
  ): Promise<{ insertedCount: number }> {
    let insertedCount = 0;
    for (let i = 0; i < rows.length; i += chunkSize) {
      const chunk = rows.slice(i, i + chunkSize);
      const { error } = await sb.from(table).insert(chunk);
      if (error) {
        onError(chunk, error);
      } else {
        insertedCount += chunk.length;
      }
    }
    return { insertedCount };
  }

  try {
    // ============ HEARTBEAT ============
    if (path === "heartbeat" && req.method === "POST") {
      const gate = await agenteNaRota("heartbeat");
      if ("resp" in gate) return gate.resp;
      const agent = gate.agent;
      const body = await req.json().catch(() => ({}));
      // Change 6: also persist schema_fingerprint and schema_mismatch
      await sb.from("tint_integration_settings").update({
        last_heartbeat_at: new Date().toISOString(),
        agent_version: body.agent_version || null,
        agent_hostname: body.hostname || null,
        schema_fingerprint: body.schema_fingerprint ?? null,
        schema_mismatch: body.schema_mismatch ?? null,
      }).eq("id", agent.settingId);
      return json({ ok: true, server_time: new Date().toISOString() });
    }

    // ============ TEST CONNECTION ============
    if (path === "test" && req.method === "POST") {
      const gate = await agenteNaRota("test");
      if ("resp" in gate) return gate.resp;
      const agent = gate.agent;
      return json({ ok: true, account: agent.account, store_code: agent.storeCode, integration_mode: agent.integrationMode });
    }

    // ============ SYNC CATALOGS ============
    if (path === "catalogs" && req.method === "POST") {
      const gate = await agenteNaRota("catalogs");
      if ("resp" in gate) return gate.resp;
      const agent = gate.agent;

      // Idempotency check
      const cached = await checkIdempotency(agent, "catalogs");
      if (cached) return cached;

      const start = Date.now();
      const body = await req.json();

      // Forma do lote ANTES de qualquer atalho: corpo que não é objeto, ou entidade gravável que
      // não veio como lista, é 400 — nunca o ack limpo do lote sem item (catalogo-rows.ts).
      const erroDeForma = erroDeFormaDoLote(body);
      if (erroDeForma) return json({ ok: false, error: erroDeForma }, 400);

      // Change 3+4: also validate precos_base batch size
      const batchErr = validateBatchSize(body, [...ENTIDADES_CATALOGO]);
      if (batchErr) return json({ ok: false, error: batchErr }, 400);

      // Só padracores/colecoes/subcolecoes/personcores (que esta rota não grava): antes abria run +
      // promoção vazia, ~700/dia (medido 2026-10-21). Mesmo ack, sem run.
      if (itensGravaveis(body) === 0) return json(ackSemRun(idempotencyKey));

      const runId = await createSyncRun(agent, "catalogs");
      if (!runId) return json({ ok: false, error: "Failed to create sync run" }, 500);

      let inserts = 0, errors = 0;
      const updates = 0, ignored = 0;
      const errorDetails: { entity_type: string; entity_id: string | null; message: string }[] = [];

      let received = 0;
      const registrosDeRecusa: Promise<boolean>[] = [];

      // Change 3: bulk insert for catalog entities (chunks of 500)
      for (const entityType of ENTIDADES_STAGING_CATALOGO) {
        const items: unknown[] = (body[entityType] as unknown[] | undefined) || [];
        received += items.length;

        // Lista fechada (catalogo-rows.ts): do item só saem as colunas de negócio da entidade.
        // Copiar o item inteiro deixava o agente escolher `created_at`, a chave que decide qual
        // linha vence na promoção, no preço e na purga. Item com campo fora da lista não vira
        // linha: conta como erro, e com erro o conector não confirma o lote e reenvia a entidade.
        const lote = separarLoteDeCatalogo(entityType, items, runId, agent.account, agent.storeCode);
        if (lote.recusados > 0) {
          const motivo = mensagemDeRecusa(lote);
          errors += lote.recusados;
          errorDetails.push({ entity_type: entityType, entity_id: null, message: motivo });
          // O registro é auxiliar (a recusa já está em errors[]): dispara agora e NÃO segura a gravação dos itens limpos.
          registrosDeRecusa.push(logError(runId, entityType, null, motivo, { campos: lote.camposRecusados.slice(0, MAX_CAMPOS_NA_RECUSA), itens_recusados: lote.recusados, nao_objetos: lote.naoObjetos }).catch(() => false));
        }

        const { insertedCount } = await bulkInsert(STAGING_CATALOGO[entityType].tabela, lote.linhas, 500, (chunk, err) => {
          errors += chunk.length;
          errorDetails.push({ entity_type: entityType, entity_id: null, message: err.message });
          // fire-and-forget logError for the chunk
          logError(runId, entityType, null, err.message, err, { chunk_size: chunk.length }).catch(() => {});
        });
        inserts += insertedCount;
      }

      // Change 4: handle precos_base entity → tint_staging_precos_base
      const precosBaseItems: TintPrecosBaseItem[] = (body.precos_base as TintPrecosBaseItem[] | undefined) || [];
      received += precosBaseItems.length;
      if (precosBaseItems.length > 0) {
        const precosRows: Record<string, unknown>[] = precosBaseItems.map((item) => ({
          sync_run_id: runId,
          account: agent.account,
          store_code: agent.storeCode,
          cod_produto: item.cod_produto ?? null,
          id_base: item.id_base ?? null,
          id_embalagem: item.id_embalagem ?? null,
          custo: item.custo ?? null,
          imposto_pct: item.imposto_pct ?? null,
          margem_pct: item.margem_pct ?? null,
          raw_data: item,
          staging_status: "pending",
        }));

        const { insertedCount: precosInserted } = await bulkInsert("tint_staging_precos_base", precosRows, 500, (chunk, err) => {
          errors += chunk.length;
          errorDetails.push({ entity_type: "precos_base", entity_id: null, message: err.message });
          logError(runId, "precos_base", null, err.message, err, { chunk_size: chunk.length }).catch(() => {});
        });
        inserts += precosInserted;
      }

      // Os registros de recusa correram em paralelo com o staging. Espera por eles com teto: se
      // tint_sync_errors não responder, o conector ainda recebe a recusa em errors[] da resposta.
      // "Respondeu" não é "gravou": o insert que o banco recusa resolve com `error`, sem lançar.
      let todosGravaram = true;
      const gravados = Promise.all(registrosDeRecusa).then((rs) => { todosGravaram = !rs.includes(false); });
      if (registrosDeRecusa.length > 0 && !(await comLimite(gravados, LIMITE_DO_REGISTRO_DE_RECUSA_MS))) {
        console.error(`[tint-sync-agent] /catalogs: registro da recusa em tint_sync_errors não confirmou em ${LIMITE_DO_REGISTRO_DE_RECUSA_MS} ms (run ${runId})`);
      } else if (!todosGravaram) {
        console.error(`[tint-sync-agent] /catalogs: registro da recusa em tint_sync_errors NÃO foi gravado (run ${runId})`);
      }

      const resp = buildResponse(runId, { received, inserts, updates, ignored, errors, errorDetails });
      return await concluirEEnfileirar(agent, "catalogs", runId,
        { duration_ms: Date.now() - start, total: received, inserts, updates, errors }, resp);
    }

    // ============ SYNC FORMULAS ============
    if (path === "formulas" && req.method === "POST") {
      const gate = await agenteNaRota("formulas");
      if ("resp" in gate) return gate.resp;
      const agent = gate.agent;

      const cached = await checkIdempotency(agent, "formulas");
      if (cached) return cached;

      const start = Date.now();
      const body = await req.json();

      const batchErr = validateBatchSize(body, ["formulas"]);
      if (batchErr) return json({ ok: false, error: batchErr }, 400);

      // Reenvio da personalizada mais recente a cada ciclo do conector 0.2.5 (HWM com margem): antes
      // abria run de 1 registro + promoção do par inteiro (~320 MB lidos), ~130/dia (medido 2026-10-27).
      // Só com TODA fórmula idêntica à última staging da chave e o oficial já refletindo; mesmo ack, sem run.
      if (await reenvioIdentico(agent, body.formulas)) {
        return json(ackSemRun(idempotencyKey, "fórmula idêntica à última staging da chave", body.formulas.length));
      }

      const runId = await createSyncRun(agent, "formulas");
      if (!runId) return json({ ok: false, error: "Failed to create sync run" }, 500);

      let inserts = 0, errors = 0;
      const ignored = 0;
      const errorDetails: { entity_type: string; entity_id: string | null; message: string }[] = [];
      const formulas: TintFormulaPayload[] = (body.formulas as TintFormulaPayload[] | undefined) || [];
      const received = formulas.length;

      // Change 3: bulk insert formulas — validate first, then bulk insert valid ones

      // Separate valid from invalid
      const validFormulas: TintFormulaPayload[] = [];
      for (const f of formulas) {
        if (!f.cor_id || !f.cod_produto || !f.id_base || !f.id_embalagem) {
          errors++;
          errorDetails.push({ entity_type: "formula", entity_id: f.cor_id || null, message: "Missing required field: cor_id, cod_produto, id_base, id_embalagem" });
          await logError(runId, "formula", f.cor_id ?? null, "Missing required fields", null, f);
        } else {
          validFormulas.push(f);
        }
      }

      // Bulk insert valid formulas. Fase 1c (Codex P2): o id do header é PRÉ-GERADO no builder — a
      // associação header→itens deixa de depender da ORDEM do retorno de .insert().select("id").
      // Fase 1d: o contrato inteiro (expected_item_count nunca-0-por-ausência, is_base_pura só
      // literal true, preservação de item inválido) vive em staging-rows.ts, com teste Deno.
      // ⚠️ Deploy: a migration 20260722113000 (coluna is_base_pura) vai ANTES desta edge (PGRST204).
      const formulaRows: Record<string, unknown>[] = validFormulas.map((f) =>
        montarStagingFormulaRow(f, runId, agent.account, agent.storeCode));

      // Insert in chunks of 500, collecting returned IDs
      const FORMULA_CHUNK = 500;
      const ITEM_CHUNK = 1000;
      const insertedFormulaIds: (string | null)[] = [];

      for (let i = 0; i < formulaRows.length; i += FORMULA_CHUNK) {
        const chunk = formulaRows.slice(i, i + FORMULA_CHUNK);
        const { error: chunkErr } = await sb.from("tint_staging_formulas")
          .insert(chunk);
        if (chunkErr) {
          // All formulas in this chunk fail — count as errors
          const chunkFormulas = validFormulas.slice(i, i + FORMULA_CHUNK);
          for (const f of chunkFormulas) {
            errors++;
            errorDetails.push({ entity_type: "formula", entity_id: f.cor_id ?? null, message: chunkErr.message });
            await logError(runId, "formula", f.cor_id ?? null, chunkErr.message, chunkErr, f);
          }
          // Push nulls so index alignment is preserved for item insertion
          for (let j = 0; j < chunk.length; j++) insertedFormulaIds.push(null);
        } else {
          inserts += chunk.length;
          // Fase 1c (Codex P2): ids pré-gerados na edge — o alinhamento é com o array LOCAL,
          // não com a ordem que o servidor devolveria.
          for (const row of chunk) insertedFormulaIds.push(row.id as string);
        }
      }

      // Build all item rows (only for successfully inserted formulas)
      const allItemRows: Array<{ row: Record<string, unknown>; formulaId: string; idx: number }> = [];
      for (let fi = 0; fi < validFormulas.length; fi++) {
        const formulaId = insertedFormulaIds[fi];
        if (!formulaId) continue; // formula insert failed, skip items
        for (const row of montarStagingItemRows(validFormulas[fi], formulaId, runId)) {
          allItemRows.push({ formulaId, idx: fi, row });
        }
      }

      // Bulk insert items in chunks of 1000 — on failure: delete staging formulas for that chunk
      for (let i = 0; i < allItemRows.length; i += ITEM_CHUNK) {
        const chunk = allItemRows.slice(i, i + ITEM_CHUNK);
        const itemRows = chunk.map((x) => x.row);
        const { error: itemErr } = await sb.from("tint_staging_formula_itens").insert(itemRows);
        if (itemErr) {
          // Collect unique formula IDs affected by this chunk
          const affectedIds = [...new Set(chunk.map((x) => x.formulaId))];
          // Delete their staging formula rows and decrement inserts
          await sb.from("tint_staging_formulas").delete().in("id", affectedIds);
          for (const formulaId of affectedIds) {
            errors++;
            inserts = Math.max(0, inserts - 1);
            // Find the original formula for error context
            const fi = insertedFormulaIds.indexOf(formulaId);
            const f = fi >= 0 ? validFormulas[fi] : null;
            const corId = f?.cor_id ?? null;
            errorDetails.push({ entity_type: "formula_item", entity_id: corId, message: itemErr.message });
            await logError(runId, "formula_item", corId, itemErr.message, itemErr, { formula_id: formulaId });
          }
        }
      }

      const resp = buildResponse(runId, { received, inserts, updates: 0, ignored, errors, errorDetails });
      return await concluirEEnfileirar(agent, "formulas", runId,
        { duration_ms: Date.now() - start, total: received, inserts, updates: 0, errors }, resp);
    }

    // ============ PLANO DE EXTRAÇÃO DAS PREPARAÇÕES (giro de corante) ============
    // O SERVIDOR planeja: o conector só executa as janelas devolvidas (sem HWM local).
    if (path === "plano" && url.pathname.split("/").at(-2) === "preparations" && req.method === "POST") {
      const gate = await agenteNaRota("preparations/plano");
      if ("resp" in gate) return gate.resp;
      const agent = gate.agent;
      // Sem promoção (modo fora de automatic_primary/preparations_only) nenhuma extração completaria: não planeja.
      if (!modoPromove(agent.integrationMode)) return json({ ok: false, error: "modo_sem_promocao" }, 422);
      const { data, error } = await sb.rpc("tint_consumo_plano_extracao", {
        p_account: agent.account,
        p_store_code: agent.storeCode,
        p_agora: new Date().toISOString(),
      });
      if (error) console.error("[tint-sync-agent] plano: RPC falhou", { code: error.code ?? null });
      const r = respostaDoPlano(data, error);
      return json(r.corpo, r.status);
    }

    // ============ SYNC PREPARATIONS (giro de corante) ============
    // Lote de UMA extração com manifesto, saneado (sem `cliente`) e tudo-ou-nada: preparacoes.ts.
    if (path === "preparations" && req.method === "POST") {
      const gate = await agenteNaRota("preparations");
      if ("resp" in gate) return gate.resp;
      const agent = gate.agent;
      try {
        const deps: DepsPreparacoes = {
          idempotencyKey,
          checkIdempotency: async (chave) => {
            const r = await consultarIdempotencia(agent, "preparations", chave);
            return r ? { status: r.status, corpo: r.body } : null;
          },
          createSyncRun: (chave) => createSyncRun(agent, "preparations", chave),
          inserir: async (tabela, linhas) => {
            for (let i = 0; i < linhas.length; i += MAX_BATCH_ITEMS) {
              await escritaCritica(`${tabela}.insert`, sb.from(tabela).insert(linhas.slice(i, i + MAX_BATCH_ITEMS)));
            }
          },
          // `logError` devolve se gravou; o contrato de /preparations (DepsPreparacoes) é Promise<void>.
          logError: async (runId, tipo, id, msg, det) => {
            await logError(runId, tipo, id, msg, det);
          },
          completeSyncRun: (runId, stats, status, resp, extra) => completeSyncRun(runId, stats, status, resp, extra),
          concluirEEnfileirar: async (runId, stats, resp) => {
            const r = await concluirEEnfileirarCorpo(agent, "preparations", runId, stats, resp);
            return { status: r.status, corpo: r.body };
          },
          novoId: () => crypto.randomUUID(),
        };
        const r = await processarPreparacoes(await req.text(), agent, deps);
        return json(r.corpo, r.status);
      } catch (e) {
        // Só o NOME da exceção: a mensagem pode citar o corpo.
        console.error("[tint-sync-agent] preparations: erro interno", { nome: e instanceof Error ? e.name : "desconhecido" });
        return json({ ok: false, error: "erro_interno", retry: true }, 500);
      }
    }

    // ============ KEYS SNAPSHOT (Change 4 — new endpoint) ============
    if (path === "keys-snapshot" && req.method === "POST") {
      const gate = await agenteNaRota("keys-snapshot");
      if ("resp" in gate) return gate.resp;
      const agent = gate.agent;

      const body = await req.json().catch(() => null);
      if (!body) return json({ ok: false, error: "Invalid JSON body" }, 400);

      const { entity, snapshot_id, generated_at, total_chunks, chunk_index, keys } = body as Record<string, unknown>;

      // Validate
      if (entity !== "formulas") {
        return json({ ok: false, error: "entity must be 'formulas' (v1)" }, 400);
      }
      if (!snapshot_id || typeof snapshot_id !== "string") {
        return json({ ok: false, error: "snapshot_id required" }, 400);
      }
      if (!generated_at) {
        return json({ ok: false, error: "generated_at required" }, 400);
      }
      // O `generated_at` é o relógio da ORIGEM e é por ele que o banco ordena os snapshots
      // (`tint_apply_keys_snapshot` pula o que vier <= ao último aplicado). Instante ilegível ou
      // no futuro além da tolerância não entra: um 2099 congelaria as retiradas para sempre.
      const relogio = validarGeneratedAt(generated_at, Date.now());
      if (!relogio.ok) return json({ ok: false, error: relogio.erro }, 400);
      if (!Number.isInteger(total_chunks) || !Number.isInteger(chunk_index)) {
        return json({ ok: false, error: "total_chunks and chunk_index must be integers" }, 400);
      }
      if ((total_chunks as number) < 1) {
        return json({ ok: false, error: "total_chunks must be >= 1" }, 400);
      }
      if ((chunk_index as number) < 0 || (chunk_index as number) >= (total_chunks as number)) {
        return json({ ok: false, error: "chunk_index must be in [0, total_chunks)" }, 400);
      }
      if (!Array.isArray(keys)) {
        return json({ ok: false, error: "keys must be an array" }, 400);
      }
      if ((keys as unknown[]).length > 50000) {
        return json({ ok: false, error: "keys.length must be <= 50000" }, 400);
      }
      if (!(keys as unknown[]).every((k) => typeof k === "string")) {
        return json({ ok: false, error: "every key must be a string" }, 400);
      }

      // Insert into tint_keys_snapshots (unique-violation = duplicate chunk replay → ok)
      const { error: insertErr } = await sb.from("tint_keys_snapshots").insert({
        setting_id: agent.settingId,
        account: agent.account,
        store_code: agent.storeCode,
        snapshot_id,
        entity,
        generated_at,
        total_chunks,
        chunk_index,
        keys,
      });

      if (insertErr && insertErr.code !== "23505") {
        return json({ ok: false, error: insertErr.message }, 500);
      }
      // duplicate chunk (23505) treated as ok

      // Count received chunks for this snapshot. Contagem que FALHOU não é "0 chunks": responder
      // 200 aqui faria o conector dar o snapshot por entregue sem ele entrar na fila → 500 + retry.
      const { count: countBruto, error: countErr } = await sb.from("tint_keys_snapshots")
        .select("chunk_index", { count: "exact", head: true })
        .eq("snapshot_id", snapshot_id)
        .eq("entity", entity);
      const count = chunksRecebidos(countBruto, countErr);
      if (count === null) {
        return json({ ok: false, error: "failed to count keys snapshot chunks", retry: true }, 500);
      }

      const allChunksReceived = count === (total_chunks as number);

      // Completo + automatic_primary → ENFILEIRA a aplicação (migration 20260925210000). O apply
      // (desativação) roda no cron tint-promocao-tick, na MESMA fila FIFO das promoções: aplicado
      // aqui ele disputava o advisory lock com a promoção em curso (lock timeout) e, quando
      // falhava, o conector recebia ok e o snapshot se perdia em silêncio.
      if (allChunksReceived && agent.integrationMode === "automatic_primary") {
        // `IS NULL`: chunk re-enviado (replay) não re-enfileira snapshot já aplicado/em erro.
        const { error: enqErr } = await sb.from("tint_keys_snapshots")
          .update({ aplicacao_status: "pendente" })
          .eq("snapshot_id", snapshot_id)
          .eq("entity", entity)
          .is("aplicacao_status", null);
        // Confirma POR FORA do UPDATE: nenhuma linha do snapshot pode ficar sem estado.
        const { count: semEstado, error: confErr } = await sb.from("tint_keys_snapshots")
          .select("chunk_index", { count: "exact", head: true })
          .eq("snapshot_id", snapshot_id)
          .eq("entity", entity)
          .is("aplicacao_status", null);
        if (!snapshotEnfileirado(enqErr, confErr, semEstado)) {
          return json({ ok: false, error: "failed to enqueue keys snapshot", retry: true }, 500);
        }
        return json({ ok: true, complete: true, applied: false, aplicacao: "pendente" });
      }

      return json({
        ok: true,
        complete: allChunksReceived,
        applied: false,
        awaiting_chunks: (total_chunks as number) - count,
      });
    }

    // ============ SIMULATE (admin - JWT auth) ============
    if (path === "simulate" && req.method === "POST") {
      const authResult = await authorizeMaster();
      if (!authResult.ok) return authResult.resp;

      const body = await req.json();
      const settingId = body.setting_id;
      const simulateMode = body.mode || "real_data";
      if (!settingId) return json({ ok: false, error: "setting_id required" }, 400);

      const { data: setting } = await sb.from("tint_integration_settings")
        .select("id, account, store_code")
        .eq("id", settingId)
        .single();
      if (!setting) return json({ ok: false, error: "Setting not found" }, 404);

      const start = Date.now();

      const { data: runData } = await sb.from("tint_sync_runs").insert({
        setting_id: setting.id,
        account: setting.account,
        store_code: setting.store_code,
        sync_type: "simulation",
        source: "simulation",
        status: "running",
      }).select("id").single();
      const runId = runData?.id;
      if (!runId) return json({ ok: false, error: "Failed to create sync run" }, 500);

      let inserts = 0, errors = 0;
      const debugLog: string[] = [];

      if (simulateMode === "real_data") {
        debugLog.push("Mode: real_data — sampling from official CSV-imported tables");

        const { data: realCorantes } = await sb.from("tint_corantes")
          .select("id_corante_sayersystem, descricao, preco_litro")
          .eq("account", setting.account);
        debugLog.push(`Found ${realCorantes?.length || 0} corantes in official table`);

        for (const c of (realCorantes || [])) {
          const { error } = await sb.from("tint_staging_corantes").insert({
            sync_run_id: runId, account: setting.account, store_code: setting.store_code,
            id_corante_sayersystem: c.id_corante_sayersystem,
            descricao: c.descricao, preco_litro: c.preco_litro,
            raw_data: c, staging_status: "pending",
          });
          if (error) { errors++; } else { inserts++; }
        }

        const { data: realFormulas } = await sb.from("tint_formulas")
          .select(`cor_id, nome_cor, volume_final_ml, preco_final_sayersystem,
            produto_id, base_id, embalagem_id,
            tint_produtos!inner(cod_produto),
            tint_bases!inner(id_base_sayersystem),
            tint_embalagens!inner(id_embalagem_sayersystem)`)
          .eq("account", setting.account)
          .limit(20);

        debugLog.push(`Sampled ${realFormulas?.length || 0} formulas from official table`);

        const formulaRows = (realFormulas || []) as unknown as TintFormulaJoinRow[];
        for (let i = 0; i < formulaRows.length; i++) {
          const f = formulaRows[i];
          const codProduto = f.tint_produtos?.cod_produto;
          const idBase = f.tint_bases?.id_base_sayersystem;
          const idEmbalagem = f.tint_embalagens?.id_embalagem_sayersystem;

          let preco = f.preco_final_sayersystem;
          if (i >= 15 && i < 18) {
            preco = preco != null ? Number((preco * 1.05).toFixed(4)) : 10.0;
            debugLog.push(`Formula ${f.cor_id}: price modified ${f.preco_final_sayersystem} → ${preco} (divergence test)`);
          }

          const key = `${f.cor_id}|${codProduto}|${idBase}|${idEmbalagem}`;
          debugLog.push(`Staging formula key: ${key}`);

          const { error: fErr } = await sb.from("tint_staging_formulas").insert({
            sync_run_id: runId, account: setting.account, store_code: setting.store_code,
            cor_id: f.cor_id, nome_cor: f.nome_cor, cod_produto: codProduto,
            id_base: idBase, id_embalagem: idEmbalagem,
            volume_final_ml: f.volume_final_ml, preco_final: preco,
            personalizada: false, raw_data: { ...f, _sim_index: i },
            staging_status: "pending",
          }).select("id").single();
          if (fErr) { errors++; } else { inserts++; }
          if (fErr) debugLog.push(`ERROR staging formula ${f.cor_id}: ${fErr.message}`);
        }

        for (const synth of [
          { cor_id: "SIM-NEW-001", nome_cor: "Cor Sintética Teste 1", cod_produto: "SIM-PROD-X", id_base: "SIM-BASE-X", id_embalagem: "SIM-EMB-X", volume_final_ml: 900, preco_final: 99.99 },
          { cor_id: "SIM-NEW-002", nome_cor: "Cor Sintética Teste 2", cod_produto: "SIM-PROD-Y", id_base: "SIM-BASE-Y", id_embalagem: "SIM-EMB-Y", volume_final_ml: 3600, preco_final: 299.99 },
        ]) {
          const { error } = await sb.from("tint_staging_formulas").insert({
            sync_run_id: runId, account: setting.account, store_code: setting.store_code,
            cor_id: synth.cor_id, nome_cor: synth.nome_cor, cod_produto: synth.cod_produto,
            id_base: synth.id_base, id_embalagem: synth.id_embalagem,
            volume_final_ml: synth.volume_final_ml, preco_final: synth.preco_final,
            personalizada: false, raw_data: synth, staging_status: "pending",
          });
          if (error) { errors++; } else { inserts++; }
          debugLog.push(`Synthetic formula ${synth.cor_id}: only_sync test`);
        }

      } else {
        debugLog.push("Mode: synthetic — using hardcoded seed data");
        const seedCorantes = [
          { id_corante_sayersystem: "COR-AX", descricao: "Amarelo Óxido", preco_litro: 42.50 },
          { id_corante_sayersystem: "COR-VM", descricao: "Vermelho Médio", preco_litro: 68.90 },
          { id_corante_sayersystem: "COR-AZ", descricao: "Azul Ftalo", preco_litro: 55.30 },
        ];
        for (const c of seedCorantes) {
          const { error } = await sb.from("tint_staging_corantes").insert({
            sync_run_id: runId, account: setting.account, store_code: setting.store_code,
            id_corante_sayersystem: c.id_corante_sayersystem, descricao: c.descricao,
            preco_litro: c.preco_litro, raw_data: c, staging_status: "pending",
          });
          if (error) { errors++; } else { inserts++; }
        }
        const seedFormulas = [
          { cor_id: "SIM-COR-001", nome_cor: "Amarelo Sol", cod_produto: "SIM-CORAL", id_base: "BASE-A", id_embalagem: "EMB-900", volume_final_ml: 900, preco_final: 89.90, personalizada: false },
          { cor_id: "SIM-COR-002", nome_cor: "Azul Horizonte", cod_produto: "SIM-SUVINIL", id_base: "BASE-B", id_embalagem: "EMB-3600", volume_final_ml: 3600, preco_final: 245.00, personalizada: false },
        ];
        for (const f of seedFormulas) {
          const { error } = await sb.from("tint_staging_formulas").insert({
            sync_run_id: runId, account: setting.account, store_code: setting.store_code,
            cor_id: f.cor_id, nome_cor: f.nome_cor, cod_produto: f.cod_produto,
            id_base: f.id_base, id_embalagem: f.id_embalagem,
            volume_final_ml: f.volume_final_ml, preco_final: f.preco_final,
            personalizada: f.personalizada, raw_data: f, staging_status: "pending",
          }).select("id").single();
          if (error) { errors++; } else { inserts++; }
        }
      }

      await completeSyncRun(runId, { duration_ms: Date.now() - start, total: inserts, inserts, updates: 0, errors });

      const { data: reconResult, error: reconErr } = await sb.rpc("tint_run_reconciliation", { p_sync_run_id: runId });

      return json({
        ok: true,
        sync_run_id: runId,
        mode: simulateMode,
        inserts,
        errors,
        reconciliation: reconResult,
        debug_log: debugLog,
        ...(reconErr ? { reconciliation_error: reconErr.message } : {}),
      });
    }

    // ============ RECONCILE (admin - JWT auth) ============
    if (path === "reconcile" && req.method === "POST") {
      const authResult = await authorizeMaster();
      if (!authResult.ok) return authResult.resp;

      const body = await req.json();
      const syncRunId = body.sync_run_id;
      if (!syncRunId) return json({ ok: false, error: "sync_run_id required" }, 400);

      const { data: result, error } = await sb.rpc("tint_run_reconciliation", { p_sync_run_id: syncRunId });
      if (error) return json({ ok: false, error: error.message }, 500);
      return json({ ok: true, ...result });
    }

    return json({ ok: false, error: `Unknown endpoint: ${path}` }, 404);
  } catch (e) {
    console.error("tint-sync-agent error:", e);
    const msg = e instanceof Error ? e.message : String(e);
    return json({ ok: false, error: msg || "Internal error" }, 500);
  }
});
