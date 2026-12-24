import { describe, it, expect, vi, beforeEach } from 'vitest';
import { render, screen, waitFor, fireEvent, within } from '@testing-library/react';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { MemoryRouter } from 'react-router-dom';

/**
 * Plano v7, C10 — as oportunidades de compra afirmavam "economia R$ 0" em falha.
 *
 * O `queryFn` de `v_otimizador_compras_insumos` já LANÇAVA; o defeito era o consumidor:
 * `data: oportunidades = []` sem ler o estado. As somas partiam de zero e a tabela caía no
 * <EstadoVazio>. Reprodução do Codex: erro simulado → 0 linhas, economia 0, IDÊNTICO ao
 * controle `[]` com sucesso. Este arquivo tem os dois lados: o controle (leitura boa vazia →
 * R$ 0,00 + "Nenhuma oportunidade ativa", que AÍ é verdade) e a falha (→ "—" + aviso).
 *
 * Terceiro caso: falha de ATUALIZAÇÃO com dado anterior em mãos — a linha fica, e a página diz
 * que ela está desatualizada (`desatualizado()`), em vez de apagar ou de fingir que é atual.
 */

type Resposta = { data: unknown; error: { message: string } | null; count?: number | null };

const OK_VAZIO: Resposta = { data: [], error: null, count: 0 };
const FALHA: Resposta = { data: null, error: { message: 'statement timeout' }, count: null };
let porTabela: Record<string, Resposta> = {};

const LINHA = {
  empresa: 'OBEN',
  sku_codigo_omie: 999,
  sku_descricao: 'Verniz Premium',
  fornecedor_nome: 'SAYERLACK',
  cenario: 'promo_flat',
  desconto_total_perc: 12.5,
  desconto_promo_perc: 10,
  data_limite_acao: '2026-11-20',
  dias_ate_limite: 3,
  demanda_diaria: 2,
  qtde_base: 10,
  qtde_oportunidade: 30,
  preco_item_eoq: 50,
  economia_bruta_estimada: 500,
  aumentos_json: null,
};

function builder(resposta: () => Resposta) {
  const q: Record<string, unknown> = {};
  for (const m of ['select', 'order', 'limit', 'eq', 'in', 'gte', 'lte', 'gt', 'lt', 'range']) q[m] = () => q;
  q.then = (ok: (r: Resposta) => unknown) => Promise.resolve(resposta()).then(ok);
  return q;
}

vi.mock('@/integrations/supabase/client', () => ({
  supabase: {
    from: (tabela: string) => builder(() => porTabela[tabela] ?? OK_VAZIO),
    rpc: (nome: string) => Promise.resolve(porTabela[nome] ?? (nome === 'ciclo_oportunidade_eventos' ? { data: [{ campanhas: 0, aumentos: 0 }], error: null } : OK_VAZIO)),
    functions: { invoke: () => Promise.resolve({ data: {}, error: null }) },
  },
}));
vi.mock('sonner', () => ({ toast: { success: vi.fn(), error: vi.fn(), info: vi.fn() } }));
vi.mock('@/components/execucoes/UltimaExecucao', () => ({ UltimaExecucao: () => null }));

import AdminReposicaoOportunidades from '../AdminReposicaoOportunidades';

function renderPagina() {
  const qc = new QueryClient({ defaultOptions: { queries: { retry: false, gcTime: 0 } } });
  return {
    qc,
    ...render(
      <QueryClientProvider client={qc}>
        <MemoryRouter>
          <AdminReposicaoOportunidades />
        </MemoryRouter>
      </QueryClientProvider>,
    ),
  };
}

beforeEach(() => {
  sessionStorage.clear();
  porTabela = {};
});

describe('AdminReposicaoOportunidades — falha da lista não vira "economia R$ 0" (C10)', () => {
  it('CONTROLE: leitura boa e vazia → R$ 0,00 e "Nenhuma oportunidade ativa" (aí é verdade)', async () => {
    renderPagina();
    expect(await screen.findByText('Nenhuma oportunidade ativa')).toBeTruthy();
    expect(screen.getAllByText(/0,00/).length).toBeGreaterThan(0);
    expect(screen.queryByTestId('aviso-oportunidades')).toBeNull();
  });

  it('ERRO: tabela FALA que não leu e os KPIs dizem "—", nunca R$ 0', async () => {
    porTabela = { v_otimizador_compras_insumos: FALHA };
    renderPagina();
    const aviso = await screen.findByTestId('aviso-oportunidades');
    expect(aviso.getAttribute('data-estado')).toBe('erro');
    expect(screen.queryByText('Nenhuma oportunidade ativa')).toBeNull();
    expect(screen.queryAllByText(/0,00/)).toHaveLength(0);
    // ganho líquido, economia, contagem e data limite: os 4 que vêm desta leitura
    expect(screen.getAllByText('Não foi possível carregar').length).toBeGreaterThanOrEqual(4);
    expect(screen.queryByText('Sem janelas ativas')).toBeNull();
  });

  it('ERRO no ciclo do dia: "—", não "Sem ciclo hoje"', async () => {
    porTabela = { ciclo_oportunidade_eventos: FALHA };
    renderPagina();
    await screen.findByText('Nenhuma oportunidade ativa');
    await waitFor(() => expect(screen.queryByText('Sem ciclo hoje')).toBeNull());
    expect(screen.getAllByText('Não foi possível carregar').length).toBeGreaterThanOrEqual(1);
  });

  it('há evento no prazo: o botão de gerar aparece; sem evento, não', async () => {
    porTabela = { ciclo_oportunidade_eventos: { data: [{ campanhas: 1, aumentos: 0 }], error: null } as unknown as Resposta };
    const { unmount } = renderPagina();
    expect((await screen.findAllByRole('button', { name: /Gerar ciclo oportunidade/ })).length).toBeGreaterThan(0);
    unmount();
    porTabela = {};
    renderPagina();
    expect(await screen.findByText('Sem ciclo hoje')).toBeTruthy();
    expect(screen.queryByRole('button', { name: /Gerar ciclo oportunidade/ })).toBeNull();
  });

  it('DESATUALIZADO: refetch que falha mantém a linha e avisa que é a leitura anterior', async () => {
    porTabela = { v_otimizador_compras_insumos: { data: [LINHA], error: null } };
    const { qc } = renderPagina();
    expect(await screen.findByText('Verniz Premium')).toBeTruthy();
    expect(screen.queryByTestId('aviso-oportunidades-desatualizadas')).toBeNull();

    porTabela = { v_otimizador_compras_insumos: FALHA };
    await qc.refetchQueries({ queryKey: ['oportunidades-hoje'] });

    const aviso = await screen.findByTestId('aviso-oportunidades-desatualizadas');
    expect(aviso.getAttribute('data-estado')).toBe('erro');
    expect(screen.getByText('Verniz Premium')).toBeTruthy();
    expect(screen.queryByTestId('aviso-oportunidades')).toBeNull();
  });

  // O PostgREST devolve numeric NaN como a STRING "NaN". A borda descartava a curva (NaN > 0 é falso) e a
  // linha saía "Manter base", como se não houvesse promoção.
  const VALIDA = { ...LINHA, custo_capital_efetivo_perc: 12 };
  const comLinha = (troca: Record<string, unknown>) => {
    porTabela = { v_otimizador_compras_insumos: { data: [{ ...VALIDA, ...troca }], error: null, count: 1 } };
    return renderPagina();
  };

  it('CONTROLE: a mesma linha com números válidos → "Comprar mais"', async () => {
    comLinha({});
    expect(await screen.findByText('Comprar mais')).toBeTruthy();
  });

  it.each([
    ['NaN', { desconto_promo_perc: 'NaN' }],
    ['-Infinity', { desconto_promo_perc: '-Infinity' }],
    ['NaN sem quantidade da oportunidade', { desconto_promo_perc: 'NaN', qtde_oportunidade: null }],
  ])('desconto promocional inválido (%s) → "Falta dado", nunca "Manter base"', async (_, troca) => {
    comLinha(troca);
    expect(await screen.findByText('Falta dado')).toBeTruthy();
    expect(screen.queryByText('Manter base')).toBeNull();
  });

  // Como a view entrega de fato: o desconto inválido contamina a economia. O filtro padrão ("apenas com
  // economia > 0") escondia a linha, e o aviso nunca chegava ao comprador.
  it('economia inválida não esconde a linha no filtro padrão, nem imprime NaN', async () => {
    const { container } = comLinha({ desconto_promo_perc: 'NaN', desconto_total_perc: 'NaN', economia_bruta_estimada: 'NaN' });
    expect(await screen.findByText('Falta dado')).toBeTruthy();
    expect(screen.getByText('Verniz Premium')).toBeTruthy();
    expect(container.textContent).not.toContain('NaN');
  });

  it('economia zero ou ausente segue fora do filtro padrão', async () => {
    comLinha({ economia_bruta_estimada: 0 });
    expect(await screen.findByTestId('vazio-por-filtro')).toBeTruthy();
  });

  it('Limpar filtros desfaz o "Ignorar hoje": com o único SKU ignorado, a linha volta', async () => {
    porTabela = { v_otimizador_compras_insumos: { data: [LINHA], error: null } };
    renderPagina();
    const linha = (await screen.findByText('Verniz Premium')).closest('tr') as HTMLElement;
    const botoes = within(linha).getAllByRole('button');
    const gatilho = botoes[botoes.length - 1];
    gatilho.focus();
    fireEvent.keyDown(gatilho, { key: 'Enter' }); // Radix abre o menu pelo teclado no jsdom (pointerDown não)
    fireEvent.click(await screen.findByRole('menuitem', { name: /Ignorar hoje/ }));
    expect(await screen.findByTestId('vazio-por-filtro')).toBeTruthy();
    expect(screen.queryByText('Verniz Premium')).toBeNull();

    fireEvent.click(screen.getByRole('button', { name: 'Limpar filtros' }));
    expect(await screen.findByText('Verniz Premium')).toBeTruthy();
  });

  it.each([
    ['sku_parametros', /de — SKUs ativos/],
    ['ciclo_oportunidade_eventos', /Não foi possível carregar/],
  ])('contagem NULA sem erro em %s é desconhecida, não 0', async (tabela, texto) => {
    porTabela = { [tabela]: { data: [], error: null, count: null } };
    const { qc } = renderPagina();
    const chave = tabela === 'sku_parametros' ? 'sku-parametros-count' : 'ciclo-hoje';
    await waitFor(() => expect(qc.getQueryState([chave, 'OBEN'])?.status).toBe('error'));
    expect((await screen.findAllByText(texto)).length).toBeGreaterThanOrEqual(1);
  });
});
