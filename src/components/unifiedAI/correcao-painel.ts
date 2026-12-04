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
  /**
   * #4413 (P0-2): ids do MESMO produto nas duas contas (o atual primeiro) quando o vendedor editou a
   * quantidade. A edge escolheu a conta (Oben × Colacor) para a quantidade ANTIGA; com outra quantidade a
   * conta certa pode ser a outra, e o preço muda junto. O item fica bloqueado até o vendedor escolher.
   */
  contasAConferir?: string[];
  /**
   * O vendedor escolheu o SKU (e a conta) depois da última edição de quantidade. Enquanto `false`, a conta
   * é reconferida a cada mudança do catálogo: o par da outra conta pode chegar DEPOIS da edição (Codex r1
   * do PR 2).
   */
  contaConfirmada?: boolean;
  /**
   * Editada a quantidade com o catálogo de UMA das contas ainda carregando ou em erro: não dá para saber
   * se o produto existe na outra conta (Codex r2 do PR 2). O item fica bloqueado até as duas carregarem.
   */
  aguardandoCatalogo?: boolean;
  /**
   * Os preços das contas do par quando o vendedor escolheu a conta (id → preço de nascimento). A escolha vale
   * para ESSES preços: se eles mudam (o cliente da IA foi selecionado, o praticado chegou), a conta volta a
   * ser perguntada (Codex r5 do PR 2).
   */
  precosDaEscolha?: Record<string, number | null>;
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

/**
 * #4413 P0-3 (decisão do Lucas): "2 lixas grão 120" lido como 120. Quantidade IGUAL a um número do
 * código ou da descrição do produto ESCOLHIDO mantém o selo "conferir", decida a IA o que decidir.
 * Espelho de `quantidadeEcoaProduto` da edge (`analyze-unified-order/saida-ia.ts`): o front o aplica
 * também porque o produto muda aqui (troca, candidato) e porque o Publish pode chegar antes da edge.
 */
export function quantidadeEcoaProduto(
  quantidade: unknown,
  produto: { codigo?: string | null; descricao?: string | null } | null | undefined,
): boolean {
  if (typeof quantidade !== 'number' || !Number.isFinite(quantidade) || !produto) return false;
  const texto = (`${typeof produto.codigo === 'string' ? produto.codigo : ''} ${typeof produto.descricao === 'string' ? produto.descricao : ''}`).normalize('NFKC');
  // Cada grupo de dígitos sozinho ("FO5.6717" tem 5 e 6717) e juntado aos vizinhos por UM separador
  // (ponto, vírgula ou qualquer espaço Unicode), lido inteiro e como decimal pt-BR e en: "1.200", "1.200,00",
  // "1 200" com espaço fino. Cada grupo abre a sua janela: "1.200 230" tem o 1.200 (Codex r1–r4 do PR 3).
  // Dígito de largura cheia vira ASCII (NFKC) e U+0085 também separa (Codex r5). Número a mais só acrescenta selo.
  // Dígito que não é ASCII depois do NFKC ("١٢٠") não dá para ler: na dúvida, o vendedor confere (Codex r6).
  if (/[^0-9]/u.test(texto.replace(/[^\p{Nd}]/gu, ''))) return true;
  const grupos = [...texto.matchAll(/\d+/g)];
  for (let i = 0; i < grupos.length; i++) {
    let bloco = grupos[i][0];
    if (Number(bloco) === quantidade) return true;
    for (let j = i + 1; j < grupos.length; j++) {
      const sep = texto.slice(grupos[j - 1].index! + grupos[j - 1][0].length, grupos[j].index);
      if (!/^[.,\s\u0085]$/.test(sep)) break;
      bloco += sep + grupos[j][0];
      const b = bloco.replace(/[\s\u0085]/g, '');
      if (Number(b.replace(/\./g, '').replace(',', '.')) === quantidade) return true;
      if (Number(b.replace(/,/g, '')) === quantidade) return true;
    }
  }
  return false;
}

/** `catalogo`: o selo confere o produto do CATÁLOGO (o que o painel mostra), não a descrição da IA
 *  ("folha" escondia o P120 — Codex r1 do PR 3). */
export function produtoParaPainel(p: AIProduct, chave: string, catalogo: ReadonlyArray<Product>): ItemPainelProduto {
  const quantity = quantidadeDaIA(p.quantity);
  const doCatalogo = catalogo.find(c => c.id === p.product_id);
  const ecoa = quantidadeEcoaProduto(quantity, p) || quantidadeEcoaProduto(quantity, doCatalogo);
  return { ...p, quantity, quantidade_inferida: p.quantidade_inferida || ecoa, chave };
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
    // O produto mudou: a quantidade que ecoa um número DELE volta a pedir conferência (P0-3). A que o
    // vendedor digitou é dele, e não volta.
    quantidade_inferida: item.quantidade_inferida || (!item.quantidadeEditada && quantidadeEcoaProduto(item.quantity, prod)),
    produtoTrocado: true,
    termoBusca: undefined,
    // Escolher o SKU (inclusive a conta) é a confirmação que a edição pedia.
    contasAConferir: undefined,
    contaConfirmada: true,
    precosDaEscolha: undefined,
  };
}

/**
 * Chave de "MESMO produto" entre as contas: código E descrição normalizados — a mesma régua de
 * `chaveDeProduto` da edge (`analyze-unified-order/variantes.ts`): o `codigo` é sequência POR CONTA e,
 * sozinho, juntava produtos diferentes (PRD03206 é lixa numa conta e base poliéster na outra).
 */
export function chaveDoProdutoNasContas(p: { codigo?: string | null; descricao?: string | null }): string {
  const cod = (typeof p.codigo === 'string' ? p.codigo : '').replace(/[.\-\s]/g, '').toLowerCase();
  if (!cod) return '';
  const desc = (typeof p.descricao === 'string' ? p.descricao : '')
    .normalize('NFD').replace(/[\u0300-\u036f]/g, '')
    .toLowerCase().replace(/[^a-z0-9]+/g, ' ').trim();
  return `${cod}|${desc}`;
}

/**
 * #4413 (P0-2) — política do Lucas (2026-12-02): "bloquear e perguntar". Regra EXPLÍCITA, sem
 * reproduzir no front a escolha por saldo da edge: editada a quantidade de um produto que existe na
 * OUTRA conta, a linha fica em "Confira a conta" com as opções (o atual primeiro). Pergunta um pouco mais
 * que a regra exata, nunca menos — e o resultado não depende do caminho (editar antes ou depois).
 */
export function marcarContaAConferir(
  item: ItemPainelProduto,
  catalogo: ReadonlyArray<Product>,
  catalogosCompletos: boolean,
): ItemPainelProduto {
  const semMarca = { ...item, contasAConferir: undefined, aguardandoCatalogo: undefined };
  if (item.quantity === null || !item.product_id) return semMarca;
  // Sem as DUAS contas carregadas, a ausência do par é ausência de dado, não prova (fail-closed).
  if (!catalogosCompletos) return { ...semMarca, aguardandoCatalogo: true };
  const atual = catalogo.find(p => p.id === item.product_id);
  if (!atual) return semMarca;
  const chave = chaveDoProdutoNasContas(atual);
  if (!chave) return semMarca;
  const outras = catalogo.filter(p =>
    p.id !== atual.id && contaDoCatalogo(p) !== contaDoCatalogo(atual) && chaveDoProdutoNasContas(p) === chave);
  if (outras.length === 0) return semMarca;
  return { ...semMarca, contasAConferir: [atual.id, ...outras.map(p => p.id)] };
}

/** O que impede o item de ir ao carrinho, ou `null`. */
export function motivoBloqueio(item: ItemPainelProduto | ItemPainelServico): string | null {
  if ('product_id' in item && !item.product_id) return 'Escolha o produto';
  if (item.quantity === null) return 'Informe a quantidade';
  if ('aguardandoCatalogo' in item && item.aguardandoCatalogo) return 'Aguarde o catálogo das duas contas (Oben e Colacor)';
  if ('contasAConferir' in item && item.contasAConferir && item.contasAConferir.length > 0) return 'Confira a conta (Oben ou Colacor)';
  return null;
}

/** O selo da linha em revisão confere o produto do catálogo ATUAL: o catálogo pode mudar depois do
 *  "Revisar" ("Folha de lixa" → "Folha de lixa P120" — Codex r5 do PR 3). A quantidade digitada não volta. */
export function seloDoItem(item: ItemPainelProduto, catalogo: ReadonlyArray<Product>): boolean {
  // Ausente = inferida (fail-closed), como o `SeloQuantidadeInferida`.
  if (item.quantidade_inferida !== false) return true;
  if (item.quantidadeEditada) return false;
  return quantidadeEcoaProduto(item.quantity, catalogo.find(c => c.id === item.product_id));
}

export function paraAIProduct(item: ItemPainelProduto, catalogo: ReadonlyArray<Product> = []): AIProduct {
  if (item.quantity === null || !item.product_id || (item.contasAConferir?.length ?? 0) > 0 || item.aguardandoCatalogo) {
    throw new Error('item bloqueado não vai ao carrinho');
  }
  // Só os campos de AIProduct: o que é do painel não vaza para o carrinho.
  return {
    product_id: item.product_id, codigo: item.codigo, descricao: item.descricao, quantity: item.quantity,
    quantidade_inferida: seloDoItem(item, catalogo), account: item.account, notes: item.notes,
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
  // Sem SKU não há alternativa a escolher: duas sugestões sem produto com o mesmo motivo genérico ("SKU não
  // identificado") são pedidos DISTINTOS, e revisar uma apagava a outra em silêncio (Codex r1 do PR 2) — nem
  // a sem SKU puxa a COM SKU de mesmo motivo (Codex r2 do PR 2).
  if (!sug.product_id) return [sug];
  // #4413 PR 3: o grupo é o que a EDGE diz (`grupo`): dois pedidos distintos com o mesmo SKU e o mesmo
  // motivo eram fundidos pelo `reason`. Sem `grupo` (edge antiga), cai no `reason`.
  if (typeof sug.grupo === 'string' && sug.grupo !== '') {
    return sugestoes.filter(s => s === sug || (s.type === 'product' && !!s.product_id && s.grupo === sug.grupo));
  }
  // Sem `grupo` (edge antiga) não há prova de que são alternativas: o mesmo `reason` ("histórico")
  // juntava a lixa e o disco, e revisar um apagava o outro (Codex r1 do PR 3). Só a clicada.
  return [sug];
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
    // Sem prova de que o vendedor disse, é inferida (fail-closed, como no 3.1).
    quantidade_inferida: quantity === null || sug.quantidade_inferida !== false
      || quantidadeEcoaProduto(quantity, prod ?? sug),
    chave,
    revisado: true,
    candidatos: candidatos.length > 0 ? candidatos : undefined,
    termoBusca: prod ? undefined : (sug.codigo || sug.descricao),
    // A observação é o que distingue dois pedidos do mesmo SKU (Codex r1 do PR 3).
    ...(sug.notes ? { notes: sug.notes } : {}),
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
