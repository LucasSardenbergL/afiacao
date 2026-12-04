import { describe, expect, it, vi, beforeEach } from 'vitest';
import { readFileSync, readdirSync, statSync } from 'node:fs';
import { join, relative } from 'node:path';
import { renderHook, waitFor } from '@testing-library/react';
import { QueryClient, QueryClientProvider, useQuery } from '@tanstack/react-query';
import type { ReactNode } from 'react';

// O builder do supabase-js é encadeável e "thenable": rpc().select().order().range() → {data, error}.
const rpc = vi.fn();
let resposta: { data: unknown[] | null; error: unknown } = { data: [], error: null };
vi.mock('@/integrations/supabase/client', () => ({
  supabase: {
    rpc: (...args: unknown[]) => {
      rpc(...args);
      const b = { select: () => b, order: () => b, range: () => Promise.resolve(resposta) };
      return b;
    },
  },
}));
vi.mock('@/lib/analytics', () => ({ captureException: vi.fn(), track: vi.fn() }));

import { consultaCobrancaFila, type LinhaCobrancaFila } from '../cobranca-fila-rpc';

const wrapper = (qc: QueryClient) =>
  function W({ children }: { children: ReactNode }) {
    return <QueryClientProvider client={qc}>{children}</QueryClientProvider>;
  };

describe('cobranca-fila-rpc — uma chave por empresa, dividida pelos leitores', () => {
  beforeEach(() => {
    rpc.mockReset();
    resposta = { data: [{ omie_codigo_cliente: 10, saldo_vencido: 300 }], error: null };
  });

  it('dois leitores com formatos diferentes na mesma empresa fazem UMA chamada à RPC', async () => {
    // O caso da home do master: o placar do CEO e o Combinado do dia leem a mesma empresa ao mesmo tempo.
    const qc = new QueryClient({ defaultOptions: { queries: { retry: false } } });
    // Cada leitor monta as SUAS opções (como os dois hooks reais); montadas uma vez, fora do render.
    const doPlacar = consultaCobrancaFila('oben');
    const daFila = consultaCobrancaFila('oben');
    const { result } = renderHook(
      () => ({
        placar: useQuery({ ...doPlacar, select: (l: LinhaCobrancaFila[]) => l.length }),
        fila: useQuery({ ...daFila, select: (l: LinhaCobrancaFila[]) => l.map((r) => r.omie_codigo_cliente) }),
      }),
      { wrapper: wrapper(qc) },
    );
    await waitFor(() => expect(result.current.placar.isSuccess && result.current.fila.isSuccess).toBe(true));
    expect(rpc).toHaveBeenCalledTimes(1);
    expect(rpc).toHaveBeenCalledWith('cobranca_fila', { p_company: 'oben' });
    expect(result.current.placar.data).toBe(1);
    expect(result.current.fila.data).toEqual([10]);
  });

  it('empresas diferentes continuam em chaves diferentes (uma chamada por empresa)', async () => {
    const qc = new QueryClient({ defaultOptions: { queries: { retry: false } } });
    renderHook(
      () => [useQuery(consultaCobrancaFila('oben')), useQuery(consultaCobrancaFila('colacor'))],
      { wrapper: wrapper(qc) },
    );
    await waitFor(() => expect(rpc).toHaveBeenCalledTimes(2));
    expect(rpc.mock.calls.map((c) => (c[1] as { p_company: string }).p_company).sort()).toEqual(['colacor', 'oben']);
  });

  it('erro de leitura LANÇA com a marca da página perdida (fila não lida ≠ ninguém deve)', async () => {
    resposta = { data: null, error: { code: '57014', message: 'canceling statement due to statement timeout' } };
    const qc = new QueryClient({ defaultOptions: { queries: { retry: false } } });
    const { result } = renderHook(() => useQuery(consultaCobrancaFila('oben')), { wrapper: wrapper(qc) });
    await waitFor(() => expect(result.current.isError).toBe(true));
    expect(String(result.current.error)).toContain('fetchAllPages: página 0 (0-999) falhou');
    expect(result.current.data).toBeUndefined();
  });

  it('a RPC cobranca_fila só é chamada neste módulo (outra chave reabriria a rajada duplicada)', () => {
    // Alertas 789–791 (04/12/2026): 5 RPCs concorrentes na home, 2 delas a mesma chamada em chaves
    // diferentes. Um 2º sítio de chamada é exatamente como isso volta.
    const raiz = join(__dirname, '..', '..');
    const sitios: string[] = [];
    const varrer = (dir: string) => {
      for (const nome of readdirSync(dir)) {
        const p = join(dir, nome);
        if (statSync(p).isDirectory()) {
          if (nome !== '__tests__' && nome !== 'node_modules') varrer(p);
        } else if (/\.(ts|tsx)$/.test(nome) && !/\.test\.tsx?$/.test(nome)) {
          if (/rpc\(\s*['"`]cobranca_fila['"`]/.test(readFileSync(p, 'utf8'))) sitios.push(relative(raiz, p));
        }
      }
    };
    varrer(raiz);
    expect(sitios).toEqual(['lib/cobranca-fila-rpc.ts']);
  });
});
