import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { render, screen, waitFor } from '@testing-library/react';
import { QueryClient, QueryClientProvider, onlineManager } from '@tanstack/react-query';
import { MemoryRouter } from 'react-router-dom';

/**
 * Guard da FATIA DE GATILHO — `picking_tasks` tem 0 linhas em prod (psql-ro, 2026-09-06).
 * Três frases afirmativas pendem dessa fonte, e as três são o sub-tipo que MENTE:
 * "Nenhuma task de picking.", "Sem movimentações.", "Nenhuma task concluída."
 * (docs/historico/a-forma-que-some-e-a-forma-que-mente.md).
 *
 * ⚠️ Os três `queryFn` **engolem o erro** (`const { data } = await supabase…; return data ?? []`):
 * a query fica `success` com `[]`, e a frase é dita com a mesma convicção do vazio real. A
 * correção começa no `queryFn` — por isso o primeiro caso de cada aba afirma o estado da QUERY,
 * senão o guard aprovaria um fix inerte.
 *
 * As queries rodam de verdade; só o supabase é mockado, roteado por tabela.
 */

type Resposta = { data: unknown; error: { message: string } | null; count?: number | null };

let falharEm: string | null = null;
/** Linhas por tabela — permite a 1ª leitura VIR e só a 2ª falhar. Um mock que só sabe
 *  "tudo ok" ou "tudo erro" não alcança a 2ª leitura de um queryFn encadeado. */
let dados: Record<string, unknown[]> = {};
const ERRO: Resposta = { data: null, error: { message: 'permission denied' }, count: null };
const ok = (t: string): Resposta => {
  const linhas = dados[t] ?? [];
  return { data: linhas, error: null, count: linhas.length };
};

function builder(resposta: () => Resposta) {
  const q: Record<string, unknown> = {};
  // `range`/`lt`/`maybeSingle`: os KPIs do topo leem o picking v2 paginado (renderizam em toda aba).
  for (const m of ['select', 'order', 'limit', 'eq', 'in', 'not', 'lte', 'lt', 'gte', 'ilike', 'range', 'maybeSingle']) q[m] = () => q;
  q.then = (ok: (r: Resposta) => unknown) => Promise.resolve(resposta()).then(ok);
  return q;
}

vi.mock('@/integrations/supabase/client', () => ({
  supabase: { from: (t: string) => builder(() => (t === falharEm ? ERRO : ok(t))) },
}));
vi.mock('sonner', () => ({ toast: { success: vi.fn(), error: vi.fn(), warning: vi.fn() } }));
vi.mock('@/hooks/useIsTouchDevice', () => ({ useIsTouchDevice: () => false }));
vi.mock('@/components/picking/ScanBar', () => ({ ScanBar: () => null }));
vi.mock('@/queries/usePedidosASeparar', () => ({ usePedidosASeparar: () => ({ data: [], isLoading: false }) }));
vi.mock('@/queries/useEnviarParaSeparacao', () => ({
  useEnviarParaSeparacao: () => ({ mutate: vi.fn(), isPending: false }),
}));

import AdminEstoquePicking from '../AdminEstoquePicking';

function renderAba(aba: string) {
  const qc = new QueryClient({ defaultOptions: { queries: { retry: false, gcTime: 0 } } });
  return {
    qc,
    ...render(
      <QueryClientProvider client={qc}>
        <MemoryRouter initialEntries={[`/admin/estoque/picking?tab=${aba}`]}>
          <AdminEstoquePicking />
        </MemoryRouter>
      </QueryClientProvider>,
    ),
  };
}

beforeEach(() => { falharEm = null; dados = {}; });
afterEach(() => { onlineManager.setOnline(true); vi.restoreAllMocks(); });

describe('Picking (aba "picking") — "Nenhuma task de picking." é afirmação, não default', () => {
  it('a query da lista entra em ERRO quando o select falha (hoje ela engole)', async () => {
    falharEm = 'picking_tasks';
    const { qc } = renderAba('picking');

    await waitFor(() => {
      const estado = qc.getQueryState(['pk-picking-list', 'OBEN']);
      expect(estado?.status).toBe('error');
    });
  });

  it('ERRO: não diz "Nenhuma task de picking." — diz que não conseguiu ler', async () => {
    falharEm = 'picking_tasks';
    const { container } = renderAba('picking');

    expect(await screen.findByTestId('aviso-picking-lista')).toBeTruthy();
    expect(container.textContent).not.toMatch(/Nenhuma task de picking/i);
  });

  it('ZERO real: aí sim a frase é verdadeira, e sem aviso', async () => {
    const { container } = renderAba('picking');

    expect(await screen.findByText(/Nenhuma task de picking/i)).toBeTruthy();
    expect(screen.queryByTestId('aviso-picking-lista')).toBeNull();
    expect(container.textContent).toBeTruthy();
  });

  it('OFFLINE: não afirma vazio — diz que falta rede', async () => {
    onlineManager.setOnline(false);
    const { container } = renderAba('picking');

    const aviso = await screen.findByTestId('aviso-picking-lista');
    expect(aviso.getAttribute('data-estado')).toBe('sem-rede');
    expect(container.textContent).not.toMatch(/Nenhuma task de picking/i);
  });
});

/**
 * Movimentações e Auditoria leem o picking V2 (plano 2026-12-13 PR 0.2): duas fontes por página
 * (`picking_eventos` + `picking_leituras`) e uma 3ª leitura de contexto (`picking_tarefas`). Cada
 * uma, falhando SOZINHA, precisa virar aviso — o mock por tabela deixa as outras responderem.
 */
const CHAVE_MOV = ['picking-v2-movimentacoes', 'oben', 'todas', ''];
const CHAVE_AUD = ['picking-v2-auditoria', 'oben'];
const EVENTO_FALTA = {
  id: 'e1', tarefa_id: 't1', linha_id: null, tipo: 'falta', de_status: 'em_separacao',
  para_status: 'aguardando_ajuste', operador_id: null,
  detalhe: { resultado: { ok: true, faltante: 2 }, observacao: 'sem peça' },
  criado_em: '2026-12-13T10:00:00+00:00',
};

describe('Picking (aba "movimentacoes", v2) — vazio é afirmação, erro é aviso', () => {
  for (const tabela of ['picking_eventos', 'picking_leituras']) {
    it(`ERRO em ${tabela}: query em erro, aviso visível, sem "Nenhuma movimentação"`, async () => {
      falharEm = tabela;
      const { qc, container } = renderAba('movimentacoes');

      await waitFor(() => expect(qc.getQueryState(CHAVE_MOV)?.status).toBe('error'));
      expect(await screen.findByTestId('aviso-picking-eventos')).toBeTruthy();
      expect(container.textContent).not.toMatch(/Nenhuma movimentação/i);
    });
  }

  it('ERRO só no CONTEXTO (picking_tarefas): não mostra a lista como se lida', async () => {
    dados = { picking_eventos: [EVENTO_FALTA] };
    falharEm = 'picking_tarefas';
    const { qc } = renderAba('movimentacoes');

    await waitFor(() => expect(qc.getQueryState(CHAVE_MOV)?.status).toBe('error'));
    expect(await screen.findByTestId('aviso-picking-eventos')).toBeTruthy();
  });

  it('ZERO real: a frase é dita, sem aviso, e o estado vazio explica que não houve separação pelo app', async () => {
    renderAba('movimentacoes');

    expect(await screen.findByText(/Nenhuma movimentação com estes filtros/i)).toBeTruthy();
    expect(await screen.findByText(/Ainda não houve separação pelo app/i)).toBeTruthy();
    expect(screen.queryByTestId('aviso-picking-eventos')).toBeNull();
  });

  it('com evento: mostra o movimento e o pedido do contexto', async () => {
    dados = {
      picking_eventos: [{ ...EVENTO_FALTA, tipo: 'criada', de_status: null, para_status: 'aguardando', detalhe: {} }],
      picking_tarefas: [{ id: 't1', numero_pedido: 'PV-123', cliente_nome: 'Marcenaria X', status: 'aguardando' }],
    };
    renderAba('movimentacoes');

    expect(await screen.findByText('Entrou na fila')).toBeTruthy();
    expect(await screen.findByText('PV-123')).toBeTruthy();
  });
});

describe('Picking (aba "auditoria", v2) — ocorrências de falta/estorno/suspensão/bloqueio', () => {
  for (const tabela of ['picking_eventos', 'picking_leituras']) {
    it(`ERRO em ${tabela}: aviso, sem afirmar "Nenhuma falta"`, async () => {
      falharEm = tabela;
      const { qc, container } = renderAba('auditoria');

      await waitFor(() => expect(qc.getQueryState(CHAVE_AUD)?.status).toBe('error'));
      expect(await screen.findByTestId('aviso-picking-auditoria')).toBeTruthy();
      expect(container.textContent).not.toMatch(/Nenhuma falta/i);
    });
  }

  it('ZERO real: a frase é dita, sem aviso', async () => {
    renderAba('auditoria');

    expect(await screen.findByText(/Nenhuma falta, estorno, suspensão ou bloqueio/i)).toBeTruthy();
    expect(screen.queryByTestId('aviso-picking-auditoria')).toBeNull();
  });

  it('falta cuja tarefa já saiu de aguardando_ajuste aparece como resolvida (inclusive resolvidas)', async () => {
    dados = {
      picking_eventos: [EVENTO_FALTA],
      picking_tarefas: [{ id: 't1', numero_pedido: 'PV-9', cliente_nome: null, status: 'separado' }],
    };
    renderAba('auditoria');

    expect(await screen.findByText('Falta')).toBeTruthy();
    expect(await screen.findByText(/resolvida/)).toBeTruthy();
    expect(screen.getByText('sem peça')).toBeTruthy();
  });
});
