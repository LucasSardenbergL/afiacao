import { describe, it, expect, vi, beforeEach } from 'vitest';
import { fireEvent, render, screen } from '@testing-library/react';
import { MemoryRouter } from 'react-router-dom';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';

/**
 * Compras é SÓ MASTER para escrever (o servidor recusa o resto com 403/42501). Em Gerir pedidos o
 * funcionário continua VENDO a fila; os botões que o servidor recusaria somem (Aprovar, Disparar,
 * Cancelar, Importar do portal) ou ficam desabilitados (Sincronizar e recalcular), com a explicação.
 *
 * A página roda de verdade; só o supabase e o papel (useAuth — identidade REAL) são mockados.
 */
type Resposta = { data: unknown; error: { message: string } | null };

let pedidosDoCiclo: unknown[] = [];
const pedido = (over: Record<string, unknown> = {}) => ({
  id: 41, empresa: 'colacor_sc', data_ciclo: '2026-11-08', fornecedor_nome: 'Sayerlack',
  fornecedor_id: 9, status: 'pendente_aprovacao', valor_total: 1234.5, itens_count: 3,
  status_envio_portal: null, criado_em: '2026-11-08T09:00:00Z', ...over,
});

function resposta(tabela: string, colunas: string[]): Resposta {
  if (tabela === 'pedido_compra_sugerido' && colunas.some((c) => c.startsWith('status.eq.falha_envio'))) {
    return { data: [], error: null };
  }
  if (tabela === 'pedido_compra_sugerido' && colunas.includes('data_ciclo')) {
    return { data: pedidosDoCiclo, error: null };
  }
  return { data: [], error: null };
}
function chain(tabela: string): unknown {
  const colunas: string[] = [];
  const c: Record<string, unknown> = {};
  for (const m of [
    'select', 'eq', 'gte', 'lt', 'lte', 'gt', 'is', 'not', 'in', 'order', 'limit',
    'range', 'or', 'neq', 'filter', 'single', 'maybeSingle', 'contains',
    'upsert', 'insert', 'update', 'delete',
  ]) {
    c[m] = (arg?: unknown) => {
      if (typeof arg === 'string') colunas.push(arg);
      return c;
    };
  }
  c.then = (resolve: (v: Resposta) => void) => resolve(resposta(tabela, colunas));
  return c;
}

const rpc = vi.fn((_fn: string, _args?: unknown) => Promise.resolve({ data: null, error: null }));
const invoke = vi.fn((_fn: string, _args?: unknown) => Promise.resolve({ data: null, error: null }));
vi.mock('@/integrations/supabase/client', () => ({
  supabase: {
    from: (t: string) => chain(t),
    rpc: (fn: string, args?: unknown) => rpc(fn, args),
    functions: { invoke: (fn: string, args?: unknown) => invoke(fn, args) },
    channel: () => {
      const ch = { on: () => ch, subscribe: () => ch };
      return ch;
    },
    removeChannel: () => Promise.resolve('ok'),
  },
}));

const user = { id: 'u-1' };
const auth = { user, isMaster: true, isEmployee: false, isGestorComercial: false, isStaff: true, loading: false };
vi.mock('@/contexts/AuthContext', () => ({ useAuth: () => auth }));
vi.mock('sonner', () => ({ toast: { error: vi.fn(), success: vi.fn(), message: vi.fn(), info: vi.fn(), warning: vi.fn() } }));
vi.mock('@/lib/analytics', () => ({ track: vi.fn(), captureException: vi.fn() }));

import AdminReposicaoPedidos from '../AdminReposicaoPedidos';

function renderPagina() {
  const qc = new QueryClient({ defaultOptions: { queries: { retry: false, gcTime: 0 } } });
  return render(
    <QueryClientProvider client={qc}>
      <MemoryRouter initialEntries={['/admin/reposicao/pedidos']}>
        <AdminReposicaoPedidos />
      </MemoryRouter>
    </QueryClientProvider>,
  );
}

const ESCRITAS_DE_COMPRA = /gerar_pedidos|cancelar_pedido|aprovar_pedido|salvar_ajustes|remover_itens|aceitar_portal/;
const botao = (nome: RegExp | string) => screen.queryByRole('button', { name: nome });

beforeEach(() => {
  auth.isMaster = true;
  auth.isEmployee = false;
  auth.isGestorComercial = false;
  rpc.mockClear();
  invoke.mockClear();
  pedidosDoCiclo = [
    pedido({ id: 41, status: 'pendente_aprovacao' }),
    pedido({ id: 42, status: 'aprovado_aguardando_disparo' }),
  ];
});

describe('Gerir pedidos — master age', () => {
  it('vê Aprovar, Disparar, Cancelar pedido, Importar do portal e Sincronizar habilitado; sem aviso', async () => {
    renderPagina();
    expect(await screen.findByRole('button', { name: 'Aprovar' })).toBeTruthy();
    expect(botao('Disparar')).not.toBeNull();
    expect(screen.queryAllByRole('button', { name: 'Cancelar pedido' }).length).toBe(2);
    expect(botao(/Importar do portal/)).not.toBeNull();
    expect((botao(/Sincronizar e recalcular/) as HTMLButtonElement).disabled).toBe(false);
    expect(screen.queryByTestId('aviso-so-master')).toBeNull();
  });
});

describe('Gerir pedidos — funcionário vê, não age', () => {
  beforeEach(() => {
    auth.isMaster = false;
    auth.isEmployee = true;
  });

  it('vê os pedidos e os Detalhes; sem Aprovar, Disparar, Cancelar nem Importar; Sincronizar desabilitado; com a explicação', async () => {
    renderPagina();
    // continua VENDO a fila
    expect((await screen.findAllByRole('button', { name: /Detalhes/ })).length).toBe(2);
    expect(screen.getAllByText('Sayerlack').length).toBeGreaterThan(0);

    expect(botao('Aprovar')).toBeNull();
    expect(botao('Disparar')).toBeNull();
    expect(botao('Cancelar pedido')).toBeNull();
    expect(botao(/Importar do portal/)).toBeNull();
    expect((botao(/Sincronizar e recalcular/) as HTMLButtonElement).disabled).toBe(true);

    expect(screen.getByTestId('aviso-so-master').textContent).toContain('Só o master aprova e dispara compras');
  });

  it('gestor comercial que não é master também não ganha override nem disparo', async () => {
    auth.isGestorComercial = true;
    pedidosDoCiclo = [pedido({ id: 43, status: 'falha_envio', resposta_canal: { gate: 'minimo_faturamento' } })];
    renderPagina();
    expect((await screen.findAllByRole('button', { name: /Detalhes/ })).length).toBeGreaterThan(0);
    expect(botao(/Disparar/)).toBeNull();
  });

  it('nenhuma escrita de compra é chamada só por abrir a tela', async () => {
    renderPagina();
    await screen.findAllByRole('button', { name: /Detalhes/ });
    expect(rpc.mock.calls.map((c) => c[0]).filter((fn) => ESCRITAS_DE_COMPRA.test(fn))).toEqual([]);
    expect(invoke.mock.calls.map((c) => c[0]).filter((fn) => /disparar|conciliar|importar|encerrar|vision/.test(fn))).toEqual([]);
  });
});

describe('Gerir pedidos — seleção para aprovar em lote', () => {
  it('master marca o pendente e abre o resumo; guardrail não marca; aprovado não tem caixa', async () => {
    pedidosDoCiclo.push(pedido({ id: 43, status: 'bloqueado_guardrail' }));
    renderPagina();
    const caixa = await screen.findByRole('checkbox', { name: /Marcar pedido 41/ });
    expect((screen.getByRole('checkbox', { name: /Marcar pedido 43/ }) as HTMLButtonElement).disabled).toBe(true);
    expect(screen.queryByRole('checkbox', { name: /Marcar pedido 42/ })).toBeNull();
    expect(botao(/Revisar e aprovar/)).toBeNull();
    fireEvent.click(caixa);
    fireEvent.click(screen.getByRole('button', { name: 'Revisar e aprovar 1' }));
    expect(await screen.findByRole('dialog', { name: 'Revisar antes de aprovar' })).toBeTruthy();
    expect(rpc.mock.calls.filter(([nome]) => ESCRITAS_DE_COMPRA.test(String(nome)))).toEqual([]);
  });

  it('funcionário não vê caixa nem barra de lote', async () => {
    auth.isMaster = false;
    auth.isEmployee = true;
    renderPagina();
    expect((await screen.findAllByText('Sayerlack')).length).toBeGreaterThan(0);
    expect(screen.queryAllByRole('checkbox')).toEqual([]);
    expect(screen.queryByTestId('barra-lote')).toBeNull();
  });
});
