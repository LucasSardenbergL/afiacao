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
//   • total = Σ quantidade × preço, por linha em centavos (como o write-back da edição).
import { construirItemsJson, precoUnitarioOmie, quantidadeOmie } from "../_shared/omie-pedido.ts";
import { descontoNaLeituraDoOmie } from "../_shared/edicao-desconto-omie.ts";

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

/** Centavos half-up via texto decimal — mesma régua de `centavos` em ./revisao-credito.ts. */
function centavosDaLinha(x: number): number {
  const [inteiro, frac] = x.toFixed(6).split(".");
  return Number(inteiro) * 100 + Number(frac.slice(0, 2)) + (Number(frac[2]) >= 5 ? 1 : 0);
}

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
  let centavos = 0;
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
    const valorTotal = centavosDaLinha(quantidade * preco) / 100;
    centavos += centavosDaLinha(quantidade * preco);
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
  return { ok: true, items, itens, total: centavos / 100, det: detPayload };
}
