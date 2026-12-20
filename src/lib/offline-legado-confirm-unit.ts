import { toast } from 'sonner';
import { track } from '@/lib/analytics';
import { logger } from '@/lib/logger';

/**
 * Pendências da fila offline da CONTAGEM ABSOLUTA (`recebimento.confirm-unit`), aposentada no PR 1.2.
 *
 * O front antigo enfileirava "a quantidade do item passa a ser N" (UPDATE absoluto) + o lote em escrita
 * separada. Depois do 1.2 o banco recusa esse UPDATE (REC28): a contagem só entra como EVENTO
 * (`registrar_contagem`). Uma pendência antiga que sobrou num aparelho não tem identidade de evento:
 * converter seria adivinhar (Codex desenho 1.2 P0.3 — offline, o cache não avança, e três toques do
 * mesmo item carregam o MESMO N: um id derivado contaria 1 de 3; reenviar como +1 contaria duas vezes
 * uma unidade que o UPDATE absoluto já tivesse gravado).
 *
 * Por isso o handler é de DESCARTE COM EVIDÊNCIA, como o do picking v1, e nunca reenvio:
 *  1. registro local (localStorage, com o payload congelado) — sobrevive para auditoria no aparelho;
 *  2. `track('recebimento.contagem_legada_descartada')` — o descarte aparece na telemetria;
 *  3. aviso ao conferente — o item tem de ser recontado (o número no banco não inclui a pendência).
 * Descartar é o lado seguro: a contagem que fica no banco é MENOR que a física, a conferência não fecha
 * e o conferente vê o que falta. Nunca vira unidade fabricada.
 */
export const KIND_CONFIRM_UNIT_LEGADO = 'recebimento.confirm-unit';

const CHAVE_DESCARTES = 'offline_descartes_recebimento_confirm_unit';
const MAX_REGISTROS = 50;

export interface DescarteConfirmUnitLegado {
  descartadoEm: string;
  /** O payload como estava na fila — nada é reinterpretado. */
  payload: unknown;
}

export function lerDescartesConfirmUnitLegado(): DescarteConfirmUnitLegado[] {
  if (typeof localStorage === 'undefined') return [];
  try {
    const bruto = localStorage.getItem(CHAVE_DESCARTES);
    const lista: unknown = bruto ? JSON.parse(bruto) : [];
    return Array.isArray(lista) ? (lista as DescarteConfirmUnitLegado[]) : [];
  } catch {
    return [];
  }
}

function registrarLocal(registro: DescarteConfirmUnitLegado): boolean {
  if (typeof localStorage === 'undefined') return false;
  try {
    const lista = [...lerDescartesConfirmUnitLegado(), registro].slice(-MAX_REGISTROS);
    localStorage.setItem(CHAVE_DESCARTES, JSON.stringify(lista));
    return true;
  } catch {
    return false;
  }
}

/**
 * Handler de flush do kind legado: descarta com evidência e devolve `true` (o item sai da fila). Sem o
 * registro local (QuotaExceededError) o payload sumiria sem rastro: LANÇA e fica na fila (Codex review 3).
 */
export async function descartarContagemLegada(payload: unknown): Promise<boolean> {
  const descartadoEm = new Date().toISOString();
  const registradoLocal = registrarLocal({ descartadoEm, payload });
  if (!registradoLocal) {
    track('recebimento.contagem_legada_descartada', { registrado_local: false });
    throw new Error('contagem antiga sem como registrar a evidência neste aparelho (armazenamento cheio): fica na fila');
  }
  // Sem ids nas propriedades (UUID tem hífen e o track() os recusa); o registro local guarda o payload.
  track('recebimento.contagem_legada_descartada', { registrado_local: registradoLocal });
  logger.warn('Offline flush: contagem absoluta antiga descartada (1.2 — contagem só por evento)', {
    kind: KIND_CONFIRM_UNIT_LEGADO,
    registradoLocal,
  });
  toast.warning(
    'Uma contagem feita offline antes da atualização do app não foi enviada. Abra a conferência e reconte o item.',
    { duration: 15_000 },
  );
  return true;
}
