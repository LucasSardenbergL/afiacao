import { describe, it, expect, vi, beforeEach } from 'vitest';
import { renderHook, waitFor, act } from '@testing-library/react';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import type { ReactNode } from 'react';
import type { CallLogRow } from '@/types/call-log';

// Cadeia PostgREST fingida: registra cada chamada e resolve (await) com o que o teste mandar.
type Chamada = [string, unknown[]];
const { estado, fromMock } = vi.hoisted(() => ({
  estado: { chamadas: [] as [string, unknown[]][][], respostas: [] as unknown[] },
  fromMock: vi.fn(),
}));

vi.mock('@/integrations/supabase/client', () => ({ supabase: { from: fromMock } }));
vi.mock('@/lib/call-log/record', () => ({ acknowledgeMissed: vi.fn() }));

import {
  useCallLog, useMissedCount, achatarPaginas, proximoOffset, intervaloDaPagina, abaDaUrl, PAGINA_HISTORICO,
} from '../useCallLog';

function novaCadeia() {
  const registro: Chamada[] = [];
  estado.chamadas.push(registro);
  const resposta = estado.respostas.shift() ?? { data: [], error: null, count: 0 };
  const cadeia: Record<string, unknown> = {};
  for (const m of ['select', 'order', 'range', 'eq', 'neq', 'is', 'like']) {
    cadeia[m] = (...args: unknown[]) => { registro.push([m, args]); return cadeia; };
  }
  cadeia.then = (ok: (v: unknown) => unknown, ko?: (e: unknown) => unknown) => Promise.resolve(resposta).then(ok, ko);
  return cadeia;
}

function wrapper({ children }: { children: ReactNode }) {
  const qc = new QueryClient({ defaultOptions: { queries: { retry: false } } });
  return <QueryClientProvider client={qc}>{children}</QueryClientProvider>;
}

const linha = (id: string): CallLogRow => ({ id, started_at: '2026-12-12T10:00:00Z' }) as CallLogRow;
const pagina = (prefixo: string, n: number) => Array.from({ length: n }, (_, i) => linha(`${prefixo}${i}`));

beforeEach(() => {
  vi.clearAllMocks();
  estado.chamadas.length = 0;
  estado.respostas.length = 0;
  fromMock.mockImplementation(() => novaCadeia());
});

describe('useCallLog paginado (D6)', () => {
  it('ordem ESTÁVEL started_at desc + id desc e .range da 1ª página', async () => {
    estado.respostas.push({ data: pagina('a', 3), error: null });
    const { result } = renderHook(() => useCallLog('recentes', 'u1'), { wrapper });
    await waitFor(() => expect(result.current.isSuccess).toBe(true));
    const c = estado.chamadas[0];
    const ordens = c.filter(([m]) => m === 'order').map(([, a]) => a);
    expect(ordens).toEqual([['started_at', { ascending: false }], ['id', { ascending: false }]]);
    expect(c).toContainEqual(['range', [0, PAGINA_HISTORICO - 1]]);
    expect(c).toContainEqual(['eq', ['farmer_id', 'u1']]);
    expect(result.current.hasNextPage).toBe(false);
  });

  it('página cheia → busca a seguinte no offset certo', async () => {
    estado.respostas.push({ data: pagina('a', PAGINA_HISTORICO), error: null }, { data: pagina('b', 2), error: null });
    const { result } = renderHook(() => useCallLog('recentes', 'u1'), { wrapper });
    await waitFor(() => expect(result.current.hasNextPage).toBe(true));
    await act(async () => { await result.current.fetchNextPage(); });
    expect(estado.chamadas[1]).toContainEqual(['range', [PAGINA_HISTORICO, 2 * PAGINA_HISTORICO - 1]]);
    await waitFor(() => expect(result.current.hasNextPage).toBe(false));
    expect(result.current.data?.pages.map((p) => p.length)).toEqual([PAGINA_HISTORICO, 2]);
  });

  it('erro da leitura LANÇA (D9): isError e sem lista — nunca vira lista vazia', async () => {
    estado.respostas.push({ data: null, error: { message: 'boom', code: '57014' } });
    const { result } = renderHook(() => useCallLog('recentes', 'u1'), { wrapper });
    await waitFor(() => expect(result.current.isError).toBe(true));
    expect(result.current.data).toBeUndefined();
  });

  it('página com data null sem erro também LANÇA (não é fim de lista)', async () => {
    estado.respostas.push({ data: null, error: null });
    const { result } = renderHook(() => useCallLog('recentes', 'u1'), { wrapper });
    await waitFor(() => expect(result.current.isError).toBe(true));
    expect(result.current.data).toBeUndefined();
  });

  it('busca com dígitos filtra phone_normalized por like (D11)', async () => {
    const { result } = renderHook(() => useCallLog('recentes', 'u1', '(11) 9999'), { wrapper });
    await waitFor(() => expect(result.current.isSuccess).toBe(true));
    expect(estado.chamadas[0]).toContainEqual(['like', ['phone_normalized', '%119999%']]);
  });

  it('busca curta/sem dígitos não filtra', async () => {
    const { result } = renderHook(() => useCallLog('recentes', 'u1', 'ab12'), { wrapper });
    await waitFor(() => expect(result.current.isSuccess).toBe(true));
    expect(estado.chamadas[0].some(([m]) => m === 'like')).toBe(false);
  });

  it('aba Time não escopa por farmer_id (a RLS de time filtra)', async () => {
    const { result } = renderHook(() => useCallLog('time', 'u1'), { wrapper });
    await waitFor(() => expect(result.current.isSuccess).toBe(true));
    expect(estado.chamadas[0].some(([m, a]) => m === 'eq' && a[0] === 'farmer_id')).toBe(false);
  });
});

describe('useMissedCount (D9: erro nunca vira 0)', () => {
  it('erro → isError e data undefined (badge some)', async () => {
    estado.respostas.push({ count: null, error: { message: 'boom' } });
    const { result } = renderHook(() => useMissedCount('u1'), { wrapper });
    await waitFor(() => expect(result.current.isError).toBe(true));
    expect(result.current.data).toBeUndefined();
  });

  it('count ausente sem erro também não fabrica 0', async () => {
    estado.respostas.push({ count: null, error: null });
    const { result } = renderHook(() => useMissedCount('u1'), { wrapper });
    await waitFor(() => expect(result.current.isError).toBe(true));
    expect(result.current.data).toBeUndefined();
  });

  it('count real passa (inclusive 0 verdadeiro)', async () => {
    estado.respostas.push({ count: 0, error: null });
    const { result } = renderHook(() => useMissedCount('u1'), { wrapper });
    await waitFor(() => expect(result.current.isSuccess).toBe(true));
    expect(result.current.data).toBe(0);
  });
});

describe('helpers puros', () => {
  it('intervaloDaPagina é inclusivo', () => {
    expect(intervaloDaPagina(0)).toEqual([0, PAGINA_HISTORICO - 1]);
  });

  it('proximoOffset: incompleta acaba; cheia soma o já carregado', () => {
    const cheia = pagina('a', PAGINA_HISTORICO);
    expect(proximoOffset(pagina('a', 3), [pagina('a', 3)])).toBeUndefined();
    expect(proximoOffset(cheia, [cheia, cheia])).toBe(2 * PAGINA_HISTORICO);
  });

  it('achatarPaginas descarta o id repetido do deslize do offset', () => {
    const out = achatarPaginas([[linha('1'), linha('2')], [linha('2'), linha('3')]]);
    expect(out.map((r) => r.id)).toEqual(['1', '2', '3']);
    expect(achatarPaginas(undefined)).toEqual([]);
  });

  it('abaDaUrl: fora do vocabulário volta para Recentes', () => {
    expect(abaDaUrl('perdidas')).toBe('perdidas');
    expect(abaDaUrl('xyz')).toBe('recentes');
    expect(abaDaUrl('')).toBe('recentes');
  });
});
