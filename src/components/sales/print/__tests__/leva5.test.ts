/**
 * @vitest-environment jsdom
 *
 * Revisão /sales pós-leva 4 (leva 5) — cupom: P2-3 (contato não lido não decide o desconto nem vira "N/A")
 * e P2-4 (subtotal não sabido sai "—", nunca R$ 0,00).
 */
import { describe, it, expect } from 'vitest';
import { buildPrintData, buildSingleOrderHtml } from '../buildPrintHtml';
import type { LeituraDescontosItens } from '../descontoCupom';
import type { SalesOrderRow } from '../types';

const SEM_ORDER_ITEMS: LeituraDescontosItens = { estado: 'nao-se-aplica' };
const CNPJ_COM_DESCONTO = '03.422.099/0001-08';

// Pedido com desconto de CABEÇALHO: itens 100, desconto 10, total 90.
const order: SalesOrderRow = {
  id: 'abc12345-9999',
  customer_user_id: 'u1',
  items: [{ codigo: 'P1', descricao: 'Produto', quantidade: 1, unidade: 'UN', valor_unitario: 100, valor_total: 100 }],
  subtotal: 100,
  desconto: 10,
  total: 90,
  status: 'aprovado',
  omie_numero_pedido: '000123',
  created_at: '2026-01-15T10:00:00',
  notes: null,
  customer_name: 'Cliente',
};

const html = (o: SalesOrderRow) => buildSingleOrderHtml(buildPrintData(o, 'colacor', undefined, SEM_ORDER_ITEMS));

describe('P2-3 contato (documento) não lido', () => {
  it('a quebra Subtotal/Desconto NÃO some: o desconto existe e já está no TOTAL', () => {
    const h = html({ ...order, customer_document_nao_lido: true });
    expect(h).toContain('<span>Desconto:</span>');
  });

  it('o documento sai "—", nunca "N/A" (não lido ≠ cliente sem documento)', () => {
    const h = html({ ...order, customer_document_nao_lido: true });
    expect(h).toContain('CPF/CNPJ: —');
    expect(h).not.toContain('N/A');
  });

  it('controle: documento LIDO de cliente fora da lista segue sem a linha Desconto', () => {
    const h = html({ ...order, customer_document: '11.111.111/0001-11' });
    expect(h).not.toContain('<span>Desconto:</span>');
    expect(h).toContain('CPF/CNPJ: 11.111.111/0001-11');
  });

  it('controle: documento LIDO de cliente da lista mostra a linha Desconto', () => {
    expect(html({ ...order, customer_document: CNPJ_COM_DESCONTO })).toContain('<span>Desconto:</span>');
  });

  it('controle: cliente lido SEM documento segue "N/A"', () => {
    expect(html(order)).toContain('CPF/CNPJ: N/A');
  });
});

describe('P2-4 subtotal não sabido', () => {
  it('sai "—" no cupom, nunca R$ 0,00', () => {
    const d = buildPrintData({ ...order, desconto: undefined, subtotal: null, total: 50 }, 'colacor', undefined, SEM_ORDER_ITEMS);
    expect(d.subtotal).toBeNull();
    // Assert POSITIVO: o pt-BR separa "R$" do número com NBSP (U+00A0), então um
    // `not.toContain('R$ 0,00')` com espaço ASCII passaria até com `fmt(subtotal ?? 0)`.
    const cupom = buildSingleOrderHtml(d);
    expect(cupom).toContain('<span>Subtotal:</span><span>—</span>');
    expect(cupom).not.toMatch(/Subtotal:<\/span><span>R\$\s0,00/);
  });

  it('controle: subtotal sabido sai em reais na linha Subtotal', () => {
    const d = buildPrintData({ ...order, desconto: undefined, subtotal: 50, total: 50 }, 'colacor', undefined, SEM_ORDER_ITEMS);
    expect(buildSingleOrderHtml(d)).toMatch(/<span>Subtotal:<\/span><span>R\$\s50,00<\/span>/);
  });
});
