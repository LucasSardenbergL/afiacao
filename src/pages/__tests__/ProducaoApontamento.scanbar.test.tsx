import { describe, it, expect, vi } from 'vitest';
import { render, screen, fireEvent } from '@testing-library/react';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { MemoryRouter } from 'react-router-dom';

/**
 * Smoke do PR 0.4a (picking v1 aposentado): o `ScanBar` saiu de `components/picking/` para o
 * módulo compartilhado `components/scan/`. A Produção é o consumidor vivo — a página tem de
 * continuar renderizando a barra REAL (não mockada) e recebendo o bipe.
 */

const OP = {
  id: 'op-1', omie_ordem_numero: '4521', product_codigo: 'ABC', product_descricao: 'Lixa', status: 'pending',
};

function builder() {
  const q: Record<string, unknown> = {};
  for (const m of ['select', 'in', 'order', 'limit', 'eq']) q[m] = () => q;
  q.then = (ok: (r: unknown) => unknown) => Promise.resolve({ data: [OP], error: null }).then(ok);
  return q;
}

vi.mock('@/integrations/supabase/client', () => ({ supabase: { from: () => builder() } }));
vi.mock('@/hooks/useOfflineMutation', () => ({
  useOfflineMutation: () => ({ mutateAsync: vi.fn(), isPending: false }),
}));
vi.mock('sonner', () => ({ toast: { success: vi.fn(), error: vi.fn(), info: vi.fn() } }));

import ProducaoApontamento from '../ProducaoApontamento';

describe('ProducaoApontamento — ScanBar compartilhado', () => {
  it('renderiza a barra de bipe e o bipe chega à página', async () => {
    const qc = new QueryClient({ defaultOptions: { queries: { retry: false } } });
    render(
      <QueryClientProvider client={qc}>
        <MemoryRouter>
          <ProducaoApontamento />
        </MemoryRouter>
      </QueryClientProvider>,
    );

    const barra = await screen.findByPlaceholderText('Bipe ou digite o número da OP / código');
    // Pré-condição: a OP aparece antes do bipe (senão o "some" abaixo seria trivial).
    expect((await screen.findAllByText(/4521/)).length).toBeGreaterThan(0);
    fireEvent.change(barra, { target: { value: 'ZZZ-NAO-EXISTE' } });
    fireEvent.keyDown(barra, { key: 'Enter' });

    // O bipe virou o filtro da lista: a OP que não casa some (prova que o onScan está ligado).
    expect(screen.queryByText(/4521/)).toBeNull();
  });
});
