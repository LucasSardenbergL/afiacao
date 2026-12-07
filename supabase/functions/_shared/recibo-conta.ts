// Recibo por conta do Novo Pedido (PR-A do 2.2, Onda 3 da rodada 3) — parte PURA das edges, testada em Deno
// (recibo-conta_test.ts). A tentativa por conta é congelada no banco (`pedido_recibo_conta`, migration
// 20261203230000) e a autoridade do veredito é a RPC `confirmar_recibo`; daqui saem:
//   · os itens do payload montados A PARTIR DO RECIBO (nunca do parâmetro solto do front);
//   · a leitura do que o ERP TEM (ConsultarPedido / ConsultarOS) no formato de linha do recibo;
//   · o mesmo veredito que o SQL dá (multiconjunto com a cor, valor ao centavo), para o log e a resposta.
// Toda linha/total pelo dono da F1 (`centavos-exato.ts`): nunca `Math.round(q * v * 100)`.
import { centavosDaLinhaExata, centavosDoValor } from "./centavos-exato.ts";

/** Linha canônica como o banco a guarda (`private.recibo_linha_canonica`). */
export interface LinhaRecibo {
  codigo: string | null;
  descricao: string | null;
  quantidade: number;
  unitario: number | null;
  desconto: number;
  cor: string | null;
  x?: Record<string, unknown>;
}

/** Linha no formato de ENTRADA das RPCs (`preparar_envio` / `confirmar_recibo`.p_linhas_erp). */
export interface LinhaEntrada {
  codigo: string | null;
  descricao?: string | null;
  quantidade: number;
  unitario: number | null;
  desconto?: number;
  cor?: string | null;
}

/** O recibo como `recibo_para_envio` devolve. */
export interface ReciboEnvio {
  id: string;
  rascunho_id: string;
  account: "oben" | "colacor" | "afiacao";
  seq: number;
  estado: string;
  versao: number;
  chave_externa: string;
  sales_order_id: string | null;
  os_order_id: string | null;
  cliente_conta: number | string;
  linhas: LinhaRecibo[];
  condicoes: Record<string, unknown>;
  marca: string;
  total_enviado: number | string | null;
  total_completo: boolean;
  erp_id: number | string | null;
  titular_user_id: string;
  /** Dono do rascunho: só ele despacha pela edge (o mesmo gate do `preparar_envio`). */
  vendedor_id?: string;
  erp_numero?: string | null;
  despachos: number;
}

export type Veredito = "confirmada" | "divergente" | "pendente";

/** Decimal normalizado sem zeros à direita (7.1200 ≡ 7.12), a partir do texto mais curto do número. `null` = ausente;
 *  não finito LANÇA (inválido ≠ ausente). */
export function decimalNormalizado(v: unknown): string | null {
  if (v === null || v === undefined) return null;
  let t: string;
  if (typeof v === "number") {
    if (!Number.isFinite(v)) throw new Error(`número não finito: ${v}`);
    t = String(v);
    if (/e/i.test(t)) t = v.toFixed(10);
  } else if (typeof v === "string" && /^-?[0-9]{1,12}(\.[0-9]{1,10})?$/.test(v)) {
    t = v;
  } else {
    throw new Error(`número ilegível: ${JSON.stringify(v)}`);
  }
  const neg = t.startsWith("-");
  let [int, frac = ""] = (neg ? t.slice(1) : t).split(".");
  int = int.replace(/^0+(?=\d)/, "");
  frac = frac.replace(/0+$/, "");
  const corpo = frac ? `${int}.${frac}` : int;
  return neg && corpo !== "0" ? `-${corpo}` : corpo;
}

/** Chave de comparação de UMA linha (o que o ERP representa). `comUnitario=false` = OS "a orçar". */
export function chaveDaLinha(l: LinhaEntrada | LinhaRecibo, comUnitario: boolean): string {
  const codigo = l.codigo === null || l.codigo === undefined || String(l.codigo).trim() === "" ? null : String(l.codigo).trim();
  const descricao = codigo === null ? (l.descricao ?? "").trim() || null : null;
  const cor = (l.cor ?? "").trim() || null;
  const partes = [
    `c=${codigo ?? "-"}`,
    `d=${descricao === null ? "-" : encodeURIComponent(descricao)}`,
    `q=${decimalNormalizado(l.quantidade)}`,
    comUnitario ? `u=${decimalNormalizado(l.unitario) ?? "-"}` : "u=*",
    `ds=${decimalNormalizado(l.desconto ?? 0)}`,
    `cor=${cor === null ? "-" : encodeURIComponent(cor)}`,
  ];
  return partes.join("|");
}

/** Multiconjunto: cada ocorrência consumida UMA vez ([A,A,B] ≠ [A,B,B]; permutação confere). */
export function mesmoMulticonjunto(a: string[], b: string[]): boolean {
  if (a.length !== b.length) return false;
  const conta = new Map<string, number>();
  for (const k of a) conta.set(k, (conta.get(k) ?? 0) + 1);
  for (const k of b) {
    const n = conta.get(k);
    if (!n) return false;
    conta.set(k, n - 1);
  }
  return true;
}

/** Total do recibo em centavos pela F1 (soma das linhas já arredondadas). `null` se algum unitário é desconhecido. */
export function totalDoReciboCentavos(linhas: Array<LinhaEntrada | LinhaRecibo>): number | null {
  let total = 0;
  for (const l of linhas) {
    if (l.unitario === null || l.unitario === undefined) return null;
    const c = centavosDaLinhaExata(Number(l.quantidade), Number(l.unitario), Number(l.desconto ?? 0));
    if (!Number.isFinite(c)) return null;
    total += c;
  }
  return total;
}

/** Centavos inteiros → decimal com 2 casas ("30.01") para o `numeric` do Postgres. */
export function decimalDeCentavos(c: number): string {
  if (!Number.isSafeInteger(c)) throw new Error(`centavos inválidos: ${c}`);
  const neg = c < 0;
  const a = Math.abs(c);
  return `${neg ? "-" : ""}${Math.floor(a / 100)}.${String(a % 100).padStart(2, "0")}`;
}

/** O mesmo veredito do `confirmar_recibo` (a autoridade é o SQL; este é o espelho do log/resposta). */
export function decidirVeredito(
  recibo: { linhas: LinhaRecibo[]; total_completo: boolean; total_enviado: number | string | null },
  leitura: { linhas: LinhaEntrada[] | null; valorCentavos: number | null },
): Veredito {
  if (leitura.linhas === null || leitura.valorCentavos === null) return "pendente";
  let chavesErp: string[];
  try {
    chavesErp = leitura.linhas.map((l) => chaveDaLinha(l, recibo.total_completo));
  } catch {
    return "divergente";
  }
  const chavesRecibo = recibo.linhas.map((l) => chaveDaLinha(l, recibo.total_completo));
  if (!mesmoMulticonjunto(chavesErp, chavesRecibo)) return "divergente";
  if (!recibo.total_completo) return "pendente";
  const total = recibo.total_enviado === null ? null : centavosDoValor(Number(recibo.total_enviado));
  return total !== null && total === leitura.valorCentavos ? "confirmada" : "divergente";
}

function registroDe(v: unknown): Record<string, unknown> {
  return v !== null && typeof v === "object" && !Array.isArray(v) ? v as Record<string, unknown> : {};
}

/** Algum desconto (percentual/legado) diferente de zero sem o valor em reais correspondente? */
function descontoSemValor(valor: unknown, outros: unknown[]): boolean {
  const temOutro = outros.some((x) => x !== undefined && x !== null && Number(x) !== 0);
  return temOutro && (typeof valor !== "number" || valor === 0);
}

function valorEmCentavos(v: unknown): number | null {
  if (typeof v !== "number" || !Number.isFinite(v) || v < 0) return null;
  // Fração de centavo (100,004 ou 100,000000001) não é arredondada para casar: os centavos têm de ser inteiros
  // seguros e voltar a reais reproduzindo EXATAMENTE o valor lido (sem tolerância, que erra nos dois sentidos).
  const c = centavosDoValor(v);
  return Number.isSafeInteger(c) && c / 100 === v ? c : null;
}

export interface LeituraErp {
  linhas: LinhaEntrada[] | null;
  valorCentavos: number | null;
  motivo: string | null;
}

/** Rótulo de cor de um campo do item: o texto inteiro (com a embalagem) quando começa por "cor:" (sem caixa, como
 *  o importador); no dados_adicionais_item, o trecho antes de " | OC: ". null = sem cor; undefined = "cor:" fora do
 *  início (ilegível). */
function corDoCampo(v: unknown, comOc: boolean): string | null | undefined {
  if (typeof v !== "string") return null;
  const trecho = (comOc ? v.replace(/\s*\|\s*OC:[\s\S]*$/, "") : v).trim();
  if (/^cor\s*:\s*\S/i.test(trecho)) return trecho;
  if (/^cor\s*:/i.test(trecho)) return undefined;     // "Cor:" vazio: o importador exige conteúdo — ilegível
  return /\bcor\s*:/i.test(v) ? undefined : null;
}

/** ConsultarPedido → linhas do recibo (SKU, qtd, unitário, desconto, cor do `obs_item`) + `valor_total_pedido`.
 *  Qualquer peça ilegível torna a LEITURA inconclusiva (pendente) — nunca linha inventada nem valor 0. */
export function lerPedidoOmie(consulta: unknown): LeituraErp {
  const raiz = registroDe(consulta);
  const pv = registroDe(raiz.pedido_venda_produto ?? raiz);
  const det = pv.det;
  const valorCentavos = valorEmCentavos(registroDe(pv.total_pedido).valor_total_pedido);
  if (!Array.isArray(det) || det.length === 0) return { linhas: null, valorCentavos, motivo: "ConsultarPedido sem det[]" };
  const linhas: LinhaEntrada[] = [];
  for (const e of det) {
    const produto = registroDe(registroDe(e).produto);
    const codigo = produto.codigo_produto;
    const q = produto.quantidade;
    const u = produto.valor_unitario;
    const d = produto.valor_desconto ?? 0;
    if (typeof codigo !== "number" || !Number.isSafeInteger(codigo) || codigo <= 0 || typeof q !== "number" ||
        typeof u !== "number" || typeof d !== "number") {
      return { linhas: null, valorCentavos, motivo: "item do PV ilegível" };
    }
    // Desconto só é lido EM VALOR: percentual/legado sem o valor correspondente seria "desconto 0" fabricado.
    if (descontoSemValor(produto.valor_desconto, [produto.percentual_desconto, produto.desconto])) {
      return { linhas: null, valorCentavos, motivo: "desconto do PV sem valor legível" };
    }
    // Cor pela MESMA gramática do importador ("cor:" sem caixa) nos DOIS campos: o obs_item (que a produção lê) e o
    // dados_adicionais_item (que vai à NF). O envio grava o mesmo rótulo nos dois; rótulos que discordam, ou cor
    // fora da posição que o envio usa, = leitura inconclusiva — nunca "item sem cor" nem a cor de um campo só.
    const corObs = corDoCampo(registroDe(registroDe(e).observacao).obs_item, false);
    const corAdic = corDoCampo(registroDe(registroDe(e).inf_adic).dados_adicionais_item, true);
    if (corObs === undefined || corAdic === undefined || corObs !== corAdic) {
      return { linhas: null, valorCentavos, motivo: "cor do PV ilegível ou discordante entre obs_item e dados_adicionais_item" };
    }
    linhas.push({ codigo: String(codigo), quantidade: q, unitario: u, desconto: d, cor: corObs });
  }
  if (valorCentavos === null) return { linhas, valorCentavos: null, motivo: "ConsultarPedido sem valor_total_pedido" };
  return { linhas, valorCentavos, motivo: null };
}

/** ConsultarOS → linhas (serviço cadastrado pelo código; avulso pela descrição) + `Cabecalho.nValorTotal`. */
export function lerOsOmie(consulta: unknown): LeituraErp {
  const raiz = registroDe(consulta);
  const valorCentavos = valorEmCentavos(registroDe(raiz.Cabecalho).nValorTotal);
  const servicos = raiz.ServicosPrestados;
  if (!Array.isArray(servicos) || servicos.length === 0) {
    return { linhas: null, valorCentavos, motivo: "ConsultarOS sem ServicosPrestados" };
  }
  const linhas: LinhaEntrada[] = [];
  for (const s of servicos) {
    const o = registroDe(s);
    const cod = o.nCodServico;
    const q = o.nQtde;
    const u = o.nValUnit ?? null;
    const d = o.nValorDesconto ?? 0;
    const temCodigo = typeof cod === "number" && Number.isSafeInteger(cod) && cod > 0;
    const tipoDesc = typeof o.cTpDesconto === "string" ? o.cTpDesconto.trim().toUpperCase() : "";
    if ((tipoDesc !== "" && tipoDesc !== "V" && (Number(o.nValorDesconto ?? 0) !== 0 || Number(o.nAliqDesconto ?? 0) !== 0)) ||
        descontoSemValor(o.nValorDesconto, [o.nAliqDesconto])) {
      return { linhas: null, valorCentavos, motivo: "desconto da OS sem valor legível" };
    }
    const desc = typeof o.cDescServ === "string" ? o.cDescServ.trim() : "";
    if (typeof q !== "number" || (u !== null && typeof u !== "number") || typeof d !== "number" || (!temCodigo && !desc)) {
      return { linhas: null, valorCentavos, motivo: "serviço da OS ilegível" };
    }
    linhas.push({ codigo: temCodigo ? String(cod) : null, descricao: temCodigo ? null : desc, quantidade: q, unitario: u, desconto: d });
  }
  if (valorCentavos === null) return { linhas, valorCentavos: null, motivo: "ConsultarOS sem nValorTotal" };
  return { linhas, valorCentavos, motivo: null };
}

/** Rótulo da cor que vai ao `obs_item` (o MESMO de `omie-vendas-sync/o-que-vai-ao-omie.ts#rotuloCorItem`). */
export type RotuloCor = (item: { tint_cor_id?: string | null; tint_nome_cor?: string | null; descricao?: string | null }) => string | null;

export interface ItemPv {
  omie_codigo_produto: number;
  quantidade: number;
  valor_unitario: number;
  descricao?: string;
  tint_cor_id?: string;
  tint_nome_cor?: string;
}

/** Itens do IncluirPedido montados A PARTIR do recibo. A cor que o recibo congelou tem de ser exatamente a que o
 *  payload vai levar ao `obs_item` — senão o recibo não descreve o que vai ao ERP e o envio é recusado. */
export function itensPvDoRecibo(linhas: LinhaRecibo[], rotuloCor: RotuloCor): ItemPv[] {
  if (!Array.isArray(linhas) || linhas.length === 0) throw new Error("Recibo sem linhas — envio recusado.");
  return linhas.map((l, i) => {
    const codigo = Number(l.codigo);
    if (!Number.isSafeInteger(codigo) || codigo <= 0 || l.unitario === null || !(Number(l.unitario) > 0) ||
        Number(l.desconto ?? 0) !== 0) {
      throw new Error(`Recibo com a linha ${i + 1} fora do que o PV aceita (código, unitário > 0, sem desconto) — envio recusado.`);
    }
    const x = l.x ?? {};
    const item: ItemPv = { omie_codigo_produto: codigo, quantidade: Number(l.quantidade), valor_unitario: Number(l.unitario) };
    if (typeof x.descricao === "string") item.descricao = x.descricao;
    if (typeof x.tint_cor_id === "string") item.tint_cor_id = x.tint_cor_id;
    if (typeof x.tint_nome_cor === "string") item.tint_nome_cor = x.tint_nome_cor;
    const corPayload = rotuloCor(item);
    if ((corPayload ?? null) !== (l.cor ?? null)) {
      throw new Error(`Recibo incoerente na linha ${i + 1}: a cor congelada não é a que iria ao Omie — envio recusado.`);
    }
    return item;
  });
}

/** Os itens que a revisão de crédito liberou são os do recibo (multiconjunto de código/qtd/unitário)? */
export function itensConferemComRecibo(
  itens: ReadonlyArray<{ omie_codigo_produto?: unknown; quantidade?: unknown; valor_unitario?: unknown; tint_cor_id?: unknown; tint_nome_cor?: unknown; descricao?: unknown }>,
  linhas: LinhaRecibo[],
  /** Com o rótulo, a COR entra na chave (vermelho × azul ao mesmo preço diverge). */
  rotuloCor?: RotuloCor,
): boolean {
  const k = (c: unknown, q: unknown, u: unknown, cor: string | null) =>
    `${String(c)}|${decimalNormalizado(Number(q))}|${decimalNormalizado(Number(u))}${rotuloCor ? `|${cor ?? ""}` : ""}`;
  const corDoItem = (i: (typeof itens)[number]) =>
    rotuloCor
      ? rotuloCor({
        tint_cor_id: typeof i.tint_cor_id === "string" ? i.tint_cor_id : null,
        tint_nome_cor: typeof i.tint_nome_cor === "string" ? i.tint_nome_cor : null,
        descricao: typeof i.descricao === "string" ? i.descricao : null,
      })
      : null;
  try {
    return mesmoMulticonjunto(
      itens.map((i) => k(i.omie_codigo_produto, i.quantidade, i.valor_unitario, corDoItem(i))),
      linhas.map((l) => k(l.codigo, l.quantidade, l.unitario, l.cor)),
    );
  } catch {
    return false;
  }
}

/** Chave externa da OS v2: fixa por order_id (espelho de `private.recibo_chave_os_v2`). */
export async function chaveOsV2(orderId: string): Promise<string> {
  if (!/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(orderId)) {
    throw new Error(`order_id inválido para a chave da OS: ${JSON.stringify(orderId)}`);
  }
  const dig = new Uint8Array(await crypto.subtle.digest("SHA-256", new TextEncoder().encode(`v2|${orderId.toLowerCase()}`)));
  return `OS_${Array.from(dig, (b) => b.toString(16).padStart(2, "0")).join("").slice(0, 22)}`;
}

/** O recibo pode ser despachado por ESTA chamada? (estado e vínculo conferidos antes de qualquer efeito.) */
export function conferirReciboParaEnvio(
  r: ReciboEnvio,
  esperado: { account: string; salesOrderId?: string | null; osOrderId?: string | null },
): string | null {
  if (r.account !== esperado.account) return `recibo da conta ${r.account}, envio da conta ${esperado.account}`;
  if (r.estado !== "aberta" && r.estado !== "despachada") return `recibo ${r.estado} não despacha`;
  if (esperado.salesOrderId !== undefined && r.sales_order_id !== esperado.salesOrderId) {
    return "recibo de outro pedido";
  }
  if (esperado.osOrderId !== undefined && r.os_order_id !== esperado.osOrderId) return "recibo de outra OS";
  return null;
}

/** 2.2 · B4a: o documento que NASCEU do envio por recibo (PV cujo `checkout_id` é um rascunho; OS cujo `order_id` é
 *  um rascunho) só sai com `recibo_id`. Sem ele, um caminho legado (aba antiga, reenvio genérico) criaria um documento
 *  fora do recibo, e o recibo depois criaria o 2º. Quem decide é o banco (`recibo_exigido`, service_role), não uma
 *  marca mandada pelo front. Fail-closed: erro ou resposta que não é booleano recusa. `null` = pode seguir no legado. */
export interface ClienteRpc {
  rpc(nome: string, args: Record<string, unknown>): PromiseLike<{ data: unknown; error: { code?: string; message: string } | null }>;
}
export async function recusaSemRecibo(
  db: ClienteRpc,
  alvo: { salesOrderId: string } | { orderId: string },
): Promise<string | null> {
  const doc = "salesOrderId" in alvo ? `o pedido ${alvo.salesOrderId}` : `a OS ${alvo.orderId}`;
  const args = "salesOrderId" in alvo ? { p_sales_order_id: alvo.salesOrderId } : { p_order_id: alvo.orderId };
  const { data, error } = await db.rpc("recibo_exigido", args);
  if (error) return `Envio recusado: não consegui conferir se ${doc} exige recibo (${error.code ?? "sem código"}: ${error.message}).`;
  if (data === false) return null;
  if (data === true) {
    return `Envio recusado: ${doc} nasceu do envio por recibo e só sai com o recibo. Envie de novo pelo Novo Pedido (recarregue a página se ela estiver aberta há muito tempo).`;
  }
  return `Envio recusado: resposta ilegível ao conferir se ${doc} exige recibo.`;
}
