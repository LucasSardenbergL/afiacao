import { describe, it, expect, vi, beforeEach } from 'vitest';
import { renderHook, act, waitFor } from '@testing-library/react';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import type { ReactNode } from 'react';

// D7: a escrita da baixa usa o usuário REAL e recusa sob a lente "Ver como"; falha (0 linhas) é visível.
const { ackMock, lente, toastMock, trackMock } = vi.hoisted(() => ({
  ackMock: vi.fn(),
  lente: { ativa: false },
  toastMock: vi.fn(),
  trackMock: vi.fn(),
}));
vi.mock('@/lib/call-log/record', () => ({ acknowledgeMissedIds: (...a: unknown[]) => ackMock(...a) }));
vi.mock('@/contexts/AuthContext', () => ({ useAuth: () => ({ user: { id: 'real' } }) }));
vi.mock('@/contexts/ImpersonationContext', () => ({ useImpersonation: () => ({ isImpersonating: lente.ativa }) }));
vi.mock('sonner', () => ({ toast: { error: (...a: unknown[]) => toastMock(...a) } }));
vi.mock('@/lib/analytics', () => ({ track: (...a: unknown[]) => trackMock(...a) }));
vi.mock('@/integrations/supabase/client', () => ({ supabase: {} }));

import { useAcknowledgeMissed, perdidaNaoLida } from '../useCallLog';

function wrapper({ children }: { children: ReactNode }) {
  const qc = new QueryClient({ defaultOptions: { mutations: { retry: false } } });
  return <QueryClientProvider client={qc}>{children}</QueryClientProvider>;
}

beforeEach(() => {
  vi.clearAllMocks();
  lente.ativa = false;
});

describe('useAcknowledgeMissed (D7)', () => {
  it('dá baixa só nos ids pedidos, com o usuário REAL', async () => {
    ackMock.mockResolvedValue({ ok: true });
    const { result } = renderHook(() => useAcknowledgeMissed(), { wrapper });
    await act(async () => { await result.current.mutateAsync(['c1']); });
    expect(ackMock).toHaveBeenCalledWith('real', ['c1']);
    expect(toastMock).not.toHaveBeenCalled();
  });

  it('sob a lente NÃO escreve e avisa', async () => {
    lente.ativa = true;
    const { result } = renderHook(() => useAcknowledgeMissed(), { wrapper });
    act(() => { result.current.mutate(['c1']); });
    await waitFor(() => expect(result.current.isError).toBe(true));
    expect(ackMock).not.toHaveBeenCalled();
  });

  it('0 linhas (RLS silenciosa) vira erro visível, não sucesso', async () => {
    ackMock.mockResolvedValue({ ok: false, etapa: 'ack', codigo: 'zero_linhas' });
    const { result } = renderHook(() => useAcknowledgeMissed(), { wrapper });
    act(() => { result.current.mutate(['c1']); });
    await waitFor(() => expect(result.current.isError).toBe(true));
    expect(toastMock).toHaveBeenCalledTimes(1);
    expect(trackMock).toHaveBeenCalledWith('telefonia.historico_falhou', { etapa: 'ack', codigo: 'zero_linhas' });
  });
});

describe('perdidaNaoLida', () => {
  it('só recebida + perdida + sem baixa', () => {
    expect(perdidaNaoLida({ direction: 'inbound', status: 'missed', acknowledged_at: null })).toBe(true);
    expect(perdidaNaoLida({ direction: 'inbound', status: 'missed', acknowledged_at: '2026-12-10' })).toBe(false);
    expect(perdidaNaoLida({ direction: 'outbound', status: 'missed', acknowledged_at: null })).toBe(false);
    expect(perdidaNaoLida({ direction: 'inbound', status: 'ended', acknowledged_at: null })).toBe(false);
  });
});
