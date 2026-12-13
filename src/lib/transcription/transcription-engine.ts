import { DeepgramClient } from '@/lib/transcription/deepgram-client';
import type { DeepgramConfig, TranscriptTurn, Speaker } from '@/lib/transcription/types';

interface EngineStartOptions {
  vendorStream: MediaStream;
  clientStream: MediaStream;
}

/** C7: quais canais estão com o socket aberto. "Ao vivo" só com os dois. */
export interface CanaisAbertos {
  vendedor: boolean;
  cliente: boolean;
}

type EngineEventMap = {
  turn: (turn: TranscriptTurn) => void;
  error: (err: Error) => void;
  canais: (c: CanaisAbertos) => void;
};

type EngineEventName = keyof EngineEventMap;

/** C7: quedas seguidas de um canal antes de desistir (cada uma espera o dobro: 1s, 2s, 4s, 8s). */
export const MAX_RECONEXOES = 4;
const ESPERA_BASE_MS = 1000;

interface Canal {
  speaker: Speaker;
  stream: MediaStream;
  client: DeepgramClient | null;
  recorder: MediaRecorder | null;
  aberto: boolean;
  quedas: number;
  timer: ReturnType<typeof setTimeout> | null;
}

/**
 * Orquestra 2 DeepgramClients (vendedor + cliente) e 2 MediaRecorders pra
 * capturar e transmitir áudio bidirecional em tempo real.
 *
 * Chunks de ~250ms (timeslice MediaRecorder) são enviados via WebSocket.
 * Transcripts vindos do Deepgram são emitidos como `TranscriptTurn` events.
 *
 * IMPORTANTE: cada turno tem um ID único client-side. Interim updates do mesmo
 * turno reutilizam o ID (consumer pode fazer Map<id, turn>). Final emit fecha
 * o turno (isFinal=true) — próximo interim cria turno novo.
 *
 * C7 (PR 4.3): canal que cai sem a gente pedir reabre com cliente E gravador novos (o pedaço seguinte
 * precisa do cabeçalho do container), com espera crescente e teto; `canais` diz quais estão abertos;
 * `encerrar()` descarrega o último trecho antes de fechar.
 */
export class TranscriptionEngine {
  private canais: Record<Speaker, Canal | null> = { vendedor: null, cliente: null };
  private parado = false;
  private listeners: { [K in EngineEventName]?: Array<EngineEventMap[K]> } = {};
  // Track current interim turn IDs per speaker (resetam após final)
  private currentTurnIds: { vendedor: string | null; cliente: string | null } = {
    vendedor: null,
    cliente: null,
  };
  // Track startedAt do turno corrente por speaker
  private currentTurnStartedAt: { vendedor: number | null; cliente: number | null } = {
    vendedor: null,
    cliente: null,
  };

  constructor(private config: DeepgramConfig) {}

  start(opts: EngineStartOptions): void {
    this.parado = false;
    this.canais.vendedor = this.novoCanal('vendedor', opts.vendorStream);
    this.canais.cliente = this.novoCanal('cliente', opts.clientStream);
    this.abrir(this.canais.vendedor);
    this.abrir(this.canais.cliente);
  }

  private novoCanal(speaker: Speaker, stream: MediaStream): Canal {
    return { speaker, stream, client: null, recorder: null, aberto: false, quedas: 0, timer: null };
  }

  private abrir(canal: Canal): void {
    const client = new DeepgramClient(this.config);
    canal.client = client;
    client.on('transcript', (data) => this.handleTranscript(data));
    // O erro do socket vem sempre seguido do close: quem decide é a queda (reconecta, e só desiste
    // depois do teto). Repassar o erro aqui marcava a transcrição como morta a cada oscilação.
    client.on('open', () => {
      if (canal.client !== client) return;
      canal.aberto = true;
      canal.quedas = 0;
      this.emitirCanais();
    });
    client.on('close', ({ esperado }) => {
      if (canal.client !== client) return;
      canal.aberto = false;
      this.emitirCanais();
      if (!esperado && !this.parado) this.reconectar(canal);
    });
    client.connect(canal.speaker);

    const recorder = new MediaRecorder(canal.stream, { mimeType: 'audio/webm;codecs=opus' });
    canal.recorder = recorder;
    recorder.ondataavailable = (ev) => {
      if (ev.data.size > 0) client.sendAudio(ev.data);
    };
    recorder.start(250);
  }

  private reconectar(canal: Canal): void {
    const velho = canal.recorder;
    canal.recorder = null;
    canal.client = null;
    if (velho) {
      velho.ondataavailable = null;
      try { velho.stop(); } catch { /* noop */ }
    }
    if (canal.quedas >= MAX_RECONEXOES) {
      this.emit('error', new Error(`A transcrição do canal do ${canal.speaker} caiu e não voltou.`));
      return;
    }
    const espera = ESPERA_BASE_MS * 2 ** canal.quedas;
    canal.quedas += 1;
    canal.timer = setTimeout(() => {
      canal.timer = null;
      if (!this.parado) this.abrir(canal);
    }, espera);
  }

  private emitirCanais(): void {
    this.emit('canais', {
      vendedor: this.canais.vendedor?.aberto ?? false,
      cliente: this.canais.cliente?.aberto ?? false,
    });
  }

  /** Fechamento IMEDIATO: descarta o último trecho. Para o fim da ligação, `encerrar()`. */
  stop(): void {
    this.parado = true;
    for (const canal of [this.canais.vendedor, this.canais.cliente]) {
      if (!canal) continue;
      if (canal.timer) clearTimeout(canal.timer);
      try { canal.recorder?.stop(); } catch { /* noop */ }
      canal.client?.close();
    }
    this.canais = { vendedor: null, cliente: null };
    this.currentTurnIds = { vendedor: null, cliente: null };
    this.currentTurnStartedAt = { vendedor: null, cliente: null };
  }

  /**
   * C7 — fim GRACIOSO: para cada canal, o gravador entrega o último pedaço (o `stop` do MediaRecorder
   * dispara `dataavailable` e só depois `stop`), o pedaço vai ao Deepgram e o cliente fecha esperando os
   * finais. Antes o socket fechava junto com o gravador e as últimas palavras sumiam. Nunca trava: o
   * cliente tem timeout próprio.
   */
  async encerrar(): Promise<void> {
    this.parado = true;
    const canais = [this.canais.vendedor, this.canais.cliente].filter((c): c is Canal => !!c);
    this.canais = { vendedor: null, cliente: null };
    await Promise.all(canais.map((canal) => this.descarregar(canal)));
    this.currentTurnIds = { vendedor: null, cliente: null };
    this.currentTurnStartedAt = { vendedor: null, cliente: null };
  }

  private async descarregar(canal: Canal): Promise<void> {
    if (canal.timer) clearTimeout(canal.timer);
    const { recorder, client } = canal;
    if (recorder && recorder.state !== 'inactive') {
      await new Promise<void>((resolve) => {
        const teto = setTimeout(resolve, 1000);
        recorder.onstop = () => { clearTimeout(teto); resolve(); };
        try { recorder.stop(); } catch { clearTimeout(teto); resolve(); }
      });
    }
    await client?.encerrar();
  }

  on<K extends EngineEventName>(event: K, handler: EngineEventMap[K]): void {
    // eslint-disable-next-line @typescript-eslint/no-explicit-any
    (this.listeners[event] ??= [] as any).push(handler);
  }

  private handleTranscript(data: { speaker: Speaker; text: string; isFinal: boolean }): void {
    const now = Date.now();
    let id = this.currentTurnIds[data.speaker];
    let startedAt = this.currentTurnStartedAt[data.speaker];
    if (!id || !startedAt) {
      id = `${data.speaker}-${now}-${Math.random().toString(36).slice(2, 8)}`;
      startedAt = now;
      this.currentTurnIds[data.speaker] = id;
      this.currentTurnStartedAt[data.speaker] = startedAt;
    }

    const turn: TranscriptTurn = {
      id,
      speaker: data.speaker,
      text: data.text,
      isFinal: data.isFinal,
      startedAt,
      endedAt: data.isFinal ? now : null,
    };

    this.emit('turn', turn);

    if (data.isFinal) {
      this.currentTurnIds[data.speaker] = null;
      this.currentTurnStartedAt[data.speaker] = null;
    }
  }

  private emit<K extends EngineEventName>(event: K, ...args: Parameters<EngineEventMap[K]>): void {
    const arr = this.listeners[event];
    if (!arr) return;
    // eslint-disable-next-line @typescript-eslint/no-explicit-any
    for (const fn of arr) (fn as any)(...args);
  }
}
