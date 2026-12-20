import { createClient, type SupabaseClient } from "npm:@supabase/supabase-js@2";
// Os helpers recebem `SupabaseClient` (idioma das edges), não `ReturnType<typeof createClient>`:
// este fixa o schema em `never`, e as tabelas `whatsapp_*` viravam erro no `deno check` — a isca
// que o agente do Lovable "consertou" com `SupabaseClient<any>` três vezes (#2541, #2579, #2595).
// As linhas lidas seguem tipadas pelas interfaces locais nos `as { ... }` abaixo.
import { authorizeCronOrStaff } from "../_shared/auth.ts";
import { classificarSonda, EFEITO, erroSondaAmbigua, respostaSonda, VERSAO } from "./versao.ts";

interface ParsedInbound {
  waMessageId: string; fromPhone: string;
  type: "text" | "audio" | "image" | "template" | "system";
  body: string | null; mediaId: string | null; contactName: string | null; waTimestamp: Date | null;
}
const KNOWN = new Set(["text", "audio", "image"]);
// Mídia com legenda (imagem/vídeo/documento): a legenda é texto do cliente e vai em p_body — um 'PARAR' nela
// revoga como no texto (Codex r5 P0). Espelho de textoDaMensagem em src/lib/whatsapp/inbound.ts.
const COM_LEGENDA = new Set(["image", "video", "document"]);
function textoDaMensagem(m: Record<string, unknown>, rawType: string): string | null {
  if (rawType === "text") return (m.text as { body: string }).body; // mensagemValida garante string
  if (COM_LEGENDA.has(rawType)) {
    const legenda = (m[rawType] as { caption?: unknown } | undefined)?.caption;
    return typeof legenda === "string" ? legenda : null;
  }
  return null;
}
// Codex r7 P1-7 (espelho de mensagemValida em src/lib/whatsapp/inbound.ts): o payload é validado no TIPO
// ORIGINAL — `body: ["OFERTAS"]` não vira "OFERTAS", e o remetente é o número internacional INTEIRO (só
// dígitos): um ramal colado não vira OUTRA chave válida.
const REMETENTE = /^[1-9][0-9]{7,14}$/;
// Codex D4-r2 #5: os prefixos das identidades INTERNAS ('sem-id:', 'conflito:') não são id externo (espelho:
// whatsapp_inbound_msg_valida) — a mensagem vira inválida e a parada, sintética.
const ID_MENSAGEM = /^(?!sem-id:|conflito:)[\x21-\x7e]{1,200}$/;
// Codex r11 P0-2: objeto de verdade (não null, não lista) — acesso opcional sobre estrutura errada lia
// "ausente" (`image: [{caption}]`, `value: [{messages}]`) e o PARAR sumia com 200.
function objetoPuro(x: unknown): x is Record<string, unknown> {
  return x !== null && typeof x === "object" && !Array.isArray(x);
}

function mensagemValida(m: unknown): m is Record<string, unknown> {
  if (m === null || typeof m !== "object" || Array.isArray(m)) return false;
  const r = m as Record<string, unknown>;
  // D4 (paridade com o trigger do bruto, whatsapp_inbound_msg_valida): id ASCII imprimível sem espaço, 1..200.
  if (typeof r.id !== "string" || !ID_MENSAGEM.test(r.id)) return false;
  if (typeof r.from !== "string" || !REMETENTE.test(r.from)) return false;
  // Codex r12 P0-1: discriminador de verdade — vazio, com espaço ou maiúscula viraria "system" e o corpo
  // (um PARAR) sumiria com 200; e `text` só acompanha o tipo "text".
  if (typeof r.type !== "string" || !/^[a-z_]+$/.test(r.type)) return false;
  // Codex r13 P0-1: nenhum campo de conteúdo de OUTRO tipo (uma legenda "PARAR" em `image` de um type "text"
  // seria ignorada) — o conteúdo presente tem de ser o do discriminador.
  for (const k of ["text", "image", "video", "document"]) {
    if (k !== r.type && r[k] !== undefined) return false;
  }
  if (r.type === "text" && typeof (r.text as { body?: unknown } | undefined)?.body !== "string") return false;
  if (COM_LEGENDA.has(r.type)) {
    if (!objetoPuro(r[r.type])) return false;
    const legenda = (r[r.type] as { caption?: unknown } | undefined)?.caption;
    if (legenda !== undefined && legenda !== null && typeof legenda !== "string") return false;
  }
  return true;
}
// Codex r8 P0-4 (espelho de timestampDaMensagem): segundos Unix INTEIROS num intervalo plausível; inválido ⇒
// null (PARAR vale com o relógio do banco; OFERTAS/VOLTAR não) e a mensagem conta como inválida (sem 200).
const TS_MIN = 1_262_304_000; // 2010-01-01
const TS_MAX = 253_402_300_799; // 9999-12-31T23:59:59Z
function timestampDaMensagem(v: unknown): Date | null {
  let seg: number;
  if (typeof v === "string" && /^[0-9]{1,12}$/.test(v)) seg = Number(v);
  else if (typeof v === "number" && Number.isSafeInteger(v)) seg = v;
  else return null;
  // Decisão B: futuro DECODIFICÁVEL é horário válido (a RPC decide); fora de [2010, 9999] ⇒ ilegível.
  if (seg < TS_MIN || seg > TS_MAX) return null;
  return new Date(seg * 1000);
}
// Codex r8 P1-4: entry/changes/messages PRESENTES mas que não são lista são erro de estrutura (contado).
function mensagensDoPayload(payload: unknown): { itens: Array<{ m: unknown; contactName: string | null }>; estruturais: number } {
  const itens: Array<{ m: unknown; contactName: string | null }> = [];
  let estruturais = 0;
  if (!objetoPuro(payload)) return { itens, estruturais: 1 }; // Codex r12 P0-1: envelope raiz em lista
  const entries = (payload as { entry?: unknown })?.entry;
  if (entries === undefined) return { itens, estruturais };
  if (!Array.isArray(entries)) return { itens, estruturais: 1 };
  for (const entry of entries) {
    if (!objetoPuro(entry)) { estruturais++; continue; }
    const changes = (entry as { changes?: unknown })?.changes;
    if (changes === undefined) continue;
    if (!Array.isArray(changes)) { estruturais++; continue; }
    for (const change of changes) {
      if (!objetoPuro(change)) { estruturais++; continue; }
      const value = (change as { value?: Record<string, unknown> })?.value;
      if (value === undefined) continue;
      if (!objetoPuro(value)) { estruturais++; continue; }
      const messages = value?.messages;
      if (messages === undefined) continue;
      if (!Array.isArray(messages)) { estruturais++; continue; }
      const contacts = value?.contacts as Array<{ profile?: { name?: unknown } }> | undefined;
      const nome = Array.isArray(contacts) ? contacts[0]?.profile?.name : undefined;
      const contactName = typeof nome === "string" ? nome : null;
      for (const m of messages) itens.push({ m, contactName });
    }
  }
  return { itens, estruturais };
}
// <lote> — Codex r10 P0-2/P0-3/P1-4. Copiado VERBATIM na edge whatsapp-inbound (o vitest confere o texto).
// Classificação de parada IDÊNTICA ao SQL (wa_is_stop_keyword: translate dos acentos, tira tudo que não é
// [A-Za-z ] — inclusive quebra de linha interna —, upper, trim de espaço): 'PA\nRAR' é parada nos dois.
const DE_ACENTO = 'àáâãäåèéêëìíîïòóôõöùúûüçñÀÁÂÃÄÅÈÉÊËÌÍÎÏÒÓÔÕÖÙÚÛÜÇÑ';
const PARA_ACENTO = 'aaaaaaeeeeiiiiooooouuuucnAAAAAAEEEEIIIIOOOOOUUUUCN';
export function isParadaSql(body: string | null | undefined): boolean {
  if (body == null) return false;
  let t = '';
  for (const ch of body) {
    const i = DE_ACENTO.indexOf(ch);
    t += i >= 0 ? PARA_ACENTO[i] : ch;
  }
  t = t.replace(/[^A-Za-z ]/g, '').toUpperCase().replace(/^ +| +$/g, '');
  return ['PARAR', 'SAIR', 'STOP', 'CANCELAR', 'DESCADASTRAR'].includes(t);
}
// Duas fases: TODAS as paradas do lote, cada uma independente (uma que falha não impede as outras); qualquer
// falha ⇒ 503 antes de qualquer outra mensagem. Decisão B: com mensagem ilegível no lote (pode ser um PARAR), os
// positivos são GRAVADOS SEM transição (admitir = false: a 1ª recepção fica registrada e a reentrega é duplicata,
// nunca ganha validade) e o lote responde 422 — um aceite nunca é confirmado ao lado de uma parada perdida.
export async function processarLote<M extends { body: string | null }>(
  msgs: M[],
  invalidas: number,
  registrar: (m: M, admitir: boolean) => Promise<void>,
): Promise<{ status: 200 | 422 | 503; falhas: number }> {
  let falhas = 0;
  for (const m of msgs.filter((x) => isParadaSql(x.body))) {
    try { await registrar(m, true); } catch { falhas++; }
  }
  if (falhas > 0) return { status: 503, falhas };
  const admitir = invalidas === 0;
  for (const m of msgs.filter((x) => !isParadaSql(x.body))) {
    try { await registrar(m, admitir); } catch { falhas++; }
  }
  if (falhas > 0) return { status: 503, falhas };
  return { status: admitir ? 200 : 422, falhas: 0 };
}
// </lote>
function parseInboundWebhook(payload: unknown): ParsedInbound[] {
  const out: ParsedInbound[] = [];
  for (const { m, contactName } of mensagensDoPayload(payload).itens) {
    if (!mensagemValida(m)) continue;
    const rawType = m.type as string;
    const type = (KNOWN.has(rawType) ? rawType : "system") as ParsedInbound["type"];
    // Codex D3 P1-7: vídeo e documento sem legenda são mensagem humana (abrem a janela) — o id da mídia vai junto
    const midia = (m.audio as { id?: unknown })?.id ?? (m.image as { id?: unknown })?.id
      ?? (m.video as { id?: unknown })?.id ?? (m.document as { id?: unknown })?.id;
    out.push({
      waMessageId: m.id as string, fromPhone: m.from as string, type,
      body: textoDaMensagem(m, rawType),
      mediaId: typeof midia === "string" ? midia : null,
      contactName, waTimestamp: timestampDaMensagem(m.timestamp),
    });
  }
  return out;
}
// <paradas> — D4 (Codex D3 P0-1/P0-2). Copiado VERBATIM na edge whatsapp-inbound (o vitest confere o texto).
// Parada ILEGÍVEL mas identificável — objeto que o parser recusa, com remetente válido e palavra de parada em text.body
// ou em qualquer legenda — também vira fato. Identidade por OCORRÊNCIA: 'sem-id:<bruto>:<posição>', a MESMA que o
// trigger do bruto grava em whatsapp_inbound_paradas (a posição é o índice em mensagensDoPayload().itens).
const CANDIDATOS_PARADA = ['text', 'image', 'video', 'document'] as const;
function candidatosDeParada(m: Record<string, unknown>): unknown[] {
  return CANDIDATOS_PARADA.map((k) => {
    const campo = m[k];
    if (!objetoPuro(campo)) return undefined;
    return k === 'text' ? campo.body : campo.caption;
  });
}
export function paradasIlegiveis(payload: unknown, eventoId: string): ParsedInbound[] {
  const out: ParsedInbound[] = [];
  mensagensDoPayload(payload).itens.forEach(({ m, contactName }, i) => {
    if (mensagemValida(m) || !objetoPuro(m)) return;
    const from = m.from;
    if (typeof from !== 'string' || !REMETENTE.test(from)) return;
    const cand = candidatosDeParada(m).find((x) => typeof x === 'string' && isParadaSql(x));
    if (typeof cand !== 'string') return;
    out.push({
      waMessageId: `sem-id:${eventoId}:${i}`, fromPhone: from, type: 'system', body: cand, mediaId: null,
      contactName, waTimestamp: timestampDaMensagem(m.timestamp),
    });
  });
  return out;
}
// O oráculo de paridade com o trigger (db/fixtures/whatsapp-paradas-paridade.json): cada item de parada do payload com
// a ocorrência que o banco espera — o id da mensagem válida, senão a ocorrência sintética — e o remetente legível
// (null ⇒ sem telefone: a edge não registra; a pendência fica aberta e bloqueia todos).
export function ocorrenciasDeParada(payload: unknown, eventoId: string): Array<{ ocorrencia: string; from: string | null }> {
  const out: Array<{ ocorrencia: string; from: string | null }> = [];
  mensagensDoPayload(payload).itens.forEach(({ m }, i) => {
    if (!objetoPuro(m)) return;
    if (!candidatosDeParada(m).some((x) => typeof x === 'string' && isParadaSql(x))) return;
    const from = typeof m.from === 'string' && REMETENTE.test(m.from) ? m.from : null;
    out.push({ ocorrencia: mensagemValida(m) ? (m.id as string) : `sem-id:${eventoId}:${i}`, from });
  });
  return out;
}
// </paradas>
function contarMensagensInvalidas(payload: unknown): number {
  const { itens, estruturais } = mensagensDoPayload(payload);
  return estruturais + itens.filter(({ m }) => !mensagemValida(m) || timestampDaMensagem(m.timestamp) === null).length;
}

// Espelho de src/lib/whatsapp/inbound.ts (parseStatusWebhook/isStatusUpgrade) — statuses
// de entrega das mensagens OUT (sent/delivered/read/failed) chegam em value.statuses[].
interface ParsedStatus {
  waMessageId: string;
  status: "sent" | "delivered" | "read" | "failed";
  erro: string | null;
  waTimestamp: Date | null;
}
const KNOWN_STATUSES = new Set(["sent", "delivered", "read", "failed"]);
function parseStatusWebhook(payload: unknown): ParsedStatus[] {
  const out: ParsedStatus[] = [];
  const entries = (payload as { entry?: unknown[] })?.entry;
  if (!Array.isArray(entries)) return out;
  for (const entry of entries) {
    const changes = (entry as { changes?: unknown[] })?.changes;
    if (!Array.isArray(changes)) continue;
    for (const change of changes) {
      const value = (change as { value?: Record<string, unknown> })?.value;
      const statuses = value?.statuses as Array<Record<string, unknown>> | undefined;
      if (!Array.isArray(statuses)) continue;
      for (const s of statuses) {
        // Codex r9 P1-1: elemento que não é objeto (null, número) é ignorado — nunca derruba o lote do PARAR
        if (s === null || typeof s !== "object" || Array.isArray(s)) continue;
        const status = String(s.status ?? "");
        if (!KNOWN_STATUSES.has(status)) continue;
        const tsRaw = s.timestamp ? Number(s.timestamp) : NaN;
        const errors = s.errors as Array<{ code?: number; title?: string; message?: string }> | undefined;
        const e0 = errors?.[0];
        out.push({
          waMessageId: String(s.id ?? ""),
          status: status as ParsedStatus["status"],
          erro: e0 ? `${e0.code ?? ""} ${e0.title ?? e0.message ?? ""}`.trim() : null,
          waTimestamp: Number.isFinite(tsRaw) ? new Date(tsRaw * 1000) : null,
        });
      }
    }
  }
  return out.filter((x) => x.waMessageId);
}
// Progressão monotônica: webhooks chegam fora de ordem; nunca regredir status.
const STATUS_RANK: Record<string, number> = { queued: 0, sent: 1, delivered: 2, read: 3, failed: 9 };
function isStatusUpgrade(current: string | null, next: string): boolean {
  const cur = current ? (STATUS_RANK[current] ?? 0) : -1;
  const nxt = STATUS_RANK[next] ?? -1;
  return nxt > cur;
}

async function processStatus(supabase: SupabaseClient, s: ParsedStatus) {
  const { data: msg } = await supabase.from("whatsapp_messages")
    .select("id, status").eq("wa_message_id", s.waMessageId).maybeSingle();
  const m = msg as { id: string; status: string | null } | null;
  if (m && isStatusUpgrade(m.status, s.status)) {
    await supabase.from("whatsapp_messages").update({ status: s.status }).eq("id", m.id);
  }
  const { data: send } = await supabase.from("whatsapp_template_sends")
    .select("id, status").eq("wa_message_id", s.waMessageId).maybeSingle();
  const sd = send as { id: string; status: string } | null;
  if (sd && isStatusUpgrade(sd.status, s.status)) {
    await supabase.from("whatsapp_template_sends").update({ status: s.status, erro: s.erro }).eq("id", sd.id);
  }
}

function timingSafeEq(a: string, b: string): boolean {
  if (a.length !== b.length) return false;
  let diff = 0;
  for (let i = 0; i < a.length; i++) diff |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return diff === 0;
}

const SUPABASE_URL = Deno.env.get("SUPABASE_URL")!;
const SERVICE_KEY = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;

// O consentimento é do BANCO (whatsapp_inbound_registrar, migration 20261213120000): numa transação por
// telefone, find-or-create da conversa (chave whatsapp_chave_telefone('+' || from)), dedupe pela
// wa_message_id, opt_in_status da conversa, a mensagem e a TABELA ÚNICA de consentimento — PARAR (texto ou
// legenda) sempre revoga; OFERTAS (texto exato) é aceite; VOLTAR só reabre a conversa. A edge não decide nada: só registra e,
// se o banco falhar, devolve 5xx para a 360dialog reentregar (200 = entregue, um PARAR não pode sumir).
async function registrarMensagem(supabase: SupabaseClient, msg: ParsedInbound, admitir: boolean): Promise<void> {
  const { data, error } = await supabase.rpc("whatsapp_inbound_registrar", {
    p_wa_message_id: msg.waMessageId, p_from: msg.fromPhone, p_tipo: msg.type, p_body: msg.body,
    p_media_id: msg.mediaId, p_wa_timestamp: msg.waTimestamp?.toISOString() ?? null, p_contact_name: msg.contactName,
    p_admitir: admitir,
  });
  if (error) throw new Error(`registro do inbound falhou (${error.code ?? "?"})`);
  const linhas = Array.isArray(data) ? data as Array<{ resultado?: string }> : [];
  if (linhas.length !== 1 || (linhas[0].resultado !== "registrada" && linhas[0].resultado !== "duplicata")) {
    throw new Error("registro do inbound devolveu resposta fora do contrato");
  }
}

Deno.serve(async (req) => {
  // ⚠️ SONDA DE VERSÃO ({"probe":true}) — ANTES do gate desta edge, de propósito, e com gate
  // PRÓPRIO (`authorizeCronOrStaff`): o gate daqui é o `x-whatsapp-secret` da 360dialog, que o
  // `net.http_post` do SQL Editor não emite — atrás dele a sonda ficaria inalcançável para quem
  // precisa dela. O corpo é lido UMA vez, aqui, e o erro de JSON é GUARDADO e respondido no ponto
  // antigo (depois do gate): quem não é sonda recebe exatamente o de antes — 401 sem o segredo,
  // 400 `json_invalido` com o segredo e corpo inválido (r8 P1-4). Ver versao.ts / _shared/sonda-versao.ts.
  let payload: unknown;
  let corpoInvalido = false;
  try {
    payload = await req.json();
  } catch {
    payload = {};
    corpoInvalido = true;
  }
  const decisaoSonda = classificarSonda(payload);
  if (decisaoSonda.tipo !== "disparo") {
    const authSonda = await authorizeCronOrStaff(req);
    if (!authSonda.ok) return authSonda.response;
    if (decisaoSonda.tipo === "sonda") {
      return new Response(JSON.stringify(respostaSonda(VERSAO)), {
        status: 200,
        headers: { "Content-Type": "application/json" },
      });
    }
    return new Response(
      JSON.stringify({ versao: VERSAO, error: erroSondaAmbigua(decisaoSonda.valor, EFEITO) }),
      { status: 400, headers: { "Content-Type": "application/json" } },
    );
  }

  const expected = Deno.env.get("WHATSAPP_WEBHOOK_SECRET");
  // Segredo SOMENTE via header (x-whatsapp-secret) — nunca em query string, que vaza em logs de
  // proxy/CDN, no Referer e no histórico (achado de segurança "WhatsApp Webhook Secret Exposed
  // via URL Query Parameter"). Configurar o header no webhook da 360dialog; o WHATSAPP_WEBHOOK_SECRET
  // é rotacionável e deve ser rotacionado após esta mudança.
  const provided = req.headers.get("x-whatsapp-secret") ?? "";
  // fail-closed: secret do ambiente E header precisam existir e bater (guarda explícita
  // contra header/secret vazio — defense-in-depth além do length-check do timingSafeEq).
  if (!expected || !provided || !timingSafeEq(expected, provided)) {
    return new Response(JSON.stringify({ error: "Unauthorized" }), { status: 401 });
  }
  // Codex r8 P1-4: JSON ilegível AUTENTICADO não é confirmado com 200 — podia ser um PARAR truncado.
  if (corpoInvalido) return new Response(JSON.stringify({ ok: false, error: "json_invalido" }), { status: 400 });

  const supabase = createClient(SUPABASE_URL, SERVICE_KEY, { auth: { persistSession: false } });
  // Decisão B (Codex D2 P0-5): o bruto é a pendência negativa DURÁVEL (a reserva o consulta até a parada virar
  // fato) e dá a identidade da parada ilegível — sem ele gravado, nada é processado: 503 e a Meta reentrega.
  const { data: ev, error: evErr } = await supabase.from("whatsapp_webhook_events").insert({ payload }).select("id").single();
  const eventoId = (ev as { id?: unknown } | null)?.id;
  if (evErr || typeof eventoId !== "string") {
    console.error("[whatsapp-inbound] evento bruto não gravou", evErr?.code);
    return new Response(JSON.stringify({ ok: false, error: "bruto_falhou" }), { status: 503, headers: { "Content-Type": "application/json" } });
  }

  // Codex r9 P0-2 / r10 P0-2/P0-3: paradas primeiro, todas e independentes; qualquer falha ⇒ 503, e mensagem
  // ilegível (o bruto ficou em whatsapp_webhook_events) ⇒ 422 — ambos ANTES de OFERTAS/VOLTAR do mesmo lote.
  // As já registradas caem na dedupe da RPC na reentrega.
  const messages = parseInboundWebhook(payload);
  const invalidas = contarMensagensInvalidas(payload);
  const lote = await processarLote([...paradasIlegiveis(payload, eventoId), ...messages], invalidas, async (m, admitir) => {
    try { await registrarMensagem(supabase, m, admitir); } catch (e) { console.error("[whatsapp-inbound] registro", e); throw e; }
  });
  if (lote.status === 503) {
    return new Response(JSON.stringify({ ok: false, error: "registro_falhou", falhas: lote.falhas }), { status: 503, headers: { "Content-Type": "application/json" } });
  }
  if (lote.status === 422) {
    console.error("[whatsapp-inbound] mensagens inválidas no webhook", invalidas);
    return new Response(JSON.stringify({ ok: false, error: "mensagem_invalida", invalidas }), { status: 422, headers: { "Content-Type": "application/json" } });
  }
  // Status de entrega (mensagens OUT) segue best-effort, depois da resposta — não decide consentimento. Lido só
  // DEPOIS das mensagens (Codex r9 P1-1: um status malformado não impede o PARAR).
  const statuses = parseStatusWebhook(payload);
  const work = (async () => {
    for (const s of statuses) { try { await processStatus(supabase, s); } catch (e) { console.error("[whatsapp-inbound] processStatus", e); } }
  })();
  const edgeRuntime = (globalThis as { EdgeRuntime?: { waitUntil?: (p: Promise<unknown>) => void } }).EdgeRuntime;
  if (edgeRuntime?.waitUntil) edgeRuntime.waitUntil(work); else await work;

  return new Response(JSON.stringify({ ok: true, received: messages.length, statuses: statuses.length }), { status: 200, headers: { "Content-Type": "application/json" } });
});
