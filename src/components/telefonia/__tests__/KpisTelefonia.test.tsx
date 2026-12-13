/** Fase 6, G5: KPIs da Central. Ausente ≠ zero — sem dado nunca vira "0". */
import { describe, it, expect, vi } from 'vitest';
import { render, screen, fireEvent } from '@testing-library/react';
import { KpisTelefonia, KpisTelefoniaView } from '../KpisTelefonia';

const { hookMock } = vi.hoisted(() => ({ hookMock: vi.fn() }));
vi.mock('@/hooks/useCallLogKpis', async (importOriginal) => ({
  ...(await importOriginal<typeof import('@/hooks/useCallLogKpis')>()),
  useCallLogKpis: hookMock,
}));
import type { KpisTelefonia } from '@/lib/call-log/kpis';

const VAZIO: KpisTelefonia = { total: 0, atendidas: null, perdidas: null, naoAtendidas: null, duracaoMediaSeg: null, taxaResultado: null };
const CHEIO: KpisTelefonia = { total: 10, atendidas: 6, perdidas: 2, naoAtendidas: 2, duracaoMediaSeg: 125, taxaResultado: 0.5 };

describe('KpisTelefoniaView', () => {
  it('sem ligação na janela: "sem dado" em cada número, nenhum zero', () => {
    render(<KpisTelefoniaView escopo="minhas" estado={{ tipo: 'ok', kpis: VAZIO }} />);
    expect(screen.getAllByText('sem dado')).toHaveLength(4);
    expect(screen.queryByText('0')).toBeNull();
  });

  it('controle: com dado mostra os números formatados', () => {
    render(<KpisTelefoniaView escopo="minhas" estado={{ tipo: 'ok', kpis: CHEIO }} />);
    expect(screen.getByText('6')).toBeTruthy();
    expect(screen.getByText('2 perdidas · 2 não atendidas')).toBeTruthy();
    expect(screen.getByText('2min05s')).toBeTruthy();
    expect(screen.getByText('50%')).toBeTruthy();
    expect(screen.queryByText('sem dado')).toBeNull();
  });

  it('zero real (houve ligação, nenhuma atendida) aparece como 0', () => {
    render(<KpisTelefoniaView escopo="minhas" estado={{ tipo: 'ok', kpis: { ...VAZIO, total: 1, atendidas: 0, perdidas: 1, naoAtendidas: 0 } }} />);
    expect(screen.getByText('0')).toBeTruthy();
  });

  it('erro de leitura: mensagem e tentar de novo, nunca zeros', () => {
    const tentar = vi.fn();
    render(<KpisTelefoniaView escopo="minhas" estado={{ tipo: 'erro' }} onTentarDeNovo={tentar} />);
    expect(screen.getByText('Não foi possível carregar os números')).toBeTruthy();
    expect(screen.queryByText('0')).toBeNull();
    fireEvent.click(screen.getByRole('button', { name: /Tentar de novo/ }));
    expect(tentar).toHaveBeenCalledTimes(1);
  });

  it('escopo time: rótulo do time', () => {
    render(<KpisTelefoniaView escopo="time" estado={{ tipo: 'ok', kpis: CHEIO }} />);
    expect(screen.getByText(/Time · últimos 7 dias/)).toBeTruthy();
  });
});

describe('KpisTelefonia (container)', () => {
  it('query com erro → mensagem de erro, não esqueleto nem zeros', () => {
    hookMock.mockReturnValue({ isError: true, data: undefined, refetch: vi.fn() });
    render(<KpisTelefonia escopo="minhas" userId="u1" />);
    expect(screen.getByText('Não foi possível carregar os números')).toBeTruthy();
  });

  it('controle: com dado mostra os números', () => {
    hookMock.mockReturnValue({ isError: false, data: CHEIO, refetch: vi.fn() });
    render(<KpisTelefonia escopo="minhas" userId="u1" />);
    expect(screen.getByText('50%')).toBeTruthy();
  });
});
