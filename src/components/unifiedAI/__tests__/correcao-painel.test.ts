// PR 3.2 do Novo Pedido: correção no painel da IA — as regras puras.
import { describe, it, expect } from 'vitest';
import {
  buscarNoCatalogo,
  contarCorrecoes,
  editarQuantidade,
  grupoDaSugestao,
  itemDeSugestao,
  chaveDoProdutoNasContas,
  lerQuantidadePainel,
  marcarContaAConferir,
  motivoBloqueio,
  paraAIProduct,
  produtoParaPainel,
  quantidadeEcoaProduto,
  seloDoItem,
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
    const i = produtoParaPainel({ product_id: 'gl', codigo: 'x', descricao: 'x', quantity: 0, account: 'oben' }, 'k', []);
    expect(i.quantity).toBeNull();
    expect(motivoBloqueio(i)).toBe('Informe a quantidade');
  });
});

describe('seloDoItem — Codex r5 #3: o catálogo muda depois do Revisar', () => {
  it('a linha passa a ecoar o produto ATUAL: selo na tela e no carrinho; a quantidade digitada não volta', () => {
    const i = produtoParaPainel({ product_id: 'gl', codigo: 'x', descricao: 'fundo', quantity: 6269, quantidade_inferida: false, account: 'oben' }, 'k', []);
    expect(i.quantidade_inferida).toBe(false);
    expect(seloDoItem(i, catalogo)).toBe(true);
    expect(paraAIProduct(i, catalogo).quantidade_inferida).toBe(true);
    const digitada = editarQuantidade(i, '6269');
    expect(seloDoItem(digitada, catalogo)).toBe(false);
  });
});

describe('editarQuantidade', () => {
  const base = produtoParaPainel(
    { product_id: 'gl', codigo: 'FO6269GL', descricao: 'Fundo', quantity: 1, quantidade_inferida: true, account: 'oben' }, 'k', []);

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
      { product_id: 'gl', codigo: 'FO6269GL', descricao: 'Fundo 6269 Galão', quantity: 2, quantidade_inferida: false, account: 'oben', notes: 'urgente' }, 'k', []),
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
    { type: 'product', product_id: 'gl', codigo: 'FO6269GL', descricao: 'Galão', quantity: 3, quantidade_inferida: false, reason: motivo, grupo: 'g1' },
    { type: 'product', product_id: 'lt', codigo: 'FO6269LT', descricao: 'Lata', quantity: 3, quantidade_inferida: false, reason: motivo, grupo: 'g1' },
    { type: 'product', product_id: 'dx', codigo: 'DX10', descricao: 'Disco', reason: 'cliente costuma levar' },
  ];

  it('o grupo é o da edge (`grupo`); os ids viram candidatos', () => {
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
    const a = editarQuantidade(produtoParaPainel({ product_id: 'gl', codigo: '', descricao: '', quantity: 1, account: 'oben' }, 'a', []), '2');
    const b = trocarProduto(produtoParaPainel({ product_id: 'gl', codigo: '', descricao: '', quantity: 1, account: 'oben' }, 'b', []), catalogo[1]);
    expect(contarCorrecoes([a, b], [])).toEqual({ qtd_editadas: 1, produtos_trocados: 1, revisados: 0 });
  });
});

describe('#4413 P0-2 — conta depois de editar a quantidade: bloquear e perguntar', () => {
  const OBEN: Product = { id: 'th-oben', codigo: 'DR.4403LT', descricao: 'THINNER DR.4403LT', valor_unitario: 90, estoque: 2, account: 'oben' };
  const COLACOR: Product = { id: 'th-colacor', codigo: 'DR4403LT', descricao: 'Thinner DR 4403LT', valor_unitario: 95, estoque: 50, account: 'colacor' };
  // Mesmo código numa conta, OUTRO produto na outra (o PRD03206 da edge): não é par.
  const OUTRO: Product = { id: 'outro', codigo: 'DR.4403LT', descricao: 'BASE POLIESTER', valor_unitario: 10, estoque: 9, account: 'colacor' };
  const cat = [OBEN, COLACOR, OUTRO];
  const item = produtoParaPainel({ product_id: 'th-oben', codigo: 'DR.4403LT', descricao: 'THINNER DR.4403LT', quantity: 2, account: 'oben' }, 'k1', []);

  it('a chave é código E descrição normalizados (a régua da edge)', () => {
    expect(chaveDoProdutoNasContas(OBEN)).toBe(chaveDoProdutoNasContas(COLACOR));
    expect(chaveDoProdutoNasContas(OBEN)).not.toBe(chaveDoProdutoNasContas(OUTRO));
    expect(chaveDoProdutoNasContas({ codigo: '', descricao: 'x' })).toBe('');
  });

  it('editar a quantidade de um produto que existe na outra conta BLOQUEIA com as duas opções', () => {
    const editado = marcarContaAConferir(editarQuantidade(item, '10'), cat, true);
    expect(editado.contasAConferir).toEqual(['th-oben', 'th-colacor']);
    expect(motivoBloqueio(editado)).toMatch(/Confira a conta/);
    expect(() => paraAIProduct(editado)).toThrow('item bloqueado não vai ao carrinho');
  });

  it('a escolha do vendedor (inclusive manter a conta) libera — com o SKU escolhido', () => {
    const editado = marcarContaAConferir(editarQuantidade(item, '10'), cat, true);
    const colacor = trocarProduto(editado, COLACOR);
    expect([colacor.product_id, colacor.account, colacor.quantity, motivoBloqueio(colacor)]).toEqual(['th-colacor', 'colacor', 10, null]);
    const mantem = trocarProduto(editado, OBEN);
    expect([mantem.product_id, motivoBloqueio(mantem)]).toEqual(['th-oben', null]);
  });

  it('editar de novo depois de escolher pergunta de novo', () => {
    const escolhido = trocarProduto(marcarContaAConferir(editarQuantidade(item, '10'), cat, true), COLACOR);
    expect(marcarContaAConferir(editarQuantidade(escolhido, '12'), cat, true).contasAConferir).toEqual(['th-colacor', 'th-oben']);
  });

  it('controle: sem o par na outra conta, ou quantidade vazia, não há conta a conferir', () => {
    expect(marcarContaAConferir(editarQuantidade(item, '10'), [OBEN, OUTRO], true).contasAConferir).toBeUndefined();
    expect(marcarContaAConferir(editarQuantidade(item, ''), cat, true).contasAConferir).toBeUndefined();
  });

  it('com um catálogo carregando ou em erro, a ausência do par não é prova: a linha espera (Codex r2 do PR 2)', () => {
    const esperando = marcarContaAConferir(editarQuantidade(item, '10'), [OBEN], false);
    expect(esperando.aguardandoCatalogo).toBe(true);
    expect(motivoBloqueio(esperando)).toBe('Aguarde o catálogo das duas contas (Oben e Colacor)');
    expect(() => paraAIProduct(esperando)).toThrow('item bloqueado não vai ao carrinho');
    // As duas contas chegaram: a espera sai e a regra do par decide.
    const completo = marcarContaAConferir(esperando, cat, true);
    expect([completo.aguardandoCatalogo, completo.contasAConferir]).toEqual([undefined, ['th-oben', 'th-colacor']]);
  });
});

describe('#4413 — agrupar sugestões só por motivo de TEXTO', () => {
  it('sem reason (ou vazio) a sugestão é sozinha: revisar uma não some com a outra', () => {
    const a: AISuggestion = { type: 'product', product_id: 'gl', descricao: 'a', reason: undefined as unknown as string };
    const b: AISuggestion = { type: 'product', product_id: 'dx', descricao: 'b', reason: undefined as unknown as string };
    expect(grupoDaSugestao([a, b], a)).toEqual([a]);
    const c: AISuggestion = { ...a, reason: '' };
    const d: AISuggestion = { ...b, reason: '' };
    expect(grupoDaSugestao([c, d], c)).toEqual([c]);
    // Mesmo motivo de texto SEM `grupo` também não junta (Codex r1 do PR 3: "histórico" fundia lixa e disco).
    const e: AISuggestion = { ...a, reason: 'outra embalagem' };
    const f: AISuggestion = { ...b, reason: 'outra embalagem' };
    expect(grupoDaSugestao([e, f], e)).toEqual([e]);
  });
});

describe('#4413 Codex r1 do PR 2 — grupo de sugestões sem SKU', () => {
  it('duas sugestões SEM produto com o mesmo motivo genérico não formam grupo', () => {
    const a = { type: 'product' as const, descricao: 'Disco', reason: 'SKU não identificado' } as AISuggestion;
    const b = { type: 'product' as const, descricao: 'Thinner', reason: 'SKU não identificado' } as AISuggestion;
    expect(grupoDaSugestao([a, b], a)).toEqual([a]);
  });
});

it('#4413 Codex r2 do PR 2: a sugestão SEM SKU não puxa a COM SKU de mesmo motivo', () => {
  const a = { type: 'product' as const, descricao: 'Disco', reason: 'r' } as AISuggestion;
  const b = { type: 'product' as const, product_id: 'dx', descricao: 'Thinner', reason: 'r' } as AISuggestion;
  expect(grupoDaSugestao([a, b], a)).toEqual([a]);
  // E o sentido inverso: revisar a COM SKU não leva junto (nem apaga) a sem SKU de mesmo motivo.
  expect(grupoDaSugestao([a, b], b)).toEqual([b]);
});

describe('#4413 PR 3 — grupo explícito da edge', () => {
  const sug = (id: string, grupo?: string, reason = 'escolha'): AISuggestion =>
    ({ type: 'product', product_id: id, codigo: id, descricao: id, reason, ...(grupo ? { grupo } : {}) });
  it('mesmo SKU e mesmo motivo em grupos DIFERENTES não se fundem', () => {
    const a = sug('lt', 'g1'); const b = sug('lt', 'g2');
    expect(grupoDaSugestao([a, b], a)).toEqual([a]);
  });
  it('mesmo grupo junta, mesmo com motivos diferentes', () => {
    const a = sug('lt', 'g1', 'x'); const b = sug('gl', 'g1', 'y'); const c = sug('dx', 'g2', 'x');
    expect(grupoDaSugestao([a, b, c], a)).toEqual([a, b]);
  });
  it('sem grupo (edge antiga) é só a clicada — o motivo igual não é prova de alternativa', () => {
    const a = sug('lt'); const b = sug('gl'); const c = sug('dx', 'g9');
    expect(grupoDaSugestao([a, b, c], a)).toEqual([a]);
  });
  it('a observação da sugestão chega ao item revisado (é o que distingue dois pedidos do mesmo SKU)', () => {
    const s: AISuggestion = { ...sug('gl', 'g1'), notes: 'etiqueta azul' };
    expect(itemDeSugestao(s, [s], catalogo, 'k').notes).toBe('etiqueta azul');
  });
});

describe('#4413 P0-3 — quantidade que ecoa um número do produto fica "conferir"', () => {
  const lixa: Product = { id: 'lx', codigo: 'PRD03206', descricao: 'FOLHA DE LIXA CA331 P120', valor_unitario: 1, estoque: 9, account: 'colacor' };
  it('quantidadeEcoaProduto lê cada sequência de dígitos', () => {
    expect(quantidadeEcoaProduto(120, lixa)).toBe(true);
    expect(quantidadeEcoaProduto(331, lixa)).toBe(true);
    expect(quantidadeEcoaProduto(2, lixa)).toBe(false);
    expect(quantidadeEcoaProduto(5, { codigo: 'x', descricao: 'FO5.6717' })).toBe(true);
    expect(quantidadeEcoaProduto(null, lixa)).toBe(false);
    expect(quantidadeEcoaProduto(1200, { codigo: 'PRD1', descricao: 'FOLHA DE LIXA GRÃO 1.200' })).toBe(true);
    // Codex r2 #9: decimal pt-BR e en.
    expect(quantidadeEcoaProduto(1200, { codigo: 'PRD1', descricao: 'MANTA 1.200,00 MM' })).toBe(true);
    expect(quantidadeEcoaProduto(1200, { codigo: 'PRD1', descricao: 'MANTA 1,200.00 MM' })).toBe(true);
    // Codex r6 #3: dígito que não é ASCII depois do NFKC ("١٢٠") — na dúvida, conferir.
    expect(quantidadeEcoaProduto(120, { codigo: 'PRD03206', descricao: 'FOLHA DE LIXA P\u0661\u0662\u0660' })).toBe(true);
    // Codex r5 #4: dígito de largura cheia e separador U+0085.
    expect(quantidadeEcoaProduto(120, { codigo: 'PRD03206', descricao: 'LIXA P\uff11\uff12\uff10' })).toBe(true);
    expect(quantidadeEcoaProduto(1200, { codigo: 'PRD1', descricao: 'LIXA GRÃO 1\u0085200' })).toBe(true);
    // Codex r4 #3: número vizinho não engole o grão.
    expect(quantidadeEcoaProduto(1200, { codigo: 'PRD1', descricao: 'LIXA GRÃO 1.200 230 X 280 MM' })).toBe(true);
    // Codex r3 #7 / r4 #3: milhar com espaço, NBSP, espaço fino estreito e espaço fino.
    for (const sep of [' ', '\u00a0', '\u202f', '\u2009']) {
      expect(quantidadeEcoaProduto(1200, { codigo: 'PRD1', descricao: `LIXA GRÃO 1${sep}200` })).toBe(true);
    }
  });
  it('o painel nasce com o selo mesmo que a IA diga explícita', () => {
    const it0 = produtoParaPainel({ product_id: 'lx', codigo: 'PRD03206', descricao: lixa.descricao, quantity: 120, quantidade_inferida: false, account: 'colacor' }, 'k', []);
    expect(it0.quantidade_inferida).toBe(true);
    const ok = produtoParaPainel({ product_id: 'lx', codigo: 'PRD03206', descricao: lixa.descricao, quantity: 2, quantidade_inferida: false, account: 'colacor' }, 'k', []);
    expect(ok.quantidade_inferida).toBe(false);
  });
  it('o selo confere o produto do CATÁLOGO, não a descrição que a IA escreveu', () => {
    const i = produtoParaPainel({ product_id: 'lx', codigo: 'PRD03206', descricao: 'folha', quantity: 120, quantidade_inferida: false, account: 'colacor' }, 'k', [lixa]);
    expect(i.quantidade_inferida).toBe(true);
  });
  it('trocar para o produto cujo número é a quantidade devolve o selo; a quantidade digitada não', () => {
    const base = produtoParaPainel({ product_id: 'dx', codigo: 'DX10', descricao: 'Disco', quantity: 120, quantidade_inferida: false, account: 'oben' }, 'k', []);
    expect(base.quantidade_inferida).toBe(false);
    expect(trocarProduto(base, lixa).quantidade_inferida).toBe(true);
    const digitada = editarQuantidade(base, '120');
    expect(trocarProduto(digitada, lixa).quantidade_inferida).toBe(false);
  });
  it('o candidato escolhido da sugestão também', () => {
    const s: AISuggestion = { type: 'product', product_id: 'lx', codigo: 'PRD03206', descricao: 'lixa', quantity: 120, quantidade_inferida: false, reason: 'r' };
    expect(itemDeSugestao(s, [s], [lixa], 'k').quantidade_inferida).toBe(true);
  });
});
