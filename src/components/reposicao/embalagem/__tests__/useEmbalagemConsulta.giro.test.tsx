import { beforeEach, describe, expect, it, vi } from 'vitest';
import { renderHook, waitFor } from '@testing-library/react';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import type { ReactNode } from 'react';

// O banco simulado respeita o filtro de empresa: a leitura com a caixa errada volta VAZIA e sem erro, como em prod.
type Linha = Record<string, unknown>;
let tabelas: Record<string, Linha[]> = {};
vi.mock('@/integrations/supabase/client', () => ({
  supabase: {
    from: (t: string) => {
      const filtros: ((l: Linha) => boolean)[] = [];
      const q: Record<string, unknown> = {};
      q.select = () => q; q.order = () => q;
      q.eq = (c: string, v: unknown) => { filtros.push((l) => l[c] === v); return q; };
      q.in = (c: string, vs: unknown[]) => { filtros.push((l) => vs.map(String).includes(String(l[c]))); return q; };
      const linhas = () => (tabelas[t] ?? []).filter((l) => filtros.every((f) => f(l)));
      q.maybeSingle = () => Promise.resolve({ data: linhas()[0] ?? null, error: null });
      q.then = (ok: (v: unknown) => void) => ok({ data: linhas(), error: null });
      return q;
    },
  },
}));

import { giroEmUnidadeBase } from '@/lib/reposicao/embalagem-helpers';
import { useEmbalagemConsulta } from '../useEmbalagemConsulta';

const wrapper = ({ children }: { children: ReactNode }) => (
  <QueryClientProvider client={new QueryClient({ defaultOptions: { queries: { retry: false } } })}>{children}</QueryClientProvider>
);
const ler = async () => {
  const { result } = renderHook(() => useEmbalagemConsulta('oben'), { wrapper });
  await waitFor(() => expect(result.current.isLoading).toBe(false));
  return result.current.grupos[0];
};

beforeEach(() => {
  tabelas = {
    sku_embalagem_equivalencia: [
      { empresa: 'oben', ativo: true, grupo_id: 'g', sku_codigo_omie: '1', unidade_base: 'QT', fator_para_base: 1, unidades_omie_por_embalagem: 0.81 },
      { empresa: 'oben', ativo: true, grupo_id: 'g', sku_codigo_omie: '2', unidade_base: 'QT', fator_para_base: 4, unidades_omie_por_embalagem: 3.24 },
    ],
    sku_parametros: [
      { empresa: 'OBEN', sku_codigo_omie: 1, demanda_media_diaria: 0.81 },
      { empresa: 'OBEN', sku_codigo_omie: 2, demanda_media_diaria: 3.24 },
    ],
    v_sku_parametros_sugeridos: [{ empresa: 'OBEN', sku_codigo_omie: 1, custo_capital_efetivo_perc: 25.75 }],
  };
});

describe('useEmbalagemConsulta — giro e custo de capital', () => {
  it('lê os parâmetros gravados em MAIÚSCULAS e converte litros em embalagens', async () => {
    const g = await ler();
    expect(g.demanda_base).toBeCloseTo(5, 6); // 1 QT/dia + 1 GL/dia = 5 QT/dia
    expect(g.cm_disponivel).toBe(true);
    expect(g.custo_capital_anual).toBeCloseTo(0.2575, 6);
  });

  it('ninguém com giro: null, não zero', async () => {
    tabelas.sku_parametros = [];
    expect((await ler()).demanda_base).toBeNull();
  });
});

describe('giroEmUnidadeBase', () => {
  const m = (fator: number, u: number | null, d: number | null) => ({ fator_para_base: fator, unidades_omie: u, demanda_omie: d });
  it('WP01 de prod: (0,2483 + 0,1302) L / 0,81 L', () => {
    expect(giroEmUnidadeBase([m(1, 0.81, 0.2483), m(4, 3.24, 0.1302)])).toBeCloseTo(0.46728, 4);
  });
  it('soma só quem tem giro, e giro zero lido continua zero', () => {
    expect(giroEmUnidadeBase([m(1, 0.81, 0.81), m(4, 3.24, null)])).toBeCloseTo(1, 6);
    expect(giroEmUnidadeBase([m(1, 0.81, 0), m(4, 3.24, null)])).toBe(0);
  });
  it('litragem ausente ou incoerente: unidade desconhecida → null', () => {
    expect(giroEmUnidadeBase([m(1, 0.81, 1), m(4, null, 1)])).toBeNull();
    expect(giroEmUnidadeBase([m(1, 0.9, 1), m(4, 3.24, 1)])).toBeNull();
    expect(giroEmUnidadeBase([m(1, 0, 1), m(4, 0, 1)])).toBeNull();
  });
});
