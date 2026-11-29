// Revisão /sales pós-leva 4 (leva 5) — edição: P2-1 "Total" bruto em pedido com ajuste, P2-6 key duplicada.
import { describe, it, expect } from 'vitest';
import { chavesDosItens, corJaNoPedido, totalDaTela } from '../edicaoLocal';
import type { OrderItem } from '../types';

const item = (over: Partial<OrderItem> = {}): OrderItem => ({
  product_id: 'p1', omie_codigo_produto: 111, codigo: 'A', descricao: 'Lixa', unidade: 'UN',
  quantidade: 2, valor_unitario: 10, valor_total: 20, ...over,
});

describe('P2-1 rodapé da edição', () => {
  const base = { bloqueado: false, itensOriginais: [item()], subtotalOriginal: 20, totalOriginal: 15 };

  it('itens iguais num pedido COM desconto: mostra o líquido gravado como Total, não a soma bruta', () => {
    expect(totalDaTela({ ...base, itensNovos: [item()], subtotalNovo: 20 })).toEqual({ rotulo: 'Total', valor: 15, nota: null });
  });

  it('bloqueado: o total gravado, mesmo que a soma dos itens diga outra coisa', () => {
    expect(totalDaTela({ ...base, bloqueado: true, itensNovos: [item({ quantidade: 9 })], subtotalNovo: 90 }))
      .toEqual({ rotulo: 'Total', valor: 15, nota: null });
  });

  it('itens mudaram num pedido COM ajuste: rotula "Subtotal dos itens" e explica (não chama a soma de Total)', () => {
    const r = totalDaTela({ ...base, itensNovos: [item({ quantidade: 3 })], subtotalNovo: 30 });
    expect(r.rotulo).toBe('Subtotal dos itens');
    expect(r.valor).toBe(30);
    expect(r.nota).toContain('desconto/frete');
  });

  it('itens mudaram num pedido SEM ajuste: a soma nova é o Total', () => {
    expect(totalDaTela({ ...base, totalOriginal: 20, itensNovos: [item({ quantidade: 3 })], subtotalNovo: 30 }))
      .toEqual({ rotulo: 'Total', valor: 30, nota: null });
  });

  it('total gravado ilegível: itens iguais saem "—" (null), nunca R$ 0,00', () => {
    expect(totalDaTela({ ...base, totalOriginal: null, itensNovos: [item()], subtotalNovo: 20 }).valor).toBeNull();
  });

  it('total gravado ilegível e itens mudaram: subtotal rotulado, com a nota de leitura', () => {
    const r = totalDaTela({ ...base, totalOriginal: undefined, itensNovos: [item({ quantidade: 3 })], subtotalNovo: 30 });
    expect(r.rotulo).toBe('Subtotal dos itens');
    expect(r.nota).toContain('não se leu');
  });
});

describe('P2-6 key do item', () => {
  const tint = (over: Partial<OrderItem> = {}) => item({ tint_cor_id: 'C1', ...over });

  it('mesma base+cor duas vezes: chaves DIFERENTES', () => {
    const chaves = chavesDosItens([tint(), tint({ quantidade: 5 })]);
    expect(new Set(chaves).size).toBe(2);
  });

  it('sem repetição, a chave é a base de sempre (remover não muda a chave dos outros)', () => {
    const a = tint();
    const b = item({ omie_codigo_produto: 222, codigo: 'B' });
    expect(chavesDosItens([a, b])).toEqual(['111-C1-A', '222--B']);
    expect(chavesDosItens([b])).toEqual(['222--B']);
  });

  it('corJaNoPedido: acha a mesma base+cor e só ela', () => {
    expect(corJaNoPedido([tint()], 111, 'C1')).toBe(true);
    expect(corJaNoPedido([tint()], 111, 'C2')).toBe(false);
    expect(corJaNoPedido([item()], 111, 'C1')).toBe(false);
  });
});
