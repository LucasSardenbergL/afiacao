/** Fase 6, G5: leitura dos KPIs — escopo (lente), ordem estável e erro que não vira número. */
import { describe, it, expect, vi, beforeEach } from 'vitest';
import { renderHook, waitFor } from '@testing-library/react';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import type { ReactNode } from 'react';

type Chamada = [string, unknown[]];
const { estado, fromMock } = vi.hoisted(() => ({
  estado: { chamadas: [] as [string, unknown[]][][], respostas: [] as unknown[] },
  fromMock: vi.fn(),
}));

vi.mock('@/integrations/supabase/client', () => ({ supabase: { from: fromMock } }));

import { useCallLogKpis } from '../useCallLogKpis';

function novaCadeia() {
  const registro: Chamada[] = [];
  estado.chamadas.push(registro);
  const resposta = estado.respostas.shift() ?? { data: [], error: null };
  const cadeia: Record<string, unknown> = {};
  for (const m of ['select', 'order', 'range', 'eq', 'gte']) {
    cadeia[m] = (...args: unknown[]) => { registro.push([m, args]); return cadeia; };
  }
  cadeia.then = (ok: (v: unknown) => unknown, ko?: (e: unknown) => unknown) => Promise.resolve(resposta).then(ok, ko);
  return cadeia;
}

function wrapper({ children }: { children: ReactNode }) {
  const qc = new QueryClient({ defaultOptions: { queries: { retry: false } } });
  return <QueryClientProvider client={qc}>{children}</QueryClientProvider>;
}

beforeEach(() => {
  vi.clearAllMocks();
  estado.chamadas.length = 0;
  estado.respostas.length = 0;
  fromMock.mockImplementation(() => novaCadeia());
});

describe('useCallLogKpis', () => {
  it('minhas: filtra farmer_id pelo id recebido, janela por started_at e ordem estável', async () => {
    estado.respostas.push({ data: [{ direction: 'outbound', status: 'ended', duration_seconds: 40, started_at: '2026-12-14T10:00:00Z', resultado_comercial: null }], error: null });
    const { result } = renderHook(() => useCallLogKpis('minhas', 'alvo-da-lente'), { wrapper });
    await waitFor(() => expect(result.current.isSuccess).toBe(true));
    const c = estado.chamadas[0];
    expect(c.filter(([m]) => m === 'eq').map(([, a]) => a)).toEqual([['farmer_id', 'alvo-da-lente']]);
    expect(c.some(([m, a]) => m === 'gte' && a[0] === 'started_at')).toBe(true);
    expect(c.filter(([m]) => m === 'order').map(([, a]) => a[0])).toEqual(['started_at', 'id']);
    expect(result.current.data?.atendidas).toBe(1);
  });

  it('time: sem filtro de farmer_id (a RLS de time recorta, como a aba)', async () => {
    const { result } = renderHook(() => useCallLogKpis('time', 'gestor'), { wrapper });
    await waitFor(() => expect(result.current.isSuccess).toBe(true));
    expect(estado.chamadas[0].some(([m]) => m === 'eq')).toBe(false);
  });

  it('erro de leitura vira erro da query, nunca KPIs', async () => {
    estado.respostas.push({ data: null, error: { code: '500', message: 'x' } });
    const { result } = renderHook(() => useCallLogKpis('minhas', 'u1'), { wrapper });
    await waitFor(() => expect(result.current.isError).toBe(true));
    expect(result.current.data).toBeUndefined();
  });

  it('sem usuário não consulta', () => {
    renderHook(() => useCallLogKpis('minhas', undefined), { wrapper });
    expect(fromMock).not.toHaveBeenCalled();
  });
});
