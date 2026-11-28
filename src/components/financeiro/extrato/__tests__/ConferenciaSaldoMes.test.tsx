import { describe, expect, it, vi } from 'vitest';
import { render, screen } from '@testing-library/react';
import { MemoryRouter } from 'react-router-dom';
import type { ConferenciaSaldo, ContaConferencia } from '@/lib/financeiro/conferencia-saldo';

let estado: { data?: ConferenciaSaldo; isLoading: boolean; isError: boolean; error: unknown } = {
  isLoading: false, isError: false, error: null,
};
vi.mock('@/hooks/useFinanceiroConferenciaSaldo', () => ({ useConferenciaSaldo: () => estado }));
import { ConferenciaSaldoMes } from '../ConferenciaSaldoMes';

const base: ContaConferencia = {
  omieNcodcc: 1, descricao: 'Itaú', ativo: true, saldoInicio: 1000, saldoFim: 1175, lidoEm: '2026-11-28T12:00:00Z',
  variacaoOmie: 175, variacaoEspelho: 175, linhasEspelho: 3, n1Diferenca: 0, n1: 'confere',
  saldoBancoFim: null, saldoOmieFimBanco: null, n2Diferenca: null, n2: 'sem_extrato',
};
const montar = () => render(<MemoryRouter><ConferenciaSaldoMes /></MemoryRouter>);

describe('ConferenciaSaldoMes', () => {
  it('mostra os dois selos; N2 sem extrato e saldo do banco "—", nunca R$ 0', () => {
    estado = { isLoading: false, isError: false, error: null, data: { tolerancia: 0.01, contas: [base] } };
    montar();
    expect(screen.getByText('Omie confere')).toBeTruthy();
    expect(screen.getByText('Sem extrato')).toBeTruthy();
    // o único R$ 0,00 é a diferença MEDIDA (fato); o saldo do banco ausente é "—"
    expect(screen.getAllByText(/R\$\s0,00/).length).toBe(1);
    expect(screen.getAllByText('—').length).toBeGreaterThan(0);
    expect(screen.getByText(/Tolerância R\$\s0,01/)).toBeTruthy();
  });

  it('sem leitura do Omie: saldo fim "—" e selo neutro', () => {
    estado = {
      isLoading: false, isError: false, error: null,
      data: { tolerancia: 0.01, contas: [{ ...base, saldoFim: null, variacaoOmie: null, n1Diferenca: null, n1: 'sem_leitura' }] },
    };
    montar();
    expect(screen.getAllByText('Sem leitura do Omie').length).toBe(1);
    expect(screen.getByText(/1 sem leitura/)).toBeTruthy();
  });

  it('falha de leitura aparece como erro, não como lista vazia', () => {
    estado = { isLoading: false, isError: true, error: new Error('boom'), data: undefined };
    montar();
    expect(screen.getByText(/Não foi possível carregar a conferência: boom/)).toBeTruthy();
  });
});
