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
//   3. NADA SOME EM SILÊNCIO. O dedup de embalagem removia as outras variantes sem dizer nada, e
//      escolhia a 1ª do grupo quando nenhuma pista do texto desempatava. Aqui só fica com uma quando
//      uma pista EXPLÍCITA a destaca; o resto vira sugestão com o motivo.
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
  /** Observação do item de origem (cor, etc.) — revisar a sugestão não pode perdê-la. */
  notes?: string;
  /** Identidade do grupo ambíguo: o painel agrupa por ela, nunca pelo texto do `reason` (revisão do Codex). */
  grupo: string;
}

/** Teto de candidatos por item ambíguo — a lista é para escolher, não um catálogo. */
export const MAX_CANDIDATOS_AMBIGUOS = 6;

/** Código sem pontuação e sem caixa: "FO5.6717" e "fo56717" são o mesmo código. */
export function normalizarCodigo(codigo: string | null | undefined): string {
  return (codigo ?? "").replace(/[.\-\s]/g, "").toLowerCase();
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
 * Filtro do resgate. A EMBALAGEM pedida (sufixo LT/QT/BH/GL/L5/BD) é DURA: sem ela o candidato sai,
 * porque resgatar a lata quando pediram o galão é o defeito. O PREFIXO da linha é brando: estreita
 * quando casa algum, e não zera a lista quando não casa nenhum (prefixo lido errado da foto).
 */
export function filtrarParaResgate<T extends CandidatoCatalogo>(
  candidatos: ReadonlyArray<T>,
  prefixo: string | null,
  sufixoEmbalagem: string | null,
): T[] {
  let r = [...candidatos];
  if (sufixoEmbalagem) {
    // O sufixo é o da EMBALAGEM (colado ao número), não duas letras soltas: `includes("LT")` casava
    // o LT de "ESMALTE" e resgatava a QT (revisão do Codex, r2).
    const s = sufixoEmbalagem.toUpperCase();
    r = r.filter((p) => sufixoDeEmbalagem(p.descricao) === s);
  }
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
  grupo: string = novoGrupo(),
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
    ...(typeof item.notes === "string" && item.notes.trim() ? { notes: item.notes } : {}),
    grupo,
  }));
}

let seqGrupo = 0;
/** Id de grupo ambíguo — único dentro da resposta (o painel só compara dentro dela). */
export function novoGrupo(): string {
  seqGrupo += 1;
  return `g${seqGrupo}`;
}

/**
 * Sufixo de EMBALAGEM de um texto (descrição/código): colado a um dígito ou ponto ("4403LT",
 * "6717.00BH", "DR.LT"), o ÚLTIMO. Duas letras dentro de palavra ("ESMALTE") não são embalagem.
 */
export function sufixoDeEmbalagem(texto: string | null | undefined): string | null {
  // Espaço opcional ("DR.4403 LT" — revisão do Codex, r3): sem ele o item pulava toda a validação.
  const ms = [...(texto ?? "").toUpperCase().matchAll(/[\d.] ?(LT|L5|QT|GL|BH|BD)\b/g)];
  return ms.length > 0 ? ms[ms.length - 1][1] : null;
}

export function rotuloItem(item: ItemProdutoIA): string {
  return item.descricao || item.codigo || "item sem descrição";
}

function notaNormalizada(notas: unknown): string {
  if (typeof notas !== "string") return "";
  return notas.normalize("NFD").replace(/[̀-ͯ]/g, "").toLowerCase().replace(/[^a-z0-9]+/g, " ").trim();
}

/**
 * Uma linha por código. O mesmo `codigo` repetido com a MESMA quantidade é a variante da outra
 * empresa (ou a IA repetindo): vira um item, na conta que `escolherContaPorQuantidade` escolher.
 * Repetido com quantidades DIFERENTES não dá para decidir qual vale: todas as ocorrências viram
 * sugestão, e o vendedor escolhe. Item sem produto no catálogo passa intacto (outra etapa cuida).
 */
export function colapsarMesmoCodigo<P extends ItemProdutoIA>(
  itens: ReadonlyArray<P>,
  catalogo: ReadonlyMap<string, CandidatoCatalogo>,
): { unicos: P[]; sugestoes: SugestaoProduto[] } {
  const grupos = new Map<string, P[]>();
  const ordem: Array<{ chave: string } | { solto: P }> = [];
  for (const item of itens) {
    const prod = item.product_id ? catalogo.get(item.product_id) : undefined;
    const chave = prod ? chaveDeProduto(prod) : "";
    if (!prod || !chave) {
      ordem.push({ solto: item });
      continue;
    }
    if (!grupos.has(chave)) {
      grupos.set(chave, []);
      ordem.push({ chave });
    }
    grupos.get(chave)!.push(item);
  }

  const unicos: P[] = [];
  const sugestoes: SugestaoProduto[] = [];
  for (const o of ordem) {
    if ("solto" in o) {
      unicos.push(o.solto);
      continue;
    }
    const grupo = grupos.get(o.chave)!;
    if (grupo.length === 1) {
      unicos.push(grupo[0]);
      continue;
    }
    const quantidades = new Set(grupo.map((g) => g.quantity));
    // Mesma quantidade, OBSERVAÇÕES diferentes (revisão do Codex, r1 e r2): "2 azul e 2 verde" são duas
    // linhas, mas "urgente" numa só das variantes Oben/Colacor é UMA — a observação sozinha não prova
    // quantos itens são. Não colapsa nem duplica: cada ocorrência vira sugestão, no próprio grupo.
    const notas = new Set(grupo.map((g) => notaNormalizada(g.notes)));
    if (quantidades.size === 1 && notas.size > 1) {
      for (const g of grupo) {
        const nota = typeof g.notes === "string" && g.notes.trim() ? ` ("${g.notes.trim()}")` : "";
        sugestoes.push(...sugestoesDeAmbiguo(
          g,
          [catalogo.get(g.product_id!)!],
          `O mesmo produto veio mais de uma vez com observações diferentes${nota} — confira se são itens distintos`,
        ));
      }
      continue;
    }
    if (quantidades.size === 1) {
      const candidatos = grupo.map((g) => catalogo.get(g.product_id!)!);
      const [rep] = representantesPorCodigo(candidatos, grupo[0].quantity);
      const escolhido = grupo.find((g) => g.product_id === rep.id) ?? grupo[0];
      // Inferida em QUALQUER ocorrência = inferida: a marca nunca se perde no colapso.
      const inferida = grupo.some((g) => g.quantidade_inferida !== false);
      unicos.push({ ...escolhido, account: rep.account ?? escolhido.account, quantidade_inferida: inferida });
      continue;
    }
    const lista = [...quantidades].map((q) => (q === undefined ? "?" : String(q))).join(", ");
    const grupoQtd = novoGrupo();
    for (const g of grupo) {
      const prod = catalogo.get(g.product_id!)!;
      sugestoes.push(...sugestoesDeAmbiguo(
        g,
        [prod],
        `O mesmo produto veio com quantidades diferentes (${lista}) — confira qual vale antes de adicionar`,
        grupoQtd,
      ));
    }
  }
  return { unicos, sugestoes };
}

/** Pista de embalagem no texto do pedido — a mesma tabela do prompt (regras 19-25). */
const PISTAS_EMBALAGEM: ReadonlyArray<{ sufixo: string; pistas: RegExp }> = [
  // Número de volume com FRONTEIRA à esquerda (sem dígito, vírgula ou ponto): o "5L" de "0,5L" não é
  // a lata de 5 litros (revisão do Codex, r3).
  { sufixo: "LT", pistas: /(?<![\d,.])18\s?L\b|\bLATAS?\b|(?<![\d,.])18 LITROS\b/ },
  { sufixo: "L5", pistas: /(?<![\d,.])5\s?L\b|(?<![\d,.])5 LITROS\b|\bCINCO LITROS\b/ },
  { sufixo: "QT", pistas: /(?<![\d,.])900\s?ML\b|(?<![\d,.])810\s?ML\b|\bQUARTINHOS?\b|(?<![\d,.])900\b|(?<![\d,.])810\b/ },
  { sufixo: "GL", pistas: /\bGAL[AÃ]O\b|\bGAL[OÕ]ES\b|(?<![\d,.])3[,.]6\s?L?\b/ },
  { sufixo: "BH", pistas: /\bBALDES?\b|(?<![\d,.])20\s?L\b|(?<![\d,.])20 LITROS\b/ },
];

/** Sufixo de embalagem que a descrição carrega no fim do código, ou null. */
function sufixoDaDescricao(descricao: string): string | null {
  return sufixoDeEmbalagem(descricao);
}

/** Os sufixos que o texto do VENDEDOR pede explicitamente. */
export function embalagensPedidas(texto: string): Set<string> {
  const t = texto.toUpperCase();
  const out = new Set<string>();
  for (const { sufixo, pistas } of PISTAS_EMBALAGEM) if (pistas.test(t)) out.add(sufixo);
  // Regra 24: só o 6269 usa BD para balde/18L.
  if (/6269/.test(t) && (out.has("BH") || out.has("LT"))) out.add("BD");
  return out;
}

/**
 * Embalagens do MESMO produto base (mesmo número de 4+ dígitos). O texto é só o do VENDEDOR: a
 * `message` da própria IA não é pista (seria a IA confirmando a si mesma).
 *   - Sufixos DIFERENTES devolvidos pela IA: fica o que o vendedor pede, se pediu exatamente um;
 *     senão nenhum (tudo sugestão, um grupo).
 *   - UM sufixo: sai se a pista o CONTRADIZ (pediu balde, veio galão), com ou sem irmã no catálogo;
 *     e, sem pista nenhuma e sem foto, sai se o catálogo tem outra embalagem do mesmo produto e o
 *     vendedor não escreveu o código exato (regra 27 do prompt; revisão do Codex, r1 e r2).
 * Mesmo sufixo com códigos distintos (FO5.6717.00BH e FO10.6717.00BH) não é conflito: os dois ficam.
 */
export function resolverEmbalagens<P extends ItemProdutoIA, C extends CandidatoCatalogo = CandidatoCatalogo>(
  itens: ReadonlyArray<P>,
  catalogo: ReadonlyMap<string, CandidatoCatalogo>,
  textoVendedor: string,
  opcoes: {
    /** Catálogo ativo inteiro: de onde saem as OUTRAS embalagens que a IA não devolveu. */
    catalogoCompleto?: ReadonlyArray<C>;
    /** Alguma foto CHEGOU ao modelo: a embalagem pode estar escrita nela — a rede "sem pista" não vale. */
    comImagem?: boolean;
  } = {},
): { mantidos: P[]; sugestoes: SugestaoProduto[]; ambiguos: number; conhecidos: C[] } {
  const grupos = new Map<string, Array<{ item: P; prod: CandidatoCatalogo; sufixo: string }>>();
  for (const item of itens) {
    const prod = item.product_id ? catalogo.get(item.product_id) : undefined;
    if (!prod) continue;
    const base = prod.descricao.match(/(\d{4,})/)?.[1];
    const sufixo = sufixoDaDescricao(prod.descricao);
    if (!base || !sufixo) continue;
    if (!grupos.has(base)) grupos.set(base, []);
    grupos.get(base)!.push({ item, prod, sufixo });
  }

  const fora = new Set<P>();
  const sugestoes: SugestaoProduto[] = [];
  const conhecidos: C[] = [];
  let ambiguos = 0;
  const codigoNoTexto = tokensDeCodigo(textoVendedor);
  for (const [base, grupo] of grupos) {
    const sufixos = new Set(grupo.map((g) => g.sufixo));
    const pedidas = pistasDistintas(embalagensPedidasPara(textoVendedor, base), base);
    // A pista só decide quando é UMA: "2 latas de 5 litros" fala em LT e em L5 — não confirma nenhuma (r3).
    const pistaUnica = pedidas.size === 1 ? [...pedidas][0] : null;
    if (sufixos.size <= 1) {
      const [sufixo] = sufixos;
      if (pistaUnica === sufixo) continue;
      const contradito = pedidas.size > 0;
      if (!contradito && (opcoes.comImagem || !opcoes.catalogoCompleto)) continue;
      for (const g of grupo) {
        if (!contradito && escreveuOCodigo(codigoNoTexto, g.prod)) continue;
        const irmas = opcoes.catalogoCompleto ? irmasDeEmbalagem(g.prod, opcoes.catalogoCompleto) : [];
        if (!contradito && irmas.length === 0) continue;
        ambiguos += 1;
        fora.add(g.item);
        for (const i of irmas) conhecidos.push(i);
        sugestoes.push(...sugestoesDeAmbiguo(
          g.item,
          [g.prod, ...irmas],
          contradito
            ? `O pedido fala em ${[...pedidas].join("/")} para o ${base}, e a IA trouxe ${sufixo} — escolha a certa`
            : `O ${base} tem mais de uma embalagem e o pedido não diz qual — escolha a certa`,
        ));
      }
      continue;
    }
    // Pista para mais de uma ("lata ou galão") não decide: tudo vira sugestão, que o painel MANTÉM
    // depois de adicionar os identificados — nenhuma embalagem some (Codex, r2).
    // Vencedor: a pista única, ou o ÚNICO item cujo código o vendedor escreveu (r3, P1-4).
    const porCodigo = grupo.filter((g) => escreveuOCodigo(codigoNoTexto, g.prod));
    const sufixoVencedor = pistaUnica && sufixos.has(pistaUnica)
      ? pistaUnica
      : porCodigo.length === 1 ? porCodigo[0].sufixo : null;
    if (!sufixoVencedor) ambiguos += 1;
    const vencedores = grupo.filter((g) => g.sufixo === sufixoVencedor);
    for (const g of grupo) {
      if (g.sufixo === sufixoVencedor) continue;
      fora.add(g.item);
      // UM grupo POR ITEM da IA, com as outras embalagens como alternativas (r3): "2 latas / 1 de 5 litros"
      // são dois itens — num grupo só, revisar a lata apagava os 5 litros.
      const irmas = opcoes.catalogoCompleto ? irmasDeEmbalagem(g.prod, opcoes.catalogoCompleto) : [];
      for (const i of irmas) conhecidos.push(i);
      sugestoes.push(...sugestoesDeAmbiguo(
        g.item,
        [g.prod, ...irmas],
        sufixoVencedor
          ? `Outra embalagem do ${base} — o pedido fala em ${sufixoVencedor}, então entrou ${vencedores.map((v) => v.prod.descricao).join(", ")}`
          : `O ${base} tem mais de uma embalagem e o pedido não diz qual — escolha a certa`,
      ));
    }
  }
  return { mantidos: itens.filter((i) => !fora.has(i)), sugestoes, ambiguos, conhecidos };
}

/**
 * O vendedor escreveu o código EXATO deste produto (o `codigo` do catálogo, ou o código com a
 * embalagem que a descrição carrega, "FO10.6717.00BH"): a embalagem está dita (revisão do Codex, r2).
 */
function escreveuOCodigo(tokensDoTexto: ReadonlySet<string>, prod: CandidatoCatalogo): boolean {
  // TOKEN inteiro, não substring (r3): "PRD003250" não é "PRD00325".
  const cod = normalizarCodigo(prod.codigo);
  if (cod.length >= 4 && tokensDoTexto.has(cod)) return true;
  const token = prod.descricao.match(/\S*\d[\d.]* ?(?:LT|L5|QT|GL|BH|BD)\b/i)?.[0];
  const tok = normalizarCodigo(token);
  return tok.length >= 6 && tokensDoTexto.has(tok);
}

/** Os tokens do texto, cada um normalizado como código ("DR.4403L5" → "dr4403l5"). */
function tokensDeCodigo(texto: string): Set<string> {
  const out = new Set<string>();
  const partes = texto.split(/[\s,;/+]+/).filter(Boolean);
  for (let i = 0; i < partes.length; i++) {
    out.add(normalizarCodigo(partes[i]));
    // "DR.4403 LT": o sufixo separado por espaço também forma o código.
    if (i + 1 < partes.length && /^(LT|L5|QT|GL|BH|BD)$/i.test(partes[i + 1])) out.add(normalizarCodigo(partes[i] + partes[i + 1]));
  }
  return out;
}

/** No 6269 o balde/18L é BD (regra 24): as pistas BH/LT do mesmo pedido são a MESMA embalagem. */
function pistasDistintas(pedidas: ReadonlySet<string>, base: string): Set<string> {
  if (base !== "6269" || !pedidas.has("BD")) return new Set(pedidas);
  return new Set([...pedidas].filter((p) => p !== "BH" && p !== "LT"));
}

/** A descrição sem o sufixo de embalagem: "THINNER DR.4403LT" → "THINNER DR.4403". */
function semEmbalagem(descricao: string): string {
  return descricao.toUpperCase().replace(/([\d.]) ?(LT|L5|QT|GL|BH|BD)\b/, "$1").replace(/\s+/g, " ").trim();
}

/**
 * As OUTRAS embalagens do mesmo produto no catálogo: mesma descrição sem o sufixo, sufixo diferente.
 * Uma por (sufixo, conta): a outra conta pode ser a que tem estoque (revisão do Codex, r2).
 */
export function irmasDeEmbalagem<C extends CandidatoCatalogo>(
  prod: CandidatoCatalogo,
  catalogoCompleto: ReadonlyArray<C>,
): C[] {
  const sufixo = sufixoDaDescricao(prod.descricao);
  if (!sufixo) return [];
  const raiz = semEmbalagem(prod.descricao);
  const vistos = new Set<string>();
  const out: C[] = [];
  for (const p of catalogoCompleto) {
    if (p.id === prod.id) continue;
    const s = sufixoDaDescricao(p.descricao ?? "");
    const chave = `${s}|${p.account ?? ""}`;
    if (!s || s === sufixo || vistos.has(chave) || semEmbalagem(p.descricao) !== raiz) continue;
    vistos.add(chave);
    out.push(p);
  }
  return out;
}

/**
 * Trechos do texto do vendedor — na prática, um item por trecho ("2 de 4403 e 1 lata de 6975",
 * "2 de 4403 / 1 lata de 6975"). A vírgula entre dígitos é decimal ("3,6L"), não separa.
 */
function trechosDoPedido(texto: string): string[] {
  return texto.split(/,(?!\d)|(?<!\d),|[;\n+/]|\s+e\s+|\s+mais\s+/i).map((t) => t.trim()).filter(Boolean);
}

/**
 * Os sufixos que o vendedor pede para UM produto base (revisão do Codex, r1). A pista vale só no
 * trecho que cita a base — a "lata" do 6975 não escolhe a embalagem do 4403. O código colado no
 * sufixo ("4403LT", "4403 L5", "6717.00BH") também é pista. Sem trecho que cite a base, o texto
 * inteiro vale só quando é um trecho único; com vários, a pista não se atribui a ninguém.
 */
export function embalagensPedidasPara(texto: string, base: string): Set<string> {
  const trechos = trechosDoPedido(texto);
  // Fronteira de dígito: "14403" não é o 4403 (r3).
  const temBase = new RegExp(`(?<!\\d)${base}(?!\\d)`);
  const comBase = trechos.filter((t) => temBase.test(t));
  const alvo = comBase.length > 0 ? comBase : trechos.length <= 1 ? trechos : [];
  const out = new Set<string>();
  for (const t of alvo) {
    for (const s of embalagensPedidas(t)) out.add(s);
    const colado = new RegExp(`(?<!\\d)${base}(?:\\.\\d{1,3})?\\s*\\.?\\s*(LT|L5|QT|GL|BH|BD)\\b`, "gi");
    for (const m of t.matchAll(colado)) out.add(m[1].toUpperCase());
  }
  return out;
}
