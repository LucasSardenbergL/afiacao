/**
 * @vitest-environment jsdom
 *
 * C7 (PR 4.3) no motor: reconecta o canal que caiu, avisa quais canais estão abertos ("ao vivo" só com
 * os dois) e, no fim, descarrega o último trecho de áudio antes de fechar.
 */
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';

type Handlers = Record<string, ((d?: unknown) => void)[]>;
interface FakeCliente {
  speaker: string;
  handlers: Handlers;
  enviados: unknown[];
  encerrar: ReturnType<typeof vi.fn>;
  close: ReturnType<typeof vi.fn>;
  emit: (ev: string, d?: unknown) => void;
}

const { clientes } = vi.hoisted(() => ({ clientes: [] as FakeCliente[] }));

vi.mock('@/lib/transcription/deepgram-client', () => ({
  DeepgramClient: vi.fn().mockImplementation(() => {
    const c: FakeCliente = {
      speaker: '',
      handlers: {},
      enviados: [],
      encerrar: vi.fn(async () => {}),
      close: vi.fn(),
      emit: (ev, d) => { for (const h of c.handlers[ev] ?? []) h(d); },
    };
    clientes.push(c);
    return {
      connect: (s: string) => { c.speaker = s; },
      sendAudio: (d: unknown) => c.enviados.push(d),
      close: c.close,
      encerrar: c.encerrar,
      on: (ev: string, h: (d?: unknown) => void) => { (c.handlers[ev] ??= []).push(h); },
    };
  }),
}));

class FakeRecorder {
  static instancias: FakeRecorder[] = [];
  state = 'inactive';
  ondataavailable: ((ev: { data: { size: number; id: string } }) => void) | null = null;
  onstop: (() => void) | null = null;
  constructor(public stream: unknown) { FakeRecorder.instancias.push(this); }
  start() { this.state = 'recording'; }
  // MediaRecorder real: o stop entrega o ÚLTIMO pedaço (dataavailable) e só depois dispara 'stop'.
  stop() {
    if (this.state === 'inactive') return;
    this.state = 'inactive';
    queueMicrotask(() => {
      this.ondataavailable?.({ data: { size: 10, id: 'ultimo' } });
      this.onstop?.();
    });
  }
}

import { TranscriptionEngine } from './transcription-engine';

const vend = { id: 'v' } as unknown as MediaStream;
const cli = { id: 'c' } as unknown as MediaStream;

beforeEach(() => {
  clientes.length = 0;
  FakeRecorder.instancias = [];
  vi.stubGlobal('MediaRecorder', FakeRecorder);
  vi.useFakeTimers();
});
afterEach(() => {
  vi.useRealTimers();
  vi.unstubAllGlobals();
});

function ligar() {
  const e = new TranscriptionEngine({ apiKey: 'k' });
  const canais: { vendedor: boolean; cliente: boolean }[] = [];
  const erros: string[] = [];
  e.on('canais', (c) => canais.push(c));
  e.on('error', (err) => erros.push(err.message));
  e.start({ vendorStream: vend, clientStream: cli });
  const [v, c] = clientes;
  return { e, v, c, canais, erros };
}

describe('canais abertos', () => {
  it('só os dois abertos contam como ao vivo; um aberto é parcial', () => {
    const { v, c, canais } = ligar();
    v.emit('open');
    expect(canais.at(-1)).toEqual({ vendedor: true, cliente: false });
    c.emit('open');
    expect(canais.at(-1)).toEqual({ vendedor: true, cliente: true });
  });
});

describe('reconexão', () => {
  it('canal do cliente cai sem a gente pedir → reabre com cliente E gravador novos', async () => {
    const { v, c, canais } = ligar();
    v.emit('open'); c.emit('open');
    c.emit('close', { esperado: false });
    expect(canais.at(-1)).toEqual({ vendedor: true, cliente: false });
    expect(clientes).toHaveLength(2);
    await vi.advanceTimersByTimeAsync(1000);
    expect(clientes).toHaveLength(3);
    expect(clientes[2].speaker).toBe('cliente');
    // Gravador novo: o pedaço de áudio seguinte precisa do cabeçalho do container (webm).
    expect(FakeRecorder.instancias).toHaveLength(3);
    expect(FakeRecorder.instancias[2].stream).toBe(cli);
    expect(FakeRecorder.instancias[2].state).toBe('recording');
  });

  it('controle: close esperado (fomos nós) não reconecta', async () => {
    const { c } = ligar();
    c.emit('open');
    c.emit('close', { esperado: true });
    await vi.advanceTimersByTimeAsync(60_000);
    expect(clientes).toHaveLength(2);
  });

  it('desiste depois de N quedas seguidas e avisa erro (nunca reconecta para sempre)', async () => {
    const { erros } = ligar();
    for (let i = 0; i < 10; i++) {
      clientes[clientes.length - 1].emit('close', { esperado: false });
      await vi.advanceTimersByTimeAsync(60_000);
    }
    expect(erros).toContain('A transcrição do canal do cliente caiu e não voltou.');
    expect(clientes.length).toBeLessThan(10);
  });

  it('motor parado não reconecta', async () => {
    const { e, c } = ligar();
    e.stop();
    c.emit('close', { esperado: false });
    await vi.advanceTimersByTimeAsync(60_000);
    expect(clientes).toHaveLength(2);
  });
});

describe('encerrar — descarga do último trecho', () => {
  it('o último pedaço do gravador vai ao Deepgram ANTES do encerrar gracioso', async () => {
    const { e, v, c } = ligar();
    const fim = e.encerrar();
    await vi.runAllTimersAsync();
    await fim;
    expect(v.enviados).toContainEqual({ size: 10, id: 'ultimo' });
    expect(c.enviados).toContainEqual({ size: 10, id: 'ultimo' });
    expect(v.encerrar).toHaveBeenCalled();
    expect(c.encerrar).toHaveBeenCalled();
    expect(v.close).not.toHaveBeenCalled();
  });

  it('os finais que chegam durante a descarga ainda viram turno', async () => {
    const { e, c } = ligar();
    const turnos: string[] = [];
    e.on('turn', (t) => turnos.push(t.text));
    c.encerrar.mockImplementationOnce(async () => {
      c.emit('transcript', { speaker: 'cliente', text: 'pode mandar', isFinal: true });
    });
    const fim = e.encerrar();
    await vi.runAllTimersAsync();
    await fim;
    expect(turnos).toEqual(['pode mandar']);
  });
});
