import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import type { ReactElement } from 'react';
import { render, act } from '@testing-library/react';
import { MemoryRouter } from 'react-router-dom';
import { QueryClient, QueryClientProvider, onlineManager, focusManager } from '@tanstack/react-query';

/**
 * Cadência de leitura de "Gerir pedidos" (revisão Codex 2026-12-19, item velocidade): quantas idas ao
 * banco a tela faz ao abrir, parada por 2 minutos e a cada evento do Realtime.
 *
 * A PÁGINA roda de verdade; só o supabase é mockado, e cada `from(tabela)`/`rpc(nome)` conta uma ida.
 * O canal do Realtime é capturado para o teste dizer o estado da conexão (SUBSCRIBED/CHANNEL_ERROR) e
 * disparar um evento de `pedido_compra_sugerido`, como a geração ou o disparo fariam por fora da tela.
 */
type Resposta = { data: unknown; error: { message: string } | null };

const idas: string[] = [];

function chain(tabela: string): unknown {
  const filtros: string[] = [];
  const c: Record<string, unknown> = {};
  for (const m of [
    'select', 'eq', 'gte', 'lt', 'lte', 'gt', 'is', 'not', 'in', 'order', 'limit',
    'range', 'or', 'neq', 'filter', 'single', 'maybeSingle', 'contains',
  ]) {
    c[m] = (arg?: unknown) => {
      if (m === 'or' && typeof arg === 'string') filtros.push('atencao');
      if (m === 'lt') filtros.push('anteriores');
      return c;
    };
  }
  c.then = (resolve: (v: Resposta) => void) => {
    // O rótulo só sai na hora da ida (o `then`): é quando a chain já tem todos os filtros.
    idas.push(filtros.length > 0 ? `${tabela}:${filtros.join(',')}` : tabela);
    resolve({ data: [], error: null });
  };
  return c;
}

let statusDoCanal: ((s: string) => void) | null = null;
let eventoDoCanal: (() => void) | null = null;

vi.mock('@/integrations/supabase/client', () => ({
  supabase: {
    from: (t: string) => chain(t),
    rpc: (nome: string) => {
      const r = { data: nome === 'reposicao_po_a_baixar_v2' ? [] : null, error: null };
      // `reposicao_po_a_baixar_v2` é paginada (.order/.range) — a chain do rpc precisa encadear também.
      const c: Record<string, unknown> = {};
      for (const m of ['order', 'range']) c[m] = () => c;
      c.then = (resolve: (v: Resposta) => void) => {
        idas.push(`rpc:${nome}`);
        resolve(r);
      };
      return c;
    },
    functions: { invoke: () => Promise.resolve({ data: null, error: null }) },
    channel: () => {
      const ch = {
        on: (_t: string, _f: unknown, cb: () => void) => {
          eventoDoCanal = cb;
          return ch;
        },
        subscribe: (cb?: (s: string) => void) => {
          statusDoCanal = cb ?? null;
          return ch;
        },
      };
      return ch;
    },
    removeChannel: () => Promise.resolve('ok'),
  },
}));
vi.mock('@/contexts/AuthContext', () => {
  const user = { id: 'master-1' };
  return {
    useAuth: () => ({ user, isMaster: true, isGestorComercial: false, isStaff: true, loading: false }),
  };
});
vi.mock('sonner', () => ({ toast: { error: vi.fn(), success: vi.fn(), message: vi.fn(), info: vi.fn() } }));
vi.mock('@/lib/analytics', () => ({ track: vi.fn(), captureException: vi.fn() }));

import AdminReposicaoPedidos from '../AdminReposicaoPedidos';

function renderPagina() {
  // staleTime 60s e sem refetch-on-focus: o default do app (§Stack).
  const qc = new QueryClient({
    defaultOptions: { queries: { retry: false, staleTime: 60_000, refetchOnWindowFocus: false } },
  });
  const ui = (): ReactElement => (
    <QueryClientProvider client={qc}>
      <MemoryRouter initialEntries={['/admin/reposicao/pedidos']}>
        <AdminReposicaoPedidos />
      </MemoryRouter>
    </QueryClientProvider>
  );
  return render(ui());
}

const passar = async (ms: number) => {
  await act(async () => {
    await vi.advanceTimersByTimeAsync(ms);
  });
};

function contar(lista: readonly string[]): Record<string, number> {
  const r: Record<string, number> = {};
  for (const k of lista) r[k] = (r[k] ?? 0) + 1;
  return r;
}

beforeEach(() => {
  vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout', 'setInterval', 'clearInterval', 'Date'] });
  vi.setSystemTime(new Date('2026-12-21T10:00:00-03:00'));
  onlineManager.setOnline(true);
  focusManager.setFocused(true);
  idas.length = 0;
  statusDoCanal = null;
  eventoDoCanal = null;
});
afterEach(() => {
  vi.useRealTimers();
  focusManager.setFocused(undefined);
});

async function abrirEContar(statusRealtime: 'SUBSCRIBED' | 'CHANNEL_ERROR') {
  renderPagina();
  await passar(1_000);
  act(() => statusDoCanal?.(statusRealtime));
  await passar(1_000);
  const carregamento = idas.length;
  idas.length = 0;
  await passar(120_000);
  const parada = [...idas];
  return { carregamento, parada };
}

describe('Gerir pedidos — cadência de leitura', () => {
  it('Realtime conectado: o polling vira contingência (poucas idas em 2 min parada)', async () => {
    const { carregamento, parada } = await abrirEContar('SUBSCRIBED');
    console.info('[cadencia] realtime OK — carregamento:', carregamento, '· 2 min parada:', parada.length, contar(parada));
    // A lista do dia e a fila de atenção (as leituras grandes, `select *`) não repolam em 2 min
    // quando o Realtime está de pé: quem as atualiza é o evento.
    expect(parada.filter((k) => k.startsWith('pedido_compra_sugerido'))).toEqual([]);
    // Idem o que nasce na geração do ciclo, junto com os pedidos.
    expect(parada).not.toContain('reposicao_motor_run');
    expect(parada).not.toContain('reposicao_estoque_nao_confirmado_log');
    // O que segue em 60s fica de propósito fora do Realtime de pedido: o par do detector de PO sumido
    // (marcador × candidatos, mesma cadência para não abrir a janela entre as duas leituras), o frescor
    // do estoque e o alerta de SKU sem fornecedor. Antes desta entrega: 25 idas em 2 min.
    expect(parada.length).toBeLessThanOrEqual(10);
  });

  it('Realtime caído: volta à cadência curta — a tela não fica velha calada', async () => {
    const { parada } = await abrirEContar('CHANNEL_ERROR');
    console.info('[cadencia] realtime caído — 2 min parada:', parada.length, contar(parada));
    // 30s → 4 leituras da lista do dia em 2 min (hoje), mesma cadência de antes desta entrega.
    expect(parada.filter((k) => k === 'pedido_compra_sugerido').length).toBeGreaterThanOrEqual(4);
  });

  it('evento de pedido recarrega só o que lê pedido — não o marcador nem a fila de PO a baixar', async () => {
    await abrirEContar('SUBSCRIBED');
    idas.length = 0;
    act(() => eventoDoCanal?.());
    await passar(3_000);
    const recarregou = contar(idas);
    console.info('[cadencia] 1 evento de pedido recarregou:', idas.length, recarregou);
    expect(recarregou['pedido_compra_sugerido']).toBeGreaterThanOrEqual(1);
    expect(recarregou['pedido_compra_sugerido:atencao']).toBeGreaterThanOrEqual(1);
    expect(recarregou['rpc:sayerlack_painel_portal']).toBeGreaterThanOrEqual(1);
    expect(recarregou['rpc:reposicao_pos_marcador']).toBeUndefined();
    expect(recarregou['rpc:reposicao_po_a_baixar_v2']).toBeUndefined();
  });

  it('reconexão do Realtime revalida uma vez (eventos perdidos na queda)', async () => {
    await abrirEContar('SUBSCRIBED');
    act(() => statusDoCanal?.('CHANNEL_ERROR'));
    idas.length = 0;
    act(() => statusDoCanal?.('SUBSCRIBED'));
    await passar(3_000);
    expect(idas.filter((k) => k === 'pedido_compra_sugerido').length).toBeGreaterThanOrEqual(1);
  });
});
