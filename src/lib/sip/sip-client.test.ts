/**
 * @vitest-environment jsdom
 *
 * Exceção ao particionamento por extensão (`projects` em vitest.config.ts): este é um
 * `.ts` — logo, no ambiente `node` por padrão — mas toca DOM. O docblock sobrepõe o
 * project e é local ao arquivo, então não vira ímã de conflito entre worktrees.
 */
import { describe, it, expect, beforeEach, afterEach, vi } from 'vitest';

const { uaMock, wsInterfaceMock } = vi.hoisted(() => {
  const uaMock = {
    on: vi.fn(),
    start: vi.fn(),
    stop: vi.fn(),
    call: vi.fn(),
    isRegistered: vi.fn(() => false),
    isConnected: vi.fn(() => false),
    register: vi.fn(),
  };
  const wsInterfaceMock = vi.fn().mockImplementation((url: string) => ({ url, via_transport: 'wss' }));
  return { uaMock, wsInterfaceMock };
});

vi.mock('jssip', () => ({
  default: {
    UA: vi.fn().mockImplementation(() => uaMock),
    WebSocketInterface: wsInterfaceMock,
    debug: { disable: vi.fn() },
  },
  UA: vi.fn().mockImplementation(() => uaMock),
  WebSocketInterface: wsInterfaceMock,
}));

import JsSIP from 'jssip';
import { SipClient } from './sip-client';

describe('SipClient — register lifecycle', () => {
  beforeEach(() => {
    vi.clearAllMocks();
  });

  it('cria UA com WebSocketInterface no URI configurado', () => {
    new SipClient({
      wsUri: 'wss://sip.nvoip.com.br:7443/ws',
      sipDomain: 'sip.nvoip.com.br',
      username: '1234567',
      password: 'abc123',
    });

    expect(wsInterfaceMock).toHaveBeenCalledWith('wss://sip.nvoip.com.br:7443/ws');
    expect(JsSIP.UA).toHaveBeenCalledWith(
      expect.objectContaining({
        uri: 'sip:1234567@sip.nvoip.com.br',
        password: 'abc123',
        register: true,
      })
    );
  });

  it('chama ua.start() em connect() e emite stateChange registering', () => {
    const client = new SipClient({
      wsUri: 'wss://sip.nvoip.com.br:7443/ws',
      sipDomain: 'sip.nvoip.com.br',
      username: '1234567',
      password: 'abc123',
    });
    const stateSpy = vi.fn();
    client.on('stateChange', stateSpy);

    client.connect();

    expect(uaMock.start).toHaveBeenCalled();
    expect(stateSpy).toHaveBeenCalledWith('registering');
  });

  it('emite stateChange("registered") quando UA dispara evento "registered"', () => {
    const client = new SipClient({
      wsUri: 'wss://sip.nvoip.com.br:7443/ws',
      sipDomain: 'sip.nvoip.com.br',
      username: '1234567',
      password: 'abc123',
    });
    const stateSpy = vi.fn();
    client.on('stateChange', stateSpy);

    const registeredHandler = uaMock.on.mock.calls.find((c) => c[0] === 'registered')?.[1];
    expect(registeredHandler).toBeDefined();

    registeredHandler();

    expect(stateSpy).toHaveBeenCalledWith('registered');
  });

  it('emite stateChange("idle") quando UA dispara evento "unregistered"', () => {
    const client = new SipClient({
      wsUri: 'wss://sip.nvoip.com.br:7443/ws',
      sipDomain: 'sip.nvoip.com.br',
      username: '1234567',
      password: 'abc123',
    });
    const stateSpy = vi.fn();
    client.on('stateChange', stateSpy);

    const unregisteredHandler = uaMock.on.mock.calls.find((c) => c[0] === 'unregistered')?.[1];
    expect(unregisteredHandler).toBeDefined();

    unregisteredHandler();

    expect(stateSpy).toHaveBeenCalledWith('idle');
  });

  it('registrationFailed: estado register_failed, SEM toast de erro (o ramal mostra) e re-tentativa agendada', () => {
    vi.useFakeTimers();
    try {
      const client = new SipClient({
        wsUri: 'wss://sip.nvoip.com.br:7443/ws',
        sipDomain: 'sip.nvoip.com.br',
        username: '1234567',
        password: 'abc123',
      });
      const stateSpy = vi.fn();
      const errorSpy = vi.fn();
      const ramalSpy = vi.fn();
      client.on('stateChange', stateSpy);
      client.on('error', errorSpy);
      client.on('ramal', ramalSpy);

      const failedHandler = uaMock.on.mock.calls.find((c) => c[0] === 'registrationFailed')?.[1];
      expect(failedHandler).toBeDefined();

      failedHandler({ cause: 'Request Timeout' });

      expect(stateSpy).toHaveBeenCalledWith('register_failed');
      expect(errorSpy).not.toHaveBeenCalled();
      expect(ramalSpy).toHaveBeenLastCalledWith(expect.objectContaining({ status: 'offline', causa: 'Request Timeout' }));
      expect(ramalSpy.mock.calls.at(-1)?.[0].proximaTentativaEm).toEqual(expect.any(Number));
    } finally {
      vi.useRealTimers();
    }
  });
});

describe('SipClient — outbound call', () => {
  beforeEach(() => {
    vi.clearAllMocks();
    uaMock.isRegistered.mockReturnValue(true);
  });

  it('chama ua.call com SIP URI E.164 e estado vira "calling"', () => {
    const session = {
      on: vi.fn(),
      terminate: vi.fn(),
      connection: {
        getReceivers: vi.fn(() => [{ track: { kind: 'audio' } }]),
      },
    };
    uaMock.call.mockReturnValue(session);

    const client = new SipClient({
      wsUri: 'wss://sip.nvoip.com.br:7443/ws',
      sipDomain: 'sip.nvoip.com.br',
      username: '1234567',
      password: 'abc',
    });
    client.connect();
    const stateSpy = vi.fn();
    client.on('stateChange', stateSpy);

    const fakeMic = new MediaStream();
    client.makeCall('37999998888', fakeMic);

    expect(uaMock.call).toHaveBeenCalledWith(
      'sip:37999998888@sip.nvoip.com.br',
      expect.objectContaining({
        mediaStream: fakeMic,
        rtcOfferConstraints: { offerToReceiveAudio: true, offerToReceiveVideo: false },
      })
    );
    expect(stateSpy).toHaveBeenCalledWith('calling');
  });

  it('emite localStream antes de chamar ua.call (ordering invariant)', () => {
    const session = {
      on: vi.fn(),
      terminate: vi.fn(),
      connection: { getReceivers: vi.fn(() => []) },
    };
    uaMock.call.mockReturnValue(session);

    const client = new SipClient({
      wsUri: 'wss://sip.nvoip.com.br:7443/ws',
      sipDomain: 'sip.nvoip.com.br',
      username: '1234567',
      password: 'abc',
    });
    client.connect();

    const callOrder: string[] = [];
    client.on('localStream', () => callOrder.push('localStream'));
    uaMock.call.mockImplementation(() => {
      callOrder.push('ua.call');
      return session;
    });

    const fakeMic = new MediaStream();
    client.makeCall('3799999', fakeMic);

    expect(callOrder).toEqual(['localStream', 'ua.call']);
  });

  it('lança erro se chamada disparada sem REGISTER', () => {
    uaMock.isRegistered.mockReturnValue(false);
    const client = new SipClient({
      wsUri: 'wss://sip.nvoip.com.br:7443/ws',
      sipDomain: 'sip.nvoip.com.br',
      username: '1234567',
      password: 'abc',
    });

    expect(() => client.makeCall('3799999', new MediaStream()))
      .toThrow(/not registered/i);
  });
});

describe('SipClient — hangUp cleanup', () => {
  beforeEach(() => {
    vi.clearAllMocks();
    uaMock.isRegistered.mockReturnValue(true);
  });

  it('hangUp chama session.terminate e para tracks do localStream', () => {
    const session = { on: vi.fn(), terminate: vi.fn(), connection: { getReceivers: () => [] } };
    uaMock.call.mockReturnValue(session);

    const client = new SipClient({
      wsUri: 'wss://sip.nvoip.com.br:7443/ws',
      sipDomain: 'sip.nvoip.com.br',
      username: '1234567',
      password: 'abc',
    });
    client.connect();
    const stopMock = vi.fn();
    const micStream = { getTracks: () => [{ stop: stopMock, kind: 'audio' }] } as unknown as MediaStream;
    client.makeCall('3799', micStream);

    client.hangUp();

    expect(session.terminate).toHaveBeenCalled();
    expect(stopMock).toHaveBeenCalled();
  });

  it('hangUp em estado idle é noop seguro', () => {
    const client = new SipClient({
      wsUri: 'wss://sip.nvoip.com.br:7443/ws',
      sipDomain: 'sip.nvoip.com.br',
      username: '1234567',
      password: 'abc',
    });
    expect(() => client.hangUp()).not.toThrow();
  });
});

// Incidente 2026-06-09 (Regina): eventos de REGISTRO compartilhavam a state machine
// da CHAMADA — um 'unregistered' (queda do WSS / re-REGISTER falho) no meio da
// conversa estampava o estado pra 'idle', a UI desmontava o <audio> e a vendedora
// parava de ouvir, enquanto a sessão SIP + mic continuavam vivos (cliente seguia
// ouvindo ela). Estes testes garantem que registro NUNCA mexe no estado da chamada.
describe('SipClient — eventos de registro durante chamada ativa (anti-stomp)', () => {
  const cfg = {
    wsUri: 'wss://sip.nvoip.com.br:7443/ws',
    sipDomain: 'sip.nvoip.com.br',
    username: '1234567',
    password: 'abc',
  };

  beforeEach(() => {
    vi.clearAllMocks();
    uaMock.isRegistered.mockReturnValue(true);
  });

  const uaHandler = (name: string) =>
    uaMock.on.mock.calls.find((c) => c[0] === name)?.[1];

  function setupEstablishedCall() {
    const session = {
      on: vi.fn(),
      terminate: vi.fn(),
      connection: { getReceivers: vi.fn(() => []) },
    };
    uaMock.call.mockReturnValue(session);
    const client = new SipClient(cfg);
    client.connect();
    const states: string[] = [];
    client.on('stateChange', (s) => states.push(s));
    const errorSpy = vi.fn();
    client.on('error', errorSpy);
    const stopMock = vi.fn();
    const mic = { getTracks: () => [{ kind: 'audio', stop: stopMock }] } as unknown as MediaStream;
    client.makeCall('37999998888', mic);
    const accepted = session.on.mock.calls.find((c) => c[0] === 'accepted')?.[1];
    accepted();
    expect(states.at(-1)).toBe('established');
    return { client, session, states, errorSpy, stopMock };
  }

  it("'unregistered' no meio da chamada NÃO derruba o estado pra idle", () => {
    const { states } = setupEstablishedCall();
    uaHandler('unregistered')();
    expect(states.at(-1)).toBe('established');
    expect(states).not.toContain('idle');
  });

  it("'registered' (re-REGISTER pós-reconexão) no meio da chamada não mexe no estado", () => {
    const { states } = setupEstablishedCall();
    uaHandler('registered')();
    expect(states.at(-1)).toBe('established');
  });

  it("'registrationFailed' no meio da chamada não estampa estado nem emite error", () => {
    const { states, errorSpy } = setupEstablishedCall();
    uaHandler('registrationFailed')({ cause: 'Connection Error' });
    expect(states.at(-1)).toBe('established');
    expect(errorSpy).not.toHaveBeenCalled();
  });

  it('eventos de registro voltam ao normal depois do hangUp', () => {
    const { client, states } = setupEstablishedCall();
    client.hangUp();
    uaHandler('unregistered')();
    expect(states.at(-1)).toBe('idle');
  });
});

describe('SipClient — duração não vaza entre chamadas', () => {
  beforeEach(() => {
    vi.clearAllMocks();
    uaMock.isRegistered.mockReturnValue(true);
  });

  // Incidente 2026-06-09: rediscagens NÃO atendidas eram logadas como 'ended' com
  // duração fantasma (130s/155s) medida do accept da chamada ANTERIOR.
  it('getCallDurationSeconds zera ao iniciar nova chamada (sem accept ainda)', () => {
    const session = { on: vi.fn(), terminate: vi.fn(), connection: { getReceivers: () => [] } };
    uaMock.call.mockReturnValue(session);
    const client = new SipClient({
      wsUri: 'wss://sip.nvoip.com.br:7443/ws',
      sipDomain: 'sip.nvoip.com.br',
      username: '1234567',
      password: 'abc',
    });
    client.connect();

    const nowSpy = vi.spyOn(Date, 'now').mockReturnValue(1_000_000);
    const mic = { getTracks: () => [{ kind: 'audio', stop: vi.fn() }] } as unknown as MediaStream;
    client.makeCall('37999998888', mic);
    session.on.mock.calls.find((c) => c[0] === 'accepted')?.[1]();

    nowSpy.mockReturnValue(1_130_000); // +130s de conversa
    expect(client.getCallDurationSeconds()).toBe(130);
    client.hangUp();

    // Nova chamada, ainda NÃO atendida: duração deve ser 0, não 130
    client.makeCall('37999998888', mic);
    expect(client.getCallDurationSeconds()).toBe(0);
    nowSpy.mockRestore();
  });
});

describe('SipClient — fim remoto libera recursos da chamada', () => {
  beforeEach(() => {
    vi.clearAllMocks();
    uaMock.isRegistered.mockReturnValue(true);
  });

  function setupCall() {
    const session = {
      on: vi.fn(),
      terminate: vi.fn(),
      connection: { getReceivers: vi.fn(() => []) },
    };
    uaMock.call.mockReturnValue(session);
    const client = new SipClient({
      wsUri: 'wss://sip.nvoip.com.br:7443/ws',
      sipDomain: 'sip.nvoip.com.br',
      username: '1234567',
      password: 'abc',
    });
    client.connect();
    const stopMock = vi.fn();
    const mic = { getTracks: () => [{ kind: 'audio', stop: stopMock }] } as unknown as MediaStream;
    client.makeCall('37999998888', mic);
    const fire = (ev: string, arg?: unknown) =>
      session.on.mock.calls.find((c) => c[0] === ev)?.[1](arg);
    return { client, fire, stopMock };
  }

  it("'ended' remoto (cliente desligou) para as tracks do stream da chamada", () => {
    const { fire, stopMock } = setupCall();
    fire('accepted');
    fire('ended');
    expect(stopMock).toHaveBeenCalled();
  });

  it("'failed' (não atendida/ocupado) também libera o stream", () => {
    const { fire, stopMock } = setupCall();
    fire('failed', { cause: 'Busy' });
    expect(stopMock).toHaveBeenCalled();
  });
});

describe('Fase 4 · PR 4.2 — causa classificada (A6) e relógio único (A8)', () => {
  beforeEach(() => {
    vi.clearAllMocks();
    uaMock.isRegistered.mockReturnValue(true);
  });

  function discar() {
    const session = { on: vi.fn(), terminate: vi.fn(), connection: { getReceivers: vi.fn(() => []) } };
    uaMock.call.mockReturnValue(session);
    const client = new SipClient({ wsUri: 'wss://x', sipDomain: 'd', username: 'u', password: 'p' });
    client.connect();
    const estados: string[] = [];
    const erros: string[] = [];
    client.on('stateChange', (s) => estados.push(s));
    client.on('error', (e) => erros.push(e.message));
    const mic = { getTracks: () => [{ kind: 'audio', stop: vi.fn() }] } as unknown as MediaStream;
    client.makeCall('37999998888', mic);
    const fire = (ev: string, arg?: unknown) => session.on.mock.calls.find((c) => c[0] === ev)?.[1](arg);
    return { client, fire, estados, erros };
  }

  it.each([
    ['Busy', 'busy'],
    ['No Answer', 'noanswer'],
    ['Request Timeout', 'noanswer'],
    ['Unavailable', 'noanswer'],
    ['Canceled', 'canceled'],
  ])("'failed' com causa %s → estado %s, SEM erro (desfecho, não falha)", (causa, esperado) => {
    const { client, fire, estados, erros } = discar();
    fire('failed', { cause: causa });
    expect(estados.at(-1)).toBe(esperado);
    expect(erros).toEqual([]);
    expect(client.getUltimaFalha()?.estado).toBe(esperado);
  });

  it("controle: causa desconhecida → 'failed' com mensagem em pt-BR (nunca o inglês \"Call failed\")", () => {
    const { fire, estados, erros } = discar();
    fire('failed', { cause: 'Internal Error' });
    expect(estados.at(-1)).toBe('failed');
    expect(erros).toEqual(['A ligação não completou (Internal Error).']);
  });

  it('nova discagem zera a falha da anterior', () => {
    const { client, fire } = discar();
    fire('failed', { cause: 'Busy' });
    client.makeCall('37999998888', { getTracks: () => [] } as unknown as MediaStream);
    expect(client.getUltimaFalha()).toBeNull();
  });

  it('getConversa: sem accept não há conversa (nunca 0 fabricado)', () => {
    const { client } = discar();
    expect(client.getConversa()).toEqual({ aceita: false, inicioMs: null, fimMs: null, duracaoSegundos: null });
  });

  it('fecharRelogio congela o fim: o 1º fim vence e a duração não cresce depois', () => {
    const nowSpy = vi.spyOn(Date, 'now').mockReturnValue(1_000_000);
    try {
      const { client, fire } = discar();
      fire('accepted');
      nowSpy.mockReturnValue(1_042_000);
      client.fecharRelogio();
      nowSpy.mockReturnValue(1_050_000);
      client.hangUp(); // 2º fim: não move o relógio
      expect(client.getConversa()).toEqual({ aceita: true, inicioMs: 1_000_000, fimMs: 1_042_000, duracaoSegundos: 42 });
      expect(client.getCallDurationSeconds()).toBe(42);
    } finally {
      nowSpy.mockRestore();
    }
  });

  it('fim remoto marca o fim no mesmo instante do ended', () => {
    const nowSpy = vi.spyOn(Date, 'now').mockReturnValue(2_000_000);
    try {
      const { client, fire } = discar();
      fire('accepted');
      nowSpy.mockReturnValue(2_010_000);
      fire('ended');
      nowSpy.mockReturnValue(2_090_000);
      expect(client.getConversa().fimMs).toBe(2_010_000);
      expect(client.getConversa().duracaoSegundos).toBe(10);
    } finally {
      nowSpy.mockRestore();
    }
  });
});

describe('SipClient — queda do WebSocket SIP (sinalização)', () => {
  beforeEach(() => {
    vi.clearAllMocks();
    uaMock.isRegistered.mockReturnValue(true);
  });

  const uaHandler = (name: string) =>
    uaMock.on.mock.calls.find((c) => c[0] === name)?.[1];

  it("avisa (error) quando o WSS cai DURANTE uma chamada ativa", () => {
    const session = { on: vi.fn(), terminate: vi.fn(), connection: { getReceivers: () => [] } };
    uaMock.call.mockReturnValue(session);
    const client = new SipClient({
      wsUri: 'wss://sip.nvoip.com.br:7443/ws',
      sipDomain: 'sip.nvoip.com.br',
      username: '1234567',
      password: 'abc',
    });
    client.connect();
    const errorSpy = vi.fn();
    client.on('error', errorSpy);
    const mic = { getTracks: () => [{ kind: 'audio', stop: vi.fn() }] } as unknown as MediaStream;
    client.makeCall('37999998888', mic);

    const disconnected = uaHandler('disconnected');
    expect(disconnected).toBeDefined();
    disconnected!();

    expect(errorSpy).toHaveBeenCalledTimes(1);
    expect(errorSpy.mock.calls[0][0].message).toMatch(/conexão sip caiu/i);
  });

  it("'disconnected' SEM chamada ativa não emite error (reconexão silenciosa)", () => {
    const client = new SipClient({
      wsUri: 'wss://sip.nvoip.com.br:7443/ws',
      sipDomain: 'sip.nvoip.com.br',
      username: '1234567',
      password: 'abc',
    });
    client.connect();
    const errorSpy = vi.fn();
    client.on('error', errorSpy);

    uaHandler('disconnected')?.();

    expect(errorSpy).not.toHaveBeenCalled();
  });
});

describe('SipClient — keepalive de registro (anti idle-timeout do WSS)', () => {
  beforeEach(() => {
    vi.clearAllMocks();
  });

  // Durante chamada estabelecida ZERO tráfego SIP flui; com o register_expires
  // default do JsSIP (600s) o 1º re-REGISTER só viria aos ~5-9min — middlebox com
  // idle-timeout de ~100-120s matava o socket aos ~2min de conversa.
  it('configura register_expires curto (90s) pra manter o WSS vivo', () => {
    new SipClient({
      wsUri: 'wss://sip.nvoip.com.br:7443/ws',
      sipDomain: 'sip.nvoip.com.br',
      username: '1234567',
      password: 'abc',
    });
    expect(JsSIP.UA).toHaveBeenCalledWith(
      expect.objectContaining({ register_expires: 90 })
    );
  });
});

describe('SipClient — mute control', () => {
  beforeEach(() => {
    vi.clearAllMocks();
    uaMock.isRegistered.mockReturnValue(true);
  });

  it('mute() desabilita todas as audio tracks do localStream', () => {
    const session = { on: vi.fn(), terminate: vi.fn(), connection: { getReceivers: () => [] } };
    uaMock.call.mockReturnValue(session);

    const client = new SipClient({
      wsUri: 'wss://app.nvoip.com.br:7443',
      sipDomain: '54.233.253.44',
      username: '137973001',
      password: 'pw',
    });
    client.connect();

    const track1 = { kind: 'audio', enabled: true };
    const track2 = { kind: 'audio', enabled: true };
    const micStream = { getTracks: () => [track1, track2] } as unknown as MediaStream;

    client.makeCall('3799', micStream);
    expect(client.isMuted()).toBe(false);

    client.mute();
    expect(track1.enabled).toBe(false);
    expect(track2.enabled).toBe(false);
    expect(client.isMuted()).toBe(true);
  });

  it('unmute() reabilita todas as audio tracks', () => {
    const session = { on: vi.fn(), terminate: vi.fn(), connection: { getReceivers: () => [] } };
    uaMock.call.mockReturnValue(session);

    const client = new SipClient({
      wsUri: 'wss://app.nvoip.com.br:7443',
      sipDomain: '54.233.253.44',
      username: '137973001',
      password: 'pw',
    });
    client.connect();

    const track = { kind: 'audio', enabled: true };
    const micStream = { getTracks: () => [track] } as unknown as MediaStream;
    client.makeCall('3799', micStream);
    client.mute();

    client.unmute();
    expect(track.enabled).toBe(true);
    expect(client.isMuted()).toBe(false);
  });

  it('mute() sem chamada ativa é noop seguro', () => {
    const client = new SipClient({
      wsUri: 'wss://app.nvoip.com.br:7443',
      sipDomain: '54.233.253.44',
      username: '137973001',
      password: 'pw',
    });
    expect(() => client.mute()).not.toThrow();
    expect(client.isMuted()).toBe(false);
  });

  it('hangUp() reseta muted pra false', () => {
    const session = { on: vi.fn(), terminate: vi.fn(), connection: { getReceivers: () => [] } };
    uaMock.call.mockReturnValue(session);

    const client = new SipClient({
      wsUri: 'wss://app.nvoip.com.br:7443',
      sipDomain: '54.233.253.44',
      username: '137973001',
      password: 'pw',
    });
    client.connect();
    const track = { kind: 'audio', enabled: true, stop: vi.fn() };
    const micStream = { getTracks: () => [track] } as unknown as MediaStream;
    client.makeCall('3799', micStream);
    client.mute();
    expect(client.isMuted()).toBe(true);

    client.hangUp();
    expect(client.isMuted()).toBe(false);
  });
});

// ───────────────────────── Fase 4 (plano 2026-12-12-telefonia-fase-4-robustez) ─────────────────────────

const cfgF4 = { wsUri: 'wss://x/ws', sipDomain: 'sip.nvoip.com.br', username: '1', password: 'p' };
const uaH = (name: string) => uaMock.on.mock.calls.find((c) => c[0] === name)?.[1];

function entranteFake(id: string) {
  const handlers: Record<string, (...a: unknown[]) => void> = {};
  return {
    id,
    remote_identity: { uri: { user: '37977776666' }, display_name: null },
    on: vi.fn((ev: string, fn: (...a: unknown[]) => void) => { handlers[ev] = fn; }),
    terminate: vi.fn(function (this: unknown) { handlers.failed?.({ originator: 'local' }); }),
    answer: vi.fn(),
    connection: undefined as unknown,
    disparar: (ev: string, ...a: unknown[]) => handlers[ev]?.(...a),
  };
}

describe('Fase 4 · E5 — ramal com re-registro e backoff', () => {
  beforeEach(() => {
    vi.clearAllMocks();
    vi.useFakeTimers();
  });
  afterEach(() => vi.useRealTimers());

  it('registrationFailed re-tenta ua.register com backoff dobrando (2s, 4s) e zera no registered', () => {
    const client = new SipClient(cfgF4);
    const ramal = vi.fn();
    client.on('ramal', ramal);
    const falhou = uaH('registrationFailed');

    falhou({ cause: 'Request Timeout' });
    vi.advanceTimersByTime(1_999);
    expect(uaMock.register).not.toHaveBeenCalled();
    vi.advanceTimersByTime(1);
    expect(uaMock.register).toHaveBeenCalledTimes(1);

    falhou({ cause: 'Request Timeout' });
    vi.advanceTimersByTime(3_999);
    expect(uaMock.register).toHaveBeenCalledTimes(1);
    vi.advanceTimersByTime(1);
    expect(uaMock.register).toHaveBeenCalledTimes(2);

    uaH('registered')();
    expect(ramal).toHaveBeenLastCalledWith({ status: 'online', proximaTentativaEm: null, causa: null });
    falhou({ cause: 'Request Timeout' });
    vi.advanceTimersByTime(2_000);
    expect(uaMock.register).toHaveBeenCalledTimes(3); // voltou a 2s
  });

  it('backoff tem teto de 60s', () => {
    new SipClient(cfgF4);
    const falhou = uaH('registrationFailed');
    for (let i = 0; i < 10; i++) {
      falhou({ cause: 'Request Timeout' });
      vi.advanceTimersByTime(60_000);
    }
    const antes = uaMock.register.mock.calls.length;
    falhou({ cause: 'Request Timeout' });
    vi.advanceTimersByTime(59_999);
    expect(uaMock.register.mock.calls.length).toBe(antes);
    vi.advanceTimersByTime(1);
    expect(uaMock.register.mock.calls.length).toBe(antes + 1);
  });

  it('erro de autenticação NÃO re-tenta (senha errada não melhora); reconectar() manual tenta já', () => {
    const client = new SipClient(cfgF4);
    const ramal = vi.fn();
    client.on('ramal', ramal);
    uaH('registrationFailed')({ cause: 'Authentication Error' });
    vi.advanceTimersByTime(120_000);
    expect(uaMock.register).not.toHaveBeenCalled();
    expect(ramal).toHaveBeenLastCalledWith({ status: 'offline', proximaTentativaEm: null, causa: 'Authentication Error' });

    client.reconectar();
    expect(uaMock.register).toHaveBeenCalledTimes(1);
    expect(ramal).toHaveBeenLastCalledWith({ status: 'conectando', proximaTentativaEm: null, causa: null });
  });

  it('disconnect() cancela a re-tentativa agendada', () => {
    const client = new SipClient(cfgF4);
    uaH('registrationFailed')({ cause: 'Request Timeout' });
    client.disconnect();
    vi.advanceTimersByTime(60_000);
    expect(uaMock.register).not.toHaveBeenCalled();
  });
});

describe('Fase 4 · C3/C4 — entrante com id e trava única', () => {
  beforeEach(() => {
    vi.clearAllMocks();
    uaMock.isRegistered.mockReturnValue(true);
  });

  it('acceptIncoming recusa id diferente do pendente (nunca atende OUTRA sessão)', () => {
    const client = new SipClient(cfgF4);
    const s = entranteFake('sip-B');
    uaH('newRTCSession')({ originator: 'remote', session: s });
    const mic = { getTracks: () => [] } as unknown as MediaStream;
    expect(() => client.acceptIncoming(mic, 'sip-A')).toThrow('A chamada pendente não é a que está na tela');
    expect(s.answer).not.toHaveBeenCalled();
    client.acceptIncoming(mic, 'sip-B');
    expect(s.answer).toHaveBeenCalledTimes(1);
  });

  it('cliente desiste no toque → incomingClosed não atendida', () => {
    const client = new SipClient(cfgF4);
    const fechou = vi.fn();
    client.on('incomingClosed', fechou);
    const s = entranteFake('sip-A');
    uaH('newRTCSession')({ originator: 'remote', session: s });
    s.disparar('failed', { originator: 'remote' });
    expect(fechou).toHaveBeenCalledWith({ sipCallId: 'sip-A', answered: false, durationSeconds: 0 });
  });

  it('recusar NÃO emite incomingClosed (o failed local não se passa por "cliente desistiu")', () => {
    const client = new SipClient(cfgF4);
    const fechou = vi.fn();
    client.on('incomingClosed', fechou);
    const s = entranteFake('sip-A');
    uaH('newRTCSession')({ originator: 'remote', session: s });
    client.rejectIncoming();
    expect(s.terminate).toHaveBeenCalledWith({ status_code: 603, reason_phrase: 'Decline' });
    expect(fechou).not.toHaveBeenCalled();
  });

  it('slot reservado (saída em preparação) → entrante recebe 486 e não vira incomingCall', () => {
    const client = new SipClient(cfgF4);
    const entrou = vi.fn();
    client.on('incomingCall', entrou);
    client.reservarSlot(true);
    const s = entranteFake('sip-A');
    uaH('newRTCSession')({ originator: 'remote', session: s });
    expect(s.terminate).toHaveBeenCalledWith({ status_code: 486, reason_phrase: 'Busy Here' });
    expect(entrou).not.toHaveBeenCalled();
  });

  it('controle: slot livre → a entrante vira incomingCall', () => {
    const client = new SipClient(cfgF4);
    const entrou = vi.fn();
    client.on('incomingCall', entrou);
    client.reservarSlot(true);
    client.reservarSlot(false);
    uaH('newRTCSession')({ originator: 'remote', session: entranteFake('sip-A') });
    expect(entrou).toHaveBeenCalledTimes(1);
  });

  it('makeCall com entrante pendente lança (sem INVITE)', () => {
    const client = new SipClient(cfgF4);
    uaH('newRTCSession')({ originator: 'remote', session: entranteFake('sip-A') });
    const mic = { getTracks: () => [] } as unknown as MediaStream;
    expect(() => client.makeCall('37999998888', mic)).toThrow('Já existe uma ligação em curso ou uma entrante pendente');
    expect(uaMock.call).not.toHaveBeenCalled();
  });
});

describe('Fase 4 · C2 — faixa remota tardia', () => {
  beforeEach(() => {
    vi.clearAllMocks();
    uaMock.isRegistered.mockReturnValue(true);
  });

  it('faixa que chega DEPOIS do accepted vira remoteStream', () => {
    const MS = vi.fn().mockImplementation((tracks: unknown[]) => ({ tracks }));
    vi.stubGlobal('MediaStream', MS);
    try {
      let receivers: { track: { kind: string } }[] = [];
      const trackListeners: (() => void)[] = [];
      const pc = {
        getReceivers: vi.fn(() => receivers),
        addEventListener: vi.fn((ev: string, fn: () => void) => { if (ev === 'track') trackListeners.push(fn); }),
      };
      const handlers: Record<string, () => void> = {};
      const session = { on: vi.fn((ev: string, fn: () => void) => { handlers[ev] = fn; }), terminate: vi.fn(), connection: pc };
      uaMock.call.mockReturnValue(session);
      const client = new SipClient(cfgF4);
      const remoto = vi.fn();
      client.on('remoteStream', remoto);
      client.makeCall('37999998888', { getTracks: () => [] } as unknown as MediaStream);

      handlers.accepted();
      expect(remoto).not.toHaveBeenCalled(); // ainda sem faixa

      receivers = [{ track: { kind: 'audio' } }];
      trackListeners.forEach((fn) => fn());
      expect(remoto).toHaveBeenCalledTimes(1);
    } finally {
      vi.unstubAllGlobals();
    }
  });
});

describe('Fase 5 · E3 — enviarDtmf (teclado da ligação)', () => {
  beforeEach(() => {
    vi.clearAllMocks();
    uaMock.isRegistered.mockReturnValue(true);
  });

  function discar() {
    const session = {
      on: vi.fn(), terminate: vi.fn(), sendDTMF: vi.fn(),
      connection: { getReceivers: vi.fn(() => []) },
    };
    uaMock.call.mockReturnValue(session);
    const client = new SipClient({ wsUri: 'wss://x', sipDomain: 'd', username: 'u', password: 'p' });
    client.connect();
    const mic = { getTracks: () => [{ kind: 'audio', stop: vi.fn() }] } as unknown as MediaStream;
    client.makeCall('37999998888', mic);
    const fire = (ev: string, arg?: unknown) => session.on.mock.calls.find((c) => c[0] === ev)?.[1](arg);
    return { client, session, fire };
  }

  it('em ligação estabelecida manda UM tom e devolve true', () => {
    const { client, session, fire } = discar();
    fire('accepted');
    expect(client.enviarDtmf('2')).toBe(true);
    expect(session.sendDTMF).toHaveBeenCalledTimes(1);
    expect(session.sendDTMF.mock.calls[0][0]).toBe('2');
    expect(client.enviarDtmf('#')).toBe(true);
    expect(client.enviarDtmf('*')).toBe(true);
  });

  it('antes do accept (chamando) recusa: o tom cairia no toque', () => {
    const { client, session } = discar();
    expect(client.enviarDtmf('2')).toBe(false);
    expect(session.sendDTMF).not.toHaveBeenCalled();
  });

  it.each(['22', 'a', '', '*2'])('tom inválido %j recusa sem chamar o JsSIP', (tom) => {
    const { client, session, fire } = discar();
    fire('accepted');
    expect(client.enviarDtmf(tom)).toBe(false);
    expect(session.sendDTMF).not.toHaveBeenCalled();
  });

  it('JsSIP lança → devolve false, nunca propaga', () => {
    const { client, session, fire } = discar();
    fire('accepted');
    session.sendDTMF.mockImplementation(() => { throw new Error('INVALID_STATE'); });
    expect(client.enviarDtmf('5')).toBe(false);
  });

  it('sem sessão recusa', () => {
    const client = new SipClient({ wsUri: 'wss://x', sipDomain: 'd', username: 'u', password: 'p' });
    expect(client.enviarDtmf('1')).toBe(false);
  });
});

describe('SipClient — qualidade do áudio (Fase 6, G2)', () => {
  const statsAudio = (bytesRecebidos: number) => new Map<string, Record<string, unknown>>([
    ['o', { type: 'outbound-rtp', kind: 'audio', bytesSent: 5000, packetsSent: 50 }],
    ['i', { type: 'inbound-rtp', kind: 'audio', bytesReceived: bytesRecebidos, packetsReceived: 40, packetsLost: 1, jitter: 0.01 }],
  ]);

  function montar(getStats: () => Promise<unknown>) {
    const connection: Record<string, unknown> = { getReceivers: () => [], signalingState: 'stable', getStats: vi.fn(getStats) };
    const session = { on: vi.fn(), terminate: vi.fn(), connection };
    uaMock.call.mockReturnValue(session);
    const client = new SipClient({ wsUri: 'wss://x/ws', sipDomain: 'x', username: 'u', password: 'p' });
    client.connect();
    const mic = { getTracks: () => [{ kind: 'audio', stop: vi.fn() }] } as unknown as MediaStream;
    client.makeCall('37999998888', mic);
    const fire = (ev: string) => session.on.mock.calls.find((c) => c[0] === ev)?.[1]();
    return { client, connection, fire };
  }

  beforeEach(() => { vi.clearAllMocks(); vi.useFakeTimers(); uaMock.isRegistered.mockReturnValue(true); });
  afterEach(() => { vi.useRealTimers(); });

  it('amostra a cada intervalo durante a conversa e guarda a última, com o segundo da leitura', async () => {
    let bytes = 100;
    const { client, fire } = montar(async () => statsAudio(bytes));
    fire('accepted');
    expect(client.getQualidade()).toBeNull(); // em t=0 não lê: tudo seria 0
    await vi.advanceTimersByTimeAsync(5_000);
    expect(client.getQualidade()?.recebimento.bytes).toBe(100);
    bytes = 900;
    await vi.advanceTimersByTimeAsync(5_000);
    expect(client.getQualidade()).toMatchObject({ v: 1, aosSeg: 10, envio: { bytes: 5000 }, recebimento: { bytes: 900, jitterMs: 10 } });
  });

  it('o fim para a amostragem e a última amostra sobrevive ao hangUp', async () => {
    const { client, connection, fire } = montar(async () => statsAudio(300));
    fire('accepted');
    await vi.advanceTimersByTimeAsync(5_000);
    const timersAntes = vi.getTimerCount();
    client.hangUp();
    expect(vi.getTimerCount()).toBe(timersAntes - 1); // o intervalo da amostragem morreu com a ligação
    const chamadas = (connection.getStats as ReturnType<typeof vi.fn>).mock.calls.length;
    await vi.advanceTimersByTimeAsync(20_000);
    expect((connection.getStats as ReturnType<typeof vi.fn>).mock.calls.length).toBe(chamadas);
    expect(client.getQualidade()?.recebimento.bytes).toBe(300);
  });

  it('ligação mais curta que o intervalo: sem amostra (null), nunca zeros', async () => {
    const { client, fire } = montar(async () => statsAudio(300));
    fire('accepted');
    await vi.advanceTimersByTimeAsync(3_000);
    client.hangUp();
    await vi.advanceTimersByTimeAsync(10_000);
    expect(client.getQualidade()).toBeNull();
  });

  it('nova ligação zera a amostra da anterior', async () => {
    const { client, fire } = montar(async () => statsAudio(300));
    fire('accepted');
    await vi.advanceTimersByTimeAsync(5_000);
    client.hangUp();
    expect(client.getQualidade()).not.toBeNull();
    const mic = { getTracks: () => [{ kind: 'audio', stop: vi.fn() }] } as unknown as MediaStream;
    client.makeCall('37999998888', mic);
    expect(client.getQualidade()).toBeNull();
  });

  it('getStats que rejeita (PC fechando) não lança e mantém a amostra anterior', async () => {
    let falhar = false;
    const { client, fire } = montar(async () => { if (falhar) throw new Error('InvalidStateError'); return statsAudio(700); });
    fire('accepted');
    await vi.advanceTimersByTimeAsync(5_000);
    falhar = true;
    await vi.advanceTimersByTimeAsync(5_000);
    expect(client.getQualidade()?.recebimento.bytes).toBe(700);
  });
});
