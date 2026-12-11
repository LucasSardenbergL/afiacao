/**
 * Plano 2026-12-11, Tarefa 2.1 (tela): o modal da entrante deixa a vendedora decidir o aviso e a
 * transcrição. Sem tocar no switch → a regra automática do contexto decide (nada é forçado);
 * tocando → o valor escolhido vai como `forceRecord`.
 */
import { describe, it, expect, vi, beforeEach } from 'vitest';
import { render, screen, fireEvent, waitFor } from '@testing-library/react';

const { ctx } = vi.hoisted(() => ({
  ctx: {
    incomingCall: { phone: '37977776666', sipCallId: 'sip-1', displayName: null as string | null },
    acceptIncoming: vi.fn(async () => {}),
    rejectIncoming: vi.fn(),
  },
}));

vi.mock('@/contexts/webrtc-call-context', () => ({ useWebRTCCallContextOptional: () => ctx }));
vi.mock('@/contexts/AuthContext', () => ({ useAuth: () => ({ user: { id: 'u1' } }) }));
vi.mock('@/lib/call-session/resolve-customer', () => ({
  resolveCustomerByPhone: vi.fn(async () => ({ customerUserId: null, phoneDialed: '37977776666', reconhecido: false, candidatos: 0 })),
}));
vi.mock('@/integrations/supabase/client', () => ({ supabase: { from: vi.fn(), rpc: vi.fn() } }));

import { IncomingCallModal } from '../IncomingCallModal';

beforeEach(() => vi.clearAllMocks());

describe('IncomingCallModal — aviso e transcrição', () => {
  it('sem tocar no switch → atende sem forçar (regra automática decide)', async () => {
    render(<IncomingCallModal />);
    fireEvent.click(screen.getByRole('button', { name: /atender/i }));
    await waitFor(() => expect(ctx.acceptIncoming).toHaveBeenCalledWith(undefined));
  });

  it('número não identificado: switch nasce desligado; ligar → forceRecord:true', async () => {
    render(<IncomingCallModal />);
    const sw = screen.getByRole('switch', { name: /aviso e transcrição/i });
    expect(sw.getAttribute('aria-checked')).toBe('false');
    fireEvent.click(sw);
    fireEvent.click(screen.getByRole('button', { name: /atender/i }));
    await waitFor(() => expect(ctx.acceptIncoming).toHaveBeenCalledWith({ forceRecord: true }));
  });
});
