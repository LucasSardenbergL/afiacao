// ESPELHO de src/lib/whatsapp/inbound.ts — NÃO edite aqui: edite a fonte e copie (whatsapp-nucleo.parity.test.ts).
export interface ParsedInbound {
  waMessageId: string;
  fromPhone: string;
  type: 'text' | 'audio' | 'image' | 'template' | 'system';
  body: string | null;
  mediaId: string | null;
  contactName: string | null;
  waTimestamp: Date | null;
}

const KNOWN_TYPES = new Set(['text', 'audio', 'image']);
// Mídia com legenda: a legenda é texto do cliente — um 'PARAR' nela revoga como no texto (Codex r5 P0).
const COM_LEGENDA = ['image', 'video', 'document'] as const;

function textoDaMensagem(m: Record<string, unknown>, rawType: string): string | null {
  if (rawType === 'text') return (m.text as { body: string }).body; // mensagemValida garante string
  if ((COM_LEGENDA as readonly string[]).includes(rawType)) {
    const legenda = (m[rawType] as { caption?: unknown } | undefined)?.caption;
    return typeof legenda === 'string' ? legenda : null;
  }
  return null;
}

// Codex r7 P1-7: o payload é validado no TIPO ORIGINAL — nada de String(...) coagindo array/objeto em texto
// (`body: ["OFERTAS"]` virava "OFERTAS"), nem remetente reduzido a dígitos (um ramal colado viraria OUTRA
// chave válida). O `from` da Cloud API é o número internacional INTEIRO, só dígitos.
const REMETENTE = /^[1-9][0-9]{7,14}$/;
// Codex D4-r2 #5: os prefixos das identidades INTERNAS ('sem-id:', 'conflito:') não são id externo (espelho:
// whatsapp_inbound_msg_valida) — a mensagem vira inválida e a parada, sintética.
const ID_MENSAGEM = /^(?!sem-id:|conflito:)[\x21-\x7e]{1,200}$/;

// Codex r11 P0-2: objeto de verdade (não null, não lista) — acesso opcional sobre estrutura errada lia
// "ausente" (`image: [{caption}]`, `value: [{messages}]`) e o PARAR sumia com 200.
function objetoPuro(x: unknown): x is Record<string, unknown> {
  return x !== null && typeof x === 'object' && !Array.isArray(x);
}

function mensagemValida(m: unknown): m is Record<string, unknown> {
  if (m === null || typeof m !== 'object' || Array.isArray(m)) return false;
  const r = m as Record<string, unknown>;
  // D4 (paridade com o trigger do bruto, whatsapp_inbound_msg_valida): id ASCII imprimível sem espaço, 1..200 — o
  // trim() Unicode e o length UTF-16 do JS não têm espelho fiel em SQL; o wamid da Meta é ASCII.
  if (typeof r.id !== 'string' || !ID_MENSAGEM.test(r.id)) return false;
  if (typeof r.from !== 'string' || !REMETENTE.test(r.from)) return false;
  // Codex r12 P0-1: discriminador de verdade — vazio, com espaço ou maiúscula viraria 'system' e o corpo
  // (um PARAR) sumiria com 200; e `text` só acompanha o tipo 'text'.
  if (typeof r.type !== 'string' || !/^[a-z_]+$/.test(r.type)) return false;
  // Codex r13 P0-1: nenhum campo de conteúdo de OUTRO tipo (uma legenda 'PARAR' em `image` de um type 'text'
  // seria ignorada) — o conteúdo presente tem de ser o do discriminador.
  for (const k of ['text', 'image', 'video', 'document']) {
    if (k !== r.type && r[k] !== undefined) return false;
  }
  if (r.type === 'text' && typeof (r.text as { body?: unknown } | undefined)?.body !== 'string') return false;
  if ((COM_LEGENDA as readonly string[]).includes(r.type)) {
    if (!objetoPuro(r[r.type])) return false;
    const legenda = (r[r.type] as { caption?: unknown } | undefined)?.caption;
    if (legenda !== undefined && legenda !== null && typeof legenda !== 'string') return false;
  }
  return true;
}

// Codex r8 P0-4: o timestamp é segundos Unix INTEIROS (string de dígitos ou inteiro seguro), num intervalo
// plausível — `Number([])` é 0 (1970) e jogaria um PARAR para antes de todo aceite. Inválido ⇒ null: o PARAR
// ainda vale (o banco usa o próprio relógio), OFERTAS/VOLTAR não (exigem o instante), e a mensagem é CONTADA
// como inválida (o webhook não responde 200).
const TS_MIN = 1_262_304_000; // 2010-01-01

const TS_MAX = 253_402_300_799; // 9999-12-31T23:59:59Z

function timestampDaMensagem(v: unknown): Date | null {
  let seg: number;
  if (typeof v === 'string' && /^[0-9]{1,12}$/.test(v)) seg = Number(v);
  else if (typeof v === 'number' && Number.isSafeInteger(v)) seg = v;
  else return null;
  // Decisão B (spec 2026-12-19): futuro DECODIFICÁVEL é horário válido — quem decide é a RPC (positivo com horário
  // depois da 1ª recepção não transiciona; PARAR vale até esse instante). Fora de [2010, 9999] ⇒ ilegível.
  if (seg < TS_MIN || seg > TS_MAX) return null;
  return new Date(seg * 1000);
}

/** Cada mensagem do webhook com o nome do contato do seu `value` — válidas e inválidas — e os erros de
 *  ESTRUTURA (Codex r8 P1-4): `entry`/`changes`/`messages` presentes mas que não são lista escondem mensagens
 *  que o contador não enxergaria. Ausentes não são erro (webhook só de status). */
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
      const contactName = typeof nome === 'string' ? nome : null;
      for (const m of messages) itens.push({ m, contactName });
    }
  }
  return { itens, estruturais };
}

export function parseInboundWebhook(payload: unknown): ParsedInbound[] {
  const out: ParsedInbound[] = [];
  for (const { m, contactName } of mensagensDoPayload(payload).itens) {
    if (!mensagemValida(m)) continue;
    const rawType = m.type as string;
    const type = (KNOWN_TYPES.has(rawType) ? rawType : 'system') as ParsedInbound['type'];
    // Codex D3 P1-7: vídeo e documento sem legenda são mensagem humana (abrem a janela) — o id da mídia vai junto
    const midia = (m.audio as { id?: unknown })?.id ?? (m.image as { id?: unknown })?.id
      ?? (m.video as { id?: unknown })?.id ?? (m.document as { id?: unknown })?.id;
    out.push({
      waMessageId: m.id as string,
      fromPhone: m.from as string,
      type,
      body: textoDaMensagem(m, rawType),
      mediaId: typeof midia === 'string' ? midia : null,
      contactName,
      waTimestamp: timestampDaMensagem(m.timestamp),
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

/** Mensagens que o parser RECUSOU (Codex r7 P1-7): o webhook não pode confirmar a entrega delas com 200 —
 *  um PARAR sem `id` sumiria em silêncio. */
export function contarMensagensInvalidas(payload: unknown): number {
  const { itens, estruturais } = mensagensDoPayload(payload);
  return estruturais + itens.filter(({ m }) => !mensagemValida(m) || timestampDaMensagem(m.timestamp) === null).length;
}

// --- Statuses do webhook (retorno de entrega de mensagens OUT — núcleo HSM) ---
// Cloud API entrega value.statuses[] separado de value.messages[].
export interface ParsedStatus {
  waMessageId: string;
  status: 'sent' | 'delivered' | 'read' | 'failed';
  erro: string | null;
  waTimestamp: Date | null;
}

const KNOWN_STATUSES = new Set(['sent', 'delivered', 'read', 'failed']);

export function parseStatusWebhook(payload: unknown): ParsedStatus[] {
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
        if (s === null || typeof s !== 'object' || Array.isArray(s)) continue;
        const status = String(s.status ?? '');
        if (!KNOWN_STATUSES.has(status)) continue;
        const tsRaw = s.timestamp ? Number(s.timestamp) : NaN;
        const errors = s.errors as Array<{ code?: number; title?: string; message?: string }> | undefined;
        const e0 = errors?.[0];
        out.push({
          waMessageId: String(s.id ?? ''),
          status: status as ParsedStatus['status'],
          erro: e0 ? `${e0.code ?? ''} ${e0.title ?? e0.message ?? ''}`.trim() : null,
          waTimestamp: Number.isFinite(tsRaw) ? new Date(tsRaw * 1000) : null,
        });
      }
    }
  }
  return out.filter((x) => x.waMessageId);
}

// Progressão monotônica: webhooks chegam fora de ordem; nunca regredir status.
const STATUS_RANK: Record<string, number> = { queued: 0, sent: 1, delivered: 2, read: 3, failed: 9 };

export function isStatusUpgrade(current: string | null, next: string): boolean {
  const cur = current ? (STATUS_RANK[current] ?? 0) : -1;
  const nxt = STATUS_RANK[next] ?? -1;
  return nxt > cur;
}

export function waPhoneCandidates(input: string | null | undefined): string[] {
  if (!input) return [];
  let d = String(input).replace(/\D/g, '');
  if (d.length > 11 && d.startsWith('55')) d = d.slice(2);
  d = d.replace(/^0+/, '');
  if (d.length < 10) return [];
  const out = new Set<string>([d]);
  const ddd = d.slice(0, 2);
  const rest = d.slice(2);
  if (rest.length === 9 && rest.startsWith('9')) {
    out.add(ddd + rest.slice(1));
  } else if (rest.length === 8 && /^[6-9]/.test(rest)) {
    out.add(ddd + '9' + rest);
  }
  return [...out];
}

export function is24hWindowOpen(lastInboundAt: Date | string | null | undefined, now: Date = new Date()): boolean {
  if (!lastInboundAt) return false;
  const t = lastInboundAt instanceof Date ? lastInboundAt.getTime() : new Date(lastInboundAt).getTime();
  if (!Number.isFinite(t)) return false;
  return now.getTime() - t < 24 * 60 * 60 * 1000;
}

// Espelho TS de public.whatsapp_phone_candidates (migration 20261213120000): as variantes com/sem o 9 de um
// telefone (leitura LARGA — opt-out, compartilhado). Zeros à esquerda saem ANTES do 55 (como no SQL).
// Ilegível ⇒ [].
export function waCandidatosChave(input: string | null | undefined): string[] {
  let d = String(input ?? "").replace(/\D/g, "").replace(/^0+/, "");
  if (d.length > 11 && d.startsWith("55")) d = d.slice(2);
  d = d.replace(/^0+/, "");
  if (d.length < 10) return [];
  const ddd = d.slice(0, 2);
  const rest = d.slice(2);
  if (rest.length === 9 && rest.startsWith("9")) return [d, ddd + rest.slice(1)];
  if (rest.length === 8 && /^[6-9]/.test(rest)) return [d, ddd + "9" + rest];
  return [d];
}

// Os espaços que o [[:space:]] do Postgres casa no ASCII (a chave só aceita ASCII: fora dele ⇒ null).
const ESPACO = "[ \\t\\n\\v\\f\\r]";
const PONTAS = new RegExp(`^${ESPACO}+|${ESPACO}+$`, "g");
const FORMATO_BR = new RegExp(
  `^(tel:)?${ESPACO}*(\\+${ESPACO}*55|0055|0)?${ESPACO}*\\(?${ESPACO}*0?[1-9][0-9]${ESPACO}*\\)?` +
  `[ \\t\\n\\v\\f\\r.-]*(9[ \\t\\n\\v\\f\\r.-]?)?[0-9]{4}[ \\t\\n\\v\\f\\r.-]?[0-9]{4}$`,
);
const DDD_ANATEL = new Set([
  "11", "12", "13", "14", "15", "16", "17", "18", "19", "21", "22", "24", "27", "28",
  "31", "32", "33", "34", "35", "37", "38", "41", "42", "43", "44", "45", "46", "47", "48", "49",
  "51", "53", "54", "55", "61", "62", "63", "64", "65", "66", "67", "68", "69",
  "71", "73", "74", "75", "77", "79", "81", "82", "83", "84", "85", "86", "87", "88", "89",
  "91", "92", "93", "94", "95", "96", "97", "98", "99",
]);

// Espelho TS de private.whatsapp_consentimento_chave (20261212090435, tabela única de consentimento): o número
// nacional EXATO — formato inteiro validado ([+55|0055|0] [(]DDD[)] [9] NNNN[-.]NNNN, ou só dígitos),
// zero de tronco só sem DDI, DDD da Anatel, sem a variante do 9. Ramal, DDI estrangeiro, '+' fora do
// início ⇒ null. Chamada só com texto ASCII (waChaveTelefone garante).
function waChaveNacional(texto: string): string | null {
  const s = texto.replace(/^ +| +$/g, ""); // btrim do Postgres: só o espaço
  let d = texto.replace(/\D/g, "");
  if (!/^[0-9]+$/.test(s) && !FORMATO_BR.test(s.toLowerCase())) return null;
  let comDdi = false;
  if (s.includes("+") || d.startsWith("00")) {
    d = d.replace(/^0+/, "");
    if (!d.startsWith("55") || (d.length !== 12 && d.length !== 13)) return null;
    d = d.slice(2);
    comDdi = true;
  } else if (d.startsWith("55") && (d.length === 12 || d.length === 13)) {
    d = d.slice(2);
    comDdi = true;
  }
  if (!comDdi) d = d.replace(/^0+/, "");
  if ((d.length !== 10 && d.length !== 11) || !DDD_ANATEL.has(d.slice(0, 2))) return null;
  if (d.length === 11 && d[2] !== "9") return null;
  return d;
}

/** Espelho de `s ~ '[^\x01-\x7e]'` (PG): NUL ou qualquer coisa acima do ASCII imprimível. */
function foraDoAscii(s: string): boolean {
  for (let i = 0; i < s.length; i++) {
    const c = s.charCodeAt(i);
    if (c === 0 || c > 0x7e) return true;
  }
  return false;
}

// Espelho TS de public.whatsapp_chave_telefone (migration 20261213120000) — a chave da conversa, do `to` e
// do consentimento: BR = waChaveNacional (a phone_key da tabela única; o `to` é '+55' + chave); DDI
// explícito que não é 55 = '+dígitos' (estrangeiro, nunca marketing). Espaço em volta = qualquer espaço
// ASCII (tab incluso); fora do ASCII ⇒ null. Ilegível ⇒ null.
export function waChaveTelefone(input: string | null | undefined): string | null {
  const s = String(input ?? "").replace(PONTAS, "");
  if (foraDoAscii(s)) return null;
  let d = s.replace(/\D/g, "");
  if ((s.startsWith("+") || d.startsWith("00")) && !d.replace(/^0+/, "").startsWith("55")) {
    d = d.replace(/^0+/, "");
    return /^(\+|00)[0-9 ().-]+$/.test(s) && d.length >= 8 && d.length <= 15 ? `+${d}` : null;
  }
  return waChaveNacional(s);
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
