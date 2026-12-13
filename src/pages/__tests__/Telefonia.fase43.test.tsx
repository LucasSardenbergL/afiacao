/**
 * PR 4.3 (plano 2026-12-12-telefonia-fase-4-robustez) na Central:
 * - C6  o card da recebida atendida mostra quem LIGOU, não o último número discado na página
 * - C10 sem o Provider carregado a página mostra esqueleto (antes renderizava e o hook estrito lançava)
 * - F1  a permissão de aviso do sistema é pedida num clique, nunca no boot
 */
import { describe, it, expect, vi, beforeEach } from 'vitest';
import { render, act, screen, fireEvent, waitFor } from '@testing-library/react';
import { MemoryRouter } from 'react-router-dom';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';

const { impMock, callBackendMock, ctxOpcional, historicoProps, permissao } = vi.hoisted(() => ({
  impMock: vi.fn(),
  callBackendMock: vi.fn(),
  ctxOpcional: { valor: {} as object | null },
  historicoProps: [] as { onCallBack: (phone: string, name?: string) => void }[],
  permissao: { atual: 'default' as NotificationPermission | 'indisponivel', pedir: vi.fn() },
}));

vi.mock('@/contexts/AuthContext', () => ({ useAuth: () => ({ user: { id: 'u1' } }) }));
vi.mock('@/contexts/ImpersonationContext', () => ({ useImpersonation: () => impMock() }));
vi.mock('@/hooks/useCallBackend', () => ({ useCallBackend: () => callBackendMock() }));
vi.mock('@/components/telefonia/useCarteiraParaDiscar', () => ({ useCarteiraParaDiscar: () => ({ discaveis: [], nomePorId: new Map() }) }));
vi.mock('@/hooks/useIsTelefoniaManager', () => ({ useIsTelefoniaManager: () => false }));
vi.mock('@/contexts/webrtc-call-context', () => ({ useWebRTCCallContextOptional: () => ctxOpcional.valor }));
vi.mock('@/components/telefonia/DialPad', () => ({ DialPad: () => <div data-testid="dialpad" /> }));
vi.mock('@/components/telefonia/CallHistoryTabs', () => ({
  CallHistoryTabs: ({ onCallBack }: { onCallBack: (phone: string, name?: string) => void }) => {
    historicoProps.push({ onCallBack });
    return <div data-testid="call-history" />;
  },
}));
vi.mock('@/lib/call/toque-entrante', () => ({
  permissaoNotificacao: () => permissao.atual,
  pedirPermissaoNotificacao: permissao.pedir,
  destravarAudio: vi.fn(),
}));

import TelefoniaPagina from '@/pages/Telefonia';

const qc = new QueryClient();
const Telefonia = () => <QueryClientProvider client={qc}><TelefoniaPagina /></QueryClientProvider>;

const backendIdle = {
  backend: 'webrtc' as const,
  callState: 'idle',
  isActive: false, isConnecting: false, isRinging: false, isEstablished: false, isFinished: false,
  callDuration: 0, audioLink: null, error: null,
  makeCall: vi.fn(async () => true), endCall: vi.fn(), toggleMute: vi.fn(),
  isMuted: false, remoteStream: null, prerollPlaying: false, prerollEndsAt: null,
  ramal: { status: 'online' as const, proximaTentativaEm: null },
  reconectarRamal: vi.fn(),
  enviarDtmf: vi.fn(() => true),
  callDirection: null as 'inbound' | 'outbound' | null,
  interlocutor: null as { direcao: 'inbound' | 'outbound'; phone: string; nome: string | null } | null,
};

beforeEach(() => {
  vi.clearAllMocks();
  historicoProps.length = 0;
  ctxOpcional.valor = {};
  permissao.atual = 'default';
  permissao.pedir.mockImplementation(async () => 'granted');
  impMock.mockReturnValue({ effectiveUserId: 'u1', isImpersonating: false });
  callBackendMock.mockReturnValue(backendIdle);
});

describe('C6 — card da recebida atendida', () => {
  it('depois de discar Fulano, a recebida da Marcenaria Sol mostra a Marcenaria (não o Fulano)', () => {
    const { rerender } = render(<Telefonia />, { wrapper: MemoryRouter });
    act(() => historicoProps.at(-1)!.onCallBack('31988887777', 'Fulano Discado'));
    callBackendMock.mockReturnValue({
      ...backendIdle, callState: 'established', isActive: true, isEstablished: true,
      callDirection: 'inbound',
      interlocutor: { direcao: 'inbound', phone: '37977776666', nome: 'Marcenaria Sol' },
    });
    rerender(<Telefonia />);
    expect(screen.getByText('Marcenaria Sol')).toBeInTheDocument();
    expect(screen.queryByText('Fulano Discado')).toBeNull();
  });

  it('recebida sem nome no SIP: mostra o telefone de quem ligou', () => {
    callBackendMock.mockReturnValue({
      ...backendIdle, callState: 'established', isActive: true, isEstablished: true,
      callDirection: 'inbound',
      interlocutor: { direcao: 'inbound', phone: '37977776666', nome: null },
    });
    render(<Telefonia />, { wrapper: MemoryRouter });
    expect(screen.getAllByText(/97777-6666/).length).toBeGreaterThan(0);
  });
});

describe('C10 — Provider ainda carregando', () => {
  it('sem contexto: esqueleto, e o hook estrito nem é chamado', () => {
    ctxOpcional.valor = null;
    render(<Telefonia />, { wrapper: MemoryRouter });
    expect(callBackendMock).not.toHaveBeenCalled();
    expect(screen.queryByText('Central de Telefonia')).toBeNull();
  });

  it('controle: com contexto, a Central monta', () => {
    render(<Telefonia />, { wrapper: MemoryRouter });
    expect(screen.getByText('Central de Telefonia')).toBeInTheDocument();
  });
});

describe('F1 — permissão do aviso de chamada', () => {
  it('nada é pedido no boot; o clique pede', async () => {
    render(<Telefonia />, { wrapper: MemoryRouter });
    expect(permissao.pedir).not.toHaveBeenCalled();
    fireEvent.click(screen.getByRole('button', { name: /avisar chamadas/i }));
    await waitFor(() => expect(permissao.pedir).toHaveBeenCalledTimes(1));
    await waitFor(() => expect(screen.queryByRole('button', { name: /avisar chamadas/i })).toBeNull());
  });

  it('permissão já concedida: sem botão', () => {
    permissao.atual = 'granted';
    render(<Telefonia />, { wrapper: MemoryRouter });
    expect(screen.queryByRole('button', { name: /avisar chamadas/i })).toBeNull();
  });

  it('negada no navegador: diz como reativar, sem botão que não funcionaria', () => {
    permissao.atual = 'denied';
    render(<Telefonia />, { wrapper: MemoryRouter });
    expect(screen.queryByRole('button', { name: /avisar chamadas/i })).toBeNull();
    expect(screen.getByText(/avisos bloqueados/i)).toBeInTheDocument();
  });

  it('lente "Ver como": sem botão', () => {
    impMock.mockReturnValue({ effectiveUserId: 'alvo', isImpersonating: true });
    render(<Telefonia />, { wrapper: MemoryRouter });
    expect(screen.queryByRole('button', { name: /avisar chamadas/i })).toBeNull();
  });
});
