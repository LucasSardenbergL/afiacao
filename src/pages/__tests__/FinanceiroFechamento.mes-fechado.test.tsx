import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { fireEvent, render, screen, waitFor } from '@testing-library/react';
import { MemoryRouter } from 'react-router-dom';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';

/**
 * Depois de fechado, o resultado só muda se reabrir. Na tela: mês reaberto tem como voltar a ser revisado e fechado (antes
 * ficava sem botão nenhum); iniciar um mês que o banco não recalculou não passa calado; aprovar sem DRE diz o motivo.
 */
const m = vi.hoisted(() => ({
  fechamentos: [] as unknown[], sync: vi.fn(), criar: vi.fn(), atualizar: vi.fn(),
  toast: { error: vi.fn(), success: vi.fn(), warning: vi.fn() },
}));
vi.mock('sonner', () => ({ toast: m.toast }));
vi.mock('@/hooks/useIcMatches', () => ({ useIcMatches: () => ({ data: [], isSuccess: true, status: 'success' }) }));
vi.mock('@/integrations/supabase/client', () => ({
  supabase: { from: () => ({ select: () => ({ eq: () => ({ limit: async () => ({ data: [], error: null }) }) }) }) },
}));
vi.mock('@/services/financeiroService', () => ({ triggerFinanceiroSync: m.sync }));
vi.mock('@/services/financeiroV2Service', () => ({
  getFechamentos: async () => m.fechamentos, criarFechamento: m.criar, atualizarFechamento: m.atualizar, getFechamentoLog: async () => [],
}));

import FinanceiroFechamento from '../FinanceiroFechamento';

const fech = (over: object) => ({ id: 'f1', company: 'oben', ano: 2026, mes: 1, status: 'aberto', versao: 1, ...over });
function montar() {
  render(<QueryClientProvider client={new QueryClient()}><MemoryRouter><FinanceiroFechamento /></MemoryRouter></QueryClientProvider>);
}

describe('FinanceiroFechamento — só muda se reabrir', () => {
  beforeEach(() => {
    vi.useFakeTimers({ now: new Date('2026-02-15T12:00:00Z'), toFake: ['Date'] });
    vi.clearAllMocks();
  });
  afterEach(() => { vi.useRealTimers(); });

  it('mês reaberto pode ser revisado de novo', async () => {
    m.fechamentos = [fech({ status: 'reaberto' })];
    montar();
    fireEvent.click(await screen.findByRole('button', { name: /Revisar/ }));
    await waitFor(() => expect(m.atualizar).toHaveBeenCalledWith('f1', 'revisar', undefined));
  });

  it('iniciar mês que não foi recalculado avisa qual fechamento trava', async () => {
    m.fechamentos = [];
    m.sync.mockResolvedValue({ meses_pulados: [{ company: 'oben', ano: 2026, mes: 1, regime: 'caixa', travado_por: '2026-02' }] });
    montar();
    fireEvent.click((await screen.findAllByRole('button', { name: /Iniciar/ }))[0]);
    await waitFor(() => expect(m.toast.warning).toHaveBeenCalledTimes(1));
    expect(m.toast.warning.mock.calls[0][1].description).toContain('Oben 01/2026 (pelo fechamento de 02/2026)');
  });

  it('aprovar sem DRE mostra o motivo que o banco deu', async () => {
    m.fechamentos = [fech({ status: 'fechado' })];
    m.atualizar.mockRejectedValue({ code: 'P0001', message: 'FECHAMENTO_SEM_DRE: o DRE de 01/2026 da empresa oben ainda não foi calculado.' });
    montar();
    fireEvent.click(await screen.findByRole('button', { name: /Aprovar/ }));
    await waitFor(() => expect(m.toast.error).toHaveBeenCalledWith('Erro', { description: 'O DRE de 01/2026 da empresa oben ainda não foi calculado.' }));
  });
});
