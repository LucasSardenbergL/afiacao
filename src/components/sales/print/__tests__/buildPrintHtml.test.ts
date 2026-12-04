/**
 * @vitest-environment jsdom
 *
 * Exceção ao particionamento por extensão (`projects` em vitest.config.ts): este é um
 * `.ts` — logo, no ambiente `node` por padrão — mas toca DOM. O docblock sobrepõe o
 * project e é local ao arquivo, então não vira ímã de conflito entre worktrees.
 */
import { describe, it, expect, vi } from 'vitest';
import { buildPrintData, buildSingleOrderHtml, buildPrintDocument } from '../buildPrintHtml';
import type { LeituraDescontosItens, LinhaDescontoItem } from '../descontoCupom';
import type { SalesOrderRow } from '../types';
import { formatPrecoOuAusente as fmt } from '@/lib/format';

const SEM_ORDER_ITEMS: LeituraDescontosItens = { estado: 'nao-se-aplica' };

const order: SalesOrderRow = {
  id: 'abc12345-9999',
  customer_user_id: 'u1',
  items: [
    { codigo: 'P1', descricao: 'Produto Alpha', quantidade: 2, unidade: 'UN', valor_unitario: 10, valor_total: 20 },
  ],
  subtotal: 20,
  total: 20,
  status: 'aprovado',
  omie_numero_pedido: '000123',
  created_at: '2026-01-15T10:00:00',
  notes: null,
  customer_name: 'João Cliente',
  customer_document: '123',
};

describe('buildPrintData', () => {
  it('mapeia pedido para PrintOrderData (oben) com número sem zeros à esquerda', () => {
    const data = buildPrintData(order, 'oben', undefined, SEM_ORDER_ITEMS);
    expect(data.companyName).toBe('OBEN COMÉRCIO LTDA');
    expect(data.isOben).toBe(true);
    expect(data.orderNumber).toBe('123');
    expect(data.customerName).toBe('João Cliente');
    expect(data.items).toHaveLength(1);
    expect(data.items[0].descricao).toBe('Produto Alpha');
    expect(data.total).toBe(20);
  });

  it('usa fallback de nome e logo por empresa', () => {
    const data = buildPrintData({ ...order, customer_name: undefined }, 'colacor', { colacor: 'http://logo' }, SEM_ORDER_ITEMS);
    expect(data.companyName).toBe('COLACOR COMERCIAL LTDA');
    expect(data.isOben).toBe(false);
    expect(data.customerName).toBe('Cliente sem nome no cadastro');
    expect(data.companyLogoUrl).toBe('http://logo');
  });

  it('orderNumber cai para id quando sem omie_numero_pedido', () => {
    const data = buildPrintData({ ...order, omie_numero_pedido: null }, 'oben', undefined, SEM_ORDER_ITEMS);
    expect(data.orderNumber).toBe('ABC12345');
  });
});

describe('buildSingleOrderHtml', () => {
  it('inclui cabeçalho, cliente, item e total', () => {
    const html = buildSingleOrderHtml(buildPrintData(order, 'colacor', undefined, SEM_ORDER_ITEMS));
    expect(html).toContain('COLACOR COMERCIAL LTDA');
    expect(html).toContain('João Cliente');
    expect(html).toContain('Produto Alpha');
    expect(html).toContain('Nº 123');
  });

  it('inclui o recibo LGPD quando isOben', () => {
    const html = buildSingleOrderHtml(buildPrintData(order, 'oben', undefined, SEM_ORDER_ITEMS));
    expect(html).toContain('RECIBO DE ENTREGA DE VENDA NÃO PRESENCIAL');
  });

  it('condição a prazo: imprime o prazo e "a definir", nunca datas nem rateio inventados', () => {
    const html = buildSingleOrderHtml(buildPrintData({ ...order, cond_pagamento: '28/42' }, 'colacor', undefined, SEM_ORDER_ITEMS));
    expect(html).toContain('CONDIÇÃO DE PAGAMENTO');
    expect(html).toContain('A definir no faturamento');
    expect(html).not.toContain('1ª parcela');
    expect(html).not.toMatch(/\d{2}\/\d{2}\/\d{4} – R\$/);
  });

  it('reimprimir em outro dia não muda os vencimentos (antes: hoje + dias do código)', () => {
    vi.useFakeTimers();
    try {
      vi.setSystemTime(new Date('2026-11-26T12:00:00Z'));
      const hoje = buildSingleOrderHtml(buildPrintData({ ...order, cond_pagamento: '28/42' }, 'colacor', undefined, SEM_ORDER_ITEMS));
      vi.setSystemTime(new Date('2026-12-10T12:00:00Z'));
      const depois = buildSingleOrderHtml(buildPrintData({ ...order, cond_pagamento: '28/42' }, 'colacor', undefined, SEM_ORDER_ITEMS));
      const vencimentos = (html: string) => html.slice(html.indexOf('CONDIÇÃO DE PAGAMENTO'), html.indexOf('CONDIÇÃO DE PAGAMENTO') + 600);
      expect(vencimentos(depois)).toBe(vencimentos(hoje));
      expect(vencimentos(hoje)).not.toContain('24/12/2026'); // 26/11 + 28 dias, o calendário que se inventava
    } finally {
      vi.useRealTimers();
    }
  });

  it('à vista (000) não gera parcelas', () => {
    const html = buildSingleOrderHtml(buildPrintData({ ...order, cond_pagamento: '000' }, 'colacor', undefined, SEM_ORDER_ITEMS));
    expect(html).not.toContain('1ª parcela');
  });
});

describe('buildPrintDocument', () => {
  it('envolve páginas com DOCTYPE, título com data, page-break e script de impressão', () => {
    const html = buildPrintDocument(['<div>A</div>', '<div>B</div>'], '15/01/2026');
    expect(html.startsWith('<!DOCTYPE html>')).toBe(true);
    expect(html).toContain('Impressão de Pedidos - 15/01/2026');
    expect(html).toContain('<div>A</div>');
    expect(html).toContain('<div class="page-break"></div>');
    expect(html).toContain('window.print()');
  });
});

// ── Desconto de item (order_items.desconto_valor) ──────────────────────────────────────────────
// Pedido real oben 12183048572: o jsonb `items` é BRUTO (a chave legado `desconto` é sempre 0) e o
// desconto de cada linha só existe em order_items. Com o cabeçalho líquido do #2469 as linhas
// somavam 1.629,25 sob um TOTAL de 1.489,34, sem nada no papel explicando os R$ 139,91.
const pedidoReal = (total: number): SalesOrderRow => ({
  id: '16b82610-2871-42b7-9fa4-9ba94d21dfb2',
  customer_user_id: 'u1',
  items: [
    { desconto: 0, descricao: 'BASE BRIL 20 FOSCO METALIZADA INTER WJOI.7666GL', quantidade: 1, valor_unitario: 460.25, omie_codigo_produto: 8689791246 },
    { desconto: 0, descricao: 'BASE BRIL 20 FOSCO BRANC WJOB.7585GL', quantidade: 2, valor_unitario: 584.5, omie_codigo_produto: 8689787325 },
  ],
  subtotal: total,
  total,
  status: 'importado',
  omie_numero_pedido: '12780',
  created_at: '2026-09-10T00:00:00+00:00',
  notes: null,
  customer_name: 'Cliente',
  customer_document: '',
});
const LINHAS: LinhaDescontoItem[] = [
  { omie_codigo_produto: 8689787325, quantity: 2, unit_price: 584.5, desconto_valor: 116.9 },
  { omie_codigo_produto: 8689791246, quantity: 1, unit_price: 460.25, desconto_valor: 23.01 },
];
const lida = (linhas: LinhaDescontoItem[] = LINHAS): LeituraDescontosItens => ({ estado: 'lida', linhas });

describe('buildPrintData — desconto de item a partir de order_items', () => {
  it('desconto fecha com o total: cada item leva o seu desconto e o LÍQUIDO da linha', () => {
    const data = buildPrintData(pedidoReal(1489.34), 'oben', undefined, lida());
    expect(data.items.map((i) => i.descontoValor)).toEqual([23.01, 116.9]);
    expect(data.items.map((i) => i.valorTotal)).toEqual([437.24, 1052.1]);
    expect(data.quebraDesconto).toEqual({ subtotalBruto: 1629.25, descontoTotal: 139.91, itensApurados: 2, ajusteArredondamento: 0 });
    expect(data.total).toBe(1489.34);
    expect(data.avisoDesconto).toBeUndefined();
  });

  it('cabeçalho ainda bruto: dados do cupom idênticos aos de hoje, mais o aviso à equipe', () => {
    const { avisoDesconto, ...cupom } = buildPrintData(pedidoReal(1629.25), 'oben', undefined, lida());
    expect(cupom).toEqual(buildPrintData(pedidoReal(1629.25), 'oben', undefined, SEM_ORDER_ITEMS));
    expect(avisoDesconto).toMatch(/^Pedido 12780: .*139,91.*1\.629,25/);
  });

  it('leitura de order_items falhou: cupom de hoje com aviso de leitura', () => {
    const data = buildPrintData(pedidoReal(1489.34), 'oben', undefined, { estado: 'falhou' });
    expect(data.quebraDesconto).toBeUndefined();
    expect(data.avisoDesconto).toMatch(/^Pedido 12780: não foi possível ler o desconto/);
  });
});

describe('buildSingleOrderHtml — desconto de item no cupom em lote', () => {
  it('com quebra: coluna Desconto, líquido por linha e Subtotal bruto − Desconto = TOTAL', () => {
    const html = buildSingleOrderHtml(buildPrintData(pedidoReal(1489.34), 'oben', undefined, lida()));
    expect(html.match(/<th[ >]/g)).toHaveLength(8);
    expect(html).toContain('>Desconto</th>');
    expect(html).toContain(`>${fmt(23.01)}</td>`);
    expect(html).toContain(`>${fmt(437.24)}</td>`);
    expect(html).toContain(`<span>Subtotal:</span><span>${fmt(1629.25)}</span>`);
    expect(html).toContain(`<span>Desconto:</span><span>- ${fmt(139.91)}</span>`);
    expect(html).toContain(`<span>TOTAL DOS PRODUTOS:</span><span>${fmt(1489.34)}</span>`);
  });

  it('linha não apurada sai "—" no desconto e no total da linha, e o rótulo diz quantos itens', () => {
    const linhas = [LINHAS[0], { ...LINHAS[1], desconto_valor: null }];
    const html = buildSingleOrderHtml(buildPrintData(pedidoReal(1512.35), 'oben', undefined, lida(linhas)));
    expect(html).toContain('<span>Desconto (1 de 2 itens):</span>');
    // 2 da linha não apurada (desconto e total) + 2 da UNIDADE: o item real do pull não traz `unidade`, e ausente
    // sai "—" (leva 7, P2-9 — antes o `|| 'UN'` inventava).
    expect(html.match(/>—<\/td>/g)).toHaveLength(4);
  });

  it('sem quebra: 7 colunas e o Subtotal do cabeçalho, como hoje', () => {
    const html = buildSingleOrderHtml(buildPrintData(pedidoReal(1629.25), 'oben', undefined, lida()));
    expect(html.match(/<th[ >]/g)).toHaveLength(7);
    expect(html).not.toContain('>Desconto</th>');
    expect(html).toContain(`<span>Subtotal:</span><span>${fmt(1629.25)}</span>`);
  });
});

// ── Revisão /sales leva 2 (#24 #26 #11 #53) ─────────────────────────────────────────────────────
describe('cupom em lote — quantidade, cor e total', () => {
  const comItens = (items: SalesOrderRow['items'], total = 20): SalesOrderRow => ({ ...order, items, total, subtotal: total });

  it('unidade ausente sai "—", nunca "UN" inventado (leva 7, P2-9); informada fica', () => {
    const data = buildPrintData(comItens([{ descricao: 'X', quantidade: 1, valor_unitario: 10, valor_total: 10 }, { descricao: 'Y', quantidade: 1, unidade: 'GL', valor_unitario: 10, valor_total: 10 }]), 'oben', undefined, SEM_ORDER_ITEMS);
    expect(data.items.map((i) => i.unidade)).toEqual(['—', 'GL']);
  });

  it('quantidade 0 sai 0, nunca 1 (#26)', () => {
    const data = buildPrintData(comItens([{ descricao: 'X', quantidade: 0, unidade: 'UN', valor_unitario: 10, valor_total: 0 }]), 'oben', undefined, SEM_ORDER_ITEMS);
    expect(data.items[0].quantidade).toBe(0);
  });

  it('quantidade ausente sai "—" e nao cobra uma unidade na linha (#26, Codex)', () => {
    const data = buildPrintData(comItens([{ descricao: 'X', unidade: 'UN', valor_unitario: 30 }]), 'oben', undefined, SEM_ORDER_ITEMS);
    expect(data.items[0].quantidade).toBeNull();
    expect(data.items[0].valorTotal).toBeNull();
    const html = buildSingleOrderHtml(data);
    expect(html).toContain('font-size:11px">—</td>');
  });

  it('linha = quantidade × preço, nunca o valor_total gravado no item (leva 9, N3)', () => {
    const data = buildPrintData(comItens([{ descricao: 'X', quantidade: 2, unidade: 'UN', valor_unitario: 10, valor_total: 99 }]), 'oben', undefined, SEM_ORDER_ITEMS);
    expect(data.items[0].valorTotal).toBe(20);
  });

  it('quantidade ausente sai "—" mesmo com valor_total gravado (leva 9, N3)', () => {
    const data = buildPrintData(comItens([{ descricao: 'X', unidade: 'UN', valor_unitario: 30, valor_total: 30 }]), 'oben', undefined, SEM_ORDER_ITEMS);
    expect(data.items[0].valorTotal).toBeNull();
  });

  it('desconto do cabecalho ausente fica null, nao 0 (#26)', () => {
    expect(buildPrintData(order, 'oben', undefined, SEM_ORDER_ITEMS).desconto).toBeNull();
  });

  it('cor so com o nome aparece no cupom em lote (#24)', () => {
    const data = buildPrintData(comItens([{ descricao: 'BASE ACRIL QT', quantidade: 1, unidade: 'UN', valor_unitario: 20, valor_total: 20, tint_nome_cor: '652J ACRIL BS - COBRE MEL - BS' }]), 'oben', undefined, SEM_ORDER_ITEMS);
    expect(buildSingleOrderHtml(data)).toContain('Cor: 652J ACRIL BS - COBRE MEL - QT');
  });

  it('item sem preco: o lote diz SUBTOTAL CONHECIDO, nunca TOTAL definitivo (#11, Codex)', () => {
    const data = buildPrintData(comItens([
      { descricao: 'A', quantidade: 1, unidade: 'UN', valor_unitario: 30, valor_total: 30 },
      { descricao: 'B', quantidade: 1, unidade: 'UN', valor_unitario: null },
    ], 30), 'oben', undefined, SEM_ORDER_ITEMS);
    const html = buildSingleOrderHtml(data);
    expect(html).toContain('SUBTOTAL CONHECIDO:');
    expect(html).not.toContain('<span>TOTAL:</span>');
    expect(html).not.toContain('<span>TOTAL DOS PRODUTOS:</span>');
  });

  it('descricao que nao e texto nao derruba o lote (Codex)', () => {
    const data = buildPrintData(comItens([{ descricao: 123 as unknown as string, nome: 'NOME OK', quantidade: 1, unidade: 'UN', valor_unitario: 20, valor_total: 20 }]), 'oben', undefined, SEM_ORDER_ITEMS);
    expect(data.items[0].descricao).toBe('NOME OK');
    expect(() => buildSingleOrderHtml(data)).not.toThrow();
  });
});

// L2-e (leva 3 /sales): o lote e o cupom avulso usam a MESMA lista (CNPJS_CLIENTES_COM_DESCONTO).
describe('linha legada de Desconto no lote', () => {
  it('sai só para cliente da regra, não para empresa do grupo', () => {
    const base = { ...buildPrintData(order, 'oben', undefined, SEM_ORDER_ITEMS), desconto: 12.5, quebraDesconto: undefined };
    for (const doc of ['03.422.099/0001-08', '51.027.034/0001-00']) {
      const lote = buildSingleOrderHtml({ ...base, customerDocument: doc }).includes(`<span>Desconto:</span><span>- ${fmt(12.5)}</span>`);
      expect({ doc, lote }).toEqual({ doc, lote: doc === '03.422.099/0001-08' });
    }
  });
});

// P1 pós-leva 9 (#4394 → leva 10 #4395): pedido IMPORTADO do Omie chega sem omie_payload (513/513 na PROD em 2026-12-01).
// A seção de condição sumia e a via de um pedido a prazo saía igual à de um à vista. Ausente ≠ à vista — e a régua
// única (`condicao_cupom`, ./condicaoDoCupom) diz QUAL ausência: não informada (lida) × não lida (o sync não leu).
describe('condição de pagamento desconhecida (pedido importado sem payload)', () => {
  const PRAZO_NAO_INFORMADO = '<strong>Prazo:</strong> condição não informada';
  const PRAZO_NAO_LIDO = '<strong>Prazo:</strong> condição não lida — confira no Omie';

  it('venda lida sem condição → "Prazo: condição não informada", sem "a definir no faturamento"', () => {
    for (const empresa of ['oben', 'colacor'] as const) {
      const data = buildPrintData({ ...order, omie_payload: undefined, cond_pagamento: undefined, condicao_cupom: { tipo: 'nao_informada' } }, empresa, undefined, SEM_ORDER_ITEMS);
      expect(data.condicaoAusente).toBe('nao_informada');
      const html = buildSingleOrderHtml(data);
      expect(html).toContain('CONDIÇÃO DE PAGAMENTO');
      expect(html).toContain(PRAZO_NAO_INFORMADO);
      expect(html).not.toContain('Vencimentos:');
    }
  });

  it('importado ainda não lido → "condição não lida — confira no Omie", sem vencimentos', () => {
    const data = buildPrintData({ ...order, omie_payload: undefined, condicao_cupom: { tipo: 'nao_lida' } }, 'oben', undefined, SEM_ORDER_ITEMS);
    const html = buildSingleOrderHtml(data);
    expect(html).toContain(PRAZO_NAO_LIDO);
    expect(html).not.toContain('Vencimentos:');
  });

  it('controle: condição conhecida imprime a condição, sem o aviso', () => {
    const data = buildPrintData({ ...order, cond_pagamento: '28 dias', condicao_cupom: { tipo: 'codigo', codigo: 'A28', qtde: 1 } }, 'oben', undefined, SEM_ORDER_ITEMS);
    expect(data.condicaoAusente).toBeUndefined();
    const html = buildSingleOrderHtml(data);
    expect(html).toContain('<strong>Prazo:</strong> 28 dias');
    expect(html).toContain('Vencimentos:');
    expect(html).not.toContain('condição não');
  });

  it('controle: à vista lido (000) segue sem vencimentos e sem o aviso', () => {
    const data = buildPrintData({ ...order, cond_pagamento: 'À vista', condicao_cupom: { tipo: 'codigo', codigo: '000', qtde: 0 } }, 'colacor', undefined, SEM_ORDER_ITEMS);
    const html = buildSingleOrderHtml(data);
    expect(html).toContain('<strong>Prazo:</strong> À vista');
    expect(html).not.toContain('Vencimentos:');
    expect(html).not.toContain('condição não');
  });

  it('sem a régua (OS da afiação; cupom do cliente, sem o canal staff): nada de aviso inventado', () => {
    for (const empresa of ['afiacao', 'oben'] as const) {
      const data = buildPrintData({ ...order, omie_payload: undefined, cond_pagamento: undefined }, empresa, undefined, SEM_ORDER_ITEMS);
      expect(data.condicaoAusente).toBeUndefined();
      expect(buildSingleOrderHtml(data)).not.toContain('CONDIÇÃO DE PAGAMENTO');
    }
  });
});

describe('#4426 — a linha do cupom arredonda em centavos por linha, como o cabeçalho', () => {
  it('0,5 × 2,01 imprime R$ 1,01 (o q × v em double dava 1.0049999… → R$ 1,00)', () => {
    const pedido: SalesOrderRow = {
      ...order,
      items: [{ codigo: 'P9', descricao: 'Meio litro', quantidade: 0.5, unidade: 'L', valor_unitario: 2.01, valor_total: 1.01 }],
      subtotal: 1.01,
      total: 1.01,
    };
    const data = buildPrintData(pedido, 'oben', undefined, SEM_ORDER_ITEMS);
    expect(data.items.map((i) => i.valorTotal)).toEqual([1.01]);
  });

  it('1,5 × 2,01 imprime R$ 3,02 no HTML (antes R$ 3,01: 3.0149999… em double)', () => {
    const pedido: SalesOrderRow = {
      ...order,
      items: [{ codigo: 'P9', descricao: 'Litro e meio', quantidade: 1.5, unidade: 'L', valor_unitario: 2.01, valor_total: 3.02 }],
      subtotal: 3.02,
      total: 3.02,
    };
    expect(buildSingleOrderHtml(buildPrintData(pedido, 'oben', undefined, SEM_ORDER_ITEMS))).toContain(fmt(3.02));
    expect(buildSingleOrderHtml(buildPrintData(pedido, 'oben', undefined, SEM_ORDER_ITEMS))).not.toContain(fmt(3.01));
  });

  it('quantidade não-número segue "—" (null), nunca 1 nem 0', () => {
    const pedido = { ...order, items: [{ codigo: 'P9', descricao: 'x', quantidade: '2', unidade: 'UN', valor_unitario: 3 }] } as unknown as SalesOrderRow;
    expect(buildPrintData(pedido, 'oben', undefined, SEM_ORDER_ITEMS).items.map((i) => i.valorTotal)).toEqual([null]);
  });
});
