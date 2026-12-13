import { toast } from 'sonner';
import { track } from '@/lib/analytics';
import { logger } from '@/lib/logger';

/**
 * Pendências da fila offline do PICKING V1 (aposentado na Fase 0 · PR 0.4).
 *
 * O v1 enfileirava `picking.confirm-item` quando o bipe falhava por rede. A RPC de escrita
 * (`confirmar_item_picking`) foi revogada e as tabelas `picking_tasks*` estão vazias em prod —
 * nenhuma tela enfileira mais esse kind. Mas um aparelho do galpão pode ter ficado com uma
 * pendência antiga no localStorage. Sem handler, o flush a RETÉM para sempre (contador de
 * pendências nunca zera); reenviar à RPC revogada só falharia em loop.
 *
 * Por isso o handler é de DESCARTE COM EVIDÊNCIA, nunca silencioso nem reenvio:
 *  1. registro local (localStorage, com o payload congelado) — sobrevive para auditoria no aparelho;
 *  2. `track('picking.v1_pendencia_descartada')` — o descarte aparece na telemetria;
 *  3. aviso ao operador — a separação tem de ser refeita no picking novo.
 * Só então devolve `true` (o item sai da fila). NÃO reativa a RPC.
 */
export const KIND_PICKING_V1 = 'picking.confirm-item';

/** Chave do registro local de descartes (lista JSON, mais recentes por último). */
export const CHAVE_DESCARTES_PICKING_V1 = 'offline_descartes_picking_v1';

/** Teto do registro local: o v1 nunca teve volume; o teto só impede crescer sem limite. */
const MAX_REGISTROS = 50;

export interface DescartePickingV1 {
  descartadoEm: string;
  /** O payload como estava na fila — nada é reinterpretado. */
  payload: unknown;
}

function campoTexto(payload: unknown, campo: string): string | null {
  if (payload === null || typeof payload !== 'object') return null;
  const v = (payload as Record<string, unknown>)[campo];
  return typeof v === 'string' ? v : null;
}

/** Lê o registro local de descartes (lista vazia se ausente/corrompido). */
export function lerDescartesPickingV1(): DescartePickingV1[] {
  if (typeof localStorage === 'undefined') return [];
  try {
    const bruto = localStorage.getItem(CHAVE_DESCARTES_PICKING_V1);
    const lista: unknown = bruto ? JSON.parse(bruto) : [];
    return Array.isArray(lista) ? (lista as DescartePickingV1[]) : [];
  } catch {
    return [];
  }
}

function registrarLocal(registro: DescartePickingV1): boolean {
  if (typeof localStorage === 'undefined') return false;
  try {
    const lista = [...lerDescartesPickingV1(), registro].slice(-MAX_REGISTROS);
    localStorage.setItem(CHAVE_DESCARTES_PICKING_V1, JSON.stringify(lista));
    return true;
  } catch {
    return false;
  }
}

/** Handler de flush do kind legado: descarta com evidência e devolve `true`. */
export async function descartarPendenciaPickingV1(payload: unknown): Promise<boolean> {
  const descartadoEm = new Date().toISOString();
  const registradoLocal = registrarLocal({ descartadoEm, payload });
  const confirmadoEm = campoTexto(payload, 'confirmedAt');
  const idadeMs = confirmadoEm ? Date.parse(descartadoEm) - Date.parse(confirmadoEm) : Number.NaN;
  // Sem ids nas propriedades (UUID tem hífen e o track() os recusa); o ledger local guarda o payload.
  track('picking.v1_pendencia_descartada', {
    registrado_local: registradoLocal,
    idade_horas: Number.isFinite(idadeMs) ? Math.round(idadeMs / 3_600_000) : null,
  });
  logger.warn('Offline flush: pendência do picking v1 descartada (v1 aposentado)', {
    kind: KIND_PICKING_V1,
    registradoLocal,
    eventId: campoTexto(payload, 'eventId'),
    pickingTaskId: campoTexto(payload, 'pickingTaskId'),
  });
  toast.warning('Uma separação do picking antigo não foi enviada', {
    description:
      'Ela ficou pendente sem internet, mas o picking antigo foi desativado. Refaça a separação no picking novo.',
    duration: 15_000,
  });
  return true;
}
