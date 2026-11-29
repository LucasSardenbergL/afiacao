import { describe, it, expect, vi, beforeEach } from 'vitest';
import { render, screen } from '@testing-library/react';
import { Table, TableBody } from '@/components/ui/table';
import type { RateioFolhaMes } from '@/lib/financeiro/rateio-folha';

const auth = { isMaster: true };
vi.mock('@/contexts/AuthContext', () => ({ useAuth: () => auth }));
const q: { data?: RateioFolhaMes[]; isLoading: boolean; error: Error | null } = { isLoading: false, error: null };
const chamadas: Array<{ anos: number[]; enabled: boolean }> = [];
vi.mock('@/hooks/useRateioFolha', () => ({
  useRateioFolha: (anos: number[], enabled: boolean) => { chamadas.push({ anos, enabled }); return q; },
}));

import { LinhaFolhaRateada } from '../LinhaFolhaRateada';

const empresa = (company: string, ajuste: number | null) => ({
  company, receitaBruta: 1000, receitaIntercompany: 0, base: 1000, receitaExtratoSemContraparte: 0,
  folhaPropria: 0, pct: ajuste === null ? null : 0.5, folhaRateada: ajuste, ajuste,
});
const mes = (m: number, over: Partial<RateioFolhaMes> = {}): RateioFolhaMes => ({
  ano: 2026, mes: m, motivo: null, confianca: 'alta', motivosConfianca: [], folhaGrupo: 2000, baseGrupo: 2000,
  origem: 'colacor_sc', empresas: [empresa('oben', 1000), empresa('colacor_sc', -1000)], ...over,
});

function renderLinha(meses = [9, 10]) {
  return render(<Table><TableBody><LinhaFolhaRateada company="oben" ano={2026} meses={meses} /></TableBody></Table>);
}

describe('LinhaFolhaRateada (item 8 — DRE gerencial)', () => {
  beforeEach(() => { auth.isMaster = true; q.data = undefined; q.isLoading = false; q.error = null; chamadas.length = 0; });

  it('mostra o ajuste com sinal e "—" (com o motivo) no mês degradado — nunca R$ 0', () => {
    q.data = [mes(9, { motivo: 'sem_snapshot', confianca: null, folhaGrupo: null, empresas: [empresa('oben', null)] }), mes(10)];
    renderLinha();
    expect(screen.getByText('Folha rateada (gerencial)')).toBeTruthy();
    const traco = screen.getByText('—');
    expect(traco.getAttribute('title')).toMatch(/Falta a DRE de compet/);
    expect(screen.getByText(/^\+/)).toBeTruthy();
    expect(screen.queryByText(/R\$\s?0[,.]00/)).toBeNull();
  });

  it('confiança baixa marca a célula com * e o aviso no title', () => {
    q.data = [mes(10, { confianca: 'baixa', motivosConfianca: ['colacor_sc: extrato sem contraparte'] })];
    renderLinha([10]);
    const cel = screen.getByText(/\*$/);
    expect(cel.getAttribute('title')).toMatch(/^Confiança baixa/);
  });

  it('erro de leitura vira célula de erro, não número', () => {
    q.error = new Error('42501 só master');
    renderLinha([10]);
    expect(screen.getByRole('alert').getAttribute('title')).toBe('42501 só master');
  });

  it('não-master: não renderiza e não consulta', () => {
    auth.isMaster = false;
    const { container } = renderLinha([10]);
    expect(container.querySelector('tr')).toBeNull();
    expect(chamadas.every((c) => c.enabled === false)).toBe(true);
  });
});
