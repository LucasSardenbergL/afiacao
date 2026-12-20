import { describe, it, expect, vi, beforeEach } from 'vitest';

vi.mock('@/hooks/useOfflineFlush', () => ({
  registerOfflineHandler: vi.fn(() => () => {}),
}));
vi.mock('@/services/recebimento-contagem', () => ({ registrarContagemDaFila: vi.fn(), KIND_CONTAGEM_EVENTO: 'recebimento.contagem-evento' }));
vi.mock('@/lib/offline-legado-confirm-unit', () => ({
  KIND_CONFIRM_UNIT_LEGADO: 'recebimento.confirm-unit',
  descartarContagemLegada: vi.fn(async () => true),
}));
vi.mock('@/services/recebimento-divergencia', () => ({ reportDivergencia: vi.fn() }));
vi.mock('@/services/recebimento-cte', () => ({ addCte: vi.fn() }));
vi.mock('@/lib/offline-legado-picking-v1', () => ({
  KIND_PICKING_V1: 'picking.confirm-item',
  descartarPendenciaPickingV1: vi.fn(async () => true),
}));
vi.mock('@/services/pcp-apontamento', () => ({ despacharApontamento: vi.fn() }));
vi.mock('@/lib/tint/contagem-wp-rpc', () => ({ registrarContagem: vi.fn(), registrarRecarga: vi.fn() }));

import { registerOfflineHandler } from '@/hooks/useOfflineFlush';
import { registerAllOfflineHandlers } from '../offline-handlers';

const mockedRegister = vi.mocked(registerOfflineHandler);

beforeEach(() => mockedRegister.mockClear());

describe('registerAllOfflineHandlers', () => {
  it('registra os 8 kinds offline (PCP e contagem de WP no boot, não só com a tela aberta)', () => {
    registerAllOfflineHandlers();
    const kinds = mockedRegister.mock.calls.map((c) => c[0]);
    expect(kinds).toEqual(expect.arrayContaining([
      'recebimento.contagem-evento',
      'recebimento.confirm-unit',
      'recebimento.report-divergencia',
      'recebimento.add-cte',
      'picking.confirm-item',
      'pcp.apontar',
      'tint.contagem-registrar',
      'tint.recarga-registrar',
    ]));
    expect(mockedRegister).toHaveBeenCalledTimes(8);
  });

  it('a cleanup desregistra todos', () => {
    const unregs = [vi.fn(), vi.fn(), vi.fn(), vi.fn(), vi.fn(), vi.fn(), vi.fn(), vi.fn()];
    let i = 0;
    mockedRegister.mockImplementation(() => unregs[i++]);
    const cleanup = registerAllOfflineHandlers();
    cleanup();
    unregs.forEach((u) => expect(u).toHaveBeenCalledTimes(1));
  });
});

describe('handlers usam o cliente do DONO, não o singleton', () => {
  it('cada handler repassa o `cliente` recebido do flush ao service', async () => {
    const { registrarContagemDaFila: registrarContagemRecebimento } = await import('@/services/recebimento-contagem');
    const { descartarContagemLegada } = await import('@/lib/offline-legado-confirm-unit');
    const { reportDivergencia } = await import('@/services/recebimento-divergencia');
    const { addCte } = await import('@/services/recebimento-cte');
    const { descartarPendenciaPickingV1 } = await import('@/lib/offline-legado-picking-v1');
    const { despacharApontamento } = await import('@/services/pcp-apontamento');
    const { registrarContagem, registrarRecarga } = await import('@/lib/tint/contagem-wp-rpc');
    const services: Record<string, ReturnType<typeof vi.fn>> = {
      'recebimento.contagem-evento': vi.mocked(registrarContagemRecebimento),
      'recebimento.report-divergencia': vi.mocked(reportDivergencia),
      'recebimento.add-cte': vi.mocked(addCte),
      'pcp.apontar': vi.mocked(despacharApontamento),
      'tint.contagem-registrar': vi.mocked(registrarContagem),
      'tint.recarga-registrar': vi.mocked(registrarRecarga),
    };
    mockedRegister.mockImplementation(() => () => {});
    registerAllOfflineHandlers();
    const cliente = { tag: 'cliente-do-dono' };
    for (const [kind, handler] of mockedRegister.mock.calls as unknown as [string, (v: unknown, c: unknown) => Promise<boolean>][]) {
      await handler({ kind }, cliente);
      if (kind === 'picking.confirm-item') {
        // v1 aposentado: o handler legado só descarta (não recebe cliente, não chama RPC nenhuma).
        expect(vi.mocked(descartarPendenciaPickingV1)).toHaveBeenLastCalledWith({ kind });
        continue;
      }
      if (kind === 'recebimento.confirm-unit') {
        // Contagem absoluta aposentada (1.2): só descarta com evidência, nunca reenvia nem usa o cliente.
        expect(vi.mocked(descartarContagemLegada)).toHaveBeenLastCalledWith({ kind });
        continue;
      }
      expect(services[kind]).toHaveBeenLastCalledWith({ kind }, cliente);
    }
  });
});
