import { describe, expect, it, vi } from 'vitest';
import { render, screen } from '@testing-library/react';

// A1 v2.11+: o parcelamento de impostos saiu da NCG — o card mostra o bloco de dívida à parte. Sem o campo
// (A1 anterior) ou sem título, o bloco não aparece (o parcelamento ainda está no CP fornecedor).
const projMock = vi.fn();
globalThis.ResizeObserver ??= class { observe() {} unobserve() {} disconnect() {} } as unknown as typeof ResizeObserver;
vi.mock('@/contexts/CompanyContext', () => ({ useCompany: () => ({ activeCompany: 'oben' }) }));
vi.mock('@/hooks/useCashflowProjection', () => ({ useCashflowProjection: () => projMock() }));

import { NcgDecomposicao } from '@/components/financeiro/cashflow/NcgDecomposicao';

type Parc = { saldo: number; titulos: number; vencidos: number; ate_12m: number };
const comParcelamento = (parcelamento: Parc | undefined) => ({
  data: {
    semanas: [],
    ncg: {
      aco: { cr_aberto: 1000, estoque: 0, adiantamentos: 0, total: 1000 },
      pco: { cp_fornecedor: 500, folha_30d: 0, tributos_a_pagar: 0, total: 500 },
      valor: 500, parcial: false, projecao_12m: [], fontes: { folha: true, tributos: true },
      ...(parcelamento ? { parcelamento_tributario: parcelamento } : {}),
    },
    indicadores: {
      dias_cobertura: null, liquidez_operacional_liquida: 0, saldo_tesouraria: 0, inadimplencia_pct: 0,
      concentracao_top5_clientes: [], prazo_medio_recebimento: null, prazo_medio_pagamento: null,
      prazo_medio_estoque: 0, cash_conversion_cycle: null,
    },
    alertas: [], premissas_aplicadas: {}, confianca_dados: { motivos: [] },
  },
  isLoading: false, error: null,
});

const TITULO = 'Parcelamento de impostos — dívida, fora da NCG';

describe('NcgDecomposicao — parcelamento fora da NCG (A1 v2.11)', () => {
  it('com títulos: mostra o bloco, a contagem e os vencidos', () => {
    projMock.mockReturnValue(comParcelamento({ saldo: 300, titulos: 4, vencidos: 2, ate_12m: 120 }));
    render(<NcgDecomposicao />);
    expect(screen.getByText(TITULO)).toBeInTheDocument();
    expect(screen.getByText(/4 título\(s\) em aberto/)).toBeInTheDocument();
    expect(screen.getByText('⚠ 2 título(s) de parcelamento vencido(s)')).toBeInTheDocument();
  });

  it('sem vencidos: não acusa vencido', () => {
    projMock.mockReturnValue(comParcelamento({ saldo: 300, titulos: 4, vencidos: 0, ate_12m: 120 }));
    render(<NcgDecomposicao />);
    expect(screen.getByText(TITULO)).toBeInTheDocument();
    expect(screen.queryByText(/de parcelamento vencido/)).toBeNull();
  });

  it('A1 anterior (sem o campo) ou zero títulos: sem o bloco', () => {
    projMock.mockReturnValue(comParcelamento(undefined));
    const { unmount } = render(<NcgDecomposicao />);
    expect(screen.queryByText(TITULO)).toBeNull();
    unmount();
    projMock.mockReturnValue(comParcelamento({ saldo: 0, titulos: 0, vencidos: 0, ate_12m: 0 }));
    render(<NcgDecomposicao />);
    expect(screen.queryByText(TITULO)).toBeNull();
  });
});
