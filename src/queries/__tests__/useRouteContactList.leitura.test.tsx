import { describe, it, expect, vi, beforeEach } from 'vitest';
import { renderHook, waitFor } from '@testing-library/react';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import type { ReactNode } from 'react';

const SEXTA = '2027-01-01'; // amanhã é sábado: ninguém entrega
const SEGUNDA = '2027-01-04';
const N = 2000; // 10 blocos de 200

const h = vi.hoisted(() => ({
  lidos: [] as Array<{ tabela: string; ids: string[] }>,
  emVoo: {} as Record<string, number>,
  pico: {} as Record<string, number>,
  falharMetricaDe: null as string | null,
  clientes: [] as string[],
}));

vi.mock('@/contexts/ImpersonationContext', () => ({
  useImpersonation: () => ({ isImpersonating: false, effectiveUserId: null }),
}));
vi.mock('@/lib/contato-cliente', () => ({
  comContatoMascarado: async (ls: Array<{ user_id: string }>) => ls.map((l) => ({ ...l, phone: `tel-${l.user_id}` })),
}));
vi.mock('@/integrations/supabase/client', () => {
  const responder = async (tabela: string, ids: string[], de: number, ate: number) => {
    h.lidos.push({ tabela, ids });
    h.emVoo[tabela] = (h.emVoo[tabela] ?? 0) + 1;
    h.pico[tabela] = Math.max(h.pico[tabela] ?? 0, h.emVoo[tabela]);
    // o 1º bloco é o mais lento: se a ordem dependesse da chegada, ele sairia por último
    await new Promise((r) => setTimeout(r, ids.includes('c0000') ? 12 : 2));
    h.emVoo[tabela]--;
    if (tabela === 'route_schedule') {
      const dias = [0, 1, 2, 3, 4, 5];
      return { data: dias.map((weekday) => ({ weekday, city: 'DIVINOPOLIS', uf: 'MG', is_daily: weekday === 0, ativo: true })), error: null };
    }
    if (tabela === 'route_calendar_override') return { data: [], error: null };
    if (tabela === 'route_disparo_config') {
      return { data: { win_back_reserva_pct: 0, cold_start_piso_dia: 0, capacidade_ligacoes_dia: 3, cadencia_min_dias: 7 }, error: null };
    }
    if (tabela === 'customer_visit_scores') {
      const todos = h.clientes.map((id) => ({ customer_user_id: id, farmer_id: 'vendedora', city: 'DIVINOPOLIS/MG', visit_score: 50 }));
      return { data: todos.slice(de, ate + 1), count: todos.length, error: null };
    }
    if (tabela === 'customer_metrics_mv') {
      if (h.falharMetricaDe && ids.includes(h.falharMetricaDe)) return { data: null, error: new Error('metricas fora') };
      return { data: ids.map((id) => ({
        customer_user_id: id, ticket_medio_90d: 1000 + Number(id.slice(1)), intervalo_medio_dias: 30,
        dias_desde_ultima_compra: 40, is_cold_start: false,
      })), error: null };
    }
    if (tabela === 'profiles') return { data: ids.map((id) => ({ user_id: id, name: `nome-${id}`, razao_social: null })), error: null };
    // route_contact_log: metade da base pediu para não ser contatada
    const fora = ids.filter((id) => Number(id.slice(1)) % 2 === 1);
    return { data: fora.map((id) => ({ customer_user_id: id, status: 'opt_out', created_at: '2026-12-01T12:00:00Z', data_rota: '2026-12-01' })).slice(de, ate + 1), error: null };
  };
  return {
    supabase: {
      from: (tabela: string) => {
        let ids: string[] = [];
        let faixa: [number, number] = [0, 999];
        const b: Record<string, unknown> = {};
        for (const m of ['select', 'eq', 'gte', 'order', 'maybeSingle']) b[m] = () => b;
        b.in = (_c: string, v: string[]) => { ids = v; return b; };
        b.range = (de: number, ate: number) => { faixa = [de, ate]; return b; };
        b.then = (ok: (v: unknown) => unknown, erro: (e: unknown) => unknown) => responder(tabela, ids, ...faixa).then(ok, erro);
        return b;
      },
    },
  };
});

import { useRouteContactList } from '@/queries/useRouteContactList';

function montar(dia: string, opts?: { pararSemEntrega?: boolean }) {
  const qc = new QueryClient({ defaultOptions: { queries: { retry: false } } });
  const wrapper = ({ children }: { children: ReactNode }) => <QueryClientProvider client={qc}>{children}</QueryClientProvider>;
  return renderHook(() => useRouteContactList(dia, opts), { wrapper });
}
const lidosDe = (tabela: string) => h.lidos.filter((l) => l.tabela === tabela);

beforeEach(() => {
  h.lidos = []; h.emVoo = {}; h.pico = {}; h.falharMetricaDe = null;
  h.clientes = Array.from({ length: N }, (_, i) => `c${String(i).padStart(4, '0')}`);
});

describe('useRouteContactList — leitura', () => {
  it('véspera sem entrega, com pararSemEntrega: responde sem ler nenhum cliente', async () => {
    const { result } = montar(SEXTA, { pararSemEntrega: true });
    await waitFor(() => expect(result.current.isSuccess).toBe(true));
    expect(result.current.data).toMatchObject({ semEntregaAmanha: true, whatsappQueue: [], motivoFilaVazia: 'sem_entrega_amanha' });
    expect(new Set(h.lidos.map((l) => l.tabela))).toEqual(new Set(['route_schedule', 'route_calendar_override', 'route_disparo_config']));
  });

  it('véspera sem entrega, sem a opção (lista de ligações): a fila continua sendo montada', async () => {
    const { result } = montar(SEXTA);
    await waitFor(() => expect(result.current.isSuccess).toBe(true));
    expect(result.current.data?.semEntregaAmanha).toBe(true);
    expect(result.current.data?.callQueue).toHaveLength(3);
  });

  it('dia com entrega: pararSemEntrega não muda a fila', async () => {
    const a = montar(SEGUNDA);
    const b = montar(SEGUNDA, { pararSemEntrega: true });
    await waitFor(() => expect(a.result.current.isSuccess && b.result.current.isSuccess).toBe(true));
    expect(a.result.current.data?.callQueue).toHaveLength(3);
    expect(b.result.current.data).toEqual(a.result.current.data);
  });

  it('lê todos os clientes uma vez, em blocos paralelos e com teto', async () => {
    const { result } = montar(SEGUNDA);
    await waitFor(() => expect(result.current.isSuccess).toBe(true));
    const blocos = lidosDe('customer_metrics_mv').map((l) => l.ids);
    expect(blocos.flat().sort()).toEqual(h.clientes);
    expect(blocos.every((b) => b.length <= 200)).toBe(true);
    expect(h.pico.customer_metrics_mv).toBe(4);
  });

  it('nome e telefone: só de quem está na tela e da vendedora, e todos eles', async () => {
    const { result } = montar(SEGUNDA);
    await waitFor(() => expect(result.current.isSuccess).toBe(true));
    const d = result.current.data!;
    const naTela = [...d.callQueue, ...d.whatsappQueue, ...d.resolvidosQueue];
    expect(naTela).toHaveLength(N / 2);
    expect(d.excluidos).toHaveLength(N / 2);
    expect(new Set(lidosDe('profiles').flatMap((l) => l.ids))).toEqual(new Set([...naTela.map((c) => c.customerUserId), 'vendedora']));
    for (const c of naTela) {
      expect(c).toMatchObject({ name: `nome-${c.customerUserId}`, phone: `tel-${c.customerUserId}`, farmerName: 'nome-vendedora' });
    }
  });

  it('um bloco que falha derruba a leitura inteira: nunca fila parcial', async () => {
    h.falharMetricaDe = 'c1999';
    const { result } = montar(SEGUNDA);
    await waitFor(() => expect(result.current.isError).toBe(true));
    expect((result.current.error as Error).message).toBe('metricas fora');
    expect(result.current.data).toBeUndefined();
  });
});
