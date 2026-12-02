// Correção no painel da IA ANTES de adicionar ao carrinho — PURO (PR 3.2 do Novo Pedido).
//
// O 3.1 deixou o resultado honesto (desfecho por item, selo de quantidade inferida, ambíguo para
// o vendedor), mas quantidade e SKU só se corrigiam refazendo a análise ou consertando no carrinho.
// Aqui o vendedor corrige no painel:
//   - quantidade: o texto é CRU; vazio/zero/inválido vira `null` e BLOQUEIA o item (ausente ≠ 1);
//     editar tira o selo "quantidade inferida", porque o vendedor confirmou;
//   - trocar produto: entre os candidatos do grupo ambíguo ou por busca no catálogo da tela. A troca
//     RECALCULA tudo o que deriva do SKU (código, descrição, conta) a partir do catálogo e não herda
//     nada do SKU velho (lição dos PRs 8.1/8.2). O preço NÃO mora aqui: o painel o lê por
//     `precoNascimentoPorId(product_id)` (a mesma fonte do carrinho), e o fluxo de cor da base
//     tintométrica é decidido na adição (`planejarAdicaoIA`), pelo produto do catálogo;
//   - revisar sugestão: a sugestão (inclusive cada candidato de um ambíguo) entra na lista editável,
//     e os irmãos do MESMO grupo saem das sugestões e viram os candidatos do item.
import type { AIProduct, AIService, AISuggestion, Product } from './types';

/** Produto no painel: a quantidade pode estar ausente (`null`) enquanto o vendedor corrige. */
export interface ItemPainelProduto extends Omit<AIProduct, 'quantity'> {
  /** `null` = vazia ou inválida: o item fica bloqueado até ter valor. Nunca vira 1 nem 0. */
  quantity: number | null;
  /** Chave estável da linha (o índice muda ao remover). Ausente só em item montado à mão (testes). */
  chave?: string;
  /** Texto cru do campo, enquanto editado. Ausente = mostra `quantity`. */
  quantidadeTexto?: string;
  /** O vendedor mexeu na quantidade (sensor). */
  quantidadeEditada?: boolean;
  /** O vendedor trocou o SKU que a IA escolheu (sensor). */
  produtoTrocado?: boolean;
  /** Veio de uma sugestão revisada (sensor). */
  revisado?: boolean;
  /** Ids do catálogo entre os quais o vendedor pode trocar (o grupo ambíguo de onde o item veio). */
  candidatos?: string[];
  /** Texto para pré-preencher a busca quando o item não tem produto (sugestão sem SKU). */
  termoBusca?: string;
  /** A quantidade mudou e o produto existe nas duas empresas: bloqueia até o vendedor escolher. */
  contaAConfirmar?: boolean;
}

export interface ItemPainelServico extends Omit<AIService, 'quantity'> {
  quantity: number | null;
  chave?: string;
  quantidadeTexto?: string;
  quantidadeEditada?: boolean;
}

/** Quantidade digitada no painel: inteiro positivo, ou `null` (bloqueia). Mesma régua do carrinho. */
export function lerQuantidadePainel(texto: string): number | null {
  const limpo = texto.trim();
  if (!/^\d+$/.test(limpo)) return null;
  const n = Number.parseInt(limpo, 10);
  return Number.isSafeInteger(n) && n > 0 ? n : null;
}

/** Quantidade que veio da IA: só um inteiro positivo vale; o resto é ausente (bloqueia). */
function quantidadeDaIA(q: unknown): number | null {
  return typeof q === 'number' && Number.isSafeInteger(q) && q > 0 ? q : null;
}

export function produtoParaPainel(p: AIProduct, chave: string): ItemPainelProduto {
  return { ...p, quantity: quantidadeDaIA(p.quantity), chave };
}

export function servicoParaPainel(s: AIService, chave: string): ItemPainelServico {
  return { ...s, quantity: quantidadeDaIA(s.quantity), chave };
}

/** Editar a quantidade: o selo de inferida sai (o vendedor confirmou), mesmo com o valor inválido. */
export function editarQuantidade<T extends ItemPainelProduto | ItemPainelServico>(item: T, texto: string): T {
  return {
    ...item,
    quantidadeTexto: texto,
    quantity: lerQuantidadePainel(texto),
    quantidade_inferida: false,
    quantidadeEditada: true,
  };
}

function contaDoCatalogo(prod: Product): 'oben' | 'colacor' {
  return prod.account === 'colacor' ? 'colacor' : 'oben';
}

/**
 * Trocar o SKU. Tudo o que deriva do produto vem do CATÁLOGO (código, descrição, conta); a
 * quantidade e as observações são do pedido do cliente, não do SKU, e ficam.
 */
export function trocarProduto(item: ItemPainelProduto, prod: Product): ItemPainelProduto {
  return {
    ...item,
    product_id: prod.id,
    codigo: prod.codigo,
    descricao: prod.descricao,
    account: contaDoCatalogo(prod),
    produtoTrocado: true,
    termoBusca: undefined,
    contaAConfirmar: false,
  };
}

/** O que impede o item de ir ao carrinho, ou `null`. */
export function motivoBloqueio(item: ItemPainelProduto | ItemPainelServico): string | null {
  if ('product_id' in item && !item.product_id) return 'Escolha o produto';
  if (item.quantity === null) return 'Informe a quantidade';
  if ('contaAConfirmar' in item && item.contaAConfirmar) return 'A quantidade mudou: confirme a empresa (Oben ou Colacor)';
  return null;
}

function descricaoNormalizada(s: string): string {
  return normalizar(s).replace(/[^a-z0-9]+/g, ' ').trim();
}

/**
 * O MESMO produto na outra empresa (mesmo código e mesma descrição — a régua do `chaveDeProduto` da
 * edge), ou `undefined`. O código colide entre as contas com produtos diferentes: sem a descrição, não é par.
 */
export function parDeConta(catalogo: ReadonlyArray<Product>, prod: Product): Product | undefined {
  const outra = prod.account === 'colacor' ? 'oben' : 'colacor';
  const desc = descricaoNormalizada(prod.descricao);
  return catalogo.find(p => p.id !== prod.id && (p.account === 'colacor' ? 'colacor' : 'oben') === outra &&
    p.codigo === prod.codigo && descricaoNormalizada(p.descricao) === desc);
}

/**
 * Editar a quantidade de um produto que existe nas DUAS empresas: a conta que a edge escolheu valia
 * para a quantidade ANTIGA (cobertura de estoque e preço mudam com ela; revisão do Codex, r2). O painel
 * não reescolhe em silêncio: o par vira candidato e o item espera o vendedor confirmar a empresa.
 */
export function editarQuantidadeComConta(item: ItemPainelProduto, texto: string, catalogo: ReadonlyArray<Product>): ItemPainelProduto {
  const editado = editarQuantidade(item, texto);
  const prod = catalogo.find(p => p.id === item.product_id);
  const par = prod ? parDeConta(catalogo, prod) : undefined;
  if (!prod || !par || editado.quantity === item.quantity) return editado;
  const candidatos = [...new Set([...(item.candidatos ?? []), prod.id, par.id])];
  return { ...editado, candidatos, contaAConfirmar: true };
}

export function paraAIProduct(item: ItemPainelProduto): AIProduct {
  if (item.quantity === null || !item.product_id) throw new Error('item bloqueado não vai ao carrinho');
  // Só os campos de AIProduct: o que é do painel não vaza para o carrinho.
  return {
    product_id: item.product_id, codigo: item.codigo, descricao: item.descricao, quantity: item.quantity,
    quantidade_inferida: item.quantidade_inferida, account: item.account, notes: item.notes,
  };
}

export function paraAIService(item: ItemPainelServico): AIService {
  if (item.quantity === null) throw new Error('item bloqueado não vai ao carrinho');
  return {
    userToolId: item.userToolId, omie_codigo_servico: item.omie_codigo_servico,
    servico_descricao: item.servico_descricao, quantity: item.quantity,
    quantidade_inferida: item.quantidade_inferida, notes: item.notes,
  };
}

/**
 * O grupo de uma sugestão de produto: as que nasceram do MESMO item (a edge dá o mesmo `reason` a
 * todos os candidatos de um ambíguo — `sugestoesDeAmbiguo`). Sugestão de serviço é sozinha.
 */
export function grupoDaSugestao(sugestoes: ReadonlyArray<AISuggestion>, sug: AISuggestion): AISuggestion[] {
  if (sug.type !== 'product') return [sug];
  // Pelo `grupo` da edge (v1.18): o mesmo `reason` em itens DIFERENTES ("2, 5" em disco e cola; duas
  // cores) fundia os grupos, e revisar um apagava o outro (revisão do Codex, r1 e r2). Sem `grupo`
  // (edge antiga, durante o deploy), cai no `reason`.
  if (sug.grupo) return sugestoes.filter(s => s === sug || (s.type === 'product' && s.grupo === sug.grupo));
  return sugestoes.filter(s => s === sug || (s.type === 'product' && !s.grupo && s.reason === sug.reason));
}

/** A sugestão escolhida vira item editável; os ids do grupo que estão no catálogo viram candidatos. */
export function itemDeSugestao(
  sug: AISuggestion,
  grupo: ReadonlyArray<AISuggestion>,
  catalogo: ReadonlyArray<Product>,
  chave: string,
): ItemPainelProduto {
  const noCatalogo = (id: string | undefined): id is string => !!id && catalogo.some(p => p.id === id);
  const candidatos = [...new Set(grupo.map(s => s.product_id).filter(noCatalogo))];
  const prod = noCatalogo(sug.product_id) ? catalogo.find(p => p.id === sug.product_id) : undefined;
  const quantity = quantidadeDaIA(sug.quantity);
  return {
    product_id: prod?.id ?? '',
    codigo: prod?.codigo ?? sug.codigo ?? '',
    descricao: prod?.descricao ?? sug.descricao,
    account: prod ? contaDoCatalogo(prod) : (sug.account === 'colacor' ? 'colacor' : 'oben'),
    quantity,
    // A observação (cor) é do pedido, não do SKU: revisar não a perde (Codex, r2).
    notes: sug.notes,
    // Sem prova de que o vendedor disse, é inferida (fail-closed, como no 3.1).
    quantidade_inferida: quantity === null || sug.quantidade_inferida !== false,
    chave,
    revisado: true,
    candidatos: candidatos.length > 0 ? candidatos : undefined,
    termoBusca: prod ? undefined : (sug.codigo || sug.descricao || ''),
  };
}

function normalizar(s: string): string {
  return s.normalize('NFD').replace(/[̀-ͯ]/g, '').toLowerCase();
}

/** Busca no catálogo JÁ carregado: todos os termos no código ou na descrição. Nunca adivinha. */
export function buscarNoCatalogo(catalogo: ReadonlyArray<Product>, termo: string, limite = 8): Product[] {
  const termos = normalizar(termo).split(/\s+/).filter(Boolean);
  if (termos.length === 0 || termos.join('').length < 2) return [];
  const out: Product[] = [];
  for (const p of catalogo) {
    const alvo = `${normalizar(p.codigo)} ${normalizar(p.descricao)}`;
    if (termos.every(t => alvo.includes(t))) {
      out.push(p);
      if (out.length >= limite) break;
    }
  }
  return out;
}

/** O que o sensor conta, dos itens que o vendedor mandou ao carrinho. */
export function contarCorrecoes(produtos: ReadonlyArray<ItemPainelProduto>, servicos: ReadonlyArray<ItemPainelServico>) {
  return {
    qtd_editadas: produtos.filter(p => p.quantidadeEditada).length + servicos.filter(s => s.quantidadeEditada).length,
    produtos_trocados: produtos.filter(p => p.produtoTrocado).length,
    revisados: produtos.filter(p => p.revisado).length,
  };
}
