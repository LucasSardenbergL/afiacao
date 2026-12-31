import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { renderHook, waitFor } from '@testing-library/react';
import { onlineManager, QueryClient, QueryClientProvider } from '@tanstack/react-query';
import type { ReactNode } from 'react';

// O banco simulado respeita o filtro de empresa: a leitura com a caixa errada volta VAZIA e sem erro, como em prod.
type Linha = Record<string, unknown>;
let tabelas: Record<string, Linha[]> = {};
let comErro = '';
vi.mock('@/integrations/supabase/client', () => ({
  supabase: {
    from: (t: string) => {
      const filtros: ((l: Linha) => boolean)[] = [];
      const q: Record<string, unknown> = {};
      q.select = () => q; q.order = () => q;
      q.eq = (c: string, v: unknown) => { filtros.push((l) => l[c] === v); return q; };
      q.neq = (c: string, v: unknown) => { filtros.push((l) => l[c] != null && l[c] !== v); return q; };
      q.in = (c: string, vs: unknown[]) => { filtros.push((l) => vs.map(String).includes(String(l[c]))); return q; };
      const linhas = () => (tabelas[t] ?? []).filter((l) => filtros.every((f) => f(l)));
      q.maybeSingle = () => Promise.resolve({ data: linhas()[0] ?? null, error: null });
      q.then = (ok: (v: unknown) => void) => ok(t === comErro ? { data: null, error: { message: 'falhou' } } : { data: linhas(), error: null });
      return q;
    },
  },
}));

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
  comErro = '';
  const hoje = new Date().toISOString();
  tabelas = {
    sku_embalagem_equivalencia: [
      { empresa: 'oben', ativo: true, grupo_id: 'g', sku_codigo_omie: '1', unidade_base: 'QT', fator_para_base: 1, unidades_omie_por_embalagem: 0.81 },
      { empresa: 'oben', ativo: true, grupo_id: 'g', sku_codigo_omie: '2', unidade_base: 'QT', fator_para_base: 4, unidades_omie_por_embalagem: 3.24 },
    ],
    sku_parametros: [
      { empresa: 'OBEN', sku_codigo_omie: 1, demanda_media_diaria: 0.81, ultima_atualizacao_calculo: hoje },
      { empresa: 'OBEN', sku_codigo_omie: 2, demanda_media_diaria: 3.24, ultima_atualizacao_calculo: hoje },
    ],
    sku_estoque_atual: [
      { empresa: 'OBEN', sku_codigo_omie: 1, estoque_fisico: 0.81 },
      { empresa: 'OBEN', sku_codigo_omie: 2, estoque_fisico: 3.24 },
    ],
    sku_status_omie: [
      { empresa: 'OBEN', sku_codigo_omie: '1', ativo_no_omie: true },
      { empresa: 'OBEN', sku_codigo_omie: '2', ativo_no_omie: false },
    ],
    empresa_configuracao_custos: [{ empresa: 'OBEN', selic_anual: 14.75, spread_oportunidade: 3, armazenagem_fisica: 8 }],
  };
});

describe('useEmbalagemConsulta — giro e custo de capital', () => {
  it('lê os parâmetros gravados em MAIÚSCULAS e converte litros em embalagens', async () => {
    const g = await ler();
    expect(g.demanda_base).toBeCloseTo(5, 6); // 1 QT/dia + 1 GL/dia = 5 QT/dia
    expect(g.estoque_base).toBeCloseTo(5, 6);
    expect(g.cm_disponivel).toBe(true);
    expect(g.custo_capital_anual).toBeCloseTo(0.2575, 6);
  });

  it('ninguém com giro: null, não zero', async () => {
    tabelas.sku_parametros = [];
    const g = await ler();
    expect(g.demanda_base).toBeNull();
    expect(g.sem_giro_motivo).toBe('calculo_parado'); // nenhum SKU recalculado, de grupo nenhum
    expect(g.cm_disponivel).toBe(true); // o custo de capital é da empresa, não some com o giro
  });

  it('giro que parou de ser recalculado não conta', async () => {
    tabelas.sku_parametros[0].ultima_atualizacao_calculo = '2026-05-15T09:00:00Z';
    expect((await ler()).demanda_base).toBeCloseTo(4, 6);
  });

  it('sem giro: distingue falta de venda de litragem ausente', async () => {
    tabelas.sku_parametros.forEach((p) => { p.demanda_media_diaria = null; });
    expect((await ler()).sem_giro_motivo).toBe('sem_venda'); // o cálculo rodou hoje
    tabelas.sku_embalagem_equivalencia[1].unidades_omie_por_embalagem = null;
    expect((await ler()).sem_giro_motivo).toBe('litragem');
  });

  it('com giro não há motivo a explicar', async () => {
    expect((await ler()).sem_giro_motivo).toBeNull();
  });

  it('custo de capital incompleto: indisponível, não zero', async () => {
    tabelas.empresa_configuracao_custos[0].spread_oportunidade = null;
    expect((await ler()).cm_disponivel).toBe(false);
  });

  it('estoque sem linha: não lido', async () => {
    tabelas.sku_estoque_atual.pop();
    expect((await ler()).estoque_base).toBeNull();
  });
});

describe('useEmbalagemConsulta — situação no Omie', () => {
  afterEach(() => { onlineManager.setOnline(true); });
  const inativas = (g: Awaited<ReturnType<typeof ler>>) => g.membros.map((m) => m.inativa_no_omie);

  it('marca só a inativa', async () => {
    const g = await ler();
    expect([g.situacao_omie_lida, inativas(g)]).toEqual([true, [false, true]]);
  });
  it('situação desconhecida de uma embalagem não é inativa', async () => {
    tabelas.sku_status_omie[1].ativo_no_omie = null;
    const g = await ler();
    expect([g.situacao_omie_lida, inativas(g)]).toEqual([true, [false, false]]);
  });
  it('erro na leitura: o grupo continua, marcado como não lido', async () => {
    comErro = 'sku_status_omie';
    const g = await ler();
    expect(g.membros).toHaveLength(2);
    expect(g.situacao_omie_lida).toBe(false);
  });
  it('nenhuma linha de situação também é não lido', async () => {
    tabelas.sku_status_omie = [];
    expect((await ler()).situacao_omie_lida).toBe(false);
  });
  it('sem rede: segue carregando, em vez de dizer que não há grupo', async () => {
    onlineManager.setOnline(false);
    const { result } = renderHook(() => useEmbalagemConsulta('oben'), { wrapper });
    await new Promise((r) => setTimeout(r, 20));
    expect(result.current.grupos).toEqual([]);
    expect(result.current.isLoading).toBe(true);
  });
});
