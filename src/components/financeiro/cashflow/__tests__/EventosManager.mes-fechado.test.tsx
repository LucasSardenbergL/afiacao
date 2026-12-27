import { beforeEach, describe, expect, it, vi } from 'vitest';
import { fireEvent, render, screen, waitFor } from '@testing-library/react';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';

/**
 * Recorrente que atravessa meses fechados e abertos: o banco recusa mudar o valor e a tela diz, em português, o que fazer
 * (encerrar no último mês fechado, criar outro no primeiro aberto). Preencher só o fim passa. O erro chega do supabase-js
 * como OBJETO, não como Error — é a forma que virava "[object Object]" em tela.
 */
const m = vi.hoisted(() => ({
  update: vi.fn(), insert: vi.fn(), remover: vi.fn(),
  toast: { error: vi.fn(), success: vi.fn(), warning: vi.fn() },
}));
const RECUSA = {
  code: 'P0001',
  message: 'PERIOD_LOCKED: Período 11/2026 da empresa oben está fechado em 2026-11-30. O evento recorrente mudaria um mês fechado: encerre o atual até essa data e crie outro a partir do dia seguinte.',
};
const ALUGUEL = {
  id: 'r1', company: 'oben', descricao: 'Aluguel', valor: 1000, tipo: 'saida', categoria_dre: null, is_folha: false,
  dia_do_mes: 5, inicio: '2026-01-01', fim: null, ativo: true, observacao: null,
};

vi.mock('sonner', () => ({ toast: m.toast }));
vi.mock('@/contexts/CompanyContext', () => ({ useCompany: () => ({ activeCompany: 'oben' }) }));
vi.mock('../EventosOnboarding', () => ({ EventosOnboarding: () => null }));
vi.mock('@/integrations/supabase/client', () => ({
  supabase: {
    auth: { getUser: async () => ({ data: { user: { id: 'u1' } } }) },
    from: (t: string) => ({
      select: () => ({ eq: () => ({ order: async () => ({ data: t === 'fin_eventos_recorrentes' ? [ALUGUEL] : [], error: null }) }) }),
      update: (patch: unknown) => ({ eq: async () => m.update(patch) }),
      insert: (linha: unknown) => ({ select: () => ({ single: async () => m.insert(linha) }) }),
      delete: () => ({ eq: async () => m.remover() }),
    }),
  },
}));

import { EventosManager } from '../EventosManager';

async function montar() {
  const qc = new QueryClient({ defaultOptions: { queries: { retry: false } } });
  render(<QueryClientProvider client={qc}><EventosManager /></QueryClientProvider>);
  return (await screen.findByText('Aluguel')).closest('tr')!;
}

describe('EventosManager — recorrente e mês fechado', () => {
  beforeEach(() => { vi.clearAllMocks(); });

  it('mudar o valor: explica encerrar no último dia fechado e recomeçar no dia seguinte', async () => {
    m.update.mockReturnValue({ error: RECUSA });
    const linha = await montar();
    fireEvent.click(linha.querySelectorAll('button')[0]);
    fireEvent.change(await screen.findByLabelText('Valor (R$)'), { target: { value: '1200' } });
    fireEvent.click(screen.getByRole('button', { name: 'Salvar' }));
    await waitFor(() => expect(m.toast.error).toHaveBeenCalledTimes(1));
    const [titulo, { description }] = m.toast.error.mock.calls[0];
    expect(titulo).toBe('Mês fechado');
    expect(description).toContain('preencha só o fim deste evento com 30/11/2026 e crie outro com início em 01/12/2026');
    expect(m.toast.success).not.toHaveBeenCalled();
    expect(screen.getByRole('button', { name: 'Salvar' })).toBeInTheDocument(); // o formulário não some com o que foi digitado
  });

  it('preencher só o fim: grava o resto como estava', async () => {
    m.update.mockReturnValue({ error: null });
    const linha = await montar();
    fireEvent.click(linha.querySelectorAll('button')[0]);
    fireEvent.change(await screen.findByLabelText('Fim (opcional)'), { target: { value: '2026-11-30' } });
    fireEvent.click(screen.getByRole('button', { name: 'Salvar' }));
    await waitFor(() => expect(m.toast.success).toHaveBeenCalledWith('Evento atualizado'));
    const { id: _id, ...resto } = ALUGUEL;
    expect(m.update.mock.calls[0][0]).toMatchObject({ ...resto, fim: '2026-11-30' });
  });

  it('remover: orienta a encerrar em vez de apagar', async () => {
    m.remover.mockReturnValue({ error: RECUSA });
    const linha = await montar();
    fireEvent.click(linha.querySelectorAll('button')[2]);
    await waitFor(() => expect(m.toast.error).toHaveBeenCalledTimes(1));
    expect(m.toast.error.mock.calls[0][1].description).toContain('Em vez de remover, edite o evento e preencha o fim com 30/11/2026');
  });

  it('outro erro continua aparecendo como falha', async () => {
    m.remover.mockReturnValue({ error: { code: '42501', message: 'permission denied' } });
    const linha = await montar();
    fireEvent.click(linha.querySelectorAll('button')[2]);
    await waitFor(() => expect(m.toast.error).toHaveBeenCalledWith('Falha: permission denied'));
  });
});
