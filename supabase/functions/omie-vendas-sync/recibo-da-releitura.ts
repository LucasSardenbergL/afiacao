// Recibo do app a partir da RELEITURA do PV no Omie — o que a liberação de uma divergência grava antes de soltar
// a edição (revisão final Fable de /sales, 2026-11-29, P1-1). Puro (zero Deno/DB): provado por
// `deno test supabase/functions/omie-vendas-sync/recibo-da-releitura_test.ts`.
//
// Por que existe: a divergência durável nasce quando uma edição TOCOU o Omie e o app não conseguiu provar como o
// PV ficou. O master conferia no Omie e "liberava" — mas a liberação só encerrava a tentativa: `items`, `total` e
// `order_items` continuavam os de ANTES da edição, e o cupom e o WhatsApp saíam com o valor velho. Agora a
// liberação relê o PV e grava o recibo DELE, na mesma transação que encerra a divergência
// (`pedido_edicao_omie_resolver_com_recibo`). Se a leitura não permite afirmar o recibo, NADA é liberado.
//
// Régua (a mesma do write-back da edição, `aplicar_edicao_pedido_omie` de 8 args):
//   • todo item com produto, quantidade > 0 e preço sabidos — ausente não é zero, e um recibo com item "—"
//     não é recibo;
//   • desconto zero: a gravação recusa desconto ≠ 0 (a fórmula do total com desconto é decisão de produto) —
//     PV com desconto não se libera por aqui;
//   • total = Σ centavosDaLinhaExata(quantidade, preço) POR LINHA (leva 11; exato desde a fatia dos escritores), como o write-back da edição (`updatedSubtotal`): a gravação compara o total
//     com essa soma (tolerância 0,01) — arredondar por linha estourava a tolerância com 3 linhas de 1,005.
import { construirItemsJson, precoUnitarioOmie, quantidadeOmie } from "../_shared/omie-pedido.ts";
import { descontoNaLeituraDoOmie } from "../_shared/edicao-desconto-omie.ts";
import { centavosDaLinhaExata, reaisDosCentavos } from "../_shared/centavos-exato.ts";

export interface ItemDaReleitura {
  ide?: { codigo_item?: unknown; codigo_item_integracao?: unknown };
  produto?: {
    codigo_produto?: unknown;
    codigo?: unknown;
    descricao?: unknown;
    unidade?: unknown;
    quantidade?: unknown;
    valor_unitario?: unknown;
    tipo_desconto?: unknown;
    percentual_desconto?: unknown;
    valor_desconto?: unknown;
  };
  observacao?: { obs_item?: string };
  inf_adic?: { dados_adicionais_item?: string };
}

/** Item como está no recibo local (`sales_orders.items`) — só o que a releitura herda dele. */
export interface ItemLocalDoRecibo {
  omie_codigo_produto?: unknown;
  product_id?: unknown;
  codigo?: unknown;
  unidade?: unknown;
  tint_cor_id?: unknown;
  tint_nome_cor?: unknown;
  tint_formula_id?: unknown;
  tint_price_source?: unknown;
  tint_discount_pct?: unknown;
  tint_preco_sem_desconto?: unknown;
}

export type ReciboDaReleitura =
  | {
    ok: true;
    /** `sales_orders.items` (jsonb). */
    items: Array<Record<string, unknown>>;
    /** `order_items` (p_itens da gravação). */
    itens: Array<Record<string, unknown>>;
    total: number;
    /** O `det` do `omie_payload`, no formato que o write-back da edição grava. */
    det: Array<{ ide: { codigo_item_integracao: number | null }; produto: { codigo_produto: number; quantidade: number; valor_unitario: number } }>;
  }
  | { ok: false; motivo: string };

const texto = (v: unknown): string | null => (typeof v === "string" && v.trim() !== "" ? v : null);
const inteiroPositivo = (v: unknown): number | null => {
  const n = typeof v === "number" ? v : typeof v === "string" && v.trim() !== "" ? Number(v) : Number.NaN;
  return Number.isInteger(n) && n > 0 ? n : null;
};

/**
 * Herda do recibo local o que o Omie não devolve (product_id, cor do tintométrico, auditoria de preço), e SÓ quando
 * aquele SKU aparece UMA vez no recibo — SKU repetido é ambíguo, e adivinhar qual linha é qual seria inventar.
 */
function herancaPorSku(locais: readonly ItemLocalDoRecibo[]): Map<number, ItemLocalDoRecibo> {
  const contagem = new Map<number, number>();
  const unico = new Map<number, ItemLocalDoRecibo>();
  for (const l of locais) {
    const sku = inteiroPositivo(l.omie_codigo_produto);
    if (sku === null) continue;
    contagem.set(sku, (contagem.get(sku) ?? 0) + 1);
    unico.set(sku, l);
  }
  for (const [sku, n] of contagem) if (n !== 1) unico.delete(sku);
  return unico;
}

export function reciboDaReleitura(input: {
  det: readonly ItemDaReleitura[];
  totalPedido: { valor_descontos?: unknown } | null;
  itensLocais: readonly ItemLocalDoRecibo[];
}): ReciboDaReleitura {
  const { det } = input;
  if (det.length === 0) {
    return { ok: false, motivo: "a leitura do pedido no Omie voltou sem itens — não dá para afirmar o recibo." };
  }
  // Mesmo teto do write-back (`codigo_item_integracao` 1..999).
  if (det.length > 999) {
    return { ok: false, motivo: `o pedido no Omie tem ${det.length} itens, acima do teto de 999 da gravação.` };
  }
  const desconto = descontoNaLeituraDoOmie({ det: det as Parameters<typeof descontoNaLeituraDoOmie>[0]["det"], total_pedido: input.totalPedido });
  if (desconto.acusado) {
    return {
      ok: false,
      motivo:
        "o pedido no Omie tem desconto (ou a leitura não permite afirmar que não tem), e o app não grava recibo com " +
        "desconto. Remova o desconto no Omie e libere de novo, ou fale com o suporte.",
    };
  }
  const cores = construirItemsJson(det as Parameters<typeof construirItemsJson>[0]);
  const heranca = herancaPorSku(input.itensLocais);

  const items: Array<Record<string, unknown>> = [];
  const itens: Array<Record<string, unknown>> = [];
  const detPayload: Extract<ReciboDaReleitura, { ok: true }>["det"] = [];
  let totalCentavos = 0n; // BigInt: soma intermediária nunca perde centavo no double (Codex, 2ª rodada)
  for (let i = 0; i < det.length; i++) {
    const prod = det[i].produto ?? {};
    const n = i + 1;
    const sku = inteiroPositivo(prod.codigo_produto);
    const quantidade = quantidadeOmie(prod.quantidade);
    const preco = precoUnitarioOmie(prod.valor_unitario);
    if (sku === null) return { ok: false, motivo: `o item ${n} do pedido no Omie veio sem código de produto.` };
    if (quantidade === null || quantidade <= 0) {
      return { ok: false, motivo: `o item ${n} do pedido no Omie veio sem quantidade positiva (${String(prod.quantidade)}).` };
    }
    if (preco === null) return { ok: false, motivo: `o item ${n} do pedido no Omie veio sem preço.` };

    const local = heranca.get(sku);
    const corLida = cores[i]?.tint_nome_cor ?? null;
    // Centavos por linha (leva 11, P2-4) — a mesma régua do write-back da edição e da RPC, sobre os decimais exatos
    // (fatia dos escritores, 2026-12-04; era `toFixed(9)` sobre o double de q × v). Fora do inteiro seguro: não é recibo.
    const centavosDaLinha = centavosDaLinhaExata(quantidade, preco);
    const valorTotal = reaisDosCentavos(centavosDaLinha);
    if (!Number.isFinite(valorTotal)) {
      return { ok: false, motivo: `o valor do item ${n} do pedido no Omie não cabe em centavos seguros.` };
    }
    totalCentavos += BigInt(centavosDaLinha);
    // A cor do tintométrico só é herdada se o Omie ainda diz a MESMA cor (ou não diz nenhuma e o recibo diz).
    const corLocal = texto(local?.tint_nome_cor);
    const herdaTint = local != null && texto(local.tint_cor_id) !== null && (corLida === null || corLida === corLocal);
    const productId = texto(local?.product_id);
    const integracao = inteiroPositivo(det[i].ide?.codigo_item_integracao);
    items.push({
      ...(productId ? { product_id: productId } : {}),
      omie_codigo_produto: sku,
      codigo: texto(prod.codigo) ?? texto(local?.codigo) ?? null,
      descricao: texto(prod.descricao) ?? "",
      unidade: texto(prod.unidade) ?? texto(local?.unidade) ?? null,
      quantidade,
      valor_unitario: preco,
      desconto: 0,
      valor_total: valorTotal,
      ...(herdaTint
        ? {
          tint_cor_id: local!.tint_cor_id,
          tint_nome_cor: corLocal ?? corLida,
          ...(texto(local!.tint_formula_id) ? { tint_formula_id: local!.tint_formula_id } : {}),
          ...(texto(local!.tint_price_source) ? { tint_price_source: local!.tint_price_source } : {}),
          ...(typeof local!.tint_discount_pct === "number" ? { tint_discount_pct: local!.tint_discount_pct } : {}),
          ...(typeof local!.tint_preco_sem_desconto === "number" ? { tint_preco_sem_desconto: local!.tint_preco_sem_desconto } : {}),
        }
        : corLida
        ? { tint_nome_cor: corLida }
        : {}),
    });
    itens.push({
      omie_codigo_produto: sku,
      product_id: productId,
      quantity: quantidade,
      unit_price: preco,
      discount: 0,
      omie_codigo_item: inteiroPositivo(det[i].ide?.codigo_item),
    });
    detPayload.push({
      ide: { codigo_item_integracao: integracao },
      produto: { codigo_produto: sku, quantidade, valor_unitario: preco },
    });
  }
  const total = reaisDosCentavos(
    totalCentavos > BigInt(Number.MAX_SAFE_INTEGER) ? Number.NaN : Number(totalCentavos),
  );
  if (!Number.isFinite(total)) return { ok: false, motivo: "o total do pedido no Omie não cabe em centavos seguros." };
  return { ok: true, items, itens, total, det: detPayload };
}

// ── Cabeçalho da releitura (leva 9 da revisão /sales, N1 — revisão final Fable 2026-12-01) ─────────────────────
// A edição manda a condição de pagamento e a observação no 1º AlterarPedidoVenda, ANTES da fase de itens. Se o
// cabeçalho entrou e os itens falharam de forma ambígua, o PV fica divergente com o prazo NOVO no Omie. A liberação
// regravava só o `det`: `cabecalho.codigo_parcela` (de onde o cupom e o /sales/print tiram o "Prazo") e `notes` (a
// observação que o cupom imprime) ficavam os de ANTES da edição — o papel dizia "30 dias" de um PV à vista.
// Agora a liberação lê os dois do MESMO ConsultarPedido. Sem a condição de pagamento lida → recusa (não fabrica,
// não deixa a velha passar como lida). Sem a observação lida → a nota e o espelho ficam os do app: leitura sem
// `observacoes` é inconclusiva (mesma régua de `observacaoParaOmie`), não "PV sem nota".

export type ObservacaoDaReleitura =
  /** `notes` = o que o cupom imprime: a `obs_venda` relida, ou `null` quando ela é só o texto padrão da conta. */
  | { lida: true; obsVenda: string; notes: string | null }
  | { lida: false };

export type CabecalhoDaReleitura =
  | { ok: true; codigoParcela: string; observacao: ObservacaoDaReleitura }
  | { ok: false; motivo: string };

interface ConsultaDoCabecalho {
  pedido_venda_produto?: { cabecalho?: { codigo_parcela?: unknown }; observacoes?: { obs_venda?: unknown } } | null;
  cabecalho?: { codigo_parcela?: unknown };
  observacoes?: { obs_venda?: unknown };
}

/** Onde `trecho` aparece ocupando linhas inteiras de `texto` (início/fim ou cercado de quebra de linha); -1 se não. */
function posicaoEmLinhas(texto: string, trecho: string): number {
  for (let i = texto.indexOf(trecho); i >= 0; i = texto.indexOf(trecho, i + 1)) {
    const fim = i + trecho.length;
    if ((i === 0 || texto[i - 1] === "\n") && (fim === texto.length || texto[fim] === "\n")) return i;
  }
  return -1;
}

export function cabecalhoDaReleitura(input: {
  consulta: ConsultaDoCabecalho | null | undefined;
  /** Os textos padrão da conta (`padroesDaConta`, o vigente e os antigos): a criação/edição manda um deles quando o
   *  vendedor não deu observação. */
  padroesDaConta: readonly string[];
}): CabecalhoDaReleitura {
  const pv = input.consulta?.pedido_venda_produto ?? null;
  // O cabeçalho sofre o mesmo drift de shape do det: aninhado em `pedido_venda_produto` ou no topo.
  const parcelaCrua = pv?.cabecalho?.codigo_parcela ?? input.consulta?.cabecalho?.codigo_parcela;
  // Só texto: o código é "000"/"001"/"S41" — um número perderia os zeros à esquerda e viraria outra condição.
  if (typeof parcelaCrua !== "string" || parcelaCrua.trim() === "") {
    return {
      ok: false,
      motivo: "a releitura do pedido no Omie veio sem a condição de pagamento — o cupom imprimiria o prazo de antes da edição. Nada foi liberado; tente de novo em instantes.",
    };
  }
  const obsCrua = pv?.observacoes?.obs_venda ?? input.consulta?.observacoes?.obs_venda;
  let observacao: ObservacaoDaReleitura = { lida: false };
  if (typeof obsCrua === "string") {
    // Comparação tolerante a forma: o padrão da Oben tem várias linhas, e o Omie pode devolvê-lo com `\r\n` ou outro
    // espaçamento — a igualdade crua faria do recibo fiscal fixo uma "nota", impressa duas vezes no cupom.
    const forma = (t: string) => t.replace(/\r\n?/g, "\n").replace(/[ \t]+/g, " ").replace(/ ?\n ?/g, "\n").trim();
    const limpa = forma(obsCrua);
    // A criação e a edição mandam o padrão da conta quando NÃO há observação (`observacaoParaOmie`): de volta ao
    // app ele é "sem nota" (`notes` NULL), como o write-back da edição grava a limpeza.
    // Padrão + algo anexado (o código antigo anexava "Cor: …"; alguém pode ter escrito no Omie antes ou depois do
    // padrão): a nota é SÓ o que sobra — o padrão inteiro como nota imprimia o recibo fiscal duas vezes (leva 10). O
    // padrão tem de ocupar LINHAS inteiras (não se corta texto no meio da linha); o mais longo primeiro.
    const padroes = input.padroesDaConta.map(forma).filter((p) => p !== "").sort((a, b) => b.length - a.length);
    let resto: string | null = null;
    for (const p of padroes) {
      const i = posicaoEmLinhas(limpa, p);
      if (i < 0) continue;
      resto = [limpa.slice(0, i).trim(), limpa.slice(i + p.length).trim()].filter((t) => t !== "").join("\n");
      break;
    }
    const notes = resto === null ? (limpa === "" ? null : obsCrua) : resto === "" ? null : resto;
    observacao = { lida: true, obsVenda: obsCrua, notes };
  }
  return { ok: true, codigoParcela: parcelaCrua.trim(), observacao };
}

/**
 * O `omie_payload` que a liberação grava: o atual (âncora `cabecalho.codigo_cliente`, frete, etc.) com o `det`, a
 * condição de pagamento e — se lida — a observação DA RELEITURA. Puro: não muta o atual.
 */
export function payloadDaLiberacao(input: {
  atual: unknown;
  det: unknown;
  cabecalho: { codigoParcela: string; observacao: ObservacaoDaReleitura };
}): Record<string, unknown> {
  const objeto = (v: unknown): Record<string, unknown> =>
    v && typeof v === "object" && !Array.isArray(v) ? v as Record<string, unknown> : {};
  const atual = objeto(input.atual);
  const payload: Record<string, unknown> = {
    ...atual,
    det: input.det,
    cabecalho: { ...objeto(atual.cabecalho), codigo_parcela: input.cabecalho.codigoParcela },
  };
  if (input.cabecalho.observacao.lida) {
    payload.observacoes = { ...objeto(atual.observacoes), obs_venda: input.cabecalho.observacao.obsVenda };
  }
  return payload;
}

/**
 * Os argumentos NOMEADOS de `pedido_edicao_omie_resolver_com_recibo` — a ligação edge ↔ RPC num lugar só, para ser
 * PROVADA executando (leva 10, P3 da revisão da leva 9): o Deno compara esta saída com as fixtures
 * `omie-vendas-sync/fixtures/args-liberacao-*.json`, e o db/test-pedido-edicao-cabecalho.sh executa a RPC real com elas. Trocar
 * `p_notes` por `p_notes_relida` (ou mandar a obs crua como nota) fica vermelho num dos dois.
 */
export function argsDaLiberacao(input: {
  salesOrderId: string;
  token: string;
  ator: string;
  recibo: { items: unknown; itens: Array<unknown>; total: number; det: unknown };
  payloadAtual: unknown;
  cabecalho: { codigoParcela: string; observacao: ObservacaoDaReleitura };
  lidoEm: string;
}): Record<string, unknown> {
  return {
    p_sales_order_id: input.salesOrderId,
    p_token: input.token,
    p_ator: input.ator,
    p_items: input.recibo.items,
    p_itens: input.recibo.itens,
    p_total: input.recibo.total,
    // A âncora do cliente (cabecalho.codigo_cliente) e o frete ficam os do app; det, parcela e observação, os relidos.
    p_omie_payload: payloadDaLiberacao({ atual: input.payloadAtual, det: input.recibo.det, cabecalho: input.cabecalho }),
    p_omie_response: {
      descricao_status: "Divergência resolvida pela releitura do Omie",
      validated: true,
      validated_items: input.recibo.itens.length,
      releitura: true,
    },
    p_lido_em: input.lidoEm,
    // Observação não lida → a RPC mantém a nota do app (leitura inconclusiva não é "PV sem nota").
    p_notes_relida: input.cabecalho.observacao.lida,
    p_notes: input.cabecalho.observacao.lida ? input.cabecalho.observacao.notes : null,
  };
}
