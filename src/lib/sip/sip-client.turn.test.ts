/**
 * @vitest-environment jsdom
 *
 * Fase 7 · PR 7.2 — credencial TURN no SipClient (plano 2026-12-13-telefonia-fase-7-infra).
 * `definirIceServers` troca o pcConfig da PRÓXIMA ligação (feita e recebida); `null` volta ao STUN.
 * `iceFalhou` sai uma vez por peer connection quando o ICE chega a 'failed'.
 */
import { describe, it, expect, beforeEach, vi } from 'vitest';

const { uaMock } = vi.hoisted(() => {
  const uaMock = {
    on: vi.fn(),
    start: vi.fn(),
    stop: vi.fn(),
    call: vi.fn(),
    isRegistered: vi.fn(() => true),
    isConnected: vi.fn(() => true),
    register: vi.fn(),
  };
  return { uaMock };
});

vi.mock('jssip', () => {
  const ws = vi.fn().mockImplementation((url: string) => ({ url, via_transport: 'wss' }));
  const UA = vi.fn().mockImplementation(() => uaMock);
  return { default: { UA, WebSocketInterface: ws, debug: { disable: vi.fn() } }, UA, WebSocketInterface: ws };
});

import { SipClient } from './sip-client';

const cfg = { wsUri: 'wss://x/ws', sipDomain: 'sip.nvoip.com.br', username: '1', password: 'p' };
const STUN = [{ urls: 'stun:stun.l.google.com:19302' }];
const TURN: RTCIceServer[] = [
  { urls: ['stun:stun.cloudflare.com:3478'] },
  { urls: ['turns:turn.cloudflare.com:443?transport=tcp'], username: 'u', credential: 'c' },
];
const uaH = (name: string) => uaMock.on.mock.calls.find((c) => c[0] === name)?.[1];

/** Peer connection falsa: guarda os listeners para o teste disparar o estado do ICE. */
function pcFalsa() {
  const ouvintes: Record<string, Array<() => void>> = {};
  const pc = {
    iceConnectionState: 'new' as string,
    addEventListener: vi.fn((ev: string, fn: () => void) => { (ouvintes[ev] ??= []).push(fn); }),
    getReceivers: vi.fn(() => []),
    mudarIce(estado: string) {
      pc.iceConnectionState = estado;
      (ouvintes.iceconnectionstatechange ?? []).forEach((fn) => fn());
    },
  };
  return pc;
}

function sessaoSaida(pc = pcFalsa()) {
  return { on: vi.fn(), terminate: vi.fn(), connection: pc };
}

function entrante(id: string, pc = pcFalsa()) {
  return {
    id,
    remote_identity: { uri: { user: '37977776666' }, display_name: null },
    on: vi.fn(),
    terminate: vi.fn(),
    answer: vi.fn(),
    connection: pc,
  };
}

const pcConfigDaChamada = () => uaMock.call.mock.calls.at(-1)?.[1]?.pcConfig;

describe('Fase 7 · PR 7.2 — definirIceServers', () => {
  beforeEach(() => {
    vi.clearAllMocks();
    uaMock.isRegistered.mockReturnValue(true);
  });

  it('sem credencial, a ligação feita usa o STUN padrão', () => {
    uaMock.call.mockReturnValue(sessaoSaida());
    const client = new SipClient(cfg);
    client.makeCall('37999998888', new MediaStream());
    expect(pcConfigDaChamada()).toEqual({ iceServers: STUN });
  });

  it('com credencial, a ligação feita leva a lista TURN no pcConfig', () => {
    uaMock.call.mockReturnValue(sessaoSaida());
    const client = new SipClient(cfg);
    client.definirIceServers(TURN);
    client.makeCall('37999998888', new MediaStream());
    expect(pcConfigDaChamada()).toEqual({ iceServers: TURN });
  });

  it('null volta ao STUN padrão', () => {
    uaMock.call.mockReturnValue(sessaoSaida());
    const client = new SipClient(cfg);
    client.definirIceServers(TURN);
    client.definirIceServers(null);
    client.makeCall('37999998888', new MediaStream());
    expect(pcConfigDaChamada()).toEqual({ iceServers: STUN });
  });

  it('lista vazia não substitui o STUN (sem servidor nenhum o ICE só teria host)', () => {
    uaMock.call.mockReturnValue(sessaoSaida());
    const client = new SipClient(cfg);
    client.definirIceServers([]);
    client.makeCall('37999998888', new MediaStream());
    expect(pcConfigDaChamada()).toEqual({ iceServers: STUN });
  });

  it('a ligação recebida, ao atender, leva a lista TURN no answer', () => {
    const client = new SipClient(cfg);
    client.connect();
    const s = entrante('in-1');
    uaH('newRTCSession')({ originator: 'remote', session: s });
    client.definirIceServers(TURN);
    client.acceptIncoming(new MediaStream(), 'in-1');
    expect(s.answer.mock.calls[0][0].pcConfig).toEqual({ iceServers: TURN });
  });
});

describe('Fase 7 · PR 7.2 — evento iceFalhou', () => {
  beforeEach(() => {
    vi.clearAllMocks();
    uaMock.isRegistered.mockReturnValue(true);
  });

  it('ligação feita com TURN: ICE failed emite { direcao: saida, turn: true } uma vez', () => {
    const pc = pcFalsa();
    uaMock.call.mockReturnValue(sessaoSaida(pc));
    const client = new SipClient(cfg);
    const falhou = vi.fn();
    client.on('iceFalhou', falhou);
    client.definirIceServers(TURN);
    client.makeCall('37999998888', new MediaStream());
    pc.mudarIce('checking');
    expect(falhou).not.toHaveBeenCalled();
    pc.mudarIce('failed');
    pc.mudarIce('failed');
    expect(falhou).toHaveBeenCalledTimes(1);
    expect(falhou).toHaveBeenCalledWith({ direcao: 'saida', turn: true });
  });

  it('ligação recebida só com STUN: ICE failed emite { direcao: entrada, turn: false }', () => {
    const client = new SipClient(cfg);
    client.connect();
    const falhou = vi.fn();
    client.on('iceFalhou', falhou);
    const pc = pcFalsa();
    const s = entrante('in-2', pc);
    uaH('newRTCSession')({ originator: 'remote', session: s });
    client.acceptIncoming(new MediaStream(), 'in-2');
    pc.mudarIce('failed');
    expect(falhou).toHaveBeenCalledWith({ direcao: 'entrada', turn: false });
  });
});
