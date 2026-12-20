import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { render, screen, waitFor } from '@testing-library/react';
import { QueryClient, QueryClientProvider, onlineManager } from '@tanstack/react-query';
import { MemoryRouter } from 'react-router-dom';
import { addDias, hojeSP } from '@/lib/time/sp-day';

/**
 * C2 do plano v6 (REC-ZERO): os cards do Recebimento mostravam "0" e "R$ 0,00" quando a
 * leitura FALHAVA — os `queryFn` descartavam `error` (`count ?? 0`, `data ?? []`) e o render
 * fabricava de novo (`?? 0`). Aqui cada card é provado nos TRÊS estados que não podem se
 * confundir: carregando (sem número), erro (— + Indisponível) e zero observado (o 0 é fato).
 *
 * Fase 0 · 0.3 (spec 2026-12-13): pendentes, divergências, falhas, valor aguardando fechamento e
 * idade saem de UMA leitura da fila (`resumirFila`) — falha dela derruba os cinco juntos, e só
 * eles; "Efetivadas Hoje" é outra leitura. O mock reconhece a query pelo `select`.
 */

type Chave = 'fila' | 'efetivadas';
type Card = 'pendentes' | 'divergencias' | 'falhas' | 'aguardando' | 'idade' | 'efetivadas';
type Resposta = { data: unknown; error: { message: string } | null; count: number | null };
type Plano = 'erro' | 'pendente' | { count?: number | null; data?: unknown[] };

let plano: Partial<Record<Chave, Plano>> = {};
/** `warehouse_id` filtrado por cada query de KPI — prova de QUAL empresa os cards leram. */
let armazensLidos: unknown[] = [];
/** Status pedidos pela leitura da fila — prova de que ela lê a fila aberta inteira. */
let statusDaFila: unknown[] = [];

function chaveDe(chamadas: Array<[string, unknown[]]>): Chave {
  const sel = chamadas.find(([m]) => m === 'select')?.[1][0];
  return typeof sel === 'string' && sel.includes('data_emissao') ? 'fila' : 'efetivadas';
}

function builder() {
  const chamadas: Array<[string, unknown[]]> = [];
  const q: Record<string, unknown> = {};
  for (const m of ['select', 'eq', 'in', 'gte', 'lt', 'range', 'order']) {
    q[m] = (...args: unknown[]) => {
      chamadas.push([m, args]);
      if (m === 'eq' && args[0] === 'warehouse_id') armazensLidos.push(args[1]);
      if (m === 'in' && args[0] === 'status') statusDaFila = args[1] as unknown[];
      return q;
    };
  }
  q.then = (ok: (r: Resposta) => unknown, ko?: (e: unknown) => unknown) => {
    const p = plano[chaveDe(chamadas)] ?? { count: 0, data: [] };
    if (p === 'pendente') return new Promise(() => {}); // nunca resolve: o card fica carregando
    const r: Resposta =
      p === 'erro'
        ? { data: null, error: { message: 'permission denied' }, count: null }
        : { data: p.data === undefined ? [] : p.data, error: null, count: p.count === undefined ? 0 : p.count };
    return Promise.resolve(r).then(ok, ko);
  };
  return q;
}

/** Armazéns do seletor do topo (fonte única da empresa, spec 2026-12-13 D6): fora do plano dos KPIs. */
function armazens() {
  const q: Record<string, unknown> = {};
  for (const m of ['select', 'eq', 'order']) q[m] = () => q;
  q.then = (ok: (r: Resposta) => unknown, ko?: (e: unknown) => unknown) =>
    Promise.resolve({
      data: [
        { id: 'b6d3569b-5952-4547-a118-4ddfe0a85ba3', code: 'CC', name: 'Colacor' },
        { id: '850960ad-b527-43d7-ba3c-f4f20f9412d2', code: 'OB', name: 'Oben' },
      ],
      error: null,
      count: null,
    }).then(ok, ko);
  return q;
}

vi.mock('@/integrations/supabase/client', () => ({
  supabase: { from: (tabela: string) => (tabela === 'warehouses' ? armazens() : builder()) },
}));
vi.mock('../Recebimento', () => ({ default: () => null }));
vi.mock('../NfeReceipt', () => ({ default: () => null }));

import AdminEstoqueRecebimento from '../AdminEstoqueRecebimento';

const ID_CC = 'b6d3569b-5952-4547-a118-4ddfe0a85ba3';
const ID_OB = '850960ad-b527-43d7-ba3c-f4f20f9412d2';

function renderPagina(
  { url = '/admin/estoque/recebimento', armazensEmCache = false }: { url?: string; armazensEmCache?: boolean } = {},
) {
  const qc = new QueryClient({ defaultOptions: { queries: { retry: false, gcTime: 0 } } });
  if (armazensEmCache) {
    qc.setQueryData(['warehouses', 'ativos'], [
      { id: ID_CC, code: 'CC', name: 'Colacor' },
      { id: ID_OB, code: 'OB', name: 'Oben' },
    ]);
  }
  return {
    qc,
    ...render(
      <QueryClientProvider client={qc}>
        <MemoryRouter initialEntries={[url]}>
          <AdminEstoqueRecebimento />
        </MemoryRouter>
      </QueryClientProvider>,
    ),
  };
}

const card = (id: Card) => screen.getByTestId(`kpi-receb-${id}`);
/** Texto do card sem espaços (o BRL usa NBSP entre "R$" e o número). */
const texto = (id: Card) => (card(id).textContent ?? '').replace(/\s/g, '');

const CARDS: Array<{ id: Card; label: string; zero: string; fonte: Chave; queryKey: string }> = [
  { id: 'pendentes', label: 'NF-esPendentes', zero: '0', fonte: 'fila', queryKey: 'estoque-receb-fila' },
  { id: 'divergencias', label: 'Divergências', zero: '0', fonte: 'fila', queryKey: 'estoque-receb-fila' },
  { id: 'falhas', label: 'Nãoefetivadas', zero: '0', fonte: 'fila', queryKey: 'estoque-receb-fila' },
  { id: 'aguardando', label: 'Aguardandofechamento', zero: 'R$0,00', fonte: 'fila', queryKey: 'estoque-receb-fila' },
  // fila vazia não tem idade: "—" observado + o porquê, nunca "0 d" nem "Indisponível"
  { id: 'idade', label: 'Idadedafila(P50/P90)', zero: '—Filavazia', fonte: 'fila', queryKey: 'estoque-receb-fila' },
  { id: 'efetivadas', label: 'EfetivadasHoje', zero: '0', fonte: 'efetivadas', queryKey: 'estoque-receb-efetivadas-hoje' },
];

beforeEach(() => {
  plano = {};
  statusDaFila = [];
});
afterEach(() => {
  onlineManager.setOnline(true);
});

describe.each(['fila', 'efetivadas'] as const)('leitura "%s" — carregando, erro e zero observado não se confundem', (fonte) => {
  const dela = CARDS.filter((c) => c.fonte === fonte);
  const outros = CARDS.filter((c) => c.fonte !== fonte);
  const queryKey = dela[0].queryKey;

  it('a query entra em ERRO quando o select falha (antes ela engolia e ficava success com 0)', async () => {
    plano = { [fonte]: 'erro' };
    const { qc } = renderPagina();
    await waitFor(() => {
      const estado = qc.getQueriesData({ queryKey: [queryKey] });
      expect(estado.length).toBe(1);
      const q = qc.getQueryState(estado[0][0]);
      expect(q?.status).toBe('error');
      // o erro é o do BANCO, não a guarda genérica de resposta nula — a camada do `throw error`
      // ficava redundante (verde sob sabotagem) sem esta asserção
      expect((q?.error as { message?: string } | null)?.message).toBe('permission denied');
    });
  });

  it('ERRO: seus cards mostram "—" + Indisponível, nunca o zero; os outros seguem lidos', async () => {
    plano = { [fonte]: 'erro' };
    renderPagina();
    for (const c of dela) {
      await waitFor(() => expect(card(c.id).getAttribute('data-estado')).toBe('erro'));
      expect(texto(c.id)).toBe(`${c.label}—Indisponível`);
    }
    expect(screen.getByTestId('aviso-receb-kpis').getAttribute('data-estado')).toBe('erro');
    for (const o of outros) {
      await waitFor(() => expect(texto(o.id)).toBe(`${o.label}${o.zero}`));
    }
  });

  it('CARREGANDO: nenhum número (nem o zero do 1º paint), nenhum aviso', async () => {
    plano = { [fonte]: 'pendente' };
    renderPagina();
    // espera os OUTROS terminarem, para provar que só esta leitura ficou pendente
    for (const o of outros) {
      await waitFor(() => expect(texto(o.id)).toBe(`${o.label}${o.zero}`));
    }
    for (const c of dela) {
      expect(card(c.id).getAttribute('data-estado')).toBe('carregando');
      expect(texto(c.id)).toBe(c.label);
    }
    expect(screen.queryByTestId('aviso-receb-kpis')).toBeNull();
  });

  it('ZERO observado: aí o zero é fato — mostrado, sem aviso', async () => {
    renderPagina();
    for (const c of dela) {
      await waitFor(() => expect(texto(c.id)).toBe(`${c.label}${c.zero}`));
    }
    expect(screen.queryByTestId('aviso-receb-kpis')).toBeNull();
  });
});

const hoje = hojeSP();
const nf = (status: string, dias: number | null, valor_total: number | null) => ({
  status,
  data_emissao: dias == null ? null : addDias(hoje, -dias),
  valor_total,
});

describe('Recebimento — os números da fila batem entre si (0.3)', () => {
  it('a leitura da fila pede EXATAMENTE os status abertos (inclui as falhas de efetivação)', async () => {
    renderPagina();
    await waitFor(() => expect(card('pendentes').getAttribute('data-estado')).toBe('pronta'));
    expect(new Set(statusDaFila)).toEqual(
      new Set(['pendente', 'em_conferencia', 'divergencia', 'falha_efetivacao', 'efetivacao_parcial', 'conferido']),
    );
  });

  it('cada NF-e aberta cai em UM card; valor e idade cobrem a fila inteira', async () => {
    plano = {
      fila: {
        data: [
          nf('pendente', 2, 100),
          nf('em_conferencia', 4, 50.5),
          nf('divergencia', 10, 10),
          nf('falha_efetivacao', 250, 1000),
          nf('efetivacao_parcial', 0, 1),
        ],
      },
    };
    renderPagina();
    await waitFor(() => expect(texto('pendentes')).toBe('NF-esPendentes2'));
    expect(texto('divergencias')).toBe('Divergências1');
    expect(texto('falhas')).toBe('Nãoefetivadas2');
    expect(texto('aguardando')).toBe('AguardandofechamentoR$1.161,50');
    // idades 0,2,4,10,250 → P50 = 4, P90 = 250
    expect(texto('idade')).toBe('Idadedafila(P50/P90)4/250d');
  });

  it('valor aguardando com NF-e sem valor é PISO ("≥"), não o total afirmado', async () => {
    plano = { fila: { data: [nf('pendente', 1, 100), nf('pendente', 1, null), nf('divergencia', 1, 50.5)] } };
    renderPagina();
    await waitFor(() => expect(card('aguardando').getAttribute('data-estado')).toBe('pronta'));
    expect(texto('aguardando')).toBe('Aguardandofechamento≥R$150,50Somaparcial—1NF-esemvalor');
  });

  it('fila com data nulo SEM erro não vira zero em nenhum card', async () => {
    plano = { fila: { data: null as unknown as unknown[] } };
    renderPagina();
    await waitFor(() => expect(card('falhas').getAttribute('data-estado')).toBe('erro'));
    for (const c of CARDS.filter((x) => x.fonte === 'fila')) expect(texto(c.id)).toBe(`${c.label}—Indisponível`);
  });

  it('NF-e sem data de emissão sai da idade, mas é avisada', async () => {
    plano = { fila: { data: [nf('pendente', 3, 1), nf('pendente', null, 1)] } };
    renderPagina();
    await waitFor(() => expect(card('idade').getAttribute('data-estado')).toBe('pronta'));
    expect(texto('idade')).toBe('Idadedafila(P50/P90)3/3d1NF-esemdatadeemissãoforadaconta');
  });

  it('count nulo SEM erro não vira 0: a contagem que não veio é ausência', async () => {
    plano = { efetivadas: { count: null } };
    renderPagina();
    await waitFor(() => expect(card('efetivadas').getAttribute('data-estado')).toBe('erro'));
    expect(texto('efetivadas')).toBe('EfetivadasHoje—Indisponível');
  });
});

describe('Recebimento — casos de borda', () => {
  it('OFFLINE: os cards não afirmam zero e o aviso diz que falta rede', async () => {
    onlineManager.setOnline(false);
    // Empresas já em cache (sessão anterior): o teste mira os KPIs, não o seletor.
    renderPagina({ armazensEmCache: true });
    const aviso = await screen.findByTestId('aviso-receb-kpis');
    expect(aviso.getAttribute('data-estado')).toBe('sem-rede');
    for (const c of CARDS) expect(texto(c.id)).toBe(`${c.label}—Indisponível`);
  });

  it('OFFLINE sem as empresas em cache: avisa em vez de chutar uma empresa', async () => {
    onlineManager.setOnline(false);
    renderPagina();
    const aviso = await screen.findByTestId('aviso-receb-armazens');
    expect(aviso.getAttribute('data-estado')).toBe('sem-rede');
    expect(screen.queryByTestId('kpi-receb-pendentes')).toBeNull();
  });
});

describe('Recebimento — empresa única (spec 2026-12-13, D6)', () => {
  beforeEach(() => {
    armazensLidos = [];
  });

  it('sem ?armazem na URL os KPIs leem a Oben, não o primeiro armazém por código (CC)', async () => {
    renderPagina();
    await waitFor(() => expect(card('pendentes').getAttribute('data-estado')).toBe('pronta'));
    expect(armazensLidos.length).toBeGreaterThan(0);
    expect(new Set(armazensLidos)).toEqual(new Set([ID_OB]));
  });

  it('?armazem=CC na URL leva os KPIs para a Colacor', async () => {
    renderPagina({ url: '/admin/estoque/recebimento?armazem=CC' });
    await waitFor(() => expect(card('pendentes').getAttribute('data-estado')).toBe('pronta'));
    expect(new Set(armazensLidos)).toEqual(new Set([ID_CC]));
  });
});
