import { describe, it, expect, afterEach } from 'vitest';
import { empresaDoDocumento, motivoSemDocumento, resolveCompanyForPrint, buildSalesOrderPrintRow, itemTotal, printSalesOrder } from '../print';
import { buildPrintData } from '@/components/sales/print/buildPrintHtml';
import type { LeituraDescontosItens } from '@/components/sales/print/descontoCupom';
import type { SalesOrder } from '../types';

const SEM_ORDER_ITEMS: LeituraDescontosItens = { estado: 'nao-se-aplica' };

// Um pedido de venda como ele chega na listagem (select('*') + _source).
// Em runtime os itens trazem codigo/unidade/tint além de descricao/qtd/valores.
const baseOrder = (overrides: Partial<SalesOrder> = {}): SalesOrder =>
  ({
    id: 'ord-1',
    customer_user_id: 'user-1',
    items: [
      { codigo: 'PRD01', descricao: 'Verniz PU', quantidade: 2, unidade: 'GL', valor_unitario: 50, valor_total: 100 },
    ],
    subtotal: 100,
    total: 100,
    status: 'cancelado',
    omie_numero_pedido: '0000011104',
    omie_pedido_id: null,
    created_at: '2026-06-02T21:00:00Z',
    notes: 'obs teste',
    account: 'oben',
    customer_address: 'Rua X, 10 - Centro',
    customer_phone: '37999999999',
    _source: 'sales',
    ...overrides,
  }) as unknown as SalesOrder;

describe('resolveCompanyForPrint', () => {
  it('oben → oben', () => expect(resolveCompanyForPrint('oben')).toBe('oben'));
  it('colacor → colacor', () => expect(resolveCompanyForPrint('colacor')).toBe('colacor'));
  it('colacor_sc → afiacao (entidade Colacor S.C.)', () =>
    expect(resolveCompanyForPrint('colacor_sc')).toBe('afiacao'));
  // Revisão /sales #26: o default Oben imprimia o CNPJ da Oben em pedido de outra empresa.
  it('undefined/desconhecido → null (nunca Oben por default)', () => {
    expect(resolveCompanyForPrint(undefined)).toBeNull();
    expect(resolveCompanyForPrint('xpto')).toBeNull();
  });
});

describe('empresaDoDocumento / motivoSemDocumento', () => {
  it('nome curto por conta conhecida', () => {
    expect(empresaDoDocumento('oben')?.nome).toBe('Oben');
    expect(empresaDoDocumento('colacor')?.nome).toBe('Colacor');
    expect(empresaDoDocumento('colacor_sc')).toEqual({ cupom: 'afiacao', nome: 'Colacor SC' });
    expect(empresaDoDocumento('xpto')).toBeNull();
  });
  it('conta conhecida e itens legiveis: sem recusa', () => {
    expect(motivoSemDocumento({ account: 'oben' })).toBeNull();
  });
  it('conta desconhecida recusa com a conta no texto', () => {
    expect(motivoSemDocumento({ account: 'xpto' })).toContain('conta "xpto"');
    expect(motivoSemDocumento({ account: undefined })).toContain('vazia');
  });
  it('itens ilegiveis recusa mesmo com conta conhecida (#27)', () => {
    expect(motivoSemDocumento({ account: 'oben', itensIlegiveis: true })).toContain('ler os itens');
  });
  it('printSalesOrder fail-closed: conta desconhecida lanca, nao imprime como Oben', () => {
    expect(() => printSalesOrder({ ...baseOrder(), account: 'xpto' } as SalesOrder, 'ACME', '', {}, { estado: 'nao-se-aplica' }))
      .toThrow('conta "xpto"');
  });
  it('printSalesOrder fail-closed: itens ilegiveis lanca', () => {
    expect(() => printSalesOrder({ ...baseOrder(), itensIlegiveis: true } as SalesOrder, 'ACME', '', {}, { estado: 'nao-se-aplica' }))
      .toThrow('ler os itens');
  });
});

describe('itemTotal', () => {
  it('usa valor_total quando presente', () => {
    expect(itemTotal({ valor_total: 100, quantidade: 2, valor_unitario: 50 })).toBe(100);
  });
  it('calcula qtd × unit quando valor_total vem 0 (rascunho sem total gravado)', () => {
    expect(itemTotal({ valor_total: 0, quantidade: 2, valor_unitario: 50 })).toBe(100);
  });
  it('calcula qtd × unit quando valor_total ausente', () => {
    expect(itemTotal({ quantidade: 3, valor_unitario: 10 })).toBe(30);
  });
  // Mudou de propósito nesta fatia: sem preço unitário NÃO há total, e devolver 0 era
  // exatamente a fabricação que a fatia mata (a tela imprimia "R$ 0,00" de um item cujo
  // preço o Omie não informou). O caller mostra "—". O caso do RASCUNHO — `valor_total: 0`
  // com preço presente — continua caindo no cálculo e devolvendo 100; é o teste acima.
  it('NULL (não zero) quando não há dados: ausente ≠ zero', () => {
    expect(itemTotal({})).toBeNull();
    expect(itemTotal({ quantidade: 3 })).toBeNull();                       // qtd sem preço
    expect(itemTotal({ quantidade: 3, valor_unitario: null })).toBeNull(); // preço explicitamente ausente
    expect(itemTotal({ quantidade: 3, valor_unitario: 0 })).toBe(0);       // zero INFORMADO é 0, não "—"
  });
});

describe('buildSalesOrderPrintRow', () => {
  it('injeta nome e documento do cliente', () => {
    const row = buildSalesOrderPrintRow(baseOrder(), 'ACME LTDA', '12.345.678/0001-99');
    expect(row.customer_name).toBe('ACME LTDA');
    expect(row.customer_document).toBe('12.345.678/0001-99');
  });

  it('preserva os campos do item (codigo/unidade), não só descricao/qtd', () => {
    const row = buildSalesOrderPrintRow(baseOrder(), 'ACME', '');
    expect(row.items).toHaveLength(1);
    expect(row.items[0].codigo).toBe('PRD01');
    expect(row.items[0].unidade).toBe('GL');
    expect(row.items[0].valor_total).toBe(100);
  });

  it('traz endereço e telefone da linha do pedido', () => {
    const row = buildSalesOrderPrintRow(baseOrder(), 'ACME', '');
    expect(row.customer_address).toBe('Rua X, 10 - Centro');
    expect(row.customer_phone).toBe('37999999999');
  });

  it('preserva total/subtotal/account/PV/observações', () => {
    const row = buildSalesOrderPrintRow(baseOrder(), 'ACME', '');
    expect(row.total).toBe(100);
    expect(row.subtotal).toBe(100);
    expect(row.account).toBe('oben');
    expect(row.omie_numero_pedido).toBe('0000011104');
    expect(row.notes).toBe('obs teste');
  });

  it('rascunho com valor_total 0: a linha do CUPOM é qtd × preço (buildPrintData), sem o recálculo morto daqui', () => {
    const o = baseOrder({
      items: [{ descricao: 'X', quantidade: 2, valor_unitario: 50, valor_total: 0 }] as unknown as SalesOrder['items'],
    });
    const row = buildSalesOrderPrintRow(o, 'ACME', '');
    expect(row.items[0].valor_total).toBe(0); // cru: não é mais reescrito aqui (leva 10, P3)
    expect(buildPrintData(row, 'oben', undefined, { estado: 'falhou' }).items[0].valorTotal).toBe(100);
  });

  it('degrada sem lançar quando items ausente e document omitido', () => {
    const row = buildSalesOrderPrintRow(baseOrder({ items: undefined as unknown as SalesOrder['items'] }), 'ACME');
    expect(row.items).toEqual([]);
    expect(row.customer_document).toBeUndefined();
  });
});

describe('integração com o pipeline de impressão real (buildPrintData)', () => {
  it('produz PrintOrderData fiel: empresa, cliente, codigo do item e nº do pedido', () => {
    const order = baseOrder({ account: 'colacor_sc' });
    const data = buildPrintData(
      buildSalesOrderPrintRow(order, 'ACME LTDA', '12.345.678/0001-99'),
      resolveCompanyForPrint(order.account)!,
      undefined,
      SEM_ORDER_ITEMS,
    );
    expect(data.companyName).toBe('COLACOR S.C LTDA');
    expect(data.customerName).toBe('ACME LTDA');
    expect(data.customerDocument).toBe('12.345.678/0001-99');
    expect(data.items[0].codigo).toBe('PRD01');
    expect(data.items[0].unidade).toBe('GL');
    expect(data.orderNumber).toBe('11104'); // strip de zeros à esquerda
  });
});

// ── printSalesOrder: o desconto de item e o aviso que volta para a tela ─────────────────────────
// `openPrintOrder` escreve o cupom numa janela nova. O ambiente aqui é node: um dublê de `window`
// guarda o HTML — sem mockar o módulo do layout, que é de outro módulo do app.
const g = globalThis as unknown as { window?: unknown };
const janelaOriginal = g.window;
const escritos: string[] = [];
afterEach(() => {
  g.window = janelaOriginal;
  escritos.length = 0;
});
function comJanelaDeImpressao() {
  g.window = { open: () => ({ document: { write: (h: string) => { escritos.push(h); }, close: () => {} } }) };
}

// Pedido real oben 12183048572 (1 × 460,25 com R$ 23,01; 2 × 584,50 com R$ 116,90).
const pedidoComDesconto = (total: number) =>
  baseOrder({
    items: [
      { descricao: 'BASE METALIZADA', quantidade: 1, valor_unitario: 460.25, omie_codigo_produto: 8689791246 },
      { descricao: 'BASE BRANCA', quantidade: 2, valor_unitario: 584.5, omie_codigo_produto: 8689787325 },
    ] as unknown as SalesOrder['items'],
    subtotal: total,
    total,
    omie_numero_pedido: '12780',
  });
const LIDA: LeituraDescontosItens = {
  estado: 'lida',
  linhas: [
    { omie_codigo_produto: 8689787325, quantity: 2, unit_price: 584.5, desconto_valor: 116.9 },
    { omie_codigo_produto: 8689791246, quantity: 1, unit_price: 460.25, desconto_valor: 23.01 },
  ],
};

describe('printSalesOrder — desconto de item', () => {
  it('imprime a quebra de desconto e não devolve aviso quando o desconto fecha com o total', () => {
    comJanelaDeImpressao();
    expect(printSalesOrder(pedidoComDesconto(1489.34), 'ACME', '', {}, LIDA)).toBeNull();
    expect(escritos).toHaveLength(1);
    expect(escritos[0]).toContain('>Desconto</th>');
  });

  it('cabeçalho ainda bruto: imprime como hoje e devolve o aviso para a tela mostrar', () => {
    comJanelaDeImpressao();
    expect(printSalesOrder(pedidoComDesconto(1629.25), 'ACME', '', {}, LIDA)).toMatch(/^Pedido 12780: /);
    expect(escritos).toHaveLength(1);
    expect(escritos[0]).not.toContain('>Desconto</th>');
  });
});
