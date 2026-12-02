// PR 3.2 do Novo Pedido: correção no painel da IA — as regras puras.
import { describe, it, expect } from 'vitest';
import {
  buscarNoCatalogo,
  contarCorrecoes,
  editarQuantidade,
  editarQuantidadeComConta,
  grupoDaSugestao,
  itemDeSugestao,
  lerQuantidadePainel,
  motivoBloqueio,
  paraAIProduct,
  produtoParaPainel,
  trocarProduto,
} from '../correcao-painel';
import type { AISuggestion, Product } from '../types';

const catalogo: Product[] = [
  { id: 'gl', codigo: 'FO6269GL', descricao: 'Fundo 6269 Galão', valor_unitario: 100, estoque: 3, account: 'oben' },
  { id: 'lt', codigo: 'FO6269LT', descricao: 'Fundo 6269 Lata 18L', valor_unitario: 400, estoque: 1, account: 'colacor' },
  { id: 'dx', codigo: 'DX10', descricao: 'Disco de Corte', valor_unitario: 9, estoque: null },
];

describe('lerQuantidadePainel — ausente ≠ 1', () => {
  it.each([['', null], ['  ', null], ['0', null], ['-2', null], ['1,5', null], ['abc', null], ['12', 12], [' 3 ', 3]])(
    '%j → %j', (t, esperado) => { expect(lerQuantidadePainel(t)).toBe(esperado); },
  );
});

describe('produtoParaPainel', () => {
  it('quantidade inválida da IA vira null (bloqueia), nunca 1', () => {
    const i = produtoParaPainel({ product_id: 'gl', codigo: 'x', descricao: 'x', quantity: 0, account: 'oben' }, 'k');
    expect(i.quantity).toBeNull();
    expect(motivoBloqueio(i)).toBe('Informe a quantidade');
  });
});

describe('editarQuantidade', () => {
  const base = produtoParaPainel(
    { product_id: 'gl', codigo: 'FO6269GL', descricao: 'Fundo', quantity: 1, quantidade_inferida: true, account: 'oben' }, 'k');

  it('tira o selo de inferida e grava o valor', () => {
    const e = editarQuantidade(base, '4');
    expect(e.quantidade_inferida).toBe(false);
    expect(e.quantity).toBe(4);
    expect(e.quantidadeEditada).toBe(true);
  });

  it('vazio bloqueia o item e não vai ao carrinho', () => {
    const e = editarQuantidade(base, '');
    expect(e.quantity).toBeNull();
    expect(motivoBloqueio(e)).toBe('Informe a quantidade');
    expect(() => paraAIProduct(e)).toThrow('item bloqueado não vai ao carrinho');
  });
});

describe('trocarProduto — recalcula, não herda', () => {
  it('código, descrição e conta vêm do catálogo; quantidade e obs ficam', () => {
    const i = { ...produtoParaPainel(
      { product_id: 'gl', codigo: 'FO6269GL', descricao: 'Fundo 6269 Galão', quantity: 2, quantidade_inferida: false, account: 'oben', notes: 'urgente' }, 'k'),
    termoBusca: 'resto' };
    const t = trocarProduto(i, catalogo[1]);
    expect(paraAIProduct(t)).toEqual({
      product_id: 'lt', codigo: 'FO6269LT', descricao: 'Fundo 6269 Lata 18L', quantity: 2,
      quantidade_inferida: false, account: 'colacor', notes: 'urgente',
    });
    expect(t.produtoTrocado).toBe(true);
    expect(t.termoBusca).toBeUndefined();
  });
});

describe('sugestões revisadas', () => {
  const motivo = '"fundo 6269" casa com 2 produtos e o pedido não diz a embalagem — escolha o certo';
  const sugs: AISuggestion[] = [
    { type: 'product', product_id: 'gl', codigo: 'FO6269GL', descricao: 'Galão', quantity: 3, quantidade_inferida: false, reason: motivo },
    { type: 'product', product_id: 'lt', codigo: 'FO6269LT', descricao: 'Lata', quantity: 3, quantidade_inferida: false, reason: motivo },
    { type: 'product', product_id: 'dx', codigo: 'DX10', descricao: 'Disco', reason: 'cliente costuma levar' },
  ];

  it('o grupo é o do mesmo motivo; os ids viram candidatos', () => {
    const g = grupoDaSugestao(sugs, sugs[1]);
    expect(g).toEqual([sugs[0], sugs[1]]);
    const i = itemDeSugestao(sugs[1], g, catalogo, 'k');
    expect(i.product_id).toBe('lt');
    expect(i.account).toBe('colacor');
    expect(i.candidatos).toEqual(['gl', 'lt']);
    expect(i.quantity).toBe(3);
    expect(i.quantidade_inferida).toBe(false);
  });

  it('sem quantidade na sugestão: bloqueia (não inventa 1) e é inferida', () => {
    const i = itemDeSugestao(sugs[2], [sugs[2]], catalogo, 'k');
    expect(i.quantity).toBeNull();
    expect(i.quantidade_inferida).toBe(true);
  });

  it('sem produto no catálogo: bloqueia pedindo o produto e pré-preenche a busca', () => {
    const s: AISuggestion = { type: 'product', codigo: 'ZZ9', descricao: 'Selador', quantity: 1, reason: 'r' };
    const i = itemDeSugestao(s, [s], catalogo, 'k');
    expect(motivoBloqueio(i)).toBe('Escolha o produto');
    expect(i.termoBusca).toBe('ZZ9');
  });
});

describe('buscarNoCatalogo', () => {
  it('todos os termos, sem acento e sem caixa', () => {
    expect(buscarNoCatalogo(catalogo, 'fundo lata').map(p => p.id)).toEqual(['lt']);
    expect(buscarNoCatalogo(catalogo, 'GALAO').map(p => p.id)).toEqual(['gl']);
    expect(buscarNoCatalogo(catalogo, 'Galão').map(p => p.id)).toEqual(['gl']);
  });
  it('termo curto não lista nada', () => {
    expect(buscarNoCatalogo(catalogo, 'f')).toEqual([]);
  });
});

describe('contarCorrecoes', () => {
  it('conta editadas, trocados e revisados', () => {
    const a = editarQuantidade(produtoParaPainel({ product_id: 'gl', codigo: '', descricao: '', quantity: 1, account: 'oben' }, 'a'), '2');
    const b = trocarProduto(produtoParaPainel({ product_id: 'gl', codigo: '', descricao: '', quantity: 1, account: 'oben' }, 'b'), catalogo[1]);
    expect(contarCorrecoes([a, b], [])).toEqual({ qtd_editadas: 1, produtos_trocados: 1, revisados: 0 });
  });
});

describe('Revisão do Codex, r2', () => {
  it('o grupo é o `grupo` da edge, não o texto do `reason`', () => {
    const a = { type: 'product' as const, product_id: 'a', descricao: 'A', reason: 'mesmo motivo', grupo: 'g1' };
    const b = { type: 'product' as const, product_id: 'b', descricao: 'B', reason: 'mesmo motivo', grupo: 'g2' };
    expect(grupoDaSugestao([a, b], a)).toEqual([a]);
    // Mesmo grupo com motivos diferentes continua UM grupo (é o grupo que decide, não o texto).
    const a2 = { ...b, reason: 'outro motivo', grupo: 'g1' };
    expect(grupoDaSugestao([a, a2, b], a)).toEqual([a, a2]);
    // Edge antiga (sem grupo): o reason ainda agrupa.
    const c = { ...a, grupo: undefined }, d = { ...b, grupo: undefined };
    expect(grupoDaSugestao([c, d], c)).toEqual([c, d]);
  });

  it('revisar mantém a observação (cor) do item de origem', () => {
    const sug = { type: 'product' as const, product_id: '', descricao: 'Base', reason: 'r', notes: 'cor verde', grupo: 'g1' };
    expect(itemDeSugestao(sug, [sug], [], 'k').notes).toBe('cor verde');
  });

  it('editar a quantidade de um produto que existe nas DUAS empresas bloqueia até escolher a conta', () => {
    const oben = { id: 'o', codigo: 'PRD1', descricao: 'Thinner 4403 LT', valor_unitario: 12, estoque: 2, account: 'oben' } as Product;
    const colacor = { ...oben, id: 'c', estoque: 30, account: 'colacor' } as Product;
    const item = { product_id: 'o', codigo: 'PRD1', descricao: 'Thinner 4403 LT', quantity: 1, quantidade_inferida: false, account: 'oben' as const, chave: 'k' };
    const editado = editarQuantidadeComConta(item, '10', [oben, colacor]);
    expect(motivoBloqueio(editado)).toMatch(/confirme a empresa/);
    expect(editado.candidatos).toEqual(['o', 'c']);
    expect(motivoBloqueio(trocarProduto(editado, colacor))).toBeNull();
    // Controle: sem par na outra empresa (descrição diferente), editar não bloqueia.
    const outro = { ...colacor, descricao: 'Base poliéster' } as Product;
    expect(motivoBloqueio(editarQuantidadeComConta(item, '10', [oben, outro]))).toBeNull();
  });
});
