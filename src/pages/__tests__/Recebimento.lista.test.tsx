import { describe, it, expect, vi, beforeEach } from 'vitest';
import { fireEvent, render, screen, waitFor } from '@testing-library/react';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { MemoryRouter } from 'react-router-dom';

/**
 * Spec 2026-12-13, Fase 0 · PR 0.4 — lista escalável: histórico DESC paginado por `.range()` com
 * ordem estável (antes ASC e sujeito ao corte silencioso de 1.000 do PostgREST), busca no servidor
 * vinda da URL, e falha de leitura avisada em vez de virar "Nenhuma NF-e".
 */

type Chamada = [string, unknown[]];
type Plano = { erro?: boolean; nulo?: boolean; paginas?: unknown[][] };

let plano: Plano = {};
/** Cada leitura de `nfe_recebimentos` da LISTA (as que pedem as colunas da tabela). */
let leiturasDaLista: Chamada[][] = [];

const ARMAZENS = [{ id: 'id-ob', code: 'OB', name: 'Oben' }];

function builder(tabela: string) {
  const chamadas: Chamada[] = [];
  const q: Record<string, unknown> = {};
  for (const m of ['select', 'eq', 'in', 'neq', 'order', 'range', 'or']) {
    q[m] = (...args: unknown[]) => {
      chamadas.push([m, args]);
      return q;
    };
  }
  q.then = (ok: (r: unknown) => unknown, ko?: (e: unknown) => unknown) => {
    if (tabela === 'warehouses') return Promise.resolve({ data: ARMAZENS, error: null }).then(ok, ko);
    const sel = String(chamadas.find(([m]) => m === 'select')?.[1][0] ?? '');
    if (!sel.includes('numero_nfe')) return Promise.resolve({ data: [], error: null }).then(ok, ko); // chip
    leiturasDaLista.push(chamadas);
    if (plano.erro) return Promise.resolve({ data: null, error: { message: 'permission denied' } }).then(ok, ko);
    if (plano.nulo) return Promise.resolve({ data: null, error: null }).then(ok, ko);
    const range = chamadas.find(([m]) => m === 'range')?.[1] as [number, number] | undefined;
    const pagina = range ? Math.floor(range[0] / 50) : 0;
    return Promise.resolve({ data: plano.paginas?.[pagina] ?? [], error: null }).then(ok, ko);
  };
  return q;
}

vi.mock('@/integrations/supabase/client', () => {
  const canal = { on: () => canal, subscribe: () => canal };
  return {
    supabase: {
      from: (t: string) => builder(t),
      channel: () => canal,
      removeChannel: () => undefined,
      functions: { invoke: vi.fn() },
      auth: { getSession: async () => ({ data: { session: null } }) },
    },
  };
});

import Recebimento from '../Recebimento';
import { STATUS_ABA_HISTORICO, STATUS_ABA_NFES } from '@/lib/recebimento/fila';

function nf(i: number, status = 'efetivado') {
  return {
    id: `nf-${i}`,
    numero_nfe: String(1000 + i),
    serie_nfe: '1',
    razao_social_emitente: 'Sayerlack',
    data_emissao: '2026-12-01',
    valor_total: 10,
    status,
    omie_id_receb: null,
    warehouse_id: 'id-ob',
    nfe_recebimento_itens: [],
    cte_associados: [],
  };
}

function renderLista(statusFilter: readonly string[], url = '/') {
  const qc = new QueryClient({ defaultOptions: { queries: { retry: false, gcTime: 0 } } });
  return {
    qc,
    ...render(
    <QueryClientProvider client={qc}>
      <MemoryRouter initialEntries={[url]}>
        <Recebimento warehouseId="id-ob" mostrarAcoes={false} statusFilter={[...statusFilter]} />
      </MemoryRouter>
    </QueryClientProvider>,
    ),
  };
}

const args = (chamadas: Chamada[], metodo: string) => chamadas.filter(([m]) => m === metodo).map(([, a]) => a);

beforeEach(() => {
  plano = {};
  leiturasDaLista = [];
});

describe('Recebimento — lista escalável (0.4)', () => {
  it('histórico: mais recentes primeiro, desempate estável por id, página de 50 pelo .range', async () => {
    plano = { paginas: [[nf(1)]] };
    renderLista(STATUS_ABA_HISTORICO);
    await screen.findByText('1001');
    const [leitura] = leiturasDaLista;
    expect(args(leitura, 'order')).toEqual([
      ['data_emissao', { ascending: false, nullsFirst: false }],
      ['id', { ascending: true }],
    ]);
    expect(args(leitura, 'range')).toEqual([[0, 49]]);
    // sem o XML: a lista não pede `*`
    expect(String(args(leitura, 'select')[0][0])).not.toContain('*');
  });

  it('fila (aba NF-es): mais antigas primeiro', async () => {
    plano = { paginas: [[nf(1, 'pendente')]] };
    renderLista(STATUS_ABA_NFES);
    await screen.findByText('1001');
    expect(args(leiturasDaLista[0], 'order')[0]).toEqual(['data_emissao', { ascending: true, nullsFirst: false }]);
  });

  it('página cheia → "Carregar mais" busca a próxima faixa (50–99), sem teto silencioso', async () => {
    plano = { paginas: [Array.from({ length: 50 }, (_, i) => nf(i)), [nf(50)]] };
    renderLista(STATUS_ABA_HISTORICO);
    await screen.findByText('1000');
    fireEvent.click(await screen.findByRole('button', { name: 'Carregar mais' }));
    await screen.findByText('1050');
    expect(leiturasDaLista.map((l) => args(l, 'range')[0])).toEqual([[0, 49], [50, 99]]);
    expect(screen.getAllByTestId('linha-nfe')).toHaveLength(51);
    expect(screen.getByText('51 NF-es')).toBeTruthy();
  });

  it('falha de leitura → aviso, nunca "Nenhuma NF-e neste armazém"', async () => {
    plano = { erro: true };
    const { qc } = renderLista(STATUS_ABA_HISTORICO);
    const aviso = await screen.findByTestId('aviso-receb-lista');
    // o erro é o do BANCO, não a guarda de resposta nula: sem isto o `throw error` ficaria
    // redundante (verde sob sabotagem)
    const [lista] = qc.getQueryCache().findAll({ queryKey: ['nfe_recebimentos'] });
    expect((lista.state.error as { message?: string } | null)?.message).toBe('permission denied');
    expect(aviso.getAttribute('data-estado')).toBe('erro');
    expect(screen.queryByText('Nenhuma NF-e neste armazém')).toBeNull();
  });

  it('data nulo SEM erro (resposta malformada) também é aviso, não lista vazia', async () => {
    plano = { nulo: true };
    renderLista(STATUS_ABA_HISTORICO);
    expect((await screen.findByTestId('aviso-receb-lista')).getAttribute('data-estado')).toBe('erro');
    expect(screen.queryByText('Nenhuma NF-e neste armazém')).toBeNull();
  });

  it('busca vinda da URL vai ao servidor sanitizada, e o vazio diz "nenhuma encontrada"', async () => {
    renderLista(STATUS_ABA_HISTORICO, '/?q=sayer');
    await screen.findByText('Nenhuma NF-e encontrada');
    expect(args(leiturasDaLista[0], 'or')).toEqual([
      ['numero_nfe.ilike.%sayer%,razao_social_emitente.ilike.%sayer%,chave_acesso.ilike.%sayer%,cnpj_emitente.ilike.%sayer%'],
    ]);
    expect((screen.getByLabelText('Buscar NF-e') as HTMLInputElement).value).toBe('sayer');
  });

  it('sem busca: nenhum .or() (lista base)', async () => {
    renderLista(STATUS_ABA_HISTORICO);
    await screen.findByText('Nenhuma NF-e neste armazém');
    await waitFor(() => expect(leiturasDaLista.length).toBeGreaterThan(0));
    expect(args(leiturasDaLista[0], 'or')).toEqual([]);
  });

  it('idade e próxima ação aparecem na linha da fila', async () => {
    plano = { paginas: [[{ ...nf(1, 'falha_efetivacao'), data_emissao: '2026-03-16' }]] };
    renderLista(STATUS_ABA_NFES);
    await screen.findByText('1001');
    expect(screen.getByTestId('proxima-acao').textContent).toBe('Reprocessar efetivação');
    expect(screen.getByText(/^\d+ d$/)).toBeTruthy();
  });
});
