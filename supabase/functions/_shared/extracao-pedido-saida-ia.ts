// Guards money-path da SAÍDA da IA — puros, sem import remoto (rodam sob
// `deno test --no-remote`, o `test:edges` do CI).

import { documentoParaCadastro } from "./cnpj-alfanumerico.ts";
import { normalizarParaBusca, termos } from "./extracao-pedido-transcricao.ts";
//
// Por que existe: forced tool-use garante que a ferramenta É USADA, não que os
// tipos declarados no `input_schema` sejam respeitados — isso só com
// `strict: true`. O gateway antigo era igualmente permissivo, então esta é uma
// trava de FRONTEIRA (a edge é o ponto por onde todo esse dado passa), não uma
// regressão da migração.
//
// Os caminhos concretos que fecha, confirmados no código consumidor:
//   - `quantity: "2"` faz `1 + "2"` virar `"12"` ao somar com item existente —
//     uma quantidade FABRICADA que ninguém digitou.
//
// PREÇO não é saneado aqui porque não SAI desta edge: a IA não precifica (ver
// `montarRespostaAnalise` abaixo, a fronteira de saída). O `unit_price: "12.50"`
// que este módulo já travou contra coerção deixou de ter consumidor.

/**
 * Número utilizável a partir da saída da IA.
 * Aceita number finito e string numérica LIMPA ("12.50"). Rejeita o ambíguo
 * ("12,50", "R$ 12,50", "", "doze") — precisão > recall: preço que não dá para
 * ler sem adivinhar não vira preço.
 */
export function numeroFinito(valor: unknown): number | null {
  if (typeof valor === "number") return Number.isFinite(valor) ? valor : null;
  if (typeof valor === "string") {
    const texto = valor.trim();
    if (!/^-?\d+(\.\d+)?$/.test(texto)) return null;
    const n = Number(texto);
    return Number.isFinite(n) ? n : null;
  }
  return null;
}

/**
 * Quantidade inválida/ausente vira 1 — o default DECLARADO no schema da tool
 * ("Quantidade (padrão 1)"), não um número inventado. Fracionário é preservado
 * (litro/kg são quantidades legítimas). O vendedor revisa antes de fechar.
 */
export function quantidadePedidaValida(valor: unknown): number {
  const n = numeroFinito(valor);
  return n !== null && n > 0 ? n : 1;
}

/**
 * A quantidade foi INFERIDA (não dita pelo vendedor)? PR 3.1, "IA honesta": até a v1.15 o `1` do
 * default entrava no carrinho sem marca, indistinguível de um "1" pedido.
 *
 * Fail-closed: só NÃO é inferida quando há prova — número válido E a IA declarou
 * `quantidade_explicita: true` (o schema da tool pede o campo). Sem o campo, com o campo falso, ou
 * com quantidade inválida/ausente, a marca fica: melhor um selo a mais que um "1" com cara de pedido.
 */
export function quantidadeFoiInferida(item: Record<string, unknown>): boolean {
  const n = numeroFinito(item.quantity);
  if (n === null || n <= 0) return true;
  return item.quantidade_explicita !== true;
}

/**
 * Normaliza UM item vindo da IA. Devolve `null` para o que não é objeto —
 * string solta ou number no array não vira item de pedido.
 */
export function sanitizarItemIA(cru: unknown): Record<string, unknown> | null {
  if (!cru || typeof cru !== "object" || Array.isArray(cru)) return null;
  const item = { ...(cru as Record<string, unknown>) };

  // A marca nasce ANTES de a quantidade ser saneada (depois o `1` do default já não se distingue).
  // `quantidade_explicita` é o insumo da IA e não sai; o que sai é a marca.
  item.quantidade_inferida = quantidadeFoiInferida(item);
  delete item.quantidade_explicita;

  // Sempre presente e numérico: `undefined` viraria NaN ao somar no carrinho.
  item.quantity = quantidadePedidaValida(item.quantity);

  // #4413 (P0-5): `codigo: 4403` derrubava a análise com 500 (`.replace` de número); a coerção
  // `String(4403)` tentada no #4402 casava por substring o código de outro produto (Codex r6), e a
  // `descricao: 4403` coagida virava pista de SKU no resgate (Codex r2 do PR). Campo de texto que não é
  // texto sai, SEM coerção nenhuma. Identificador malformado não chega aqui: `motivoDeDescarte` tira o
  // item da lista.
  for (const campo of CAMPOS_DE_TEXTO) {
    if (campo in item && typeof item[campo] !== "string") delete item[campo];
  }
  // `reason` não é pista de casamento: só se exibe e AGRUPA as alternativas no painel. Sumir com ele
  // juntava sugestões distintas (`undefined === undefined` — Codex r3 do PR); o número vira texto.
  if (typeof item.reason === "number" && Number.isFinite(item.reason)) item.reason = String(item.reason);
  else if ("reason" in item && typeof item.reason !== "string") delete item.reason;

  if ("omie_codigo_servico" in item) {
    const cod = numeroFinito(item.omie_codigo_servico);
    if (cod === null) delete item.omie_codigo_servico;
    else item.omie_codigo_servico = cod;
  }

  return item;
}

/** Identificadores: não-string (ou vazio) torna o item inutilizável — sai em `descartados`, com motivo. */
const CAMPOS_IDENTIFICADOR = ["type", "product_id", "userToolId"] as const;
/** Texto (pista de casamento, exibido ou agrupado): não-string sai, sem coerção. */
const CAMPOS_DE_TEXTO = ["codigo", "account", "descricao", "servico_descricao", "notes"] as const;

/** Item que saiu da lista com o MOTIVO — o mesmo formato de `descartados` da resposta. */
export type Descartado = { descricao: string; motivo: string };

export const MOTIVO_QUANTIDADE_RECUSADA =
  "a IA leu uma quantidade que não é um número positivo (zero, negativa ou ilegível) — confirme com o cliente";
const MOTIVO_LISTA_INVALIDA =
  "a IA devolveu a lista de itens num formato inválido — analise de novo";
export const MOTIVO_IDENTIFICADOR_INVALIDO =
  "a IA devolveu o item com um identificador inválido — busque o produto ou a ferramenta à mão";

/** Quantidade AUSENTE: só aqui vale o default `1` declarado no schema da tool (com o selo de conferir). */
function quantidadeAusente(valor: unknown): boolean {
  return valor === undefined || valor === null || (typeof valor === "string" && valor.trim() === "");
}

/**
 * Quantidade PRESENTE que não é um número limpo > 0 (0, -2, "0", "0,00", "-0,5", "doze", "12,50")?
 * #4413 (P0-7): o default `1` virava a unidade que ninguém pediu — no serviço, sem o selo à vista antes
 * do aceite (Codex r6). A régua não tenta ler mais formatos (cada forma nova era uma superfície nova,
 * Codex r1 do PR): presente e não legível como positivo = o vendedor confirma.
 */
function quantidadeRecusada(valor: unknown): boolean {
  if (quantidadeAusente(valor)) return false;
  const n = numeroFinito(valor);
  return n === null || n <= 0;
}

/**
 * A IA DECLAROU uma quantidade que não serve (presente e não positiva, ou "li" sem número)? É declaração
 * sobre o ITEM ("não mandar thinner"), e vale mesmo que outro campo da linha esteja malformado (Codex r6
 * do PR).
 */
function recusouQuantidade(cru: Record<string, unknown>): boolean {
  if (quantidadeRecusada(cru.quantity)) return true;
  // A IA declarou que LEU a quantidade e ela não está lá (`" "` com `quantidade_explicita: true` — Codex
  // r2 do PR): não é ausência, é leitura que se perdeu.
  // Qualquer marca que não seja ausente/false conta como "li" (`"true"` em texto — Codex r3 do PR).
  const declarouQueLeu = cru.quantidade_explicita !== undefined && cru.quantidade_explicita !== null &&
    cru.quantidade_explicita !== false;
  return quantidadeAusente(cru.quantity) && declarouQueLeu;
}

/** Por que o item cru não pode virar linha, ou `null`. Vale antes de qualquer saneamento. */
function motivoDeDescarte(cru: Record<string, unknown>): string | null {
  for (const campo of CAMPOS_IDENTIFICADOR) {
    if (!(campo in cru) || cru[campo] === undefined || cru[campo] === null) continue;
    if (typeof cru[campo] !== "string") return MOTIVO_IDENTIFICADOR_INVALIDO;
  }
  return recusouQuantidade(cru) ? MOTIVO_QUANTIDADE_RECUSADA : null;
}

/**
 * Aplica `sanitizarItemIA` na lista; entrada não-array degrada para []. O item com `motivoDeDescarte`
 * não vira linha: sai em `descartados`, com o motivo (o sumidouro é OBRIGATÓRIO — não some em silêncio).
 */
export function sanitizarListaIA(
  bruto: unknown,
  descartados: Descartado[],
  conflitos?: Set<string>,
  tipo: TipoDeLista = "sugestao",
): Record<string, unknown>[] {
  if (!Array.isArray(bruto)) {
    // Lista ausente é lista vazia; lista em OUTRO formato (um objeto solto) é leitura perdida — sai com
    // motivo, não some (Codex r4 do PR). A quantidade recusada que ele declarou continua valendo para o
    // mesmo item nas outras listas (Codex r6 do PR).
    if (bruto !== undefined && bruto !== null) {
      descartados.push({ descricao: "Itens da análise", motivo: MOTIVO_LISTA_INVALIDA });
      const item = sanitizarItemIA(bruto);
      if (item && recusouQuantidade(bruto as Record<string, unknown>)) registrarConflito(item, conflitos, tipo);
    }
    return [];
  }
  const out: Record<string, unknown>[] = [];
  for (const cru of bruto) {
    const item = sanitizarItemIA(cru);
    if (!item) {
      // Elemento que não é objeto (lista aninhada, número solto) é leitura perdida: sai com motivo, não
      // some (Codex r5 do PR). Só o vazio (`null`) é ausência.
      if (cru !== undefined && cru !== null) {
        descartados.push({ descricao: "Item da análise", motivo: MOTIVO_LISTA_INVALIDA });
      }
      continue;
    }
    const motivo = motivoDeDescarte(cru as Record<string, unknown>);
    if (motivo) {
      const nome = [item.descricao, item.servico_descricao, item.codigo].find((v) => typeof v === "string" && v.trim());
      descartados.push({ descricao: (nome as string | undefined) ?? "Item sem descrição", motivo });
    }
    // Só a QUANTIDADE recusada é declaração sobre o item ("não mandar thinner"): o MESMO item em outra
    // linha, de qualquer lista, também sai (Codex r4/r5 do PR) — inclusive quando esta linha caiu por
    // outro motivo (Codex r6 do PR). Identificador inválido sozinho não bloqueia nada (Codex r5 do PR).
    if (recusouQuantidade(cru as Record<string, unknown>)) registrarConflito(item, conflitos, tipo);
    if (motivo) continue;
    out.push(item);
  }
  return out;
}

/** De qual lista veio o item: decide se ele é PRODUTO ou SERVIÇO (sugestão: pelo `type`). */
export type TipoDeLista = "produto" | "servico" | "sugestao";

/** Motivo da linha que sai porque o MESMO item veio com quantidade recusada em outra linha. */
export const MOTIVO_CONFLITO_DE_QUANTIDADE =
  "o mesmo item veio com quantidade recusada em outra linha — confirme com o cliente";

function ehServico(item: Record<string, unknown>, tipo: TipoDeLista): boolean {
  // O TIPO decide, não a presença de `userToolId`: a sugestão de produto que trouxe uma ferramenta de
  // carona bloqueava o serviço e liberava o produto (Codex r6 do PR).
  return tipo === "servico" || (tipo === "sugestao" && item.type === "service");
}

function textoDaIA(v: unknown): string | null {
  return typeof v === "string" && v.trim() ? v.trim() : null;
}

/** Código de serviço utilizável: número > 0 (o `0` é ausência, como na validação da sugestão — Codex r6). */
function codigoDeServico(v: unknown): number | null {
  return typeof v === "number" && Number.isFinite(v) && v > 0 ? v : null;
}

function registrarConflito(item: Record<string, unknown>, conflitos: Set<string> | undefined, tipo: TipoDeLista): void {
  if (!conflitos) return;
  if (ehServico(item, tipo)) {
    const ferramenta = textoDaIA(item.userToolId);
    if (!ferramenta) return;
    // Serviço = ferramenta + CÓDIGO do serviço: zerar a troca de pastilha não apaga a afiação pedida da
    // mesma ferramenta (Codex r5 do PR). Sem código, a recusa vale para a ferramenta inteira.
    const cod = codigoDeServico(item.omie_codigo_servico);
    conflitos.add(cod !== null ? `servico:${ferramenta}:${cod}` : `servico:${ferramenta}:`);
    conflitos.add(`servico:${ferramenta}:*`);
    return;
  }
  // Produto: pelo id E pelo código lido — o id provisório (`product_id: "PRD00326"`) só vira o SKU no
  // resgate, DEPOIS daqui; o chamador confere o conflito no id FINAL (Codex r6 do PR).
  const id = textoDaIA(item.product_id);
  if (id) conflitos.add(`produto:${id}`);
  const cod = textoDaIA(item.codigo);
  if (cod) conflitos.add(`codigo:${cod}`);
}

/**
 * A linha (já com o id FINAL) cai num conflito registrado? Serviço: mesmo código, ou a recusa sem código
 * (vale para a ferramenta toda), ou ESTA linha sem código diante de qualquer recusa da ferramenta (na
 * dúvida, o vendedor confirma). Produto: mesmo id — código lido e par da outra conta quem resolve é o
 * chamador, que tem o catálogo.
 */
export function emConflito(item: Record<string, unknown>, conflitos: Set<string>, tipo: TipoDeLista): boolean {
  if (ehServico(item, tipo)) {
    const ferramenta = textoDaIA(item.userToolId);
    if (!ferramenta) return false;
    const cod = codigoDeServico(item.omie_codigo_servico);
    if (cod === null) return conflitos.has(`servico:${ferramenta}:*`);
    return conflitos.has(`servico:${ferramenta}:${cod}`) || conflitos.has(`servico:${ferramenta}:`);
  }
  const id = textoDaIA(item.product_id);
  return id !== null && conflitos.has(`produto:${id}`);
}

/**
 * Documento de cliente lido pela IA, na gramática ESTRITA de `documentoParaCadastro` (rótulo `CPF`/`CNPJ`
 * tirado, CNPJ alfanumérico preservado, letra fora de CNPJ válido recusada) — ou `null` se não dá para ler
 * sem adivinhar. #4413 (P0-6): o `normalizarDocumento` reduzia `CNPJ: 66.ABC.843/5356-90` aos dígitos, e
 * eles eram o CPF exato de OUTRO cliente.
 */
export function documentoLegivel(bruto: unknown): string | null {
  // Só TEXTO: o número perde o zero à esquerda (`40188000100` era o CNPJ `00040188000100` e virou o CPF
  // de outro cliente — Codex r1 do PR). Quem lê o cliente da IA marca o não-texto como ilegível.
  if (typeof bruto !== "string") return null;
  const s = bruto.trim();
  const rotulo = ROTULO_DOCUMENTO_RE.exec(s);
  const corpo = (rotulo ? s.slice(rotulo[0].length) : s).trim();
  // Formato EXATO (cru ou máscara oficial), nunca "tirar os separadores de onde estiverem": a máscara
  // quebrada `66..843/5356-90` (o `ABC` se perdeu) sobrava em 11 dígitos = o CPF de outro cliente
  // (Codex r2 do PR). Medido em prod (psql-ro, 2026-12-02): os 16.114 `profiles.document` estão todos
  // num destes formatos.
  if (!FORMATOS_DE_DOCUMENTO.some((re) => re.test(corpo))) return null;
  let doc: string;
  try {
    doc = documentoParaCadastro(corpo); // letra só passa se for CNPJ alfanumérico válido
  } catch {
    return null;
  }
  const tipo = rotulo?.[1]?.toUpperCase();
  if (tipo === "CPF" && doc.length !== 11) return null;
  if (tipo === "CNPJ" && doc.length !== 14) return null;
  return doc; // os formatos aceitos já têm 11 ou 14 posições
}

/**
 * Rótulo aceito antes do documento: `CPF`, `CNPJ`, ou o duplo `CPF/CNPJ` / `CNPJ/CPF` (o próprio cupom
 * imprime `CPF/CNPJ:`), seguido de `:` ou de espaço. O duplo não fixa o tamanho; o simples fixa.
 */
// O duplo vem ANTES na alternância: senão `CPF` casa sozinho e o `/ CNPJ` fica no corpo.
const ROTULO_DOCUMENTO_RE = /^(CPF\s*\/\s*CNPJ|CNPJ\s*\/\s*CPF|CPF|CNPJ)(?:\s*:\s*|\s+)/i;
const FORMATOS_DE_DOCUMENTO: ReadonlyArray<RegExp> = [
  /^[0-9]{11}$/,
  /^[0-9]{14}$/,
  /^[0-9]{3}\.[0-9]{3}\.[0-9]{3}-[0-9]{2}$/,
  /^[0-9]{2}\.[0-9]{3}\.[0-9]{3}\/[0-9]{4}-[0-9]{2}$/,
  /^[0-9A-Za-z]{12}[0-9]{2}$/,
  /^[0-9A-Za-z]{2}\.[0-9A-Za-z]{3}\.[0-9A-Za-z]{3}\/[0-9A-Za-z]{4}-[0-9]{2}$/,
];

// ─── Fronteira de SAÍDA: a IA não precifica ─────────────────────────────────
//
// O preço de nascimento de um item no carrinho tem UM decisor: o `precoPartida` do
// front (`getProductPrice`: último praticado ≤180d da RPC `get_ultimos_precos_cliente`
// → tabela×mult(tier) → tabela), para o cliente SELECIONADO. Enquanto esta edge mandava
// `unit_price`, o carrinho o aplicava VERBATIM e sem `precoNascimento` (nunca
// reprecificava), e eram dois decisores. Medido em prod (2026-09-30, 23.496 pares
// cliente×produto): com cliente já selecionado a edge nem buscava preço e saía o
// `unit_price` do LLM (que só via a TABELA no prompt) ou `match.valor_unitario` — até
// 2.571 pares em que o manual aplicaria o praticado ≤180d; com o cliente identificado
// pela IA saía o `order_items` cru + Omie de qualquer idade — 16.840 pares em que o
// manual aplicaria a tabela. Sem `unit_price`, o front já nasce o item pelo
// `getProductPrice` e marca `precoNascimento`.
//
// LISTA FECHADA, não "apaga unit_price": a garantia é sobre o que SAI, e uma lista de
// bloqueio só barra o nome que alguém lembrou (um `preco`/`price` alucinado, ou um campo
// novo de amanhã, vazaria). Campo fora daqui não sai — inclusive os que o LLM inventar.
// Os campos são exatamente os que o front lê (`src/components/unifiedAI/types.ts`).
export const CAMPOS_SAIDA_PRODUTO = [
  "product_id", "codigo", "descricao", "quantity", "quantidade_inferida", "account", "notes",
] as const;
export const CAMPOS_SAIDA_SERVICO = [
  "userToolId", "omie_codigo_servico", "servico_descricao", "quantity", "quantidade_inferida", "notes",
] as const;
export const CAMPOS_SAIDA_SUGESTAO = [
  "type", "product_id", "codigo", "descricao", "quantity", "quantidade_inferida", "account", "reason",
  "grupo", "notes", "userToolId", "omie_codigo_servico", "servico_descricao",
] as const;
/** O que a edge recebeu da IA e NÃO devolve como item (PR 3.1): sai com o motivo, nunca some. */
const CAMPOS_SAIDA_DESCARTADO = ["descricao", "motivo"] as const;

/** Copia só as chaves permitidas que vieram preenchidas — o resto (preço incluso) fica. */
export function apenasCampos(
  item: object,
  campos: ReadonlyArray<string>,
): Record<string, unknown> {
  const origem = item as Record<string, unknown>;
  const out: Record<string, unknown> = {};
  for (const campo of campos) {
    if (Object.prototype.hasOwnProperty.call(origem, campo) && origem[campo] !== undefined) {
      out[campo] = origem[campo];
    }
  }
  return out;
}

export interface RespostaAnalise {
  products: Record<string, unknown>[];
  services: Record<string, unknown>[];
  suggestions: Record<string, unknown>[];
  descartados: Record<string, unknown>[];
  customer: unknown;
  imagens_rejeitadas: unknown;
  message: string;
}

/**
 * Monta o corpo de resposta do fluxo real — e da canária, que chama ESTA função com fixture
 * (a canária prova o bundle servido; o guard textual do vitest prova que o fluxo real passa
 * por aqui). Toda via até o JSON cruza este ponto.
 */
export function montarRespostaAnalise(entrada: {
  products: ReadonlyArray<object>;
  services: ReadonlyArray<object>;
  suggestions: ReadonlyArray<object>;
  /** Opcional: a canária e os caminhos de erro não descartam nada. */
  descartados?: ReadonlyArray<object>;
  customer: unknown;
  imagens_rejeitadas: unknown;
  message: string;
}): RespostaAnalise {
  return {
    products: entrada.products.map((p) => apenasCampos(p, CAMPOS_SAIDA_PRODUTO)),
    services: entrada.services.map((s) => apenasCampos(s, CAMPOS_SAIDA_SERVICO)),
    suggestions: entrada.suggestions.map((s) => apenasCampos(s, CAMPOS_SAIDA_SUGESTAO)),
    descartados: (entrada.descartados ?? []).map((d) => apenasCampos(d, CAMPOS_SAIDA_DESCARTADO)),
    customer: entrada.customer,
    imagens_rejeitadas: entrada.imagens_rejeitadas,
    message: entrada.message,
  };
}

/**
 * A MEDIÇÃO da canária de preço. O envelope (`canary: true` e o `contrato` LITERAL) mora no bloco da
 * canária em index.ts, e não aqui: o `canaria-contrato-bump-gate` localiza cada canária pelo literal
 * `contrato: "…"` no fonte da edge — uma constante importada a deixaria INVISÍVEL para o gate.
 */
export interface MedicaoCanariaPreco {
  precos_na_saida: number;
  itens_na_saida: number;
  ok: boolean;
}

/**
 * Canária `{canary:true}`: roda a fronteira de saída sobre uma fixture cujos itens TRAZEM preço — o
 * `unit_price` que o LLM devolvia e um `preco` alucinado — e exige que nenhum saia E que os itens saiam.
 *
 * Conta pelo NOME LITERAL da chave, não pelas listas `CAMPOS_SAIDA_*`: comparar a saída com a lista que
 * a produziu é tautológico (uma lista sabotada, com `unit_price` dentro, aprovaria a si mesma).
 * `itens_na_saida` fecha o outro lado: "zero preços porque zero itens" é o sempre-verde, não a propriedade.
 *
 * `montar` é injetável SÓ para o controle de calibração do teste (a forma velha tem de deixar a canária
 * vermelha); a edge chama sem argumento.
 */
export function canariaSemPreco(
  montar: typeof montarRespostaAnalise = montarRespostaAnalise,
): MedicaoCanariaPreco {
  const saida = montar({
    products: [{ product_id: "CANARY", quantity: 1, account: "oben", unit_price: 999, preco: 999 }],
    services: [],
    suggestions: [
      { type: "product", product_id: "CANARY", descricao: "canária", reason: "canária", unit_price: 999 },
    ],
    customer: null,
    imagens_rejeitadas: [],
    message: "canária",
  });
  const itens = [...saida.products, ...saida.suggestions];
  const precosNaSaida = itens.reduce(
    (n, item) => n + Object.keys(item).filter((k) => /pre[cç]o|price/i.test(k)).length,
    0,
  );
  const itensNaSaida = itens.filter((item) => item.product_id === "CANARY").length;
  return {
    precos_na_saida: precosNaSaida,
    itens_na_saida: itensNaSaida,
    ok: precosNaSaida === 0 && itensNaSaida === 2,
  };
}

export type ResultadoToolUse =
  | { ok: true; input: unknown }
  | { ok: false; motivo: "ausente" | "multiplo"; quantidade: number };

/**
 * Exige EXATAMENTE um bloco `tool_use`.
 *
 * `tool_choice: {type:"tool"}` sozinho NÃO desliga chamada paralela — o modelo
 * pode emitir um bloco por grupo de itens/foto. Pegar só o primeiro entregaria
 * pedido PARCIAL com cara de completo, que é a falha money-path clássica.
 * O caller manda `disable_parallel_tool_use: true`; este guard é a rede.
 */
export function extrairToolUseUnico(
  blocos: ReadonlyArray<{ type: string; input?: unknown }>,
): ResultadoToolUse {
  const usos = blocos.filter((b) => b?.type === "tool_use");
  if (usos.length === 0) return { ok: false, motivo: "ausente", quantidade: 0 };
  if (usos.length > 1) {
    return { ok: false, motivo: "multiplo", quantidade: usos.length };
  }
  return { ok: true, input: usos[0].input };
}

/** Cliente da IA saneado: campos de texto viram texto (número → string), o resto sai (revisão do Codex, r2). */
export function sanitizarClienteIA(cru: unknown): Record<string, unknown> | null {
  if (!cru || typeof cru !== "object" || Array.isArray(cru)) return null;
  const c = { ...(cru as Record<string, unknown>) };
  // #4413 (Codex r1 do PR): documento que não é texto (número sem o zero à esquerda, objeto) não se lê
  // sem adivinhar — sai, com a marca, e o casamento trata como documento ilegível.
  // A marca é NOSSA: a que vier da IA sai (Codex r2 do PR — um campo extra vetava o cliente exato).
  delete c.documento_ilegivel;
  if (c.cnpj_cpf !== undefined && c.cnpj_cpf !== null && typeof c.cnpj_cpf !== "string") {
    delete c.cnpj_cpf;
    c.documento_ilegivel = true;
  }
  // Texto que não é texto sai, SEM coerção (#4413, Codex r3 do PR): `nome_fantasia: 1001` virava "1001" e
  // o casamento por nome escolhia "1001 MOVEIS" para o pedido da "1001 TINTAS".
  for (const campo of ["nome_fantasia", "razao_social", "cidade", "user_id", "confidence"]) {
    const v = c[campo];
    if (v === undefined || v === null || typeof v === "string") continue;
    delete c[campo];
  }
  if ("codigo_cliente" in c) {
    const n = numeroFinito(c.codigo_cliente);
    if (n === null) delete c.codigo_cliente;
    else c.codigo_cliente = n;
  }
  return c;
}

/**
 * #4413 P0-3 (decisão do Lucas): "2 lixas grão 120" lido como 120 unidades. Se a quantidade é IGUAL a
 * um número que aparece no código ou na descrição do produto ESCOLHIDO ("P120", "DR.4403LT", "5 LT"),
 * o selo "conferir" fica — decida a IA o que decidir (`quantidade_explicita: true` não tira). Só
 * acrescenta o selo, nunca o tira: falso positivo custa um clique, falso negativo custa 120 lixas.
 */
export function quantidadeEcoaProduto(
  quantidade: unknown,
  produto: { codigo?: string | null; descricao?: string | null } | null | undefined,
): boolean {
  if (typeof quantidade !== "number" || !Number.isFinite(quantidade) || !produto) return false;
  const texto = `${typeof produto.codigo === "string" ? produto.codigo : ""} ${typeof produto.descricao === "string" ? produto.descricao : ""}`;
  // Cada grupo de dígitos sozinho ("FO5.6717" tem 5 e 6717) e juntado aos vizinhos por UM separador
  // (ponto, vírgula ou qualquer espaço Unicode), lido inteiro e como decimal pt-BR e en: "1.200", "1.200,00",
  // "1 200" com espaço fino. Cada grupo abre a sua janela: "1.200 230" tem o 1.200 (Codex r1–r4 do PR 3).
  // U+0085 também separa (Codex r5). Número a mais só acrescenta selo.
  // Dígito que não é ASCII ("１２０", "١٢٠") não dá para ler: na dúvida, o vendedor confere (Codex r5/r6).
  if (/[^0-9]/u.test(texto.replace(/[^\p{Nd}]/gu, ""))) return true;
  const grupos = [...texto.matchAll(/\d+/g)];
  for (let i = 0; i < grupos.length; i++) {
    let bloco = grupos[i][0];
    if (Number(bloco) === quantidade) return true;
    for (let j = i + 1; j < grupos.length; j++) {
      const sep = texto.slice(grupos[j - 1].index! + grupos[j - 1][0].length, grupos[j].index);
      if (!/^[.,\s\u0085]$/.test(sep)) break;
      bloco += sep + grupos[j][0];
      const b = bloco.replace(/[\s\u0085]/g, "");
      if (Number(b.replace(/\./g, "").replace(",", ".")) === quantidade) return true;
      if (Number(b.replace(/,/g, "")) === quantidade) return true;
    }
  }
  return false;
}

// ─────────────── Saída da política `agente` (F1.4 do agente de pedido por WhatsApp) ───────────────
//
// Mesmo princípio da fronteira da tela (lista fechada), com outra régua: não há vendedor na frente, então nada
// é escolhido nem completado. A empresa sai do cadastro, no banco (F1.6); aqui saem CANDIDATOS. O que se perdeu
// ou se contradisse na leitura não tem campo próprio no contrato: rebaixa a classe para `incerto`.

type ClasseEntrada = "pedido" | "nao_pedido" | "incerto";

interface LinhaExtraidaAgente {
  tipo: "produto" | "servico";
  /** O pedaço da mensagem que originou a linha, como a IA o devolveu: quem chama confere que ele está lá. */
  trecho: string;
  /** Ids de `omie_products`, na ordem do ranking; pode trazer as duas contas. */
  candidatosProduto: string[];
  /** Id de `omie_servicos`. */
  servicoId: string | null;
  /** Só a que o cliente disse. Ausente é `null`, nunca 1. */
  quantidade: number | null;
  /** A inferida, só para exibir. */
  quantidadeSugerida: number | null;
}

export interface RespostaAgente {
  classe: ClasseEntrada;
  linhas: LinhaExtraidaAgente[];
}

const CLASSES_ENTRADA: readonly ClasseEntrada[] = ["pedido", "nao_pedido", "incerto"];

const CAMPOS_COMUNS_TOOL_AGENTE = {
  trecho: { type: "string", description: "Cópia literal do pedaço da mensagem que originou esta linha" },
  quantity: { type: "number", description: "Quantidade dita pelo cliente. OMITA se ele não disse" },
  quantidade_explicita: { type: "boolean", description: "true SÓ se o cliente disse ou escreveu a quantidade deste item" },
};

/** A ferramenta do agente: não tem campo para preço, empresa, cliente nem sugestão. */
export const TOOL_AGENTE = {
  name: "identify_order_items",
  description: "Classifica a mensagem do cliente e lista os produtos e serviços pedidos, com os candidatos do catálogo",
  input_schema: {
    type: "object" as const,
    properties: {
      classe_da_mensagem: { type: "string", enum: [...CLASSES_ENTRADA], description: "A mensagem é um pedido? Na dúvida, incerto" },
      products: {
        type: "array",
        description: "Um elemento por produto pedido. Lista vazia se não há nenhum",
        items: {
          type: "object",
          properties: {
            product_ids: {
              type: "array",
              items: { type: "string" },
              description: "TODOS os IDs UUID do catálogo que podem ser o item, incluindo o de cada empresa. Vazio se nenhum corresponde",
            },
            ...CAMPOS_COMUNS_TOOL_AGENTE,
          },
          required: ["product_ids", "trecho", "quantidade_explicita"],
        },
      },
      services: {
        type: "array",
        description: "Um elemento por serviço de afiação pedido. Lista vazia se não há nenhum",
        items: {
          type: "object",
          properties: {
            omie_codigo_servico: { type: "number", description: "Código do serviço na lista de serviços. OMITA se nenhum corresponde" },
            ...CAMPOS_COMUNS_TOOL_AGENTE,
          },
          required: ["trecho", "quantidade_explicita"],
        },
      },
    },
    required: ["classe_da_mensagem", "products", "services"],
  },
};

interface ProdutoDoAgente {
  id: string;
  codigo: string;
  descricao: string;
  account?: string | null;
}

export interface CadastroDoAgente {
  /** Os produtos que foram ao prompt, na ordem do ranking: só destes o modelo pode falar. */
  mostrados: ReadonlyArray<ProdutoDoAgente>;
  /** O catálogo ativo inteiro: é onde se procura o mesmo produto na outra empresa. */
  catalogo: ReadonlyArray<ProdutoDoAgente>;
  servicos: ReadonlyArray<{ id?: string; omie_codigo_servico: number; descricao: string | null }>;
  /** Alguma foto ficou de fora: o que saiu não é a mensagem inteira. */
  leituraParcial: boolean;
  /** O que o cliente escreveu ("" quando mandou só foto). */
  texto: string;
  /** Só foto: o que a transcrição leu, com os elementos que ela não conseguiu ler. Tudo isso tem de reaparecer na análise. */
  transcritos: readonly unknown[];
}

interface LinhaLida {
  linha: LinhaExtraidaAgente;
  /** Tudo o que a IA citou como sendo o item, válido ou não: serve só para achar contradição. */
  citados: Set<string>;
  /** O cadastro reconheceu o item? */
  identificada: boolean;
  /** O trecho e o que o cadastro diz dos candidatos. */
  evidencia: string;
  recusada: boolean;
}

/**
 * Linhas que saíram da MESMA ocorrência da mensagem: "Quero 3 escovas" e "3 escovas" são um pedido só, a menos
 * que o cliente tenha escrito duas vezes. Cada trecho ocupa um lugar no texto, os longos primeiro; quem não acha
 * lugar livre disputa com quem o ocupou. Trecho que não está no texto (veio da foto) se compara com os outros.
 */
function linhasDaMesmaOcorrencia(lidas: readonly LinhaLida[], texto: string, itensDaFoto: number): Set<LinhaLida> {
  const alvo = ` ${normalizarParaBusca(texto)} `;
  const disputadas = new Set<LinhaLida>();
  const colocadas: Array<{ lida: LinhaLida; de: number; ate: number }> = [];
  const fora: Array<{ lida: LinhaLida; trecho: string }> = [];
  const porTamanho = lidas
    .map((lida) => ({ lida, trecho: normalizarParaBusca(lida.linha.trecho) }))
    .filter((x) => x.trecho !== "")
    .sort((a, b) => b.trecho.length - a.trecho.length);
  for (const { lida, trecho } of porTamanho) {
    const ocupantes: LinhaLida[] = [];
    let achou = false, livre = false;
    for (let de = alvo.indexOf(` ${trecho} `); de !== -1 && !livre; de = alvo.indexOf(` ${trecho} `, de + 1)) {
      achou = true;
      const ate = de + trecho.length + 1;
      const aqui = colocadas.filter((c) => c.de < ate && de < c.ate);
      if (aqui.length > 0) { ocupantes.push(...aqui.map((c) => c.lida)); continue; }
      colocadas.push({ lida, de, ate });
      livre = true;
    }
    if (livre) continue;
    if (!achou) {
      ocupantes.push(...fora.filter((f) => ` ${f.trecho} `.includes(` ${trecho} `) ||
        // Produtos distintos, e a foto tem um item para cada linha: dividir só "3 un" não é dividir o pedido.
        sobrepoe(f.trecho, trecho, itensDaFoto >= lidas.length && ![...f.lida.citados].some((id) => lida.citados.has(id)))).map((f) => f.lida));
      fora.push({ lida, trecho });
      if (ocupantes.length === 0) continue;
    }
    for (const l of [lida, ...ocupantes]) disputadas.add(l);
  }
  return disputadas;
}

/** Palavras que só medem: "3 un" em comum não diz que dois trechos falam do mesmo item. */
const PALAVRA_DE_MEDIDA = /^(\d+|un|und|unid|unidades?|pcs?|pecas?|latas?|galao|galoes|baldes?|litros?|lts?|l|ml|kgs?|cx|caixas?|folhas?|rolos?|pacotes?|pct|pares|par|de)$/;

/**
 * As palavras do fim de um são o começo do outro ("quero 3 escovas" e "3 escovas de aco"), 2 ou mais?
 * Com `ignorarMedida`, a emenda precisa ter alguma palavra que não seja quantidade nem unidade.
 */
function sobrepoe(a: string, b: string, ignorarMedida: boolean): boolean {
  const [x, y] = [a.split(" "), b.split(" ")];
  const emenda = (p: string[], q: string[]) => {
    for (let n = 2; n <= Math.min(p.length, q.length); n++) {
      const comum = q.slice(0, n);
      if (p.slice(-n).join(" ") === comum.join(" ") && !(ignorarMedida && comum.every((t) => PALAVRA_DE_MEDIDA.test(t)))) return true;
    }
    return false;
  };
  return emenda(x, y) || emenda(y, x);
}

/** Código sem espaço, e PRD sem os zeros que o cliente costuma omitir ("PRD701" é "PRD00701"). */
function compactarCodigo(texto: string): string {
  return normalizarParaBusca(texto).replace(/ /g, "").replace(/prd0+(?=\d)/g, "prd");
}

/** O trecho cita o código interno, inteiro ou abreviado? */
function trechoCitaCodigo(trecho: string, codigo: string): boolean {
  const alvo = compactarCodigo(codigo);
  const palavras = normalizarParaBusca(trecho).split(" ").map(compactarCodigo);
  const citados = palavras.map((t, i) => t === "prd" ? compactarCodigo(`prd${palavras[i + 1] ?? ""}`) : t);
  return alvo !== "" && citados.includes(alvo);
}

/** Alguma palavra (não número) da descrição está INTEIRA no trecho, no singular ou no plural? */
function trechoNomeiaProduto(trecho: string, descricao: string): boolean {
  const singular = (t: string) => t.length > 3 ? t.replace(/s$/, "") : t;
  const doTrecho = new Set(termos(trecho).map(singular));
  return termos(descricao).some((t) => !/\d/.test(t) && doTrecho.has(singular(t)));
}

/** O item transcrito da foto aparece em alguma linha? Pelo código, se ele tem um; senão, por alguma palavra. */
function transcritoReaparece(cru: unknown, evidencias: readonly string[]): boolean {
  const { descricao, codigo } = (cru && typeof cru === "object" ? cru : {}) as { descricao?: unknown; codigo?: unknown };
  const juntas = evidencias.map((e) => compactarCodigo(e));
  const cod = compactarCodigo(textoDaIA(codigo) ?? "");
  // O código não pode continuar em outro dígito: PRD701 não é PRD7010.
  if (cod !== "") return juntas.some((e) => e.split(cod).slice(1).some((resto) => !/^\d/.test(resto)));
  // Item ilegível não tem palavra nenhuma: não reaparece, e a leitura fica incerta.
  return termos(textoDaIA(descricao) ?? "").some((t) => juntas.some((e) => e.includes(t)));
}

/** "1.000" escrito pelo cliente e lido como 1 (ou "1.500" como 1,5): o ponto de milhar virou decimal. */
function milharViraDecimal(quantidade: number | null, trecho: string): boolean {
  return [...trecho.matchAll(/\d{1,3}(?:\.\d{3})+/g)].some((m) => Number(m[0]) === quantidade);
}

export function montarRespostaAgente(bruto: unknown, cadastro: CadastroDoAgente): RespostaAgente {
  const ehObjeto = (v: unknown): v is Record<string, unknown> => !!v && typeof v === "object" && !Array.isArray(v);
  const saida = ehObjeto(bruto) ? bruto : {};
  const compacto = (v: string) => normalizarParaBusca(v ?? "").replace(/ /g, "");
  let duvida = cadastro.leituraParcial;

  // Lista de itens numa chave que a ferramenta não tem: não se lê, mas também não some.
  for (const [chave, v] of Object.entries(saida)) {
    if (chave !== "products" && chave !== "services" && Array.isArray(v) && v.length > 0) duvida = true;
  }

  const ranking = new Map(cadastro.mostrados.map((p, i) => [p.id, i]));
  const posicao = (p: ProdutoDoAgente) => ranking.get(p.id) ?? ranking.size;
  /**
   * Os candidatos do cadastro. O mesmo produto em outra empresa entra SEMPRE, mesmo que o modelo tenha
   * devolvido um só: senão ele escolheria a empresa por omissão. "Mesmo produto" é a mesma DESCRIÇÃO, não o
   * código, que é sequência por conta (prod, 2026-12-27: 15 pares com códigos diferentes, e 373 códigos
   * iguais em produtos diferentes). Mas se o trecho só cita o CÓDIGO, sem nomear o produto ("3 PRD701"), o mesmo código na outra
   * empresa é tão provável quanto ele, e entra também.
   */
  const candidatosDe = (ids: readonly unknown[], trecho: string): { candidatos: ProdutoDoAgente[]; perdeu: boolean } => {
    const lidos = new Set(ids.map((v) => typeof v === "string" ? v.trim() : v));
    const validos = cadastro.mostrados.filter((p) => lidos.has(p.id));
    const perdeu = validos.length < lidos.size; // id que o catálogo não tem, ou que nem é id
    const todos = new Map<string, ProdutoDoAgente>();
    for (const p of validos) {
      todos.set(p.id, p);
      const descricao = normalizarParaBusca(p.descricao ?? "");
      const codigo = compacto(p.codigo);
      const soPeloCodigo = trechoCitaCodigo(trecho, p.codigo) && !trechoNomeiaProduto(trecho, descricao);
      for (const q of cadastro.catalogo) {
        if (q.account === p.account) continue;
        const mesmaDescricao = descricao !== "" && normalizarParaBusca(q.descricao ?? "") === descricao;
        if (mesmaDescricao || (soPeloCodigo && compacto(q.codigo) === codigo)) todos.set(q.id, q);
      }
    }
    return { candidatos: [...todos.values()].sort((a, b) => posicao(a) - posicao(b)), perdeu };
  };

  const lidas: LinhaLida[] = [];
  for (const [lista, tipo] of [["products", "produto"], ["services", "servico"]] as const) {
    const itens = saida[lista];
    if (!Array.isArray(itens)) { duvida = true; continue; } // as duas listas são obrigatórias na ferramenta
    for (const item of itens) {
      if (!ehObjeto(item)) { duvida = true; continue; }
      const trecho = textoDaIA(item.trecho) ?? "";
      const cru = tipo === "produto" ? item.product_ids : item.omie_codigo_servico;
      const citados = new Set((Array.isArray(cru) ? cru : [cru]).filter((v) => v !== undefined && v !== null).map((v) => String(v).trim()));

      let candidatos: ProdutoDoAgente[] = [];
      let perdeu = false;
      let servico: CadastroDoAgente["servicos"][number] | undefined;
      if (tipo === "produto") {
        if (Array.isArray(cru)) ({ candidatos, perdeu } = candidatosDe(cru, trecho));
        else perdeu = true;
        if (perdeu) duvida = true;
      } else {
        const codigo = numeroFinito(cru);
        servico = codigo === null ? undefined : cadastro.servicos.find((s) => s.omie_codigo_servico === codigo);
        if (citados.size > 0 && !servico) duvida = true; // código ilegível ou que o cadastro não tem
      }

      // Texto só vale como inteiro simples: "1.000" é mil para o cliente e um para o `Number`.
      const emTexto = textoDaIA(item.quantity);
      const recusada = recusouQuantidade(item) || (emTexto !== null && !/^\d+$/.test(emTexto));
      if (trecho === "" || recusada) duvida = true;

      const lida = numeroFinito(item.quantity);
      const quantidade = !recusada && lida !== null && lida > 0 ? lida : null;
      // "2 lixas grão 120" lido como 120: o número do próprio item nunca é quantidade firme (#4413 P0-3).
      const alvos = servico ? [{ codigo: String(servico.omie_codigo_servico), descricao: servico.descricao }] : candidatos;
      const firme = trecho !== "" && !quantidadeFoiInferida(item) && !milharViraDecimal(quantidade, trecho) &&
        !alvos.some((p) => quantidadeEcoaProduto(quantidade, p));
      lidas.push({
        citados: new Set([...citados, ...candidatos.map((p) => p.id)]),
        identificada: candidatos.length > 0 || servico !== undefined,
        evidencia: [trecho, ...candidatos.map((p) => `${p.codigo} ${p.descricao}`), servico?.descricao ?? ""].join(" "),
        recusada,
        linha: {
          tipo,
          trecho,
          // Uma alternativa se perdeu e sobrou uma só: o banco a daria por resolvida. Sai sem candidato, à vista.
          candidatosProduto: perdeu && candidatos.length === 1 ? [] : candidatos.map((p) => p.id),
          servicoId: servico?.id ?? null,
          quantidade: firme ? quantidade : null,
          quantidadeSugerida: firme ? null : quantidade,
        },
      });
    }
  }

  // Contradição ("3 escovas… não manda a escova") ou a mesma ocorrência lida em duas linhas: nenhuma some, e
  // nenhuma fica com quantidade firme. Recusa de item que o cadastro não reconhece vale para todas do tipo.
  const contraditas = linhasDaMesmaOcorrencia(lidas, cadastro.texto, cadastro.transcritos.length);
  for (const r of lidas.filter((l) => l.recusada)) {
    for (const l of lidas) {
      if (l.linha.tipo !== r.linha.tipo) continue;
      if (!r.identificada || [...r.citados].some((id) => l.citados.has(id))) contraditas.add(l);
    }
  }
  for (const { linha } of contraditas) {
    duvida = true;
    linha.quantidadeSugerida ??= linha.quantidade;
    linha.quantidade = null;
  }

  const linhas = lidas.map((l) => l.linha);
  const evidencias = lidas.map((l) => l.evidencia);
  if (linhas.length < cadastro.transcritos.length || !cadastro.transcritos.every((t) => transcritoReaparece(t, evidencias))) duvida = true;
  const declarada = CLASSES_ENTRADA.find((c) => c === saida.classe_da_mensagem) ?? "incerto";
  const contradiz = declarada === "nao_pedido" ? linhas.length > 0 : linhas.length === 0;
  return { classe: duvida || contradiz ? "incerto" : declarada, linhas };
}
