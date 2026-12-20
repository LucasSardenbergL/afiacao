import { toast } from 'sonner';
import { supabase } from '@/integrations/supabase/client';
import { track } from '@/lib/analytics';
import { logger } from '@/lib/logger';

/**
 * Contagem como EVENTO (Recebimento 1.2 — R0.6, R0.7, D3).
 *
 * Cada toque "recebi N" vira um evento com `eventId` (uuid) gerado AQUI, no aparelho, no momento do toque,
 * e congelado nas variáveis da fila offline. A RPC `registrar_contagem` é idempotente por ele: reenviar o
 * mesmo evento (flush, retry, duas abas) conta UMA vez e devolve `repetido`. O banco soma os eventos e
 * materializa o total em `quantidade_conferida` — o número que a finalização e a edge leem. A tela NUNCA
 * calcula o total: só mostra o que o banco devolveu.
 *
 * O lote viaja no evento, na mesma transação da unidade (antes eram duas escritas separadas).
 * Estorno = evento com quantidade negativa; só online (Codex desenho P1.7: um estorno recusado na fila
 * poderia ser aceito depois, consumindo uma contagem posterior).
 *
 * A RPC nasce na migration `db/2026-12-20-recebimento-1-2-contagem-evento.sql` e ainda não está no
 * `types.ts` gerado: o acesso passa por um cliente de forma solta e TODA resposta é conferida aqui
 * (forma errada LANÇA — nunca vira contagem 0).
 */

/** Kind da fila offline (o legado `recebimento.confirm-unit` é descartado com evidência). */
export const KIND_CONTAGEM_EVENTO = 'recebimento.contagem-evento';

type MetodoLeitura = 'manual' | 'ocr' | 'scanner';

export interface ContagemEventoVars {
  /** uuid do evento, gerado no toque — a identidade do replay. */
  eventId: string;
  nfeId: string;
  itemId: string;
  /** Unidades de ESTOQUE (negativa = estorno). Nunca 0. */
  quantidade: number;
  /** "Recebi 3 caixas de 12": embalagens = 3, unidadesPorEmbalagem = 12, quantidade = 36. */
  embalagens: number | null;
  unidadesPorEmbalagem: number | null;
  lote: string | null;
  fabricacao: string | null;
  validade: string | null;
  metodo: MetodoLeitura;
  /** Relógio do aparelho no toque (informativo; a ordem é a do banco). */
  contadoEm: string;
  /**
   * ESTORNO: o total do item que o conferente via ao estornar. O banco recusa (REC32) se o total mudou desde
   * então — tela velha (outra aba, cache do PWA) nunca tira de novo (Codex review 4). Contagem: ausente.
   */
  totalVisto?: number | null;
  /** ESTORNO: o saldo do grupo (lote ou sem lote) que o seletor mostrava. Diferente do atual → REC32. */
  saldoVisto?: number | null;
  /**
   * ESTORNO: a revisão vista (nº de eventos do item). Total e saldo podem voltar ao mesmo valor; a revisão
   * não volta — diferente da atual → REC32 (Codex review 6).
   */
  revisaoVista?: number | null;
}

export interface ResultadoContagem {
  resultado: 'registrado' | 'repetido';
  quantidadeConferida: number;
  statusItem: string;
  statusNf: string;
  /** Nº de eventos do item depois desta operação (revisão monotônica); null se o banco não informou. */
  eventosItem: number | null;
}

type Cliente = typeof supabase;

interface RespostaSolta {
  data: unknown;
  error: { message: string; code?: string; details?: string; hint?: string } | null;
}
interface ClienteSolto {
  rpc(fn: string, args: Record<string, unknown>): PromiseLike<RespostaSolta>;
}
const solto = (c: Cliente) => c as unknown as ClienteSolto;

/** SQLSTATE da RPC → frase para o conferente. */
const MOTIVOS: Record<string, string> = {
  '42501': 'sem permissão para contar nesta NF-e (staff com vínculo ao armazém)',
  REC11: 'item sem quantidade esperada (conversão desconhecida): não pode ser contado no app',
  REC20: 'conferência congelada: a NF-e já foi finalizada e a contagem não muda mais',
  REC21: 'efetivação em andamento nesta NF-e: aguarde ela terminar',
  REC26: 'o item não pertence a esta NF-e',
  REC29: 'este evento já foi registrado com outro conteúdo: nada foi contado de novo',
  REC30: 'estorno maior que o contado (no lote escolhido)',
  REC31: 'este evento foi anulado pelo conferente e não é mais aplicado',
  REC32: 'o total do item mudou desde que você viu: confira o total e estorne de novo',
  '23514': 'quantidade, embalagem ou lote inválidos',
  '55P03': 'outra contagem desta NF-e está em andamento: tente de novo em instantes',
};

/** Erro da RPC com a SQLSTATE preservada (a tela e a fila decidem por ela, não pelo texto). */
export class ErroContagem extends Error {
  constructor(message: string, readonly code: string | undefined) {
    super(message);
    this.name = 'ErroContagem';
  }
}

function inteiroValido(n: number, campo: string): number {
  if (!Number.isInteger(n) || Math.abs(n) > 2_147_483_647) throw new Error(`${campo} inválido: ${n}`);
  return n;
}

/** O mesmo limite do CHECK `nfe_conferencia_eventos_lote_check` (em caracteres, como o `length` do Postgres). */
const TAMANHO_MAX_LOTE = 100;

function dataValida(texto: string | null, campo: string): string | null {
  if (!texto) return null;
  const m = /^(\d{4})-(\d{2})-(\d{2})$/.exec(texto);
  // Validação de CALENDÁRIO (31/02 não existe), UTC contra UTC — não é "hoje": compara os componentes.
  const [a, mes, dia] = m ? [Number(m[1]), Number(m[2]), Number(m[3])] : [0, 0, 0];
  const d = new Date(Date.UTC(a, mes - 1, dia));
  if (!m || d.getUTCFullYear() !== a || d.getUTCMonth() !== mes - 1 || d.getUTCDate() !== dia) {
    throw new Error(`data de ${campo} inválida: ${texto}`);
  }
  return texto;
}

/** Monta o evento no TOQUE: o `eventId` nasce aqui e nunca é regenerado num reenvio. */
export function novaContagem(campos: Omit<ContagemEventoVars, 'eventId' | 'contadoEm'>): ContagemEventoVars {
  if (typeof crypto === 'undefined' || typeof crypto.randomUUID !== 'function') {
    // Sem uuid do aparelho não há idempotência: melhor recusar do que contar duas vezes num reenvio.
    throw new Error('este aparelho não gera identificador de evento (crypto.randomUUID) — atualize o navegador');
  }
  const quantidade = inteiroValido(campos.quantidade, 'quantidade');
  if (quantidade === 0) throw new Error('quantidade zero não é contagem');
  if ((campos.embalagens === null) !== (campos.unidadesPorEmbalagem === null)) {
    throw new Error('embalagem pela metade: informe quantas embalagens E quantas unidades por embalagem');
  }
  if (campos.embalagens !== null && campos.unidadesPorEmbalagem !== null) {
    const e = inteiroValido(campos.embalagens, 'embalagens');
    const u = inteiroValido(campos.unidadesPorEmbalagem, 'unidades por embalagem');
    if (e <= 0 || u <= 0 || Math.abs(quantidade) !== e * u) {
      throw new Error(`embalagem incoerente: ${e} × ${u} ≠ ${Math.abs(quantidade)}`);
    }
  }
  // Espelho dos CHECKs do banco ANTES de enfileirar (Codex review P1: um lote de 101 caracteres ia
  // para a fila com "salvo offline" e travava a finalização do aparelho num 23514 eterno).
  const lote = campos.lote?.trim() || null;
  if (lote !== null && Array.from(lote).length > TAMANHO_MAX_LOTE) {
    throw new Error(`lote com mais de ${TAMANHO_MAX_LOTE} caracteres`);
  }
  const fabricacao = lote ? dataValida(campos.fabricacao, 'fabricação') : null;
  const validade = lote ? dataValida(campos.validade, 'validade') : null;
  return {
    ...campos,
    quantidade,
    lote,
    fabricacao,
    validade,
    eventId: crypto.randomUUID(),
    contadoEm: new Date().toISOString(),
  };
}

// Revisão devolvida pelo banco: inteiro ≥ 0, ou null (ausente ≠ zero — sem ela o próximo estorno pede releitura).
function eventosDe(r: Record<string, unknown>): number | null {
  const v = r.eventos_item;
  return typeof v === 'number' && Number.isInteger(v) && v >= 0 ? v : null;
}

function lerResultado(data: unknown, eventId: string): ResultadoContagem {
  if (data === null || typeof data !== 'object' || Array.isArray(data)) {
    throw new Error(`resposta inesperada ao registrar a contagem: ${JSON.stringify(data)}`);
  }
  const r = data as Record<string, unknown>;
  const qtd = r.quantidade_conferida;
  if (
    (r.resultado !== 'registrado' && r.resultado !== 'repetido') ||
    r.event_id !== eventId ||
    typeof qtd !== 'number' || !Number.isInteger(qtd) || qtd < 0 ||
    typeof r.status_item !== 'string' || r.status_item === '' ||
    typeof r.status_nf !== 'string' || r.status_nf === ''
  ) {
    // Ausente ≠ zero: resposta fora do contrato nunca vira "contado".
    throw new Error(`resposta fora do contrato ao registrar a contagem: ${JSON.stringify(data)}`);
  }
  return { resultado: r.resultado, quantidadeConferida: qtd, statusItem: r.status_item, statusNf: r.status_nf, eventosItem: eventosDe(r) };
}

/**
 * Registra UM evento. `cliente`: no flush offline, o cliente VINCULADO ao token do dono do item
 * (offline-cliente-do-dono.ts), nunca o singleton.
 */
export async function registrarContagem(vars: ContagemEventoVars, cliente: Cliente = supabase): Promise<ResultadoContagem> {
  const { data, error } = await solto(cliente).rpc('registrar_contagem', {
    p_event_id: vars.eventId,
    p_nfe_id: vars.nfeId,
    p_item_id: vars.itemId,
    p_quantidade: vars.quantidade,
    p_embalagens: vars.embalagens,
    p_unidades_por_embalagem: vars.unidadesPorEmbalagem,
    p_lote: vars.lote,
    p_fabricacao: vars.fabricacao,
    p_validade: vars.validade,
    p_metodo: vars.metodo,
    p_contado_em: vars.contadoEm,
    p_total_visto: vars.totalVisto ?? null,
    p_saldo_visto: vars.saldoVisto ?? null,
    p_revisao_vista: vars.revisaoVista ?? null,
  });
  if (error) {
    const motivo = error.code ? MOTIVOS[error.code] : undefined;
    throw new ErroContagem(motivo ? `${motivo} (${error.message})` : error.message, error.code);
  }
  return lerResultado(data, vars.eventId);
}

/**
 * Recusas do banco que NENHUM reenvio do mesmo evento muda (Codex review P1): forma inválida, NF
 * congelada, item fora da NF ou apagado, `event_id` já usado com outro conteúdo. Ficar na fila travaria a
 * finalização do aparelho para sempre. Fora daqui (rede, 42501, REC21, 55P03, REC11 — a conversão pode ser
 * corrigida) o evento continua na fila e é reenviado com o MESMO id.
 */
const RECUSAS_DEFINITIVAS: ReadonlySet<string> = new Set([
  '23514', '23503', '22007', '22008', '22P02', 'REC20', 'REC26', 'REC29', 'REC31',
]);

/**
 * Erros que a RPC levanta ANTES de gravar (validação, regra de negócio, trava): a transação não gravou o
 * evento. Só eles encerram um estorno como "não aplicado". Qualquer outro código (PGRST*, perda do COMMIT
 * entre PostgREST e o banco) é resultado INDETERMINADO e vira estorno incerto (Codex review 3).
 */
const RECUSAS_SEM_GRAVACAO: ReadonlySet<string> = new Set([
  '42501', '22023', '22P02', '23514', '23503', 'REC11', 'REC20', 'REC21', 'REC26', 'REC29', 'REC30', 'REC31', 'REC32',
  '55P03', '40001', '40P01',
]);
export function recusaSemGravacao(err: unknown): boolean {
  return err instanceof ErroContagem && !!err.code && RECUSAS_SEM_GRAVACAO.has(err.code);
}

const CHAVE_RECUSADAS = 'offline_recusas_recebimento_contagem';
const MAX_RECUSADAS = 50;

export interface RecusaContagem {
  recusadoEm: string;
  code: string;
  mensagem: string;
  /** O evento como estava na fila — nada é reinterpretado. */
  evento: ContagemEventoVars;
}

export function lerRecusasDeContagem(): RecusaContagem[] {
  if (typeof localStorage === 'undefined') return [];
  try {
    const bruto = localStorage.getItem(CHAVE_RECUSADAS);
    const lista: unknown = bruto ? JSON.parse(bruto) : [];
    return Array.isArray(lista) ? (lista as RecusaContagem[]) : [];
  } catch {
    return [];
  }
}

function guardarRecusa(r: RecusaContagem): boolean {
  if (typeof localStorage === 'undefined') return false;
  try {
    localStorage.setItem(CHAVE_RECUSADAS, JSON.stringify([...lerRecusasDeContagem(), r].slice(-MAX_RECUSADAS)));
    return true;
  } catch {
    return false;
  }
}

/**
 * Handler da fila offline: reenvia o evento congelado (mesmo id). Recusa DEFINITIVA → sai da fila COM
 * EVIDÊNCIA (registro local com o evento + track + aviso de recontagem) e nunca vira contagem; o número no
 * banco fica menor que o físico e o conferente vê o que falta. Qualquer outro erro relança (fica na fila).
 */
export async function registrarContagemDaFila(
  vars: ContagemEventoVars,
  cliente: Cliente = supabase,
): Promise<'registrado' | 'recusado'> {
  try {
    await registrarContagem(vars, cliente);
    return 'registrado';
  } catch (err) {
    if (!(err instanceof ErroContagem) || !err.code || !RECUSAS_DEFINITIVAS.has(err.code)) throw err;
    const registradoLocal = guardarRecusa({
      recusadoEm: new Date().toISOString(), code: err.code, mensagem: err.message, evento: vars,
    });
    // Sem o registro local o evento sumiria sem rastro (Codex review 2: QuotaExceededError): fica na fila,
    // que é a evidência que sobrou.
    if (!registradoLocal) throw err;
    track('recebimento.contagem_offline_recusada', { codigo: err.code, registrado_local: registradoLocal });
    logger.warn('Offline flush: contagem recusada em definitivo pelo banco (sai da fila com evidência)', {
      kind: KIND_CONTAGEM_EVENTO, code: err.code, registradoLocal,
    });
    toast.warning(`Uma contagem feita offline foi recusada pelo banco (${err.message}). Abra a conferência e reconte o item.`, {
      duration: 15_000,
    });
    return 'recusado';
  }
}

// ── Estorno de resultado incerto ─────────────────────────────────────────────────────────────────────
// O estorno é só online e fora da fila. Se a resposta se perde, o banco pode ou não ter gravado. A pendência
// é gravada ANTES do envio, por NF, no localStorage: sobrevive a sair e voltar à tela (Codex review 2 — o
// estado de React sumia e a finalização passava por cima). Ela nunca é REENVIADA: uma recusa (REC30) não
// deixa rastro e o mesmo evento, reenviado depois, poderia consumir uma contagem posterior. Resolve-se
// VERIFICANDO no banco se o evento existe.

const CHAVE_ESTORNO = 'recebimento_estorno_incerto:';

export function lerEstornoIncerto(nfeId: string): ContagemEventoVars | null {
  if (typeof localStorage === 'undefined') return null;
  try {
    const bruto = localStorage.getItem(CHAVE_ESTORNO + nfeId);
    if (!bruto) return null;
    const v = JSON.parse(bruto) as ContagemEventoVars;
    return v && typeof v.eventId === 'string' && v.nfeId === nfeId ? v : null;
  } catch {
    return null;
  }
}

/** Grava a pendência; `false` = não deu para gravar (quem chama NÃO envia: sem rastro, não há como verificar). */
export function marcarEstornoIncerto(vars: ContagemEventoVars): boolean {
  if (typeof localStorage === 'undefined') return false;
  try {
    localStorage.setItem(CHAVE_ESTORNO + vars.nfeId, JSON.stringify(vars));
    return true;
  } catch {
    return false;
  }
}

/** Só apaga se a pendência ainda for ESTE evento (outra aba pode ter registrado outra). */
// Decisão TERMINAL de um estorno incerto, guardada até o conferente dar ciência (Codex review 8): o toast
// é transitório e a aba pode morrer antes de mostrá-lo; sem isto, o aparelho perdia o vínculo com a decisão.
const CHAVE_DECISAO = 'recebimento_estorno_decidido:';
export interface DecisaoEstorno {
  eventId: string;
  itemId: string;
  resultado: 'aplicado' | 'anulado';
  quantidadeConferida: number;
}

// Uma LISTA por NF: uma decisão sem ciência nunca é sobrescrita por outra (Codex review 9).
function validaDecisao(d: Partial<DecisaoEstorno>): d is DecisaoEstorno {
  return typeof d.eventId === 'string' && typeof d.itemId === 'string'
    && (d.resultado === 'aplicado' || d.resultado === 'anulado') && typeof d.quantidadeConferida === 'number';
}

export function lerDecisoesEstorno(nfeId: string): DecisaoEstorno[] {
  if (typeof localStorage === 'undefined') return [];
  try {
    const bruto = localStorage.getItem(CHAVE_DECISAO + nfeId);
    if (!bruto) return [];
    const lista: unknown = JSON.parse(bruto);
    return Array.isArray(lista) ? lista.filter((d): d is DecisaoEstorno => !!d && typeof d === 'object' && validaDecisao(d)) : [];
  } catch {
    return [];
  }
}

/** false = não consegui guardar: quem chama NÃO apaga a pendência (resolver de novo dá a mesma decisão). */
export function marcarDecisaoEstorno(nfeId: string, d: DecisaoEstorno): boolean {
  if (typeof localStorage === 'undefined') return false;
  try {
    const lista = lerDecisoesEstorno(nfeId).filter((x) => x.eventId !== d.eventId);
    localStorage.setItem(CHAVE_DECISAO + nfeId, JSON.stringify([...lista, d]));
    return true;
  } catch {
    return false;
  }
}

export function limparDecisaoEstorno(nfeId: string, eventId: string): void {
  if (typeof localStorage === 'undefined') return;
  try {
    const lista = lerDecisoesEstorno(nfeId).filter((x) => x.eventId !== eventId);
    if (lista.length) localStorage.setItem(CHAVE_DECISAO + nfeId, JSON.stringify(lista));
    else localStorage.removeItem(CHAVE_DECISAO + nfeId);
  } catch {
    // sem storage não há o que limpar
  }
}

export function limparEstornoIncerto(nfeId: string, eventId: string): void {
  if (typeof localStorage === 'undefined') return;
  try {
    if (lerEstornoIncerto(nfeId)?.eventId === eventId) localStorage.removeItem(CHAVE_ESTORNO + nfeId);
  } catch {
    // sem storage não há o que limpar
  }
}

export interface ResultadoAnulacao {
  /** 'aplicado' = o evento existe (o estorno valeu); 'anulado' = nunca vai valer (lápide no banco). */
  resultado: 'aplicado' | 'anulado';
  quantidadeConferida: number;
  statusItem: string;
  statusNf: string;
  /** Nº de eventos do item depois desta operação (revisão monotônica); null se o banco não informou. */
  eventosItem: number | null;
}

/**
 * Decisão TERMINAL sobre um evento de resultado incerto (`anular_evento_pendente`): sob a trava do item, ou o
 * evento já existe ('aplicado'), ou fica uma lápide e ele nunca mais entra ('anulado' — uma RPC atrasada leva
 * REC31). "Não achei" por SELECT não servia: a RPC podia estar em voo (Codex review 3, P0). Erro LANÇA.
 */
export async function anularEventoPendente(vars: ContagemEventoVars, cliente: Cliente = supabase): Promise<ResultadoAnulacao> {
  const { data, error } = await solto(cliente).rpc('anular_evento_pendente', {
    p_event_id: vars.eventId, p_nfe_id: vars.nfeId, p_item_id: vars.itemId,
  });
  if (error) {
    const motivo = error.code ? MOTIVOS[error.code] : undefined;
    throw new ErroContagem(`não consegui resolver o estorno: ${motivo ?? error.message}`, error.code);
  }
  const r = (data !== null && typeof data === 'object' && !Array.isArray(data) ? data : {}) as Record<string, unknown>;
  if ((r.resultado !== 'aplicado' && r.resultado !== 'anulado') || r.event_id !== vars.eventId
      || typeof r.quantidade_conferida !== 'number' || !Number.isSafeInteger(r.quantidade_conferida)
      || typeof r.status_item !== 'string' || typeof r.status_nf !== 'string') {
    throw new Error(`resposta inesperada ao resolver o estorno: ${JSON.stringify(data)}`);
  }
  return {
    resultado: r.resultado, quantidadeConferida: r.quantidade_conferida, statusItem: r.status_item, statusNf: r.status_nf,
    eventosItem: eventosDe(r as Record<string, unknown>),
  };
}
