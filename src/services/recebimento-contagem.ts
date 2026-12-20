import { supabase } from '@/integrations/supabase/client';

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

export type MetodoLeitura = 'manual' | 'ocr' | 'scanner';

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
}

export interface ResultadoContagem {
  resultado: 'registrado' | 'repetido';
  quantidadeConferida: number;
  statusItem: string;
  statusNf: string;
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
  const lote = campos.lote?.trim() || null;
  return {
    ...campos,
    quantidade,
    lote,
    fabricacao: lote ? campos.fabricacao || null : null,
    validade: lote ? campos.validade || null : null,
    eventId: crypto.randomUUID(),
    contadoEm: new Date().toISOString(),
  };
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
  return { resultado: r.resultado, quantidadeConferida: qtd, statusItem: r.status_item, statusNf: r.status_nf };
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
  });
  if (error) {
    const motivo = error.code ? MOTIVOS[error.code] : undefined;
    throw new ErroContagem(motivo ? `${motivo} (${error.message})` : error.message, error.code);
  }
  return lerResultado(data, vars.eventId);
}
