import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import type { ComponentType } from 'react';
import { fireEvent, render, screen, waitFor } from '@testing-library/react';
import { MemoryRouter } from 'react-router-dom';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';

/**
 * #4905: a lista de anos era escrita à mão e parava em 2026. As telas abrem no ano corrente, então
 * em janeiro de 2027 o seletor ficava vazio (o Radix só escreve no gatilho o ano que tem opção).
 */

vi.mock('@/integrations/supabase/client', () => {
  const cadeia: unknown = new Proxy(() => undefined, {
    get: (_a, m) => (m === 'then'
      ? (ok: (v: unknown) => void) => ok({ data: [], error: null, count: 0 })
      : () => cadeia),
    apply: () => cadeia,
  });
  return { supabase: { from: () => cadeia, rpc: () => cadeia, functions: { invoke: async () => ({ data: null, error: null }) } } };
});
vi.mock('@/contexts/AuthContext', () => ({
  useAuth: () => ({ isMaster: true, isAdmin: true, isStaff: true, user: { id: 'u1' }, loading: false }),
}));

const TELAS: Array<[string, () => Promise<{ default: ComponentType }>]> = [
  ['Fechamento', () => import('../FinanceiroFechamento')],
  ['Analytics', () => import('../FinanceiroAnalytics')],
  ['Dashboard', () => import('../FinanceiroDashboard')],
  ['Sync', () => import('../FinanceiroSync')],
  ['Intercompany', () => import('../FinanceiroIntercompany')],
  ['Orcamento', () => import('../FinanceiroOrcamento')],
  ['Tributario', () => import('../FinanceiroTributario')],
];

describe('seletor de ano do financeiro na virada para 2027', () => {
  beforeEach(() => { vi.useFakeTimers({ toFake: ['Date'], now: new Date(2027, 0, 5, 12) }); });
  afterEach(() => { vi.useRealTimers(); });

  it.each(TELAS)('%s abre com 2027 selecionado', async (nome, carregar) => {
    const { default: Tela } = await carregar();
    const qc = new QueryClient({ defaultOptions: { queries: { retry: false } } });
    render(<QueryClientProvider client={qc}><MemoryRouter><Tela /></MemoryRouter></QueryClientProvider>);
    // No Dashboard o seletor de ano só existe na aba DRE.
    if (nome === 'Dashboard') fireEvent.mouseDown(screen.getByRole('tab', { name: 'DRE' }));
    await waitFor(() => {
      const textos = screen.getAllByRole('combobox').map((c) => c.textContent?.trim());
      expect(textos).toContain('2027');
    });
  }, 30_000);
});
