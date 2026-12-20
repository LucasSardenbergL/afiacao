/**
 * Teste de integração do ciclo offline→reconnect, exercitando o caminho REAL: offline-queue
 * (localStorage) + registerAllOfflineHandlers + useOfflineFlush. Só o cliente Supabase, a
 * telemetria e o toast são mockados.
 *
 * Picking v1 aposentado (Fase 0 · PR 0.4c): uma pendência `picking.confirm-item` que sobrou num
 * aparelho é DESCARTADA COM EVIDÊNCIA — nunca reenviada à RPC revogada, nunca retida para sempre.
 */
import { describe, it, expect, vi, beforeEach } from 'vitest';
import type { ReactNode } from 'react';
import { renderHook, waitFor } from '@testing-library/react';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';

vi.mock('@/lib/analytics', () => ({ track: vi.fn() }));
vi.mock('sonner', () => ({ toast: { warning: vi.fn() } }));
vi.mock('@/integrations/supabase/client', () => ({
  supabase: {
    rpc: vi.fn(),
    auth: { onAuthStateChange: () => ({ data: { subscription: { unsubscribe: () => undefined } } }) },
  },
}));
// A sessão do aparelho é do dono dos itens; o cliente do dono reaproveita o mock do rpc. A
// assinatura por token é provada com o SDK real em src/lib/__tests__/offline-cliente-do-dono.test.tsx.
vi.mock('@/lib/offline-cliente-do-dono', async () => {
  const { supabase } = await import('@/integrations/supabase/client');
  return {
    credencialDaSessao: async () => ({ userId: 'user-1', accessToken: 'tok-user-1' }),
    criarClienteDoDono: () => supabase,
  };
});

import { supabase } from '@/integrations/supabase/client';
import { enqueue, getOfflineQueueDepth } from '@/lib/offline-queue';
import { registerAllOfflineHandlers } from '@/lib/offline-handlers';
import { useOfflineFlush, registerOfflineHandler, __clearHandlersForTest } from '@/hooks/useOfflineFlush';
import { lerDescartesPickingV1 } from '@/lib/offline-legado-picking-v1';
import { track } from '@/lib/analytics';
import { toast } from 'sonner';

const mockedRpc = vi.mocked((supabase as unknown as { rpc: ReturnType<typeof vi.fn> }).rpc);

// useOfflineFlush usa useQueryClient() → provider.
let queryClient: QueryClient;
const wrapper = ({ children }: { children: ReactNode }) => (
  <QueryClientProvider client={queryClient}>{children}</QueryClientProvider>
);

// Payload como o picking v1 enfileirava (congelado no aparelho antes da aposentadoria).
const vars = {
  eventId: 'evt-int-1',
  pickingTaskId: 'task-int-1',
  pickingTaskItemId: 'item-int-1',
  userId: 'user-1',
  quantidade: 6,
  quantidadeSeparada: 6,
  loteEsperado: 'LOTE-A',
  loteInformado: 'LOTE-A',
  justificativa: null,
  confirmedAt: '2026-05-24T12:00:00.000Z',
};

beforeEach(() => {
  localStorage.clear();
  __clearHandlersForTest();
  mockedRpc.mockReset();
  vi.mocked(track).mockClear();
  vi.mocked(toast.warning).mockClear();
  queryClient = new QueryClient({ defaultOptions: { queries: { retry: false } } });
  Object.defineProperty(navigator, 'onLine', { value: true, configurable: true });
});

describe('pendência legada do picking v1 no reconnect', () => {
  it('é descartada com evidência: fila drena, nenhuma RPC, registro local, track e aviso', async () => {
    registerAllOfflineHandlers();
    await enqueue('picking.confirm-item', vars, 'user-1');
    expect(await getOfflineQueueDepth()).toBe(1);

    renderHook(() => useOfflineFlush(), { wrapper });

    // Sai da fila (não fica retida para sempre)…
    await waitFor(async () => expect(await getOfflineQueueDepth()).toBe(0));
    // …sem reativar a RPC revogada…
    expect(mockedRpc).not.toHaveBeenCalled();
    // …com o payload congelado no registro local do aparelho…
    const descartes = lerDescartesPickingV1();
    expect(descartes).toHaveLength(1);
    expect(descartes[0].payload).toEqual(vars);
    // …na telemetria…
    expect(track).toHaveBeenCalledWith('picking.v1_pendencia_descartada', expect.objectContaining({ registrado_local: true }));
    // …e com aviso ao operador.
    expect(toast.warning).toHaveBeenCalledTimes(1);
  });
});

describe('guard de re-entrância do flush', () => {
  it('handler que falha mantém na fila SEM loop infinito', async () => {
    const handler = vi.fn(async () => false);
    registerOfflineHandler('teste.sempre-falha', handler);
    await enqueue('teste.sempre-falha', { x: 1 }, 'user-1');

    renderHook(() => useOfflineFlush(), { wrapper });

    // Dá tempo do flush rodar; a fila NÃO deve zerar (operação preservada).
    await new Promise((r) => setTimeout(r, 100));
    expect(await getOfflineQueueDepth()).toBe(1);
    // Sem o guard, o re-emit do writeQueue re-dispararia o flush em loop (centenas de chamadas).
    expect(handler.mock.calls.length).toBeLessThanOrEqual(2);
  });
});
