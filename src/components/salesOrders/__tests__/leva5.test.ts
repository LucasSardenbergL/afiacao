// Revisão /sales pós-leva 4 (leva 5) — lista e detalhe: P2-3 documento não lido no cupom, P2-4 afiação
// sem quantidade/subtotal fabricados, P2-7 "Hoje"/7d/30d e o agrupamento no dia civil de São Paulo.
// Os instantes são ISO explícitos: o resultado não pode depender do fuso de quem roda o teste.
import { describe, it, expect } from 'vitest';
import { corteDoPeriodo, corteDoPeriodoDoDia, feedRowDaLinha, mapAfiacaoDetail } from '../feed';
import { agruparPorDia, ultimoDiaAberto, type OrderFeedRow } from '../types';
import { buildSalesOrderPrintRow, DOCUMENTO_NAO_LIDO, itemTotal } from '../print';
import { montarCompartilhamento } from '../compartilhar';
import type { SalesOrder } from '../types';

describe('P2-7 período no dia civil de SP', () => {
  it('"Hoje" às 23h de SP (02h Z do dia seguinte) é o dia de SP, de meia-noite a meia-noite de SP', () => {
    const corte = corteDoPeriodo('hoje', new Date('2026-11-23T02:00:00Z'))!;
    expect(corte.desde).toBe('2026-11-22T03:00:00.000Z');
    expect(corte.ate).toBe('2026-11-23T03:00:00.000Z');
    // Data-pura do dia 22 à meia-noite UTC é 21h do dia 21 em SP: fica de fora pelo instante, entra pela lista.
    expect(corte.puros).toEqual(['2026-11-22T00:00:00.000Z']);
    expect(corte.purosFim).toEqual(['2026-11-23T00:00:00.000Z']);
  });

  it('7d e 30d contam dias de SP para trás (o de hoje incluso)', () => {
    expect(corteDoPeriodoDoDia('7d', '2026-11-22')!.desde).toBe('2026-11-16T03:00:00.000Z');
    expect(corteDoPeriodoDoDia('30d', '2026-11-22')!.desde).toBe('2026-10-24T03:00:00.000Z');
    expect(corteDoPeriodoDoDia('tudo', '2026-11-22')).toBeNull();
  });

  it('virada de mês e de ano', () => {
    const c = corteDoPeriodoDoDia('hoje', '2026-12-31')!;
    expect(c.desde).toBe('2026-12-31T03:00:00.000Z');
    expect(c.ate).toBe('2027-01-01T03:00:00.000Z');
  });

  it('agrupamento: pedido das 23h30 de SP cai no dia de SP e o rótulo "Hoje" é o de SP', () => {
    const linha = { origin: 'sales', id: 'a', created_at: '2026-11-20T02:30:00.000Z' } as OrderFeedRow;
    const [g] = agruparPorDia([linha], '2026-11-19');
    expect(g.dia).toBe('2026-11-19');
    expect(g.rotulo).toBe('Hoje');
  });

  it('ultimoDiaAberto usa o dia de SP (ou o UTC, se maior)', () => {
    // 01h Z do 21 = 22h do 20 em SP; o UTC (21) é maior.
    expect(ultimoDiaAberto('2026-11-21T01:00:00Z')).toBe('2026-11-21');
    // 15h Z do 21 = 12h do 21 em SP.
    expect(ultimoDiaAberto('2026-11-21T15:00:00Z')).toBe('2026-11-21');
  });
});

describe('P2-4 afiação sem número fabricado', () => {
  const raw = (over: Record<string, unknown>) => ({
    id: 'o1', user_id: 'u1', status: 'em_afiacao', subtotal: 40, total: 40,
    created_at: '2026-06-01T10:00:00Z', notes: null, items: [], ...over,
  });

  it('quantity ausente: quantidade null e sem total da linha (nunca "1 un")', () => {
    const o = mapAfiacaoDetail(raw({ items: [{ category: 'Serra', unitPrice: 40 }] }) as never);
    expect(o.items[0].quantidade).toBeNull();
    expect(o.items[0].valor_total).toBeNull();
  });

  it('controle: quantity 0 real fica 0; quantity 2 fica 2', () => {
    const o = mapAfiacaoDetail(raw({ items: [{ category: 'A', quantity: 0, unitPrice: 10 }, { category: 'B', quantity: 2, unitPrice: 10 }] }) as never);
    expect(o.items.map((i) => i.quantidade)).toEqual([0, 2]);
    expect(o.items[1].valor_total).toBe(20);
  });

  it('subtotal 0 (DEFAULT) com total > 0: null, nunca o total copiado', () => {
    expect(mapAfiacaoDetail(raw({ subtotal: 0, total: 50 }) as never).subtotal).toBeNull();
  });

  it('controle: subtotal preenchido fica; 0 com total 0 fica 0', () => {
    expect(mapAfiacaoDetail(raw({ subtotal: 45, total: 50 }) as never).subtotal).toBe(45);
    expect(mapAfiacaoDetail(raw({ subtotal: 0, total: 0 }) as never).subtotal).toBe(0);
  });

  it('itemTotal (painel e cupom): quantidade null explícita não vira 1 × preço', () => {
    expect(itemTotal({ quantidade: null, valor_unitario: 40 })).toBeNull();
    expect(itemTotal({ quantidade: 2, valor_unitario: 40 })).toBe(80);
  });

  it('a mensagem de WhatsApp recebe a quantidade AUSENTE (não 1)', () => {
    const o = mapAfiacaoDetail(raw({ items: [{ category: 'Serra', unitPrice: 40 }] }) as never);
    const { items } = montarCompartilhamento(o, { estado: 'nao-se-aplica' });
    expect(items[0].quantity).toBeNull();
  });
});

describe('P2-3 documento do cupom', () => {
  const pedido = {
    id: 'p1', customer_user_id: 'u1', items: [], subtotal: 10, total: 10, status: 'rascunho',
    omie_numero_pedido: null, omie_pedido_id: null, created_at: '2026-11-20T10:00:00Z', notes: null, account: 'oben',
  } as unknown as SalesOrder;

  it('NAO_LIDO marca a linha como não lida e não grava documento', () => {
    const r = buildSalesOrderPrintRow(pedido, 'ACME', DOCUMENTO_NAO_LIDO);
    expect(r.customer_document_nao_lido).toBe(true);
    expect(r.customer_document).toBeUndefined();
  });

  it('controle: lido (com ou sem documento) não marca', () => {
    expect(buildSalesOrderPrintRow(pedido, 'ACME', '123').customer_document_nao_lido).toBeUndefined();
    expect(buildSalesOrderPrintRow(pedido, 'ACME', undefined).customer_document_nao_lido).toBeUndefined();
  });
});

// Revisão independente da leva 5 (P1 latente): com a migration 20261128212140, a view devolve item_quantity
// NULL quando algum item não tem quantidade legível. Coluna EXIGIDA derrubaria a página inteira da lista.
describe('item_quantity NULL da view não derruba a linha', () => {
  const linha = {
    origin: 'afiacao', id: 'o1', created_at: '2026-11-20T10:00:00Z', account: 'colacor_sc', order_number: null,
    omie_pedido_id: null, customer_user_id: 'u1', customer_name: 'ACME', item_names: ['Serra'], item_quantity: null,
    status: 'pedido_recebido', subtotal: 10, total: 10, origem_omie: false,
  };
  it('feedRowDaLinha aceita item_quantity null e o mantém null', () => {
    expect(feedRowDaLinha(linha as never).item_quantity).toBeNull();
  });
  it('controle: coluna exigida nula segue lançando', () => {
    expect(() => feedRowDaLinha({ ...linha, status: null } as never)).toThrow(/status/);
  });
});

// Leva 7 (revisão final Fable 2026-11-29, P2-11): o par subtotal/total da afiação nos DOIS sentidos.
describe('P2-11 afiação: total 0 de padrão não vira "R$ 0,00"', () => {
  const raw = (over: Record<string, unknown>) => ({
    id: 'o1', user_id: 'u1', status: 'em_afiacao', subtotal: 40, total: 40,
    created_at: '2026-06-01T10:00:00Z', notes: null, items: [], ...over,
  });

  it('total 0 (DEFAULT) com subtotal > 0: total null', () => {
    expect(mapAfiacaoDetail(raw({ subtotal: 45, total: 0 }) as never).total).toBeNull();
  });

  it('par 0/0 fica 0/0 mesmo com linha de valor (pode ser cortesia — não se anula o que pode ser fato)', () => {
    const o = mapAfiacaoDetail(raw({ subtotal: 0, total: 0, items: [{ category: 'Serra', quantity: 2, unitPrice: 30 }] }) as never);
    expect([o.subtotal, o.total]).toEqual([0, 0]);
  });

  it('controle: 0/0 sem linha de valor fica 0/0; total preenchido fica', () => {
    const vazio = mapAfiacaoDetail(raw({ subtotal: 0, total: 0, items: [{ category: 'Serra', quantity: 1 }] }) as never);
    expect([vazio.subtotal, vazio.total]).toEqual([0, 0]);
    expect(mapAfiacaoDetail(raw({ subtotal: 45, total: 50 }) as never).total).toBe(50);
  });
});

describe('P2-11 total não apurado não vira documento', () => {
  it('motivoSemDocumento recusa total null com a mensagem própria; total 0 apurado passa', async () => {
    const { motivoSemDocumento, MOTIVO_TOTAL_NAO_APURADO } = await import('../print');
    expect(motivoSemDocumento({ account: 'oben', total: null })).toBe(MOTIVO_TOTAL_NAO_APURADO);
    expect(motivoSemDocumento({ account: 'oben', total: 0 })).toBeNull();
  });
});
