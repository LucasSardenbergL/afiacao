// Revisão /sales, leva 4 — edição: #43 preço em pt-BR, #44 nomes acessíveis por item, #49 volta à lista.
import { describe, it, expect, vi } from 'vitest';
import { render, screen } from '@testing-library/react';
import { destinoDaVolta, estadoDaEdicao } from '../voltaDaEdicao';
import { lerPrecoPtBr, textoDoPreco } from '../priceGuard';
import { OrderItemCard } from '../OrderItemCard';
import type { OrderItem } from '../types';

describe('#49 volta da edicao', () => {
  it('leva o recorte da lista', () => {
    expect(destinoDaVolta(estadoDaEdicao('/sales', '?q=verniz&status=rascunhos'))).toBe('/sales?q=verniz&status=rascunhos');
    expect(destinoDaVolta(estadoDaEdicao('/sales', ''))).toBe('/sales');
  });
  it.each([
    [undefined], [null], ['/sales?q=x'], [{}], [{ voltarPara: 42 }], [{ voltarPara: '//evil.com/sales' }],
    [{ voltarPara: 'https://evil.com' }], [{ voltarPara: '/admin' }], [{ voltarPara: '/salesX' }], [{ voltarPara: '/sales?x=1\\@evil' }],
  ])('estado %j cai em /sales', (estado) => {
    expect(destinoDaVolta(estado)).toBe('/sales');
  });
});

describe('#43 preco em pt-BR', () => {
  it.each([
    ['R$ 1.234,50', 1234.5], ['R$12,5', 12.5], ['r$ 7', 7], ['R$ 12,50', 12.5], ['12,50', 12.5],
  ])('%s -> %s', (t, n) => {
    expect(lerPrecoPtBr(t)).toBe(n);
  });
  it.each(['R$', '12 34', 'R$ 1.234', 'abc', 'R$ -5'])('%s continua sem preco (null)', (t) => {
    expect(lerPrecoPtBr(t)).toBeNull();
  });
  it('o campo mostra os centavos', () => {
    expect(textoDoPreco(12.5)).toBe('12,50');
    expect(textoDoPreco(12)).toBe('12,00');
    expect(textoDoPreco(1.2345)).toBe('1,2345');
    expect(textoDoPreco(null)).toBe('');
  });
});

describe('#44 nomes acessiveis por item', () => {
  const item = {
    product_id: 'x', omie_codigo_produto: 1, codigo: 'V1', descricao: 'Verniz PU', unidade: 'L', quantidade: 2,
    valor_unitario: 12.5, valor_total: 25,
  } as unknown as OrderItem;
  it('campos e lixeira dizem de qual item sao', () => {
    render(<OrderItemCard item={item} index={0} isBlocked={false} onUpdate={vi.fn()} onRemove={vi.fn()} />);
    expect(screen.getByRole('textbox', { name: 'Quantidade de Verniz PU' })).toBeTruthy();
    const preco = screen.getByRole('textbox', { name: 'Valor unitário de Verniz PU' }) as HTMLInputElement;
    expect(preco.value).toBe('12,50');
    expect(screen.getByRole('button', { name: 'Remover Verniz PU' })).toBeTruthy();
  });
  it('erro de preco descrito no campo', () => {
    render(<OrderItemCard item={{ ...item, valor_unitario: 0 }} index={0} isBlocked={false} isPriceInvalid onUpdate={vi.fn()} onRemove={vi.fn()} />);
    const preco = screen.getByRole('textbox', { name: 'Valor unitário de Verniz PU' });
    const id = preco.getAttribute('aria-describedby');
    expect(id).toBeTruthy();
    expect(document.getElementById(id!)?.textContent).toMatch(/Valor inválido/);
  });
});
