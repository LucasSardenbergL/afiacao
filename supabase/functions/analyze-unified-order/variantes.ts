// Variante e ambiguidade da saída da IA (PR 3.1 do Novo Pedido, "IA honesta"). Puro, sem import
// remoto: roda sob `deno test --no-remote`, o `test:edges` do CI.
//
// Três defeitos que este módulo fecha, todos medidos no código anterior do index.ts:
//
//   1. UMA VARIANTE POR ITEM. O prompt mandava a IA devolver "TODAS as variantes (oben E colacor)"
//      de cada item, e a única deduplicação era por `codigo + quantidade`. O mesmo item nas duas
//      empresas com quantidades diferentes passava duas vezes, e o "adicionar tudo" o duplicava. Aqui
//      o mesmo `codigo` vira UM item. A empresa sai de `escolherContaPorQuantidade` (#4109), não da
//      ordem em que a IA listou.
//   2. AMBÍGUO FICA PARA O VENDEDOR. O resgate de `product_id` inválido usava `.find` — o primeiro
//      candidato que casava pelo prefixo virava o produto, mesmo com outras embalagens na lista e
//      sem conferir a embalagem pedida. Aqui só resgata quando há UM código distinto; com mais de um,
//      os candidatos voltam como sugestão. Embalagem pedida (sufixo) é filtro DURO: um candidato sem
//      ela nunca é resgatado.
//   3. NADA SOME EM SILÊNCIO. O dedup de embalagem removia as outras variantes sem dizer nada.
//
// #4413 PR 3 (decisão do Lucas, 2026-12-02): casamento por TEXTO não converge remendando heurística.
// A pista de embalagem ("lata" → LT) e o agrupamento por número-base (que fundia duas cores da mesma
// base) SAÍRAM. Política que corta a classe: sem o CÓDIGO EXATO do SKU no pedido, produto de uma
// família com mais de um SKU (embalagem, cor, linha) vira sugestão, e o vendedor escolhe. O resgate de
// `product_id` só resolve sozinho por código exato (token inteiro, nunca substring: "DR" não é
// "DR.4403LT"); o número solto só OFERECE candidatos.
//
// Precisão > recall (money-path, princípio 1): melhor o vendedor escolher entre duas latas do que o
// pedido nascer com a embalagem errada.

import { escolherContaPorQuantidade } from "./escolha-conta.ts";

export interface CandidatoCatalogo {
  id: string;
  codigo: string;
  descricao: string;
  account?: string | null;
  estoque?: number | null;
}

/** Item de produto como sai do sanitizador (`sanitizarListaIA`). */
export interface ItemProdutoIA {
  product_id?: string;
  codigo?: string;
  descricao?: string;
  quantity?: number;
  quantidade_inferida?: boolean;
  account?: string;
  notes?: string;
}

/** Sugestão de produto que a edge devolve ao front. */
export interface SugestaoProduto {
  type: "product";
  product_id: string;
  codigo: string;
  descricao: string;
  quantity?: number;
  quantidade_inferida?: boolean;
  account?: string;
  reason: string;
  /** A observação da linha ("etiqueta azul"): é o que distingue dois pedidos do mesmo SKU. */
  notes?: string;
  /** As sugestões que nasceram do MESMO item (alternativas entre si). O front agrupa por ele: pelo
   *  `reason` dois pedidos distintos com o mesmo motivo viravam um grupo só (#4413 PR 3). */
  grupo?: string;
}

/** Teto de candidatos por item ambíguo — a lista é para escolher, não um catálogo. */
export const MAX_CANDIDATOS_AMBIGUOS = 6;

/**
 * Forma canônica de um CÓDIGO para comparar por igualdade: só letras e dígitos, sem caixa e sem
 * acento. "DR.4403LT", "dr-4403 lt" e "(DR4403LT)" são o mesmo código; "DR" e "4403" não são ele.
 */
export function codigoCanonico(v: unknown): string {
  if (typeof v !== "string") return "";
  return v.normalize("NFD").replace(/[\u0300-\u036f]/g, "").toLowerCase().replace(/[^a-z0-9]/g, "");
}

/**
 * Os códigos que identificam o SKU: o `codigo` do Omie e cada palavra da descrição com dígito e 3+
 * caracteres ("DR.4403LT", "CA331", "P120"). É contra ESTE conjunto que o código lido é comparado,
 * por igualdade.
 */
export function codigosDoSku(p: { codigo?: string | null; descricao?: string | null }): Set<string> {
  const out = new Set<string>();
  const cod = codigoCanonico(p.codigo ?? "");
  if (cod) out.add(cod);
  for (const palavra of (p.descricao ?? "").split(/\s+/)) {
    const c = codigoCanonico(palavra);
    if (c.length >= 3 && /\d/.test(c) && /[a-z]/.test(c) && !MEDIDA.test(c)) out.add(c);
  }
  return out;
}

/** Medida não é código (Codex r1 do PR 3): "18L", "900ML", "3,6L" na descrição não identificam o SKU —
 *  senão "18L de thinner" escolhia a lata pela porta dos fundos (a pista de embalagem de volta). */
const MEDIDA = /^\d{1,4}(ml|l|lt|lts|litro|litros|kg|g|gr|mm|cm|m|un|und|pc|pcs)$/;

/** Código sem pontuação e sem caixa: "FO5.6717" e "fo56717" são o mesmo código. */
export function normalizarCodigo(codigo: unknown): string {
  // #4413 (P0-5): número não é código (sem coerção — `String(4403)` casava substring de outro SKU).
  if (typeof codigo !== "string") return "";
  return codigo.replace(/[.\-\s]/g, "").toLowerCase();
}

/**
 * Chave de "MESMO produto" entre as contas: código E descrição normalizada.
 *
 * O `codigo` (`PRDnnnnn`) é sequência POR CONTA, não chave de equivalência: medido em prod
 * (psql-ro, 2026-11-30), 423 códigos existem em oben E colacor e só 46 desses pares têm a mesma
 * descrição — `PRD03206` é FOLHA DE LIXA CA331 P120 na colacor e BASE POLIESTER ALUMINIO na oben.
 * Casar só pelo código fazia a "otimização de conta" trocar o PRODUTO por outro (P0 da revisão do
 * PR 3.3). Sem prova além do código, não é par: precisão > recall.
 */
export function chaveDeProduto(p: { codigo?: string | null; descricao?: string | null }): string {
  const cod = normalizarCodigo(p.codigo);
  if (!cod) return "";
  const desc = (p.descricao ?? "")
    .normalize("NFD").replace(/[\u0300-\u036f]/g, "")
    .toLowerCase().replace(/[^a-z0-9]+/g, " ").trim();
  return `${cod}|${desc}`;
}

/**
 * Colapsa o par Oben/Colacor do MESMO produto (`chaveDeProduto`) num representante só. A conta sai de
 * `escolherContaPorQuantidade` (cobre o pedido > cobre em parte > desconhecido > zero); empate
 * mantém o primeiro. A ordem dos códigos é a da primeira aparição.
 */
export function representantesPorCodigo<T extends CandidatoCatalogo>(
  candidatos: ReadonlyArray<T>,
  quantidade: unknown,
): T[] {
  const porCodigo = new Map<string, T>();
  for (const c of candidatos) {
    const chave = chaveDeProduto(c) || `id:${c.id}`;
    const atual = porCodigo.get(chave);
    if (!atual) {
      porCodigo.set(chave, c);
      continue;
    }
    if (atual.account !== c.account &&
      escolherContaPorQuantidade(atual.estoque, c.estoque, quantidade) === "outra") {
      porCodigo.set(chave, c);
    }
  }
  return [...porCodigo.values()];
}

export type Resolucao<T> =
  | { tipo: "nenhum" }
  | { tipo: "unico"; produto: T }
  | { tipo: "ambiguo"; candidatos: T[] };

/** Um código distinto resolve; mais de um é ambíguo; zero é nenhum. */
export function resolverCandidatos<T extends CandidatoCatalogo>(
  candidatos: ReadonlyArray<T>,
  quantidade: unknown,
): Resolucao<T> {
  const reps = representantesPorCodigo(candidatos, quantidade);
  if (reps.length === 0) return { tipo: "nenhum" };
  if (reps.length === 1) return { tipo: "unico", produto: reps[0] };
  return { tipo: "ambiguo", candidatos: reps };
}

/**
 * Filtro dos candidatos OFERECIDOS por número (nunca resgatados sozinhos — #4413 PR 3). O PREFIXO da
 * linha é brando: estreita quando casa algum, e não zera a lista quando não casa nenhum (prefixo lido
 * errado da foto). A embalagem não filtra mais: quem escolhe é o vendedor.
 */
export function filtrarParaResgate<T extends CandidatoCatalogo>(
  candidatos: ReadonlyArray<T>,
  prefixo: string | null,
): T[] {
  let r = [...candidatos];
  if (prefixo) {
    const pre = prefixo.toUpperCase();
    const comPrefixo = r.filter((p) => p.descricao.toUpperCase().includes(pre));
    if (comPrefixo.length > 0) r = comPrefixo;
  }
  return r;
}

/** As sugestões de um item ambíguo: um candidato por código, com o motivo. */
export function sugestoesDeAmbiguo(
  item: ItemProdutoIA,
  candidatos: ReadonlyArray<CandidatoCatalogo>,
  motivo: string,
  grupo: string,
): SugestaoProduto[] {
  return candidatos.slice(0, MAX_CANDIDATOS_AMBIGUOS).map((c) => ({
    type: "product" as const,
    product_id: c.id,
    codigo: c.codigo,
    descricao: c.descricao,
    quantity: item.quantity,
    quantidade_inferida: item.quantidade_inferida,
    account: c.account ?? undefined,
    reason: motivo,
    ...(typeof item.notes === "string" && item.notes.trim() !== "" ? { notes: item.notes } : {}),
    grupo,
  }));
}

export function rotuloItem(item: ItemProdutoIA): string {
  return item.descricao || item.codigo || "item sem descrição";
}

/** Observação comparável por IGUALDADE: nem espaço é ruído ("A B" × "A" e "B" em linhas — Codex r2). */
function notaCanonica(n: unknown): string {
  return typeof n === "string" ? n : "";
}

/**
 * Funde só a DUPLICATA: o par de contas (ids diferentes, mesma `chaveDeProduto`) com a mesma quantidade, a mesma observação e o
 * mesmo texto lido pela IA (código e descrição, crus) — é a variante da outra empresa, ou a IA repetindo. Vira um
 * item, na conta de `representantesPorCodigo`. Qualquer diferença ("2 azul e 3 verde"; o mesmo id com
 * "tinta preta" numa linha e "verniz incolor" na outra — Codex r3) mantém as linhas separadas: cada uma
 * vira a sua sugestão adiante (`tudoParaSugestao`). Item sem produto no catálogo passa intacto.
 */
export function colapsarMesmoCodigo<P extends ItemProdutoIA>(
  itens: ReadonlyArray<P>,
  catalogo: ReadonlyMap<string, CandidatoCatalogo>,
): P[] {
  const grupos = new Map<string, P[]>();
  const ordem: Array<{ chave: string } | { solto: P }> = [];
  for (const item of itens) {
    const prod = item.product_id ? catalogo.get(item.product_id) : undefined;
    const chaveProd = prod ? chaveDeProduto(prod) : "";
    if (!prod || !chaveProd) {
      ordem.push({ solto: item });
      continue;
    }
    const chave = JSON.stringify([
      chaveProd, item.quantity ?? null, notaCanonica(item.notes),
      // Texto CRU da IA: canonizar fundia "1,5 mm" e "15 mm" (Codex r4).
      typeof item.codigo === "string" ? item.codigo : "", typeof item.descricao === "string" ? item.descricao : "",
    ]);
    if (!grupos.has(chave)) {
      grupos.set(chave, []);
      ordem.push({ chave });
    }
    grupos.get(chave)!.push(item);
  }

  const unicos: P[] = [];
  for (const o of ordem) {
    if ("solto" in o) {
      unicos.push(o.solto);
      continue;
    }
    const grupo = grupos.get(o.chave)!;
    // O MESMO id repetido é outra linha do pedido ("2 DR.4403LT" e "mais 2 DR.4403LT" — Codex r5): só o
    // par de contas (ids diferentes, mesma chave) é a duplicata que funde.
    // E uma linha por CONTA: dois ids da mesma conta com a mesma chave ("AB-12" e "AB12") são produtos
    // distintos, não o par Oben/Colacor (Codex r6).
    const contas = new Set(grupo.map((g) => catalogo.get(g.product_id!)!.account ?? `sem-conta:${g.product_id}`));
    if (grupo.length === 1 || new Set(grupo.map((g) => g.product_id)).size < grupo.length || contas.size < grupo.length) {
      unicos.push(...grupo);
      continue;
    }
    const candidatos = grupo.map((g) => catalogo.get(g.product_id!)!);
    const [rep] = representantesPorCodigo(candidatos, grupo[0].quantity);
    const escolhido = grupo.find((g) => g.product_id === rep.id) ?? grupo[0];
    // Inferida em QUALQUER ocorrência = inferida: a marca nunca se perde no colapso.
    const inferida = grupo.some((g) => g.quantidade_inferida !== false);
    unicos.push({ ...escolhido, account: rep.account ?? escolhido.account, quantidade_inferida: inferida });
  }
  return unicos;
}

/** Palavras da descrição sem a última, na forma canônica: "SELADORA INCOLOR LT" e "SELADORA INCOLOR GL". */
function radical(descricao: string | null | undefined): string {
  const palavras = (descricao ?? "").split(/\s+/).map(codigoCanonico).filter((c) => c !== "");
  return palavras.length >= 2 ? palavras.slice(0, -1).join(" ") : "";
}

/** Todos os números de 4+ dígitos da descrição (não só o 1º: "THINNER 2025 DR.4403LT" tem 2025 e 4403). */
function numerosDaDescricao(descricao: string | null | undefined): string[] {
  return (descricao ?? "").match(/(?<!\d)\d{4,}(?!\d)/g) ?? [];
}

/**
 * Os OUTROS produtos (outra `chaveDeProduto`) que podem ser a "mesma coisa em outra embalagem/cor":
 * compartilham um número de 4+ dígitos, ou a descrição só difere na última palavra. Largo de propósito
 * (fail-closed): irmão demais custa um clique; irmão de menos põe a lata no lugar do galão.
 */
function irmaosDoProduto<T extends CandidatoCatalogo>(prod: CandidatoCatalogo, catalogo: ReadonlyArray<T>): T[] {
  const chave = chaveDeProduto(prod) || `id:${prod.id}`;
  const nums = numerosDaDescricao(prod.descricao);
  const res = nums.map((n) => new RegExp(`(?<!\\d)${n}(?!\\d)`));
  const rad = radical(prod.descricao);
  return catalogo.filter((p) => {
    if ((chaveDeProduto(p) || `id:${p.id}`) === chave) return false;
    if (res.some((re) => re.test(p.descricao ?? ""))) return true;
    return rad !== "" && radical(p.descricao) === rad;
  });
}

/** Índice código canônico → produtos que têm esse código (`codigosDoSku`). */
export function indicePorCodigo<T extends CandidatoCatalogo>(catalogo: Iterable<T>): Map<string, T[]> {
  const m = new Map<string, T[]>();
  for (const p of catalogo) {
    for (const c of codigosDoSku(p)) {
      if (!m.has(c)) m.set(c, []);
      m.get(c)!.push(p);
    }
  }
  return m;
}

/**
 * #4413 PR 3 (decisão do Lucas, 2026-12-03, após o Codex r3): NENHUM produto da IA entra direto. Cada
 * linha vira sugestão no seu grupo, com os irmãos que o cadastro mostra (`irmaosDoProduto`), e o vendedor
 * confirma uma a uma. Nem o código exato no texto prova a linha: "220V" é atributo, "não mandar
 * DR.4403LT" cita para recusar, e o código não diz a QUANTIDADE. O produto da IA vem primeiro.
 */
export function tudoParaSugestao<P extends ItemProdutoIA>(
  itens: ReadonlyArray<P>,
  catalogo: ReadonlyArray<CandidatoCatalogo>,
  conhecido: ReadonlyMap<string, CandidatoCatalogo>,
  novoGrupo: () => string,
  excluir: (p: CandidatoCatalogo) => boolean = () => false,
): SugestaoProduto[] {
  const porId = new Map<string, CandidatoCatalogo>();
  for (const p of catalogo) porId.set(p.id, p);
  for (const [id, p] of conhecido) if (!porId.has(id)) porId.set(id, p);
  const todos = [...porId.values()];

  const sugestoes: SugestaoProduto[] = [];
  for (const item of itens) {
    const prod = item.product_id ? porId.get(item.product_id) : undefined;
    if (!prod) {
      sugestoes.push({
        type: "product",
        product_id: "",
        codigo: typeof item.codigo === "string" ? item.codigo : "",
        descricao: rotuloItem(item),
        quantity: item.quantity,
        quantidade_inferida: item.quantidade_inferida,
        reason: `"${rotuloItem(item)}" sem produto do catálogo — escolha o produto`,
        ...(typeof item.notes === "string" && item.notes.trim() !== "" ? { notes: item.notes } : {}),
        grupo: novoGrupo(),
      });
      continue;
    }
    const irmaos = representantesPorCodigo(irmaosDoProduto(prod, todos).filter((p) => !excluir(p)), item.quantity);
    const opcoes = [prod, ...irmaos];
    const corte = opcoes.length > MAX_CANDIDATOS_AMBIGUOS
      ? ` (${MAX_CANDIDATOS_AMBIGUOS} de ${opcoes.length}: se o certo não está aqui, busque pelo código)`
      : "";
    const motivo = irmaos.length > 0
      ? `"${rotuloItem(item)}" tem mais de uma opção no cadastro (embalagem, cor ou linha) — confira produto e quantidade${corte}`
      : `Confira produto e quantidade de "${rotuloItem(item)}" antes de adicionar`;
    sugestoes.push(...sugestoesDeAmbiguo(item, opcoes, motivo, novoGrupo()));
  }
  return sugestoes;
}
