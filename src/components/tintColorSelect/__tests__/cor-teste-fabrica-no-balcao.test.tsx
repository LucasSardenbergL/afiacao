// A busca do balcão (cor-primeiro) esconde cor de TESTE da fábrica (CK) NO SERVIDOR,
// antes do limit — founder, 2026-12-10. O padrão em si é testado em src/lib/tint.
import { describe, it, expect, vi } from 'vitest';
import { renderHook, waitFor, act } from '@testing-library/react';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import type { ReactNode } from 'react';

const from = vi.fn();
const not = vi.fn();
vi.mock('@/integrations/supabase/client', () => ({ supabase: { from: (...a: unknown[]) => from(...a) } }));
vi.mock('@/hooks/useTintPricing', () => ({ useTintPrices: () => ({ data: undefined, isLoading: false, isError: false }) }));

import { useCorPrimeiro } from '../useCorPrimeiro';
import { PADRAO_COR_TESTE_FABRICA } from '@/lib/tint/cor-teste-fabrica';

function cadeia() {
  const q: Record<string, unknown> = {};
  for (const m of ['select', 'eq', 'or', 'order']) q[m] = () => q;
  q.not = (...a: unknown[]) => { not(...a); return q; };
  q.limit = () => Promise.resolve({ data: [], error: null });
  return q;
}

function wrapper() {
  const qc = new QueryClient({ defaultOptions: { queries: { retry: false } } });
  return ({ children }: { children: ReactNode }) => <QueryClientProvider client={qc}>{children}</QueryClientProvider>;
}

describe('balcão — cor-primeiro sem cor de teste da fábrica', () => {
  it('a busca de cores nega o padrão CK em cor_id no servidor', async () => {
    from.mockImplementation(cadeia);
    const { result } = renderHook(() => useCorPrimeiro(true), { wrapper: wrapper() });
    act(() => result.current.onSearchChange('azul'));
    await waitFor(() => expect(from).toHaveBeenCalledWith('v_tint_formula_canonica'), { timeout: 2000 });
    expect(not).toHaveBeenCalledWith('cor_id', 'match', PADRAO_COR_TESTE_FABRICA);
  });
});
