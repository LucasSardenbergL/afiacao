import { describe, it, expect, vi, beforeEach } from 'vitest';
import { renderHook, act, waitFor } from '@testing-library/react';

const { engineMock, invokeMock } = vi.hoisted(() => {
  const handlers: Record<string, ((data: unknown) => void)[]> = {};
  return {
    engineMock: {
      TranscriptionEngine: vi.fn().mockImplementation(() => ({
        // C7: o status só vira 'active' com os dois canais abertos — o duble abre os dois no start.
        start: vi.fn(() => {
          for (const h of handlers['canais'] ?? []) h({ vendedor: true, cliente: true });
        }),
        stop: vi.fn(),
        encerrar: vi.fn(async () => {}),
        on: vi.fn((event: string, handler: (data: unknown) => void) => {
          (handlers[event] ??= []).push(handler);
        }),
        _trigger: (event: string, data: unknown) => {
          for (const h of handlers[event] ?? []) h(data);
        },
      })),
      _handlers: handlers,
    },
    invokeMock: vi.fn(),
  };
});

vi.mock('@/lib/transcription/transcription-engine', () => ({
  TranscriptionEngine: engineMock.TranscriptionEngine,
}));

vi.mock('@/lib/invoke-function', () => ({
  invokeFunction: invokeMock,
}));

import { useTranscription } from '../useTranscription';

beforeEach(() => {
  vi.clearAllMocks();
  Object.keys(engineMock._handlers).forEach((k) => delete engineMock._handlers[k]);
  invokeMock.mockResolvedValue({ key: 'temp_key_abc', expiresAt: '2026-12-31T00:00:00Z' });
});

describe('useTranscription', () => {
  it('estado inicial é idle, turns vazio', () => {
    const { result } = renderHook(() =>
      useTranscription({ vendorStream: null, clientStream: null, enabled: false })
    );
    expect(result.current.status).toBe('idle');
    expect(result.current.turns).toEqual([]);
  });

  it('quando enabled+streams disponíveis: fetcha token e inicia engine', async () => {
    const { result } = renderHook(() =>
      useTranscription({
        vendorStream: new MediaStream(),
        clientStream: new MediaStream(),
        enabled: true,
      })
    );

    await waitFor(() => expect(invokeMock).toHaveBeenCalledWith('deepgram-token', {}));
    await waitFor(() => expect(engineMock.TranscriptionEngine).toHaveBeenCalled());
    await waitFor(() => expect(result.current.status).toBe('active'));
  });

  it('eventos turn do engine atualizam turns array', async () => {
    const { result } = renderHook(() =>
      useTranscription({
        vendorStream: new MediaStream(),
        clientStream: new MediaStream(),
        enabled: true,
      })
    );

    await waitFor(() => expect(result.current.status).toBe('active'));

    act(() => {
      const handlers = engineMock._handlers['turn'] ?? [];
      handlers[0]?.({
        id: 'vendedor-1',
        speaker: 'vendedor',
        text: 'olá',
        isFinal: false,
        startedAt: Date.now(),
        endedAt: null,
      });
    });

    expect(result.current.turns).toHaveLength(1);
    expect(result.current.turns[0].text).toBe('olá');
  });

  it('interim updates do mesmo turno (mesmo id) substituem em vez de duplicar', async () => {
    const { result } = renderHook(() =>
      useTranscription({
        vendorStream: new MediaStream(),
        clientStream: new MediaStream(),
        enabled: true,
      })
    );

    await waitFor(() => expect(result.current.status).toBe('active'));
    const startedAt = Date.now();

    act(() => {
      const handlers = engineMock._handlers['turn'] ?? [];
      handlers[0]?.({
        id: 'vendedor-1',
        speaker: 'vendedor',
        text: 'olá',
        isFinal: false,
        startedAt,
        endedAt: null,
      });
      handlers[0]?.({
        id: 'vendedor-1',
        speaker: 'vendedor',
        text: 'olá, tudo bem?',
        isFinal: true,
        startedAt: startedAt + 100, // engine pode mandar startedAt atualizado
        endedAt: startedAt + 500,
      });
    });

    expect(result.current.turns).toHaveLength(1);
    expect(result.current.turns[0].text).toBe('olá, tudo bem?');
    expect(result.current.turns[0].isFinal).toBe(true);
    // Preserva startedAt do PRIMEIRO interim, não do update
    expect(result.current.turns[0].startedAt).toBe(startedAt);
  });

  it('quando enabled=false: status fica idle, engine não inicia', () => {
    renderHook(() =>
      useTranscription({
        vendorStream: new MediaStream(),
        clientStream: new MediaStream(),
        enabled: false,
      })
    );
    expect(engineMock.TranscriptionEngine).not.toHaveBeenCalled();
  });

  it('nova chamada NÃO herda os turns da chamada anterior (vazamento entre clientes/LGPD)', async () => {
    const { result, rerender } = renderHook(
      ({ enabled }) =>
        useTranscription({
          vendorStream: new MediaStream(),
          clientStream: new MediaStream(),
          enabled,
        }),
      { initialProps: { enabled: true } }
    );

    // Chamada A: engine ativa e gera um turno com conteúdo do cliente A
    await waitFor(() => expect(result.current.status).toBe('active'));
    act(() => {
      (engineMock._handlers['turn'] ?? [])[0]?.({
        id: 'clienteA-1',
        speaker: 'cliente',
        text: 'dado confidencial do cliente A',
        isFinal: true,
        startedAt: Date.now(),
        endedAt: Date.now(),
      });
    });
    expect(result.current.turns).toHaveLength(1);

    // Fim da chamada A → início da chamada B (Provider WebRTC é global, não desmonta)
    rerender({ enabled: false });
    rerender({ enabled: true });
    await waitFor(() => expect(result.current.status).toBe('active'));

    // A transcrição do cliente A não pode sobreviver para a chamada B
    expect(result.current.turns).toEqual([]);
  });

  // Plano 2026-12-11 (Fase 2, Tarefa 2.4): a fronteira é a SESSÃO, não só o `enabled`.
  const turno = (id: string, text: string) => ({
    id, speaker: 'cliente' as const, text, isFinal: true, startedAt: Date.now(), endedAt: Date.now(),
  });
  const vs = new MediaStream();
  const cs = new MediaStream();

  it('áudio remoto atrasado: com enabled já true, a transcrição começa quando o stream chega', async () => {
    const { result, rerender } = renderHook(
      ({ cliente }: { cliente: MediaStream | null }) =>
        useTranscription({ vendorStream: vs, clientStream: cliente, enabled: true, sessao: 'A' }),
      { initialProps: { cliente: null as MediaStream | null } },
    );
    expect(engineMock.TranscriptionEngine).not.toHaveBeenCalled();
    rerender({ cliente: cs });
    await waitFor(() => expect(result.current.status).toBe('active'));
  });

  it('sessão nova zera os turnos na hora, mesmo sem passar por enabled=false e sem áudio remoto', async () => {
    const { result, rerender } = renderHook(
      ({ sessao, cliente }: { sessao: string; cliente: MediaStream | null }) =>
        useTranscription({ vendorStream: vs, clientStream: cliente, enabled: true, sessao }),
      { initialProps: { sessao: 'A', cliente: cs as MediaStream | null } },
    );
    await waitFor(() => expect(result.current.status).toBe('active'));
    act(() => { (engineMock._handlers['turn'] ?? [])[0]?.(turno('A-1', 'dado do cliente A')); });
    expect(result.current.turns).toHaveLength(1);

    rerender({ sessao: 'B', cliente: null });
    expect(result.current.turns).toEqual([]);
  });

  it('turno atrasado do motor da sessão anterior é descartado', async () => {
    const { result, rerender } = renderHook(
      ({ sessao }: { sessao: string }) =>
        useTranscription({ vendorStream: vs, clientStream: cs, enabled: true, sessao }),
      { initialProps: { sessao: 'A' } },
    );
    await waitFor(() => expect(result.current.status).toBe('active'));
    const handlerDeA = (engineMock._handlers['turn'] ?? [])[0];
    rerender({ sessao: 'B' });
    await waitFor(() => expect(engineMock.TranscriptionEngine).toHaveBeenCalledTimes(2));
    await waitFor(() => expect(result.current.status).toBe('active'));
    act(() => { handlerDeA?.(turno('A-tardio', 'fala atrasada do cliente A')); });
    expect(result.current.turns).toEqual([]);
  });
});
