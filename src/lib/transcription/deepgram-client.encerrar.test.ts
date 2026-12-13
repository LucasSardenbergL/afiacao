/**
 * @vitest-environment jsdom
 *
 * C7 (plano 2026-12-12-telefonia-fase-4-robustez, PR 4.3): o fim da transcrição não pode cortar as
 * últimas palavras. Antes o `close()` mandava `CloseStream` e fechava o socket NA MESMA hora — os
 * resultados finais que o Deepgram devolve depois do `CloseStream` nunca chegavam.
 */
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { DeepgramClient } from './deepgram-client';

class FakeWS {
  static instancias: FakeWS[] = [];
  readyState = 0;
  enviados: unknown[] = [];
  fechadoPeloCliente = false;
  onopen: (() => void) | null = null;
  onmessage: ((ev: { data: string }) => void) | null = null;
  onerror: (() => void) | null = null;
  onclose: (() => void) | null = null;
  constructor(public url: string) { FakeWS.instancias.push(this); }
  send(d: unknown) { this.enviados.push(d); }
  close() { this.fechadoPeloCliente = true; this.readyState = 3; this.onclose?.(); }
  // helpers do teste
  abrir() { this.readyState = 1; this.onopen?.(); }
  servidorFecha() { this.readyState = 3; this.onclose?.(); }
  final(texto: string) {
    this.onmessage?.({ data: JSON.stringify({ type: 'Results', is_final: true, channel: { alternatives: [{ transcript: texto }] } }) });
  }
}

beforeEach(() => {
  FakeWS.instancias = [];
  vi.stubGlobal('WebSocket', FakeWS);
  vi.useFakeTimers();
});
afterEach(() => {
  vi.useRealTimers();
  vi.unstubAllGlobals();
});

function cliente() {
  const c = new DeepgramClient({ apiKey: 'k' });
  const textos: string[] = [];
  const fechamentos: boolean[] = [];
  c.on('transcript', (t) => textos.push(t.text));
  c.on('close', (info) => fechamentos.push(info.esperado));
  c.connect('cliente');
  return { c, ws: FakeWS.instancias[FakeWS.instancias.length - 1], textos, fechamentos };
}

describe('DeepgramClient.encerrar — descarga graciosa', () => {
  it('manda CloseStream e ESPERA o servidor fechar: o final que chega depois ainda é entregue', async () => {
    const { c, ws, textos } = cliente();
    ws.abrir();
    const fim = c.encerrar();
    expect(ws.enviados).toContainEqual(JSON.stringify({ type: 'CloseStream' }));
    expect(ws.fechadoPeloCliente).toBe(false); // não derruba o socket na hora
    ws.final('obrigado, até amanhã');
    ws.servidorFecha();
    await fim;
    expect(textos).toEqual(['obrigado, até amanhã']);
  });

  it('servidor mudo: força o fechamento no timeout (o fim nunca trava)', async () => {
    const { c, ws } = cliente();
    ws.abrir();
    const fim = c.encerrar(1000);
    await vi.advanceTimersByTimeAsync(1000);
    await fim;
    expect(ws.fechadoPeloCliente).toBe(true);
  });

  it('encerrar com o socket ainda abrindo: o áudio pendente sai antes do CloseStream', async () => {
    const { c, ws } = cliente();
    c.sendAudio('ultimo-pedaco' as unknown as Blob);
    const fim = c.encerrar();
    ws.abrir();
    expect(ws.enviados).toEqual(['ultimo-pedaco', JSON.stringify({ type: 'CloseStream' })]);
    ws.servidorFecha();
    await fim;
  });

  it('o close pedido por nós sai como esperado; a queda do servidor, não', () => {
    const a = cliente();
    a.ws.abrir();
    a.ws.servidorFecha();
    expect(a.fechamentos).toEqual([false]);

    const b = cliente();
    b.ws.abrir();
    b.c.close();
    expect(b.fechamentos).toEqual([true]);
  });
});
