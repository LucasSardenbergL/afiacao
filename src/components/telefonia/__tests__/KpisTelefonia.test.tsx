/** Fase 6, G5: KPIs da Central. Ausente ≠ zero — sem dado nunca vira "0". */
import { describe, it, expect, vi } from 'vitest';
import { render, screen, fireEvent } from '@testing-library/react';
import { KpisTelefoniaView } from '../KpisTelefonia';
import { lerTodasAsPaginas, MAX_PAGINAS } from '@/hooks/useCallLogKpis';
import type { KpisTelefonia } from '@/lib/call-log/kpis';

const VAZIO: KpisTelefonia = { total: 0, atendidas: null, perdidas: null, naoAtendidas: null, duracaoMediaSeg: null, taxaResultado: null };
const CHEIO: KpisTelefonia = { total: 10, atendidas: 6, perdidas: 2, naoAtendidas: 2, duracaoMediaSeg: 125, taxaResultado: 0.5 };

describe('KpisTelefoniaView', () => {
  it('sem ligação na janela: "sem dado" em cada número, nenhum zero', () => {
    render(<KpisTelefoniaView escopo="minhas" estado={{ tipo: 'ok', kpis: VAZIO, incompleto: false }} />);
    expect(screen.getAllByText('sem dado')).toHaveLength(4);
    expect(screen.queryByText('0')).toBeNull();
  });

  it('controle: com dado mostra os números formatados', () => {
    render(<KpisTelefoniaView escopo="minhas" estado={{ tipo: 'ok', kpis: CHEIO, incompleto: false }} />);
    expect(screen.getByText('6')).toBeTruthy();
    expect(screen.getByText('2 perdidas · 2 não atendidas')).toBeTruthy();
    expect(screen.getByText('2min05s')).toBeTruthy();
    expect(screen.getByText('50%')).toBeTruthy();
    expect(screen.queryByText('sem dado')).toBeNull();
  });

  it('zero real (houve ligação, nenhuma atendida) aparece como 0', () => {
    render(<KpisTelefoniaView escopo="minhas" estado={{ tipo: 'ok', kpis: { ...VAZIO, total: 1, atendidas: 0, perdidas: 1, naoAtendidas: 0 }, incompleto: false }} />);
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

  it('incompleto: avisa que passou do teto', () => {
    render(<KpisTelefoniaView escopo="time" estado={{ tipo: 'ok', kpis: CHEIO, incompleto: true }} />);
    expect(screen.getByText(/Números parciais/)).toBeTruthy();
  });

  it('escopo time: rótulo do time', () => {
    render(<KpisTelefoniaView escopo="time" estado={{ tipo: 'ok', kpis: CHEIO, incompleto: false }} />);
    expect(screen.getByText(/Time · últimos 7 dias/)).toBeTruthy();
  });
});

describe('lerTodasAsPaginas', () => {
  const linha = { direction: 'outbound' as const, status: 'ended' as const, duration_seconds: 1, started_at: '2026-12-14T00:00:00Z' };

  it('para na página curta', async () => {
    const buscar = vi.fn()
      .mockResolvedValueOnce({ data: Array(500).fill(linha), error: null })
      .mockResolvedValueOnce({ data: [linha], error: null });
    const r = await lerTodasAsPaginas(buscar);
    expect(r).toEqual({ linhas: expect.any(Array), incompleto: false });
    expect(r.linhas).toHaveLength(501);
    expect(buscar).toHaveBeenNthCalledWith(2, 500, 999);
  });

  it('teto de páginas: incompleto', async () => {
    const buscar = vi.fn().mockResolvedValue({ data: Array(500).fill(linha), error: null });
    const r = await lerTodasAsPaginas(buscar);
    expect(r.incompleto).toBe(true);
    expect(buscar).toHaveBeenCalledTimes(MAX_PAGINAS);
  });

  it('erro numa página lança (vira estado de erro, não número parcial)', async () => {
    const buscar = vi.fn()
      .mockResolvedValueOnce({ data: Array(500).fill(linha), error: null })
      .mockResolvedValueOnce({ data: null, error: { code: '500' } });
    await expect(lerTodasAsPaginas(buscar)).rejects.toEqual({ code: '500' });
  });
});
