/**
 * C8 (plano 2026-12-12-telefonia-fase-4-robustez, PR 4.3): Esc ou "fechar" no modal da entrante NÃO
 * recusa a chamada — só o botão "Rejeitar". Antes o `onOpenChange(false)` do Esc chamava o reject.
 */
import { describe, it, expect, vi, beforeEach } from 'vitest';
import { render, screen, fireEvent } from '@testing-library/react';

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

describe('IncomingCallModal — Esc não recusa', () => {
  it('Esc não chama rejectIncoming e o modal segue na tela', () => {
    render(<IncomingCallModal />);
    fireEvent.keyDown(screen.getByRole('dialog'), { key: 'Escape' });
    expect(ctx.rejectIncoming).not.toHaveBeenCalled();
    expect(screen.getByRole('dialog')).toBeInTheDocument();
  });

  it('não há "fechar" (X) que recuse por tabela', () => {
    render(<IncomingCallModal />);
    expect(screen.queryByRole('button', { name: /^close$/i })).toBeNull();
  });

  it('controle: o botão "Rejeitar" recusa', () => {
    render(<IncomingCallModal />);
    fireEvent.click(screen.getByRole('button', { name: /rejeitar/i }));
    expect(ctx.rejectIncoming).toHaveBeenCalledTimes(1);
  });
});
