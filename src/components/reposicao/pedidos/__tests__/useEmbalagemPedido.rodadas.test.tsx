import { describe, it, expect, vi, beforeEach } from 'vitest';
import type { ReactNode } from 'react';
import { renderHook, waitFor } from '@testing-library/react';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';

/**
 * Velocidade (revisão Codex 2026-12-19): as leituras de embalagem saíam em FILA (7 idas, uma após a
 * outra). Cada ida registra quantas outras já tinham VOLTADO quando ela saiu — leituras paralelas
 * saem com o mesmo número, então os números distintos são as rodadas de espera.
 */
let voltaram = 0;
const idas: { alvo: string; voltaramAoSair: number }[] = [];
let semGrupo = false;

const linhas: Record<string, unknown[]> = {
  equiv: [{ empresa: 'OBEN', grupo_id: 'g1', sku_codigo_omie: '1', unidade_base: 'L', fator_para_base: 1 }],
  membros: [
    { empresa: 'OBEN', grupo_id: 'g1', sku_codigo_omie: '1', unidade_base: 'L', fator_para_base: 1 },
    { empresa: 'OBEN', grupo_id: 'g1', sku_codigo_omie: '2', unidade_base: 'L', fator_para_base: 4 },
  ],
};

function chain(tabela: string): unknown {
  let porGrupo = false;
  const c: Record<string, unknown> = {};
  for (const m of ['select', 'eq', 'order', 'maybeSingle']) c[m] = () => c;
  c.in = (col: string) => {
    if (col === 'grupo_id') porGrupo = true;
    return c;
  };
  c.then = (resolve: (v: unknown) => void) => {
    const alvo = tabela === 'sku_embalagem_equivalencia' ? (porGrupo ? 'membros' : 'equiv') : tabela;
    idas.push({ alvo, voltaramAoSair: voltaram });
    const data = alvo === 'equiv' ? (semGrupo ? [] : linhas.equiv)
      : alvo === 'membros' ? linhas.membros
      : tabela === 'company_config' ? null : [];
    // Volta numa macrotarefa: quem saiu junto já saiu antes de qualquer uma voltar.
    setTimeout(() => {
      voltaram += 1;
      resolve({ data, error: null });
    }, 0);
  };
  return c;
}

vi.mock('@/integrations/supabase/client', () => ({ supabase: { from: (t: string) => chain(t) } }));

import { useEmbalagemPedido } from '../useEmbalagemPedido';
import type { PedidoItem } from '../types';

function wrapper({ children }: { children: ReactNode }) {
  const qc = new QueryClient({ defaultOptions: { queries: { retry: false } } });
  return <QueryClientProvider client={qc}>{children}</QueryClientProvider>;
}

const itens = [{ sku_codigo_omie: 1, qtde_final: 4, qtde_sugerida: 4 }] as unknown as PedidoItem[];

beforeEach(() => {
  voltaram = 0;
  idas.length = 0;
  semGrupo = false;
});

describe('useEmbalagemPedido — leituras em rodadas, não em fila', () => {
  it('7 leituras em 3 rodadas: grupos → membros + config → preço, demanda e custo de capital', async () => {
    const { result } = renderHook(() => useEmbalagemPedido('OBEN', itens), { wrapper });
    await waitFor(() => expect(result.current.isLoading).toBe(false));
    expect(idas).toHaveLength(7);
    const rodadas = [...new Set(idas.map((i) => i.voltaramAoSair))];
    expect(rodadas).toHaveLength(3);
    const naRodada = (n: number) => idas.filter((i) => i.voltaramAoSair === rodadas[n]).map((i) => i.alvo).sort();
    expect(naRodada(0)).toEqual(['equiv']);
    expect(naRodada(1)).toEqual(['company_config', 'company_config', 'membros']);
    expect(naRodada(2)).toEqual(['sku_parametros', 'sku_preco_fornecedor_capturado', 'v_sku_parametros_sugeridos']);
  });

  it('pedido sem embalagem equivalente continua custando 1 leitura', async () => {
    semGrupo = true;
    const { result } = renderHook(() => useEmbalagemPedido('OBEN', itens), { wrapper });
    await waitFor(() => expect(result.current.isLoading).toBe(false));
    await new Promise((r) => setTimeout(r, 5));
    expect(idas.map((i) => i.alvo)).toEqual(['equiv']);
  });
});
