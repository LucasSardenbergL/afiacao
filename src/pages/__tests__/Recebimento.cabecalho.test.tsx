import { describe, it, expect, vi } from 'vitest';
import { render, screen, waitFor } from '@testing-library/react';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { MemoryRouter } from 'react-router-dom';

/**
 * PR 0.1/0.2 do plano 2026-12-13 (D8, D15): no shell `/admin/estoque/recebimento` a lista não
 * repete o `<h1>` da página, e Importar/Sincronizar aparecem só onde o shell pede (aba NF-es).
 * A rota avulsa `/recebimento` mantém título e ações.
 */

const ARMAZENS = [
  { id: 'id-cc', code: 'CC', name: 'Colacor' },
  { id: 'id-ob', code: 'OB', name: 'Oben' },
];

function builder(tabela: string) {
  const q: Record<string, unknown> = {};
  for (const m of ['select', 'eq', 'in', 'neq', 'order', 'range', 'or']) q[m] = () => q;
  q.then = (ok: (r: unknown) => unknown, ko?: (e: unknown) => unknown) =>
    Promise.resolve({ data: tabela === 'warehouses' ? ARMAZENS : [], error: null }).then(ok, ko);
  return q;
}

vi.mock('@/integrations/supabase/client', () => {
  const canal = { on: () => canal, subscribe: () => canal };
  return {
    supabase: {
      from: (t: string) => builder(t),
      channel: () => canal,
      removeChannel: () => undefined,
      functions: { invoke: vi.fn() },
      auth: { getSession: async () => ({ data: { session: null } }) },
    },
  };
});

import Recebimento from '../Recebimento';

function renderLista(props: Parameters<typeof Recebimento>[0]) {
  const qc = new QueryClient({ defaultOptions: { queries: { retry: false, gcTime: 0 } } });
  return render(
    <QueryClientProvider client={qc}>
      <MemoryRouter>
        <Recebimento {...props} />
      </MemoryRouter>
    </QueryClientProvider>,
  );
}

describe('Recebimento — cabeçalho e ações', () => {
  it('no shell (controlado, aba NF-es): sem <h1> duplicado, com as ações globais', async () => {
    renderLista({ warehouseId: 'id-ob' });
    await screen.findByText('Nenhuma NF-e neste armazém');
    expect(screen.queryByRole('heading', { level: 1 })).toBeNull();
    expect(screen.getByRole('button', { name: /Sincronizar Omie/ })).toBeTruthy();
  });

  it('no shell, abas Em Conferência/Histórico (mostrarAcoes=false): nem título nem ações', async () => {
    renderLista({ warehouseId: 'id-ob', mostrarAcoes: false });
    await screen.findByText('Nenhuma NF-e neste armazém');
    expect(screen.queryByRole('heading', { level: 1 })).toBeNull();
    expect(screen.queryByRole('button', { name: /Sincronizar Omie/ })).toBeNull();
    expect(screen.queryByRole('button', { name: /Importar NF-e/ })).toBeNull();
  });

  it('no shell o vazio não oferece atalho para outra rota (a aba Manual está ao lado)', async () => {
    renderLista({ warehouseId: 'id-ob' });
    await screen.findByText('Nenhuma NF-e neste armazém');
    expect(screen.queryByRole('button', { name: /Processar NF-e manualmente/ })).toBeNull();
    // o texto não promete o webhook (sem tráfego) — o caminho real é o cron horário
    expect(screen.queryByText(/webhook/i)).toBeNull();
  });

  it('rota avulsa (não controlada): mantém título, chips e o atalho para a aba Manual', async () => {
    renderLista({});
    expect(screen.getByRole('heading', { level: 1, name: 'Recebimento de NF-e' })).toBeTruthy();
    await waitFor(() => expect(screen.getByRole('button', { name: /Oben \(OB\)/ })).toBeTruthy());
    await screen.findByRole('button', { name: /Processar NF-e manualmente/ });
  });
});
