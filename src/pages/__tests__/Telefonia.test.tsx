import { describe, it, expect, vi, beforeEach } from 'vitest';
import { render, act } from '@testing-library/react';
import { MemoryRouter } from 'react-router-dom';

// Hooks/contextos mockados na borda — o objetivo é capturar QUAL userId a página
// repassa ao histórico de chamadas. Na lente "Ver como", deve ser o id do ALVO
// (effectiveUserId), nunca o do master logado.
const authMock = vi.fn();
const impMock = vi.fn();
const callBackendMock = vi.fn();

vi.mock('@/contexts/AuthContext', () => ({ useAuth: () => authMock() }));
vi.mock('@/contexts/ImpersonationContext', () => ({ useImpersonation: () => impMock() }));
vi.mock('@/hooks/useCallBackend', () => ({ useCallBackend: () => callBackendMock() }));
vi.mock('@/hooks/useIsTelefoniaManager', () => ({ useIsTelefoniaManager: () => false }));
// E4 (Fase 5): carteira e Cmd-K mockados na borda; os comandos registrados ficam capturados.
const carteiraMock = vi.fn(() => ({ discaveis: [] as { customerUserId: string; nome: string; numero: string }[], nomePorId: new Map<string, string>() }));
vi.mock('@/components/telefonia/useCarteiraParaDiscar', () => ({ useCarteiraParaDiscar: () => carteiraMock() }));
const comandosRegistrados: { label: string; perform: (close: () => void) => void }[][] = [];
vi.mock('@/components/shell/CommandsRegistry', () => ({
  useRegisterCommands: (c: { label: string; perform: (close: () => void) => void }[]) => { comandosRegistrados.push(c); },
}));
// C10: a página só monta o conteúdo com o Provider carregado (contexto opcional não nulo).
// E6 (Fase 5.4): o componente do resultado é testado à parte; aqui só QUAL ligação a página entrega.
const resultadoProps: { sipCallId: string }[] = [];
vi.mock('@/components/telefonia/ResultadoComercial', () => ({
  ResultadoComercial: (p: { sipCallId: string }) => { resultadoProps.push(p); return <div data-testid="resultado-comercial" />; },
}));
vi.mock('@/contexts/webrtc-call-context', () => ({ useWebRTCCallContextOptional: () => ({}) }));
// DialPad mockado: expõe o switch controlado pela página.
const dialPadProps: { gravar?: boolean; onGravarChange?: (v: boolean) => void; emChamada?: boolean; onDtmf?: (t: string) => boolean; initialPhone?: string; onCall?: (p: string, o: { forceRecord: boolean }) => void; renderPrevia?: unknown }[] = [];
vi.mock('@/components/telefonia/DialPad', () => ({
  DialPad: (p: (typeof dialPadProps)[number]) => {
    dialPadProps.push(p);
    return <div data-testid="dialpad" />;
  },
}));

// CallHistoryTabs mockado: registra o userId recebido a cada render.
const recebidoUserIds: (string | undefined)[] = [];
const historicoProps: { onCallBack: (phone: string, name?: string) => void }[] = [];
vi.mock('@/components/telefonia/CallHistoryTabs', () => ({
  CallHistoryTabs: ({ userId, onCallBack }: { userId: string | undefined; onCallBack: (phone: string, name?: string) => void }) => {
    recebidoUserIds.push(userId);
    historicoProps.push({ onCallBack });
    return <div data-testid="call-history" data-userid={userId ?? ''} />;
  },
}));

import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import TelefoniaPagina from '@/pages/Telefonia';

const qc = new QueryClient();
const invalidarSpy = vi.spyOn(qc, 'invalidateQueries');
const Telefonia = () => <QueryClientProvider client={qc}><TelefoniaPagina /></QueryClientProvider>;

const backendIdle = {
  backend: 'webrtc' as const,
  callState: 'idle',
  isActive: false,
  isConnecting: false,
  isRinging: false,
  isEstablished: false,
  isFinished: false,
  callDuration: 0,
  audioLink: null,
  error: null,
  makeCall: vi.fn(),
  endCall: vi.fn(),
  toggleMute: vi.fn(),
  isMuted: false,
  remoteStream: null,
  prerollPlaying: false,
  prerollEndsAt: null,
  ramal: { status: 'online' as const, proximaTentativaEm: null },
  reconectarRamal: vi.fn(),
  enviarDtmf: vi.fn(() => true),
  sipCallIdUltima: null as string | null,
};

beforeEach(() => {
  vi.clearAllMocks();
  recebidoUserIds.length = 0;
  dialPadProps.length = 0;
  comandosRegistrados.length = 0;
  carteiraMock.mockReturnValue({ discaveis: [], nomePorId: new Map() });
  historicoProps.length = 0;
  resultadoProps.length = 0;
  authMock.mockReturnValue({ user: { id: 'u1' } });
  impMock.mockReturnValue({ effectiveUserId: 'u1', isImpersonating: false });
  callBackendMock.mockReturnValue(backendIdle);
});

describe('Telefonia — histórico respeita a lente "Ver como"', () => {
  it('na lente: passa o id do ALVO (effectiveUserId), não o do master logado', () => {
    authMock.mockReturnValue({ user: { id: 'master-id' } });
    impMock.mockReturnValue({ effectiveUserId: 'tatyana-id', isImpersonating: true });
    render(<Telefonia />, { wrapper: MemoryRouter });
    expect(recebidoUserIds.at(-1)).toBe('tatyana-id');
  });

  it('fora da lente: passa o id do próprio usuário', () => {
    authMock.mockReturnValue({ user: { id: 'master-id' } });
    impMock.mockReturnValue({ effectiveUserId: 'master-id', isImpersonating: false });
    render(<Telefonia />, { wrapper: MemoryRouter });
    expect(recebidoUserIds.at(-1)).toBe('master-id');
  });
});

describe('Telefonia — "religar" segue o switch de gravação (plano 2026-12-11, Tarefa 1.2)', () => {
  it('switch ligado (padrão) → religar disca com forceRecord:true', () => {
    render(<Telefonia />, { wrapper: MemoryRouter });
    expect(dialPadProps.at(-1)?.gravar).toBe(true);
    act(() => historicoProps.at(-1)!.onCallBack('37999998888', ''));
    expect(backendIdle.makeCall).toHaveBeenCalledWith('37999998888', { forceRecord: true });
  });

  it('switch desligado → religar disca com forceRecord:false e o switch re-arma', () => {
    render(<Telefonia />, { wrapper: MemoryRouter });
    act(() => dialPadProps.at(-1)!.onGravarChange!(false));
    expect(dialPadProps.at(-1)?.gravar).toBe(false);
    act(() => historicoProps.at(-1)!.onCallBack('37999998888', ''));
    expect(backendIdle.makeCall).toHaveBeenCalledWith('37999998888', { forceRecord: false });
    expect(dialPadProps.at(-1)?.gravar).toBe(true);
  });
});

describe('Telefonia — histórico se atualiza ao fim da ligação (Tarefa 1.4)', () => {
  it('callState vai a finished → invalida call_log', () => {
    const { rerender } = render(<Telefonia />, { wrapper: MemoryRouter });
    invalidarSpy.mockClear();
    callBackendMock.mockReturnValue({ ...backendIdle, callState: 'finished', isFinished: true });
    rerender(<Telefonia />);
    expect(invalidarSpy).toHaveBeenCalledWith({ queryKey: ['call_log'] });
  });

  it('controle: idle → idle não invalida', () => {
    const { rerender } = render(<Telefonia />, { wrapper: MemoryRouter });
    invalidarSpy.mockClear();
    rerender(<Telefonia />);
    expect(invalidarSpy).not.toHaveBeenCalled();
  });
});

describe('Fase 5 (E3) — teclado da ligação', () => {
  function renderPagina() {
    return render(<MemoryRouter><Telefonia /></MemoryRouter>);
  }

  it('ligação estabelecida → o DialPad vira teclado da ligação e manda o tom pelo contexto', () => {
    callBackendMock.mockReturnValue({ ...backendIdle, callState: 'established', isEstablished: true, isActive: true });
    renderPagina();
    const p = dialPadProps.at(-1)!;
    expect(p.emChamada).toBe(true);
    p.onDtmf?.('2');
    expect(backendIdle.enviarDtmf).toHaveBeenCalledWith('2');
  });

  it('controle: chamando (antes do accept) o teclado segue de discagem', () => {
    callBackendMock.mockReturnValue({ ...backendIdle, callState: 'calling_destination', isRinging: true, isActive: true });
    renderPagina();
    expect(dialPadProps.at(-1)!.emChamada).toBe(false);
  });
});

describe('Fase 5 (E4) — Cmd-K "Ligar para"', () => {
  const alvo = { customerUserId: 'c1', nome: 'Marcenaria Silva', numero: '37999991234' };

  it('registra um comando por cliente discável da carteira', () => {
    carteiraMock.mockReturnValue({ discaveis: [alvo], nomePorId: new Map([['c1', 'Marcenaria Silva']]) });
    render(<Telefonia />, { wrapper: MemoryRouter });
    expect(comandosRegistrados.at(-1)!.map((c) => c.label)).toEqual(['Ligar para Marcenaria Silva']);
    expect(dialPadProps.at(-1)!.renderPrevia).toBeTypeOf('function');
  });

  it('o comando PREENCHE o discador (não disca) e a ligação sai com o cliente como desempate', () => {
    carteiraMock.mockReturnValue({ discaveis: [alvo], nomePorId: new Map() });
    render(<Telefonia />, { wrapper: MemoryRouter });
    act(() => { comandosRegistrados.at(-1)![0].perform(() => {}); });
    expect(backendIdle.makeCall).not.toHaveBeenCalled();
    const p = dialPadProps.at(-1)!;
    expect(p.initialPhone).toBe('37999991234');
    act(() => { p.onCall!('37999991234', { forceRecord: true }); });
    expect(backendIdle.makeCall).toHaveBeenCalledWith('37999991234', { forceRecord: true, clienteOrigemId: 'c1' });
  });

  it('controle: número editado depois do Cmd-K → sem desempate (o cliente escolhido não vale para outro número)', () => {
    carteiraMock.mockReturnValue({ discaveis: [alvo], nomePorId: new Map() });
    render(<Telefonia />, { wrapper: MemoryRouter });
    act(() => { comandosRegistrados.at(-1)![0].perform(() => {}); });
    act(() => { dialPadProps.at(-1)!.onCall!('37988887777', { forceRecord: true }); });
    expect(backendIdle.makeCall).toHaveBeenCalledWith('37988887777', { forceRecord: true, clienteOrigemId: null });
  });
});

describe('Fase 5.4 (E6) — resultado comercial no card encerrado', () => {
  const renderPagina = () => render(<MemoryRouter><Telefonia /></MemoryRouter>);

  it('ligação encerrada com sip_call_id → o card mostra o resultado daquela ligação', () => {
    callBackendMock.mockReturnValue({ ...backendIdle, callState: 'finished', isFinished: true, sipCallIdUltima: 'sid-7' });
    const { getByTestId } = renderPagina();
    expect(getByTestId('resultado-comercial')).toBeTruthy();
    expect(resultadoProps.at(-1)).toEqual({ sipCallId: 'sid-7' });
  });

  it('não atendida (noanswer) também pede o resultado ("Não atendeu" é um desfecho)', () => {
    callBackendMock.mockReturnValue({ ...backendIdle, callState: 'noanswer', isFinished: true, sipCallIdUltima: 'sid-8' });
    renderPagina();
    expect(resultadoProps.at(-1)).toEqual({ sipCallId: 'sid-8' });
  });

  it('failed (nem tocou) → sem resultado', () => {
    callBackendMock.mockReturnValue({ ...backendIdle, callState: 'failed', isFinished: true, sipCallIdUltima: 'sid-9' });
    const { queryByTestId } = renderPagina();
    expect(queryByTestId('resultado-comercial')).toBeNull();
  });

  it('controle: em curso (established) → sem resultado, mesmo com sip_call_id', () => {
    callBackendMock.mockReturnValue({ ...backendIdle, callState: 'established', isEstablished: true, isActive: true, sipCallIdUltima: 'sid-9' });
    const { queryByTestId } = renderPagina();
    expect(queryByTestId('resultado-comercial')).toBeNull();
  });

  it('encerrada sem sip_call_id → sem resultado (não há linha para gravar)', () => {
    callBackendMock.mockReturnValue({ ...backendIdle, callState: 'finished', isFinished: true, sipCallIdUltima: null });
    const { queryByTestId } = renderPagina();
    expect(queryByTestId('resultado-comercial')).toBeNull();
  });
});
