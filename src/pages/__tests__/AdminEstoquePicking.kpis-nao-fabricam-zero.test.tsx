import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { render, screen, waitFor, fireEvent } from '@testing-library/react';
import { QueryClient, QueryClientProvider, onlineManager } from '@tanstack/react-query';
import { MemoryRouter } from 'react-router-dom';

/**
 * Guard da classe IRMÃ da que some: `ausente → zero` (CLAUDE.md §Money-path).
 *
 * O painel de KPIs (desde 2026-12-13 lendo o picking V2, `picking_tarefas`) PINTA o card. A leitura que falha deixa `data === undefined`, o `??` a converte em "0", e o separador
 * lê "0 Tasks Abertas" / "0 SKUs Críticos" / "0,0% FEFO" como afirmação sobre o chão de fábrica.
 * É pior que sumir: um número tem exatamente a mesma aparência quando é medido e quando é
 * fabricado, então nada na tela convida a desconfiar.
 *
 * ⚠️ DENOMINADOR (psql-ro, 2026-09-07) — as duas metades NÃO são iguais:
 *   `picking_tasks`/`picking_task_items`/`picking_events` = 0 linhas → dano ainda hipotético.
 *   `inventory_position` = 3.166 linhas (colacor_vendas 1.452 · vendas 837 · oben 828), com
 *   5/1/1 SKUs de saldo ≤ 0 → o card "SKUs Críticos" e a aba Estoque JÁ servem dado real, e a
 *   negativa de permissão da view operacional (`has_role`, medida no psql-ro) é o modo de falha
 *   ESPERADO ali. Para esses dois sítios o "0" não é risco futuro: é a mentira de hoje.
 *
 * O primeiro caso de cada bloco afirma o estado da QUERY, senão o guard aprovaria um fix inerte
 * (degradar o card não é alcançável enquanto o `queryFn` engolir o erro).
 *
 * As queries rodam de verdade; só o supabase é mockado, roteado por tabela.
 */

type Resposta = { data: unknown; error: { message: string } | null; count?: number | null };

let falharEm: string | null = null;
let dados: Record<string, unknown[]> = {};
// Contagem `head:true` por tabela — o mock não filtra, então "separadas hoje" (count sobre
// picking_tarefas) precisa de valor próprio, senão herdaria o tamanho da fila.
let contagens: Record<string, number | null> = {};
// Chamadas `.or()`/`.is()` por tabela — a busca e o "desconhecido" do Estoque rodam NO SERVIDOR, e
// é isto que o prova (o mock não filtra; filtrar no navegador não deixaria rastro aqui).
let chamadas: { t: string; metodo: string; args: unknown[] }[] = [];
const ERRO: Resposta = { data: null, error: { message: 'permission denied' }, count: null };
const ok = (t: string, head: boolean, sufixo = ''): Resposta => {
  const linhas = dados[t] ?? [];
  const chave = `${t}${sufixo}`;
  const contagem = chave in contagens ? contagens[chave] : linhas.length;
  return { data: head ? null : linhas, error: null, count: head ? contagem : linhas.length };
};

function builder(t: string) {
  let head = false;
  let sufixo = '';
  const q: Record<string, unknown> = {};
  for (const m of ['order', 'limit', 'in', 'not', 'lte', 'lt', 'gte', 'ilike', 'range', 'maybeSingle']) q[m] = () => q;
  for (const m of ['or', 'is', 'eq']) {
    q[m] = (...args: unknown[]) => {
      chamadas.push({ t, metodo: m, args });
      if (m === 'is') sufixo = ':is-null';
      return q;
    };
  }
  q.select = (_c: string, opts?: { head?: boolean }) => {
    head = !!opts?.head;
    return q;
  };
  q.then = (cb: (r: Resposta) => unknown) => Promise.resolve(t === falharEm ? ERRO : ok(t, head, sufixo)).then(cb);
  return q;
}

vi.mock('@/integrations/supabase/client', () => ({
  supabase: { from: (t: string) => builder(t) },
}));
vi.mock('@/lib/analytics', () => ({ track: vi.fn() }));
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

/**
 * O VALOR do card, lido pela estrutura (label e valor são irmãos no mesmo `<div>`) — não por
 * `getByText('0')`, que casaria com qualquer "0" da página e passaria verde pelo card errado.
 */
async function valorDoCard(label: string) {
  const el = await screen.findByText(label);
  return el.nextElementSibling?.textContent ?? '';
}

/**
 * Espera a query ASSENTAR antes de ler o card — e esta espera é a asserção, não cerimônia.
 *
 * MEDIDO no laço de falsificação (2026-09-07): durante o loading o card já exibe o valor
 * TRANSITÓRIO — `fefoCompliance?.pct == null` é true quando `data` ainda é `undefined`, então o
 * FEFO mostra "—" antes de qualquer leitura acontecer. Um `waitFor(() => expect(valor).toBe('—'))`
 * passava na PRIMEIRA tentativa, e o teste aprovava o spinner em vez da medição: sabotar
 * `pct: null → 0` ficava VERDE. O espelho vale para os counts, que mostram "0" no loading
 * (`undefined ?? 0`) — ali um teste de "ZERO real" passaria sem nunca ver o zero medido.
 */
async function assentar(
  qc: QueryClient,
  chave: readonly unknown[],
  status: 'success' | 'error',
) {
  await waitFor(() => expect(qc.getQueryState([...chave])?.status).toBe(status));
}

beforeEach(() => { falharEm = null; dados = {}; contagens = {}; chamadas = []; });
afterEach(() => { onlineManager.setOnline(true); vi.restoreAllMocks(); });

const FILA = ['picking-v2-supervisor', 'fila', 'oben'] as const;
const SEPARADAS = ['picking-v2-supervisor', 'separadas-hoje', 'oben'] as const;
const tarefa = (id: string, status: string, ausente_rodadas = 0, incluido_em: string | null = null) => ({
  id, account: 'oben', omie_codigo_pedido: Number(id.replace(/\D/g, '')) || 1, numero_pedido: id, cliente_nome: null,
  status, revisao: 1, estado_seq: 1, operador_id: null, atribuicao_id: null,
  motivo_bloqueio: status === 'bloqueado_dado' ? 'sem EAN' : null, ausente_rodadas, incluido_em,
  pega_em: null, atualizado_em: '2026-12-13T10:00:00Z', ausente_desde: null,
});

describe('KPIs — leem o picking V2 e a leitura que falhou não vira o número "0"', () => {
  it('a fila v2 entra em ERRO quando picking_tarefas falha (o queryFn lança)', async () => {
    falharEm = 'picking_tarefas';
    const { qc } = renderAba('picking');

    await waitFor(() => expect(qc.getQueryState([...FILA])?.status).toBe('error'));
  });

  it('ERRO: os cards da fila e "Separadas hoje" mostram "—", nunca "0", e o bloco FALA', async () => {
    falharEm = 'picking_tarefas';
    const { qc } = renderAba('picking');

    await assentar(qc, FILA, 'error');
    await assentar(qc, SEPARADAS, 'error');
    for (const label of ['Aguardando', 'Em separação', 'Suspensas / bloqueadas', 'Separadas hoje', 'Mais velha na fila']) {
      expect(await valorDoCard(label)).toBe('—');
    }
    expect((await screen.findByTestId('aviso-picking-kpis')).getAttribute('data-estado')).toBe('erro');
  });

  it('não lê mais o v1: picking_tasks falhando não derruba nenhum KPI', async () => {
    falharEm = 'picking_tasks';
    const { qc } = renderAba('picking');

    await assentar(qc, FILA, 'success');
    expect(await valorDoCard('Aguardando')).toBe('0');
    expect(screen.queryByTestId('aviso-picking-kpis')).toBeNull();
  });

  it('FEFO Compliance saiu da tela (o v2 não tem lote)', async () => {
    const { qc } = renderAba('picking');
    await assentar(qc, FILA, 'success');
    expect(screen.queryByText('FEFO Compliance')).toBeNull();
  });

  it('a query de Ruptura entra em ERRO quando a view operacional nega permissão', async () => {
    falharEm = 'inventory_position_operacional';
    const { qc } = renderAba('picking');

    await waitFor(() => {
      expect(qc.getQueryState(['pk-ruptura', 'OBEN'])?.status).toBe('error');
    });
  });

  it('ERRO na view: "Ruptura" mostra "—" — o "0" aqui seria "estoque sadio"', async () => {
    falharEm = 'inventory_position_operacional';
    const { qc } = renderAba('picking');

    await assentar(qc, ['pk-ruptura', 'OBEN'], 'error');
    expect(await valorDoCard('Ruptura')).toBe('—');
    expect(await screen.findByTestId('aviso-picking-kpis')).toBeTruthy();
  });

  it('ZERO real: counts mostram "0", a idade da mais velha é "—" (fila vazia não tem idade), sem aviso', async () => {
    const { qc } = renderAba('picking');

    await assentar(qc, FILA, 'success');
    await assentar(qc, SEPARADAS, 'success');
    await assentar(qc, ['pk-ruptura', 'OBEN'], 'success');
    expect(await valorDoCard('Aguardando')).toBe('0');
    expect(await valorDoCard('Em separação')).toBe('0');
    expect(await valorDoCard('Separadas hoje')).toBe('0');
    expect(await valorDoCard('Mais velha na fila')).toBe('—');
    expect(await valorDoCard('Ruptura')).toBe('0');
    expect(screen.queryByTestId('aviso-picking-kpis')).toBeNull();
  });

  it('classificação única: ausentes ≥2× ficam FORA dos contadores e aparecem à parte com contagem', async () => {
    dados = {
      picking_tarefas: [
        tarefa('P1', 'aguardando', 0, '2026-12-13T09:00:00Z'),
        tarefa('P2', 'aguardando', 1, '2026-12-13T09:30:00Z'),
        tarefa('P3', 'aguardando', 2, '2026-11-01T00:00:00Z'),
        tarefa('P4', 'em_separacao', 2),
        tarefa('P5', 'suspensa_alteracao'),
        tarefa('P6', 'bloqueado_dado'),
      ],
    };
    contagens = { picking_tarefas: 3 };
    const { qc } = renderAba('picking');

    await assentar(qc, FILA, 'success');
    await assentar(qc, SEPARADAS, 'success');
    expect(await valorDoCard('Aguardando')).toBe('2');
    expect(await valorDoCard('Em separação')).toBe('0');
    expect(await valorDoCard('Suspensas / bloqueadas')).toBe('2');
    expect(await valorDoCard('Separadas hoje')).toBe('3');
    expect((await screen.findByTestId('kpi-fora-da-listagem')).textContent).toMatch(/\+ 2 fora da listagem/);
  });

  it('Ruptura conta só a consulta ≤ 0 (ativos), e o saldo NULL aparece À PARTE como desconhecido', async () => {
    contagens = { inventory_position_operacional: 102, 'inventory_position_operacional:is-null': 4 };
    const { qc } = renderAba('picking');

    await assentar(qc, ['pk-ruptura', 'OBEN'], 'success');
    expect(await valorDoCard('Ruptura')).toBe('102');
    expect((await screen.findByTestId('kpi-saldo-desconhecido')).textContent).toMatch(/\+ 4 SKUs ativos com saldo\s+desconhecido/);
    expect(chamadas.some((c) => c.metodo === 'is' && c.args[0] === 'saldo' && c.args[1] === null)).toBe(true);
    // Ruptura é de SKU ATIVO: sem este filtro voltaria a contar os 33 inativos de vendas.
    expect(chamadas.some((c) => c.metodo === 'eq' && c.args[0] === 'omie_products.ativo' && c.args[1] === true)).toBe(true);
  });

  it('desconhecido = 0 medido: sem a linha de desconhecido (controle)', async () => {
    contagens = { inventory_position_operacional: 7, 'inventory_position_operacional:is-null': 0 };
    const { qc } = renderAba('picking');

    await assentar(qc, ['pk-ruptura', 'OBEN'], 'success');
    expect(await valorDoCard('Ruptura')).toBe('7');
    expect(screen.queryByTestId('kpi-saldo-desconhecido')).toBeNull();
  });

  it('contagem que não veio (count null sem erro) → "—", nunca "0 em ruptura"', async () => {
    contagens = { inventory_position_operacional: null, 'inventory_position_operacional:is-null': null };
    const { qc } = renderAba('picking');

    await assentar(qc, ['pk-ruptura', 'OBEN'], 'success');
    expect(await valorDoCard('Ruptura')).toBe('—');
    expect(screen.queryByTestId('kpi-saldo-desconhecido')).toBeNull();
  });

  it('OFFLINE: cards mudos e aviso de rede — não um painel de zeros', async () => {
    onlineManager.setOnline(false);
    renderAba('picking');

    const aviso = await screen.findByTestId('aviso-picking-kpis');
    expect(aviso.getAttribute('data-estado')).toBe('sem-rede');
    expect(await valorDoCard('Aguardando')).toBe('—');
  });
});

describe('Itens da task expandida — "Sem itens." e o spinner eterno', () => {
  const UMA_TASK = [{ id: 'task-aaa-1111', sales_order_id: 'so-1', status: 'pendente', assigned_to: null, created_at: '2026-09-01T10:00:00Z' }];

  async function expandir() {
    const linha = (await screen.findByText('task-aaa')).closest('tr');
    fireEvent.click(linha!.querySelector('button')!);
  }

  it('a query dos itens entra em ERRO quando o select falha', async () => {
    dados = { picking_tasks: UMA_TASK };
    falharEm = 'picking_task_items';
    const { qc } = renderAba('picking');
    await expandir();

    await waitFor(() => {
      expect(qc.getQueryState(['pk-picking-items', 'task-aaa-1111'])?.status).toBe('error');
    });
  });

  it('ERRO: não diz "Sem itens." nem trava em "Carregando itens..."', async () => {
    dados = { picking_tasks: UMA_TASK };
    falharEm = 'picking_task_items';
    const { container } = renderAba('picking');
    await expandir();

    expect(await screen.findByTestId('aviso-picking-itens')).toBeTruthy();
    expect(container.textContent).not.toMatch(/Sem itens/i);
    expect(container.textContent).not.toMatch(/Carregando itens/i);
  });

  it('ZERO real: aí sim "Sem itens.", e sem aviso', async () => {
    dados = { picking_tasks: UMA_TASK, picking_task_items: [] };
    renderAba('picking');
    await expandir();

    expect(await screen.findByText(/Sem itens/i)).toBeTruthy();
    expect(screen.queryByTestId('aviso-picking-itens')).toBeNull();
  });
});

describe('Aba Estoque — fonte VIVA (3.166 linhas em prod)', () => {
  it('a query de inventário entra em ERRO quando a view nega permissão', async () => {
    falharEm = 'inventory_position_operacional';
    const { qc } = renderAba('estoque');

    await waitFor(() => {
      expect(qc.getQueryState(['pk-inventory', 'OBEN', 'todos', ''])?.status).toBe('error');
    });
  });

  it('ERRO: não diz "Nenhum SKU encontrado." — diz que não conseguiu ler', async () => {
    falharEm = 'inventory_position_operacional';
    const { container } = renderAba('estoque');

    expect(await screen.findByTestId('aviso-picking-inventario')).toBeTruthy();
    expect(container.textContent).not.toMatch(/Nenhum SKU encontrado/i);
  });

  it('ZERO real: aí sim "Nenhum SKU encontrado.", e sem aviso', async () => {
    const { container } = renderAba('estoque');

    expect(await screen.findByText(/Nenhum SKU encontrado/i)).toBeTruthy();
    expect(screen.queryByTestId('aviso-picking-inventario')).toBeNull();
    expect(container.textContent).toBeTruthy();
  });

  it('busca da URL vai ao SERVIDOR (.or no omie_products, por código E descrição) — não filtra no navegador', async () => {
    const qc = new QueryClient({ defaultOptions: { queries: { retry: false, gcTime: 0 } } });
    render(
      <QueryClientProvider client={qc}>
        <MemoryRouter initialEntries={['/admin/estoque/picking?tab=estoque&eq_busca=seladora&eq_filtro=desconhecido']}>
          <AdminEstoquePicking />
        </MemoryRouter>
      </QueryClientProvider>,
    );

    await assentar(qc, ['pk-inventory', 'OBEN', 'desconhecido', 'seladora'], 'success');
    const or = chamadas.find((c) => c.t === 'inventory_position_operacional' && c.metodo === 'or');
    expect(or?.args).toEqual(['codigo.ilike.%seladora%,descricao.ilike.%seladora%', { referencedTable: 'omie_products' }]);
    expect(chamadas.some((c) => c.t === 'inventory_position_operacional' && c.metodo === 'is')).toBe(true);
  });

  it('linha com saldo NULL é "Saldo desconhecido" e mostra "—", nunca "0.00"', async () => {
    dados = {
      inventory_position_operacional: [
        { id: 'a', omie_codigo_produto: 11, saldo: null, synced_at: null, omie_products: { codigo: 'SKU-A', descricao: 'Verniz', ativo: true } },
        { id: 'b', omie_codigo_produto: 12, saldo: 0, synced_at: null, omie_products: { codigo: 'SKU-B', descricao: 'Seladora', ativo: true } },
        { id: 'c', omie_codigo_produto: 13, saldo: 0, synced_at: null, omie_products: { codigo: 'SKU-C', descricao: 'Antigo', ativo: false } },
      ],
    };
    renderAba('estoque');

    const linhaA = (await screen.findByText('SKU-A')).closest('tr')!;
    expect(linhaA.getAttribute('data-situacao')).toBe('desconhecido');
    expect(linhaA.textContent).not.toMatch(/0\.00/);
    expect((await screen.findByText('SKU-B')).closest('tr')!.getAttribute('data-situacao')).toBe('ruptura');
    expect((await screen.findByText('SKU-C')).closest('tr')!.getAttribute('data-situacao')).toBe('inativo');
  });

  it('OFFLINE: não afirma estoque vazio — diz que falta rede', async () => {
    onlineManager.setOnline(false);
    const { container } = renderAba('estoque');

    const aviso = await screen.findByTestId('aviso-picking-inventario');
    expect(aviso.getAttribute('data-estado')).toBe('sem-rede');
    expect(container.textContent).not.toMatch(/Nenhum SKU encontrado/i);
  });
});
