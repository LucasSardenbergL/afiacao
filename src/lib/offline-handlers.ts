import { registerOfflineHandler } from '@/hooks/useOfflineFlush';
import { confirmUnit, type ConfirmUnitVars } from '@/services/recebimento-confirm';
import { reportDivergencia, type ReportDivergenciaVars } from '@/services/recebimento-divergencia';
import { addCte, type AddCteVars } from '@/services/recebimento-cte';
import { descartarPendenciaPickingV1, KIND_PICKING_V1 } from '@/lib/offline-legado-picking-v1';
import { despacharApontamento, type AcaoApontamento } from '@/services/pcp-apontamento';
import { registrarContagem, registrarRecarga } from '@/lib/tint/contagem-wp-rpc';
import { KIND_CONTAGEM, KIND_RECARGA, type ContagemPayload, type RecargaPayload } from '@/lib/tint/contagem-wp';

/**
 * Registra TODOS os handlers de flush por kind, uma única vez, no boot do app.
 *
 * Por que central (e não por página): os handlers eram registrados dentro de
 * RecebimentoConferencia e desregistravam no unmount — se o conferente confirmava
 * offline e saía da página, o flush ao reconectar não achava handler e o item
 * ficava preso na fila. Registrando no boot, reconectar em QUALQUER tela drena a fila.
 *
 * Retorna uma cleanup que desregistra todos.
 */
export function registerAllOfflineHandlers(): () => void {
  // O 3º arg (invalidateKeys) é revalidado quando o item drena no flush pós-reconnect
  // — assim o que foi confirmado offline aparece na UI sem esperar refetch natural.
  // Keys por prefixo (casam ['nfe_conferencia', id] etc.).
  const unsubs = [
    registerOfflineHandler<ConfirmUnitVars>('recebimento.confirm-unit', async (v, cliente) => {
      await confirmUnit(v, cliente);
      return true;
    }, [['nfe_conferencia'], ['nfe_lotes']]),
    registerOfflineHandler<ReportDivergenciaVars>('recebimento.report-divergencia', async (v, cliente) => {
      await reportDivergencia(v, cliente);
      return true;
    }, [['nfe_conferencia']]),
    registerOfflineHandler<AddCteVars>('recebimento.add-cte', async (v, cliente) => {
      await addCte(v, cliente);
      return true;
    }, [['nfe_conferencia']]),
    // Picking v1 aposentado (Fase 0 · PR 0.4c): pendência antiga que sobrou num aparelho é
    // DESCARTADA COM EVIDÊNCIA (registro local + track + aviso), nunca reenviada à RPC revogada
    // nem retida para sempre. Ver offline-legado-picking-v1.ts.
    registerOfflineHandler<unknown>(KIND_PICKING_V1, (v) => descartarPendenciaPickingV1(v)),
    // PCP no boot também (antes só com a tela de apontamento aberta: sair dela deixava o item
    // sem handler, e voltar a entrar não drenava).
    registerOfflineHandler<AcaoApontamento>('pcp.apontar', async (v, cliente) => {
      await despacharApontamento(v, cliente);
      return true;
    }, [['pcp-apontamento-ops']]),
    // Contagem e recarga dos WP no balcão (giro de corante, Fase 2): o payload congelado no toque é
    // reenviado TAL QUAL, com o mesmo client_uuid — a RPC é idempotente por ele (reenvio conta uma vez).
    registerOfflineHandler<ContagemPayload>(KIND_CONTAGEM, async (v, cliente) => {
      await registrarContagem(v, cliente);
      return true;
    }, [['tint-contagem-wp']]),
    registerOfflineHandler<RecargaPayload>(KIND_RECARGA, async (v, cliente) => {
      await registrarRecarga(v, cliente);
      return true;
    }, [['tint-contagem-wp']]),
  ];
  return () => unsubs.forEach((u) => u());
}
