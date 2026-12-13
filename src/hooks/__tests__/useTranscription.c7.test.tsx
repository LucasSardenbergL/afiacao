/**
 * C7 (PR 4.3) no hook: "ao vivo" só com os dois canais, e `finalizar(sessao)` devolve os turnos da
 * sessão DEPOIS da descarga do motor — inclusive o final que chega depois do fim da ligação.
 */
import { describe, it, expect, vi, beforeEach } from 'vitest';
import { renderHook, act, waitFor } from '@testing-library/react';
import type { TranscriptTurn } from '@/lib/transcription/types';

interface FakeMotor {
  handlers: Record<string, ((d: unknown) => void)[]>;
  emit: (ev: string, d: unknown) => void;
  encerrar: ReturnType<typeof vi.fn>;
  stop: ReturnType<typeof vi.fn>;
}
const { motores, invokeMock } = vi.hoisted(() => ({ motores: [] as FakeMotor[], invokeMock: vi.fn() }));

vi.mock('@/lib/transcription/transcription-engine', () => ({
  TranscriptionEngine: vi.fn().mockImplementation(() => {
    const m: FakeMotor = {
      handlers: {},
      emit: (ev, d) => { for (const h of m.handlers[ev] ?? []) h(d); },
      encerrar: vi.fn(async () => {}),
      stop: vi.fn(),
    };
    motores.push(m);
    return {
      start: vi.fn(),
      stop: m.stop,
      encerrar: m.encerrar,
      on: (ev: string, h: (d: unknown) => void) => { (m.handlers[ev] ??= []).push(h); },
    };
  }),
}));
vi.mock('@/lib/invoke-function', () => ({ invokeFunction: invokeMock }));

import { useTranscription } from '../useTranscription';

const v = {} as MediaStream;
const c = {} as MediaStream;
const turno = (id: string, text: string, isFinal = true): TranscriptTurn => ({
  id, speaker: 'cliente', text, isFinal, startedAt: 1, endedAt: isFinal ? 2 : null,
});

beforeEach(() => {
  motores.length = 0;
  invokeMock.mockResolvedValue({ key: 'k', expiresAt: 'x' });
});

type Props = { enabled: boolean; sessao: string | null };
function montar(inicial: Props = { enabled: true, sessao: 's1' }) {
  return renderHook((p: Props) => useTranscription({ vendorStream: v, clientStream: c, ...p }), { initialProps: inicial });
}

describe('"ao vivo" só com os dois canais', () => {
  it('motor iniciado sem canal aberto é "connecting"; um canal = "parcial"; dois = "active"', async () => {
    const { result } = montar();
    await waitFor(() => expect(motores).toHaveLength(1));
    await waitFor(() => expect(result.current.status).toBe('connecting'));
    act(() => motores[0].emit('canais', { vendedor: true, cliente: false }));
    expect(result.current.status).toBe('parcial');
    act(() => motores[0].emit('canais', { vendedor: true, cliente: true }));
    expect(result.current.status).toBe('active');
    act(() => motores[0].emit('canais', { vendedor: true, cliente: false }));
    expect(result.current.status).toBe('parcial');
  });
});

describe('finalizar(sessao)', () => {
  it('fim da ligação: o final que chega DURANTE a descarga entra na sessão', async () => {
    const { result, rerender } = montar();
    await waitFor(() => expect(motores).toHaveLength(1));
    const m = motores[0];
    act(() => m.emit('turn', turno('t1', 'bom dia')));
    // O final chega DEPOIS de um tick — a descarga é assíncrona (o servidor responde ao CloseStream).
    m.encerrar.mockImplementationOnce(async () => { await new Promise((r) => setTimeout(r, 0)); m.emit('turn', turno('t2', 'pode mandar o orçamento')); });
    // Fim da ligação: enabled cai e a sessão vira null no mesmo commit (como no Provider).
    rerender({ enabled: false, sessao: null });
    const turnos = await result.current.finalizar('s1');
    expect(turnos.map((t) => t.text)).toEqual(['bom dia', 'pode mandar o orçamento']);
    expect(m.encerrar).toHaveBeenCalled();
    expect(m.stop).not.toHaveBeenCalled();
  });

  it('finalizar com o motor ainda vivo (Encerrar da vendedora) encerra e devolve os turnos', async () => {
    const { result } = montar();
    await waitFor(() => expect(motores).toHaveLength(1));
    act(() => motores[0].emit('turn', turno('t1', 'alô')));
    let turnos: TranscriptTurn[] = [];
    await act(async () => { turnos = await result.current.finalizar('s1'); });
    expect(turnos.map((t) => t.text)).toEqual(['alô']);
    expect(motores[0].encerrar).toHaveBeenCalledTimes(1);
  });

  it('interim atualizado vira o mesmo turno (sem duplicar)', async () => {
    const { result } = montar();
    await waitFor(() => expect(motores).toHaveLength(1));
    act(() => motores[0].emit('turn', turno('t1', 'pode', false)));
    act(() => motores[0].emit('turn', turno('t1', 'pode mandar', true)));
    let turnos: TranscriptTurn[] = [];
    await act(async () => { turnos = await result.current.finalizar('s1'); });
    expect(turnos.map((t) => t.text)).toEqual(['pode mandar']);
  });

  it('LGPD: sessão de OUTRA ligação nunca recebe os turnos desta', async () => {
    const { result, rerender } = montar();
    await waitFor(() => expect(motores).toHaveLength(1));
    act(() => motores[0].emit('turn', turno('t1', 'conversa da ligação 1')));
    rerender({ enabled: false, sessao: null });
    expect(await result.current.finalizar('s2')).toEqual([]);
  });

  it('o turno tardio do motor encerrado NÃO aparece na tela da sessão seguinte', async () => {
    const { result, rerender } = montar();
    await waitFor(() => expect(motores).toHaveLength(1));
    const m = motores[0];
    let liberar: () => void = () => {};
    m.encerrar.mockImplementationOnce(() => new Promise<void>((r) => { liberar = r; }));
    rerender({ enabled: false, sessao: 's2' });
    act(() => m.emit('turn', turno('t9', 'atrasado da 1')));
    expect(result.current.turns).toEqual([]);
    liberar();
    expect((await result.current.finalizar('s1')).map((t) => t.text)).toEqual(['atrasado da 1']);
  });
});
