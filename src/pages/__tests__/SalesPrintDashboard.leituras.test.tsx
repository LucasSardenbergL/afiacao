// Revisão /sales, leva 3 A2 — /sales/print:
//   L2-c  parcela chaveada POR CONTA (a lista da Colacor não sobrescreve a da Oben);
//   L2-d  leitura que FALHA aparece na tela (nunca "Nenhum pedido encontrado" / "Cliente" calados);
//   #36   leituras `.in('user_id', …)` em LOTES — dia cheio não estoura a URL do PostgREST.
// É o teste que prova o 4→0 da baseline do gate `erro-colapsado-em-vazio` como CONSERTO: cada erro
// que o detector deixou de ver aqui é renderizado.
import { describe, it, expect, vi, beforeEach } from 'vitest';
import { render, screen, fireEvent, within, waitFor, act } from '@testing-library/react';

const h = vi.hoisted(() => {
  type Resp = { data: unknown; error: unknown };
  const estado = {
    respostas: {} as Record<string, Resp>,
    formas: {} as Record<string, unknown>,
    /** Leva 6 (a): o invoke de formas devolve este erro por conta (o invoke RETORNA o erro, não lança). */
    formasErro: {} as Record<string, unknown>,
    payloads: [] as Array<{ id: string; omie_payload: unknown; [coluna: string]: unknown }>,
    /** Leva 6, P2-B: a RPC do payload devolve este erro (null = lê). */
    payloadErro: null as unknown,
    /** Leva 9: ids que a RPC NÃO devolve (a real devolve uma linha por pedido existente, payload NULL incluso). */
    payloadsAusentes: [] as string[],
    inChamadas: {} as Record<string, unknown[][]>,
    faixas: {} as Record<string, Array<[number, number]>>,
    /** Revisão Fable: as colunas de `.order` por tabela, na ordem em que a query as pede. */
    ordens: {} as Record<string, string[]>,
    /** Revisão Fable: enquanto não nulo, o invoke de formas só responde quando esta promessa resolve. */
    formasSegura: null as Promise<void> | null,
    contato: new Map<string, unknown>(),
    /** Quantas leituras de contato passam antes de falhar (Infinity = nunca falha). */
    contatoOkAte: Infinity,
    contatoLidas: 0,
    consultarCliente: { data: null, error: null } as Resp,
  };
  const builder = (tabela: string) => {
    const b: Record<string, unknown> = {};
    for (const m of ['select', 'gte', 'lte', 'not', 'is', 'neq', 'eq']) b[m] = () => b;
    b.order = (col: string) => { (estado.ordens[tabela] ??= []).push(col); return b; };
    // Leva 6 (c): `.range` fatia a resposta como o PostgREST — e registra as páginas pedidas.
    let faixa: [number, number] | null = null;
    b.range = (de: number, ate: number) => {
      faixa = [de, ate];
      (estado.faixas[tabela] ??= []).push(faixa);
      return b;
    };
    b.in = (_col: string, ids: unknown[]) => {
      (estado.inChamadas[tabela] ??= []).push(ids);
      return b;
    };
    b.then = (ok: (r: Resp) => unknown, ko: (e: unknown) => unknown) => {
      const r = estado.respostas[tabela] ?? { data: [], error: null };
      const fatiada = faixa && Array.isArray(r.data) ? { ...r, data: r.data.slice(faixa[0], faixa[1] + 1) } : r;
      return Promise.resolve(fatiada).then(ok, ko);
    };
    return b;
  };
  return { estado, builder };
});

vi.mock('react-router-dom', () => ({ useNavigate: () => vi.fn() }));
vi.mock('sonner', () => ({ toast: { success: vi.fn(), error: vi.fn(), warning: vi.fn(), info: vi.fn() } }));
vi.mock('@/components/sales/print/buscarDescontosItens', () => ({ buscarDescontosItens: vi.fn(async () => new Map()) }));
vi.mock('@/lib/contato-cliente', () => ({
  lerContatoOperacional: vi.fn(async () => {
    h.estado.contatoLidas++;
    if (h.estado.contatoLidas > h.estado.contatoOkAte) throw new Error('contato 503');
    return h.estado.contato;
  }),
}));
vi.mock('@/integrations/supabase/client', () => ({
  supabase: {
    from: (t: string) => h.builder(t),
    // Como o PostgREST: devolve só os ids pedidos e capa em 1.000 linhas, calado (leva 6, c).
    rpc: vi.fn(async (_nome: string, args: { p_order_ids: string[] }) => (h.estado.payloadErro
      ? { data: null, error: h.estado.payloadErro }
      : {
          data: args.p_order_ids
            .filter((id) => !h.estado.payloadsAusentes.includes(id))
            .map((id) => h.estado.payloads.find((p) => p.id === id) ?? { id, omie_payload: null })
            .slice(0, 1000),
          error: null,
        })),
    functions: {
      invoke: vi.fn(async (_nome: string, opts: { body: { action: string; account?: string } }) => {
        if (opts.body.action === 'listar_formas_pagamento') {
          if (h.estado.formasSegura) await h.estado.formasSegura;
          const erro = h.estado.formasErro[opts.body.account ?? ''];
          if (erro) return { data: null, error: erro };
          return { data: h.estado.formas[opts.body.account ?? ''] ?? { formas: [] }, error: null };
        }
        if (opts.body.action === 'buscar_logos_empresas') return { data: { logos: {} }, error: null };
        if (opts.body.action === 'consultar_cliente') return h.estado.consultarCliente;
        return { data: null, error: null };
      }),
    },
  },
}));

import SalesPrintDashboard from '../SalesPrintDashboard';
import { comQueryClient } from '@/test/query-client';
// O cupom é de OUTRO módulo (fronteiras.gate): nem import nem vi.mock dele — o teste lê o HTML que o cupom
// REAL escreve na janela de impressão, que é o que vai ao papel.
const vias: string[] = [];
const ultimaVia = () => vias.at(-1) ?? '';
const prazo = (texto: string) => `<strong>Prazo:</strong> ${texto}</div>`;
import { toast } from 'sonner';
import { supabase } from '@/integrations/supabase/client';
import { lerContatoOperacional } from '@/lib/contato-cliente';
// O tipo gerado do `rpc` é fundo demais para o `vi.mocked` (TS2589): as chamadas do MOCK, como o mock as recebe.
const chamadasRpc = () => (supabase.rpc as unknown as { mock: { calls: Array<[string, { p_order_ids: string[] }]> } }).mock.calls;

const agora = () => new Date().toISOString();
const ITENS = [{ omie_codigo_produto: 1, codigo: 'C1', descricao: 'Lixa', unidade: 'UN', quantidade: 1, valor_unitario: 10, valor_total: 10 }];

function pedido(id: string, account: string, numero: string, cliente: string) {
  return {
    id, customer_user_id: cliente, account, omie_numero_pedido: numero, created_at: agora(), items: ITENS,
    subtotal: 10, total: 10, discount: null, notes: null, status: 'pendente', order_date_kpi: null,
  };
}

function contatoDe(cliente: string) {
  return {
    customer_user_id: cliente, document: '123', phone: '11',
    enderecos: [{ street: 'Rua A', number: '1', complement: null, neighborhood: 'B', city: 'C', state: 'SP', zip_code: '0' }],
  };
}

function cenario(pedidos: ReturnType<typeof pedido>[]) {
  h.estado.respostas = {
    sales_orders: { data: pedidos, error: null },
    orders: { data: [], error: null },
    profiles: { data: pedidos.map((p) => ({ user_id: p.customer_user_id, name: `Nome ${p.customer_user_id}` })), error: null },
  };
  h.estado.contato = new Map(pedidos.map((p) => [p.id, contatoDe(p.customer_user_id)]));
}

const renderizar = () => render(<SalesPrintDashboard />, { wrapper: comQueryClient() });

function imprimirUm(numero: string) {
  const linha = screen.getByText(`#${numero}`).closest('[class*="cursor-pointer"]') as HTMLElement;
  fireEvent.click(within(linha).getByRole('button'));
}

/** O clique de imprimir é ASSÍNCRONO (o contato é lido no clique, P2-3): clica e drena as promessas. */
async function imprimirEsperando(numero: string) {
  imprimirUm(numero);
  await act(async () => { await new Promise((r) => setTimeout(r, 0)); });
}

beforeEach(() => {
  vi.clearAllMocks();
  vias.length = 0;
  // O "Preparando o pedido…" da janela reservada no clique não é via: só o cupom entra em `vias`.
  vi.spyOn(window, 'open').mockImplementation(() => ({
    closed: false,
    close: vi.fn(),
    document: { write: (html: string) => { if (!html.includes('Preparando o pedido')) vias.push(html); }, close: () => {} },
  }) as never);
  h.estado.formas = {};
  h.estado.formasErro = {};
  h.estado.faixas = {};
  h.estado.ordens = {};
  h.estado.formasSegura = null;
  h.estado.payloads = [];
  h.estado.payloadErro = null;
  h.estado.payloadsAusentes = [];
  h.estado.inChamadas = {};
  h.estado.contatoOkAte = Infinity;
  h.estado.contatoLidas = 0;
  h.estado.consultarCliente = { data: null, error: null };
});

describe('SalesPrintDashboard — L2-d: a leitura que falha aparece', () => {
  it('controle: tudo lido → a folha lista o pedido com o nome, sem aviso de leitura', async () => {
    cenario([pedido('p1', 'oben', '1001', 'c1')]);
    renderizar();
    expect(await screen.findByText('Nome c1')).toBeTruthy();
    expect(screen.queryByTestId('leitura-do-dia-falhou')).toBeNull();
    expect(screen.queryAllByRole('alert').filter((a) => a.dataset.testid?.startsWith('aviso-leitura'))).toEqual([]);
  });

  it('pedidos de venda que não leram → aviso de falha, nunca "Nenhum pedido encontrado"', async () => {
    cenario([]);
    h.estado.respostas.sales_orders = { data: null, error: { message: 'statement timeout', code: '57014' } };
    renderizar();
    const alerta = await screen.findByTestId('leitura-do-dia-falhou');
    expect(alerta.textContent).toContain('pedidos de venda');
    expect(screen.queryByText(/Nenhum pedido encontrado/)).toBeNull();
  });

  it('OS de afiação que não leram → aviso próprio', async () => {
    cenario([pedido('p1', 'oben', '1001', 'c1')]);
    h.estado.respostas.orders = { data: null, error: { message: 'boom' } };
    renderizar();
    expect((await screen.findByTestId('leitura-do-dia-falhou')).textContent).toContain('afiação');
  });

  it('nomes (profiles) que não leram → aviso, e a impressão NÃO sai com "Cliente"', async () => {
    cenario([pedido('p1', 'oben', '1001', 'c1')]);
    h.estado.respostas.profiles = { data: null, error: { message: 'boom' } };
    renderizar();
    expect(await screen.findByTestId('aviso-leitura-nomes')).toBeTruthy();
    await imprimirEsperando('1001');
    expect(vias).toHaveLength(0);
    expect(toast.error).toHaveBeenCalled();
  });

  it('contato operacional que não leu NO CLIQUE → nada impresso, janela fechada, a equipe é avisada', async () => {
    cenario([pedido('p1', 'oben', '1001', 'c1')]);
    h.estado.contatoOkAte = 0;
    renderizar();
    await screen.findByText('Nome c1');
    await imprimirEsperando('1001');
    expect(vias).toHaveLength(0);
    const janela = vi.mocked(window.open).mock.results[0]?.value as { close: ReturnType<typeof vi.fn> };
    expect(janela.close).toHaveBeenCalled();
    expect(toast.error).toHaveBeenCalledWith('Não consegui ler o documento, o telefone e o endereço dos clientes', expect.anything());
  });
});

describe('SalesPrintDashboard — P3-1: impressão espera a leitura do nome', () => {
  it('nomes ainda lendo → a via NÃO sai com "Cliente"; quando chegam, imprime com o nome', async () => {
    cenario([pedido('p1', 'oben', '1001', 'c1')]);
    let liberar: () => void = () => {};
    const nomes = h.estado.respostas.profiles;
    const segura = new Promise<void>((r) => { liberar = r; });
    // Builder de `profiles` só resolve quando o teste libera.
    const original = h.builder;
    h.builder = ((t: string) => {
      const b = original(t) as Record<string, unknown>;
      if (t === 'profiles') {
        b.then = (ok: (r: unknown) => unknown, ko: (e: unknown) => unknown) => segura.then(() => nomes).then(ok, ko);
      }
      return b;
    }) as typeof h.builder;
    try {
      renderizar();
      await screen.findByText('#1001');
      await imprimirEsperando('1001');
      expect(vias).toHaveLength(0);
      expect(toast.error).toHaveBeenCalled();
      liberar();
      await screen.findByText('Nome c1');
      await imprimirEsperando('1001');
      expect(ultimaVia()).toContain('Nome c1');
    } finally {
      h.builder = original;
    }
  });
});

describe('SalesPrintDashboard — cadastro LIDO e sem nome', () => {
  it('controle: cadastro com nome → a via imprime o nome', async () => {
    cenario([pedido('p1', 'oben', '1001', 'c1')]);
    renderizar();
    await screen.findByText('Nome c1');
    await imprimirEsperando('1001');
    expect(ultimaVia()).toContain('Nome c1');
  });

  it('cadastro leu mas não tem nome (alias fiscal sem profiles) → a via diz que falta, não imprime "Cliente" como se fosse nome', async () => {
    cenario([pedido('p1', 'oben', '1001', 'c1')]);
    h.estado.respostas.profiles = { data: [], error: null };
    renderizar();
    await screen.findByText('#1001');
    await imprimirEsperando('1001');
    expect(ultimaVia()).toContain('Cliente sem nome no cadastro');
  });
});

describe('SalesPrintDashboard — L2-d: endereço do Omie', () => {
  function semEnderecoLocal() {
    cenario([pedido('p1', 'oben', '1001', 'c1')]);
    h.estado.contato = new Map([['p1', { ...contatoDe('c1'), enderecos: [] }]]);
    h.estado.respostas.omie_customer_account_map_fresco = { data: [{ user_id: 'c1', omie_codigo_cliente: 55 }], error: null };
  }

  const consultasOmie = () => vi.mocked(supabase.functions.invoke).mock.calls
    .filter(([, o]) => (o as { body: { action: string } }).body.action === 'consultar_cliente');

  it('controle: endereço do Omie lido NO CLIQUE → a via sai com ele, sem aviso', async () => {
    semEnderecoLocal();
    h.estado.consultarCliente = { data: { cliente: { endereco: 'Rua Omie', cidade: 'X', estado: 'SP' } }, error: null };
    renderizar();
    await screen.findByText('Nome c1');
    await waitFor(() => expect(h.estado.inChamadas.omie_customer_account_map_fresco?.length).toBeGreaterThan(0));
    // Abrir a tela não consulta o Omie (o endereço é dado do cliente: lido só para o que vai ao papel).
    expect(consultasOmie()).toHaveLength(0);
    await imprimirEsperando('1001');
    expect(ultimaVia()).toContain('Rua Omie');
    expect(consultasOmie()).toHaveLength(1);
    expect(vi.mocked(toast.warning).mock.calls.filter(([t]) => String(t).includes('endereço'))).toEqual([]);
  });

  it('consulta do endereço que falhou → a via sai sem endereço e a equipe é avisada (contado), não calado', async () => {
    semEnderecoLocal();
    h.estado.consultarCliente = { data: null, error: { message: 'edge 503' } };
    renderizar();
    await screen.findByText('Nome c1');
    await waitFor(() => expect(h.estado.inChamadas.omie_customer_account_map_fresco?.length).toBeGreaterThan(0));
    await imprimirEsperando('1001');
    expect(vias).toHaveLength(1);
    expect(toast.warning).toHaveBeenCalledWith('1 endereço do Omie não carregou', expect.anything());
  });

  it('códigos Omie que não leram → aviso próprio', async () => {
    semEnderecoLocal();
    h.estado.respostas.omie_customer_account_map_fresco = { data: null, error: { message: 'boom' } };
    renderizar();
    expect(await screen.findByTestId('aviso-leitura-codigos')).toBeTruthy();
  });
});

describe('SalesPrintDashboard — L2-c: parcela por conta', () => {
  it('mesmo código nas duas empresas → cada via com a descrição da SUA conta', async () => {
    cenario([pedido('po', 'oben', '1001', 'c1'), pedido('pc', 'colacor', '2002', 'c2')]);
    h.estado.payloads = [
      { id: 'po', omie_payload: { cabecalho: { codigo_parcela: '001' } } },
      { id: 'pc', omie_payload: { cabecalho: { codigo_parcela: '001' } } },
    ];
    h.estado.formas = {
      oben: { formas: [{ codigo: '001', descricao: 'À vista' }] },
      colacor: { formas: [{ codigo: '001', descricao: '30 dias' }] },
    };
    renderizar();
    await screen.findByText('Nome c2');
    await waitFor(() => {
      imprimirUm('1001');
      expect(ultimaVia()).toContain(prazo('À vista'));
    });
    await imprimirEsperando('2002');
    expect(ultimaVia()).toContain(prazo('30 dias'));
  });

  it('Colacor degradada → a via da Colacor sai com o CÓDIGO cru, não com a descrição da Oben', async () => {
    cenario([pedido('po', 'oben', '1001', 'c1'), pedido('pc', 'colacor', '2002', 'c2')]);
    h.estado.payloads = [
      { id: 'po', omie_payload: { cabecalho: { codigo_parcela: '001' } } },
      { id: 'pc', omie_payload: { cabecalho: { codigo_parcela: '001' } } },
    ];
    h.estado.formas = {
      oben: { formas: [{ codigo: '001', descricao: 'À vista' }] },
      colacor: { formas: [{ codigo: '001', descricao: 'GENÉRICA' }], degraded: true, source: 'fallback' },
    };
    renderizar();
    await screen.findByText('Nome c2');
    await waitFor(() => {
      imprimirUm('1001');
      expect(ultimaVia()).toContain(prazo('À vista'));
    });
    await imprimirEsperando('2002');
    expect(ultimaVia()).toContain(prazo('001'));
  });
});

describe('SalesPrintDashboard — #36: leituras por cliente em lotes', () => {
  it('150 clientes → profiles e códigos Omie em lotes de no máximo 100', async () => {
    cenario(Array.from({ length: 150 }, (_, i) => pedido(`p${i}`, 'oben', String(3000 + i), `c${i}`)));
    renderizar();
    await screen.findByText('Nome c149');
    const lotes = h.estado.inChamadas.profiles ?? [];
    expect(lotes.length).toBeGreaterThanOrEqual(2);
    expect(Math.max(...lotes.map((l) => l.length))).toBeLessThanOrEqual(100);
    expect(new Set(lotes.flat()).size).toBe(150);
    const codigos = h.estado.inChamadas.omie_customer_account_map_fresco ?? [];
    expect(codigos.length).toBeGreaterThanOrEqual(2);
    expect(Math.max(...codigos.map((l) => l.length))).toBeLessThanOrEqual(100);
  });
});

// Leva 6 (/sales/print, P2-B) — espelho do /sales (leva 5, P2-2): a RPC do payload que falha não sai calada.
// Leva 6 (/sales/print, P2-B) + leva 9 (N2): a RPC do payload que falha não sai calada — e não vai ao papel.
// Antes (leva 6) a via saía sem "Prazo" (igual à de um pedido à vista) e o aviso vinha DEPOIS de impresso.
describe('SalesPrintDashboard — N2: payload indisponível trava a impressão até ler', () => {
  const leiturasPayload = () =>
    chamadasRpc().filter(([nome]) => nome === 'staff_get_sales_order_impressao').length;

  it('controle: payload lido → a via sai com o Prazo e sem o aviso', async () => {
    cenario([pedido('p1', 'oben', '1001', 'c1')]);
    h.estado.payloads = [{ id: 'p1', omie_payload: { cabecalho: { codigo_parcela: '001' } } }];
    h.estado.formas = { oben: { formas: [{ codigo: '001', descricao: 'À vista' }] } };
    renderizar();
    await screen.findByText('Nome c1');
    await waitFor(() => {
      imprimirUm('1001');
      expect(ultimaVia()).toContain(prazo('À vista'));
    });
    expect(screen.queryByTestId('aviso-leitura-condicao')).toBeNull();
    expect(leiturasPayload()).toBe(1);
  });

  it('RPC falhou → nada vai ao papel, a equipe vê o aviso, e o "recarregar" LÊ DE NOVO e destrava', async () => {
    cenario([pedido('p1', 'oben', '1001', 'c1')]);
    h.estado.payloadErro = { message: 'permission denied', code: '42501' };
    h.estado.formas = { oben: { formas: [{ codigo: '001', descricao: 'À vista' }] } };
    renderizar();
    const aviso = await screen.findByTestId('aviso-leitura-condicao');
    await imprimirEsperando('1001');
    expect(vias).toHaveLength(0);
    expect(toast.error).toHaveBeenCalledWith(expect.stringMatching(/condição de pagamento/));
    // A leitura volta: o recarregar refaz o payload e a via sai com o Prazo.
    h.estado.payloadErro = null;
    h.estado.payloads = [{ id: 'p1', omie_payload: { cabecalho: { codigo_parcela: '001' } } }];
    fireEvent.click(within(aviso).getByRole('button'));
    await waitFor(() => expect(screen.queryByTestId('aviso-leitura-condicao')).toBeNull());
    expect(leiturasPayload()).toBeGreaterThanOrEqual(2);
    await waitFor(() => {
      imprimirUm('1001');
      expect(ultimaVia()).toContain(prazo('À vista'));
    });
  });
});

describe('SalesPrintDashboard — N2 (revisão): pedido que a RPC do payload não devolveu', () => {
  it('id ausente da resposta → leitura incompleta: trava como a falha, não imprime "sem prazo"', async () => {
    cenario([pedido('p1', 'oben', '1001', 'c1')]);
    h.estado.payloadsAusentes = ['p1'];
    renderizar();
    expect(await screen.findByTestId('aviso-leitura-condicao')).toBeTruthy();
    await imprimirEsperando('1001');
    expect(vias).toHaveLength(0);
  });

  it('controle: pedido do APP pendente com payload NULL (sem envio) imprime, sem aviso e sem "Prazo" (fora)', async () => {
    cenario([pedido('p1', 'oben', '1001', 'c1')]);
    h.estado.payloads = [{ id: 'p1', omie_payload: null }];
    renderizar();
    await screen.findByText('Nome c1');
    await waitFor(() => {
      imprimirUm('1001');
      expect(vias.length).toBeGreaterThan(0);
    });
    expect(ultimaVia()).not.toContain('CONDIÇÃO DE PAGAMENTO');
    expect(screen.queryByTestId('aviso-leitura-condicao')).toBeNull();
  });
});

// Leva 10 (P1 da revisão da leva 9): o pedido IMPORTADO do Omie tem payload NULL por desenho — em prod, os 513 pedidos
// ativos de 30 dias. Antes a via dele saía sem "Prazo" (o papel de um pedido à vista); agora a condição vem das colunas
// `condicao_*` que o sync grava, e a ausência diz QUAL ausência é.
describe('SalesPrintDashboard — leva 10: a condição do pedido importado', () => {
  const importado = (status = 'faturado') => ({ ...pedido('p1', 'oben', '1001', 'c1'), status, hash_payload: 'omie_oben_1001' });
  const lida = { condicao_lida_em: '2026-12-01T12:00:00Z' };

  it('condição lida → "Prazo" com a descrição da conta e "Vencimentos" a definir', async () => {
    cenario([importado()]);
    h.estado.payloads = [{ id: 'p1', omie_payload: null, condicao_parcela_codigo: 'A28', condicao_qtde_parcelas: 1, ...lida }];
    h.estado.formas = { oben: { formas: [{ codigo: 'A28', descricao: '28 dias' }] } };
    renderizar();
    await screen.findByText('Nome c1');
    await waitFor(() => {
      imprimirUm('1001');
      expect(ultimaVia()).toContain(prazo('28 dias'));
    });
    expect(ultimaVia()).toContain('A definir no faturamento');
  });

  it('código fora do mapa da conta → o código cru (dado bruto verdadeiro), nunca o papel vazio', async () => {
    cenario([importado()]);
    h.estado.payloads = [{ id: 'p1', omie_payload: null, condicao_parcela_codigo: 'T54', condicao_qtde_parcelas: 1, ...lida }];
    renderizar();
    await screen.findByText('Nome c1');
    await waitFor(() => {
      imprimirUm('1001');
      expect(ultimaVia()).toContain(prazo('T54'));
    });
  });

  it('lida e o Omie sem condição → "condição não informada", sem "Vencimentos"', async () => {
    cenario([importado()]);
    h.estado.payloads = [{ id: 'p1', omie_payload: null, condicao_parcela_codigo: null, condicao_qtde_parcelas: null, ...lida }];
    renderizar();
    await screen.findByText('Nome c1');
    await waitFor(() => {
      imprimirUm('1001');
      expect(ultimaVia()).toContain(prazo('condição não informada'));
    });
    expect(ultimaVia()).not.toContain('Vencimentos');
  });

  it('AINDA NÃO lida (pré-backfill) → "condição não lida — confira no Omie", nunca igual a à vista', async () => {
    cenario([importado()]);
    h.estado.payloads = [{ id: 'p1', omie_payload: null }];
    renderizar();
    await screen.findByText('Nome c1');
    await waitFor(() => {
      imprimirUm('1001');
      expect(ultimaVia()).toContain(prazo('condição não lida — confira no Omie'));
    });
    expect(ultimaVia()).not.toContain('Vencimentos');
  });
});

describe('SalesPrintDashboard — leva 6 (a): invoke de formas que falha marca a conta degradada', () => {
  it('controle: formas lidas → sem aviso de condições indisponíveis', async () => {
    cenario([pedido('p1', 'oben', '1001', 'c1')]);
    h.estado.formas = { oben: { formas: [{ codigo: '001', descricao: 'À vista' }] } };
    renderizar();
    await screen.findByText('Nome c1');
    expect(screen.queryByText(/Condições do Omie indisponíveis/)).toBeNull();
  });

  it('erro do invoke (Oben) → aviso nomeando a Oben, nunca "lista vazia não degradada"', async () => {
    cenario([pedido('p1', 'oben', '1001', 'c1')]);
    h.estado.formasErro = { oben: { message: 'Edge Function returned a non-2xx status code' } };
    renderizar();
    expect(await screen.findByText(/Condições do Omie indisponíveis para Oben\./)).toBeTruthy();
  });
});

describe('SalesPrintDashboard — leva 6 (c): o dia acima de 1.000 linhas não sai truncado', () => {
  it('1.001 pedidos de venda → 2 páginas lidas e o payload pedido para TODOS (em lotes)', async () => {
    const muitos = Array.from({ length: 1001 }, (_, i) => pedido(`p${i}`, 'oben', String(5000 + i), 'c1'));
    cenario(muitos);
    renderizar();
    await waitFor(() => {
      const idsPedidos = chamadasRpc()
        .filter(([nome]) => nome === 'staff_get_sales_order_impressao')
        .flatMap(([, args]) => args.p_order_ids);
      expect(new Set(idsPedidos).size).toBe(1001);
    });
    expect(h.estado.faixas.sales_orders?.slice(0, 2)).toEqual([[0, 999], [1000, 1999]]);
    expect(h.estado.faixas.orders?.[0]).toEqual([0, 999]);
  });

  it('o pedido 1.001º também sai com a condição de pagamento (a RPC vai em lotes abaixo do corte)', async () => {
    const muitos = Array.from({ length: 1001 }, (_, i) => pedido(`p${i}`, 'oben', String(5000 + i), 'c1'));
    cenario(muitos);
    h.estado.payloads = muitos.map((p) => ({ id: p.id, omie_payload: { cabecalho: { codigo_parcela: '001' } } }));
    h.estado.formas = { oben: { formas: [{ codigo: '001', descricao: 'À vista' }] } };
    renderizar();
    await screen.findByText('#6000');
    await waitFor(() => {
      imprimirUm('6000');
      expect(ultimaVia()).toContain(prazo('À vista'));
    });
  });
});


describe('SalesPrintDashboard — revisão Fable pós-leva 6', () => {
  it('formas ainda carregando → a via NÃO sai com o código cru; quando chegam, sai com a descrição', async () => {
    cenario([pedido('po', 'oben', '1001', 'c1')]);
    h.estado.payloads = [{ id: 'po', omie_payload: { cabecalho: { codigo_parcela: '001' } } }];
    h.estado.formas = { oben: { formas: [{ codigo: '001', descricao: 'À vista' }] } };
    let liberar: () => void = () => {};
    h.estado.formasSegura = new Promise<void>((r) => { liberar = r; });
    renderizar();
    await screen.findByText('Nome c1');
    await imprimirEsperando('1001');
    expect(vias, 'imprimiu antes de ler as condições de pagamento').toHaveLength(0);
    expect(toast.error).toHaveBeenCalledWith('Ainda estou lendo as condições de pagamento. Aguarde um instante para imprimir.');
    liberar();
    await waitFor(() => {
      imprimirUm('1001');
      expect(ultimaVia()).toContain(prazo('À vista'));
    });
  });

  it('as duas leituras do dia desempatam por id (created_at se repete às centenas no sync)', async () => {
    cenario([pedido('po', 'oben', '1001', 'c1')]);
    renderizar();
    await screen.findByText('#1001');
    expect(h.estado.ordens.sales_orders?.slice(0, 2)).toEqual(['created_at', 'id']);
    expect(h.estado.ordens.orders?.slice(0, 2)).toEqual(['created_at', 'id']);
  });
});

// Revisão final /sales (pós-leva 7): P2-2 (OS com total no DEFAULT), P2-3 (contato só no clique, só do que vai ao
// papel), P2-4 (pop-up bloqueado avisa e não finge; a seleção zera ao trocar o recorte).
describe('SalesPrintDashboard — revisão final pós-leva 7', () => {
  const contatoMock = () => vi.mocked(lerContatoOperacional).mock.calls;

  it('P2-3: abrir a tela NÃO lê o contato; o clique lê UMA vez por tipo, só o pedido impresso', async () => {
    cenario([pedido('p1', 'oben', '1001', 'c1'), pedido('p2', 'oben', '1002', 'c2')]);
    renderizar();
    await screen.findByText('Nome c2');
    await waitFor(() => expect(h.estado.inChamadas.omie_customer_account_map_fresco?.length).toBeGreaterThan(0));
    expect(contatoMock()).toHaveLength(0);
    await imprimirEsperando('1001');
    expect(contatoMock()).toEqual([
      ['pedido', ['p1'], 'impressao_pedido'],
      ['ordem_servico', [], 'lista_os'],
    ]);
    expect(ultimaVia()).toContain('Rua A');
  });

  it('P2-3: pedido de dia vizinho (na janela da query, fora do dia civil) não entra na leitura do contato', async () => {
    const vizinho = { ...pedido('pv', 'oben', '9009', 'c9'), created_at: new Date(Date.now() - 3 * 86400000).toISOString() };
    cenario([pedido('p1', 'oben', '1001', 'c1'), vizinho]);
    renderizar();
    await screen.findByText('Nome c1');
    fireEvent.click(screen.getByRole('button', { name: /Selecionar todos/ }));
    fireEvent.click(screen.getByRole('button', { name: /Imprimir selecionados/ }));
    await act(async () => { await new Promise((r) => setTimeout(r, 0)); });
    expect(vias).toHaveLength(1);
    expect(contatoMock().flatMap(([, ids]) => ids as string[])).toEqual(['p1']);
  });

  it('P2-4: pop-up bloqueado → avisa, NÃO lê o contato e não dá aviso de "impresso"', async () => {
    cenario([pedido('p1', 'oben', '1001', 'c1')]);
    // (Até a leva 9 este teste ligava `payloadErro` para provar o silêncio do aviso pós-impressão; o payload que
    // falha agora trava ANTES do pop-up — N2 —, então o cenário segue com o payload lido.)
    vi.mocked(window.open).mockImplementation(() => null);
    renderizar();
    await screen.findByText('Nome c1');
    await imprimirEsperando('1001');
    expect(toast.error).toHaveBeenCalledWith('O navegador bloqueou a janela', expect.anything());
    expect(contatoMock()).toHaveLength(0);
    expect(toast.warning).not.toHaveBeenCalled();
  });

  it('P2-4: pop-up bloqueado também no lote (Imprimir selecionados)', async () => {
    cenario([pedido('p1', 'oben', '1001', 'c1')]);
    vi.mocked(window.open).mockImplementation(() => null);
    renderizar();
    await screen.findByText('Nome c1');
    fireEvent.click(screen.getByRole('button', { name: /Selecionar todos/ }));
    fireEvent.click(screen.getByRole('button', { name: /Imprimir selecionados/ }));
    await act(async () => { await new Promise((r) => setTimeout(r, 0)); });
    expect(toast.error).toHaveBeenCalledWith('O navegador bloqueou a janela', expect.anything());
    expect(contatoMock()).toHaveLength(0);
  });

  it('P2-4: trocar a empresa zera a seleção', async () => {
    cenario([pedido('p1', 'oben', '1001', 'c1')]);
    renderizar();
    await screen.findByText('Nome c1');
    fireEvent.click(screen.getByRole('button', { name: /Selecionar todos/ }));
    expect(screen.getByText('1 selecionado(s)')).toBeTruthy();
    fireEvent.click(screen.getAllByText('Colacor')[0]); // toggle de empresa (Badge)
    expect(screen.getByText('0 selecionado(s)')).toBeTruthy();
  });

  it('P2-2: OS com total 0 e subtotal ≠ 0 → "a orçar" na lista e NÃO vai ao papel com R$ 0,00', async () => {
    cenario([]);
    h.estado.respostas.orders = {
      data: [{ id: 'os000001-aaaa', user_id: 'c1', created_at: agora(), items: [], subtotal: 50, total: 0, notes: null, status: 'pendente' }],
      error: null,
    };
    h.estado.respostas.profiles = { data: [{ user_id: 'c1', name: 'Nome c1' }], error: null };
    renderizar();
    await screen.findByText('Nome c1');
    expect(screen.getByText('a orçar')).toBeTruthy();
    const linha = screen.getByText('OS000001').closest('[class*="cursor-pointer"]') as HTMLElement;
    fireEvent.click(within(linha).getByRole('button'));
    await act(async () => { await new Promise((r) => setTimeout(r, 0)); });
    expect(vias).toHaveLength(0);
    expect(toast.error).toHaveBeenCalledWith('Uma OS ficou fora da impressão', expect.objectContaining({ description: expect.stringContaining('não foi apurado') }));
    expect(contatoMock()).toHaveLength(0);
  });
});
