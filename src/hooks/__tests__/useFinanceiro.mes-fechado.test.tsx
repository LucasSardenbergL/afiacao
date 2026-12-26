import { beforeEach, describe, expect, it, vi } from 'vitest';
import { act, renderHook } from '@testing-library/react';

/** Recalcular o DRE não pode parecer que recalculou quando o mês está fechado. */
const m = vi.hoisted(() => ({
  triggerFinanceiroSync: vi.fn(), getDRE: vi.fn(), getResumoFinanceiro: vi.fn(), getContasPagar: vi.fn(), getContasReceber: vi.fn(),
  getAgingReceber: vi.fn(), getAgingPagar: vi.fn(), getFluxoCaixa: vi.fn(), getTopInadimplentes: vi.fn(), getLastSyncTime: vi.fn(),
}));
const toast = vi.hoisted(() => ({ warning: vi.fn(), error: vi.fn(), success: vi.fn() }));
vi.mock('@/services/financeiroService', () => m);
vi.mock('sonner', () => ({ toast }));

import { useFinanceiro } from '../useFinanceiro';

const PULOU = { meses_pulados: [{ company: 'oben', ano: 2026, mes: 3, regime: 'caixa', travado_por: '2026-03' }] };

describe('useFinanceiro — recálculo pulado', () => {
  beforeEach(() => { vi.clearAllMocks(); m.getDRE.mockResolvedValue([]); });

  it('mês e ano: avisa o que ficou de fora', async () => {
    m.triggerFinanceiroSync.mockResolvedValue(PULOU);
    const { result } = renderHook(() => useFinanceiro('oben'));
    await act(async () => { await result.current.calcularDRE(2026, 3); });
    await act(async () => { await result.current.calcularDREAnual(2026); });
    expect(toast.warning).toHaveBeenCalledTimes(2);
    expect(toast.warning.mock.calls[0][1].description).toContain('Oben 03/2026');
  });

  it('recalculou tudo: nenhum aviso', async () => {
    m.triggerFinanceiroSync.mockResolvedValue({ meses_pulados: [] });
    const { result } = renderHook(() => useFinanceiro('oben'));
    await act(async () => { await result.current.calcularDRE(2026, 3); });
    expect(toast.warning).not.toHaveBeenCalled();
  });
});
