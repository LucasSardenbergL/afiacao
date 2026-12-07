// 2.2 · PR-B3 — linhas do recibo por conta montadas A PARTIR do MESMO objeto que vai à edge.
//
// O `preparar_envio` congela as linhas e a edge recusa o envio se o corpo não for o recibo
// (`itensConferemComRecibo` no PV — código, quantidade, unitário E cor; `itensOsConferemComRecibo` na OS — código ou
// descrição do avulso, quantidade e unitário). Montar as linhas de outra fonte (o carrinho) abriria um 2º caminho que
// pode divergir do corpo; aqui cada linha nasce do item do corpo, e a paridade com a edge é testada pelo comportamento
// (o comparador REAL da edge aceita o par corpo × linhas).

export type ContaRecibo = 'oben' | 'colacor' | 'afiacao';

/** Linha como `private.recibo_linha_canonica` a recebe (o SQL canoniza e confere). */
export interface LinhaReciboEnvio {
  codigo: string | null;
  descricao: string | null;
  quantidade: number;
  /** `null` = serviço A ORÇAR (ausente ≠ zero: 0 é gratuidade explícita). PV sempre > 0. */
  unitario: number | null;
  /** R$ da LINHA. O Novo Pedido não dá desconto de linha hoje: 0 explícito. */
  desconto: number;
  cor: string | null;
  x: Record<string, string>;
}

/** O item do PV como vai no corpo do `criar_pedido`. */
export interface ItemPvCorpo {
  omie_codigo_produto: number;
  quantidade: number;
  valor_unitario: number;
  descricao?: string;
  tint_cor_id?: string;
  tint_nome_cor?: string;
}

/** O item da OS como vai no `orderData.items` do `sync_order`. */
export interface ItemOsCorpo {
  category: string;
  quantity: number;
  omie_codigo_servico?: number;
  unitPrice: number | null;
}

/** Espelho de `omie-vendas-sync/o-que-vai-ao-omie.ts` (paridade de comportamento no teste). Embalagem lida da descrição ("… QT", "… GL", "… LT", "… 405ML"); '' quando não há. */
function embalagemDaDescricao(descricao: string | null | undefined): string {
  const d = (descricao || "").toUpperCase();
  if (d.includes(" QT") || d.endsWith("QT")) return "QT";
  if (d.includes(" GL") || d.endsWith("GL")) return "GL";
  if (d.includes(" LT") || d.endsWith("LT")) return "LT";
  const ml = d.match(/(\d+(?:[.,]\d+)?)\s*ML\b/);
  return ml ? ml[1].replace(",", ".") + "ML" : "";
}

/** "Cor: <id> - <nome>[ - <emb>]" do item tintométrico; null quando o item não tem cor. */
export function rotuloCorItem(item: ItemComCor): string | null {
  const id = item.tint_cor_id?.trim();
  const nome = item.tint_nome_cor?.trim();
  if (!id || !nome) return null;
  const corLabel = nome.toUpperCase().includes(id.toUpperCase()) ? nome : `${id} - ${nome}`;
  const emb = embalagemDaDescricao(item.descricao);
  return `Cor: ${corLabel}${emb ? ` - ${emb}` : ""}`;
}

interface ItemComCor {
  tint_cor_id?: string | null;
  tint_nome_cor?: string | null;
  descricao?: string | null;
}

/** Linhas do PV a partir dos itens do corpo. A cor congelada é a que a edge vai mandar ao `obs_item`, e o `x` leva os
 *  campos de que a edge remonta o item (`itensPvDoRecibo`): descrição e cor, só quando estão no corpo. */
export function linhasDoPv(itens: ReadonlyArray<ItemPvCorpo>): LinhaReciboEnvio[] {
  return itens.map((i) => {
    const x: Record<string, string> = {};
    if (typeof i.descricao === 'string') x.descricao = i.descricao;
    if (typeof i.tint_cor_id === 'string') x.tint_cor_id = i.tint_cor_id;
    if (typeof i.tint_nome_cor === 'string') x.tint_nome_cor = i.tint_nome_cor;
    return {
      codigo: String(i.omie_codigo_produto),
      descricao: null,
      quantidade: i.quantidade,
      unitario: i.valor_unitario,
      desconto: 0,
      cor: rotuloCorItem(i),
      x,
    };
  });
}

/** Linhas da OS a partir dos itens do corpo: serviço com código compara pelo código, avulso pela descrição — o mesmo
 *  critério de `chaveDoItem` da edge (`omie_codigo_servico` número > 0). */
export function linhasDaOs(itens: ReadonlyArray<ItemOsCorpo>): LinhaReciboEnvio[] {
  return itens.map((i) => {
    const comCodigo = typeof i.omie_codigo_servico === 'number' && i.omie_codigo_servico > 0;
    return {
      codigo: comCodigo ? String(i.omie_codigo_servico) : null,
      descricao: comCodigo ? null : String(i.category ?? ''),
      quantidade: i.quantity,
      unitario: i.unitPrice,
      desconto: 0,
      cor: null,
      x: {},
    };
  });
}

/** Preço do serviço NO RECIBO: > 0 é o preço; o resto ("a orçar", 0 de input vazio, null) é desconhecido. O legado
 *  manda `price || 0` (submitOrder: a orçar vira 0 no payload); no recibo 0 seria gratuidade e a edge recusaria o par
 *  item 0 × linha a orçar — por isso a orçar fica `null` ANTES de virar 0 (desenho v2, `submitOrder.ts:690`). */
export function precoDoServicoNoRecibo(preco: number | null | undefined): number | null {
  return typeof preco === 'number' && Number.isFinite(preco) && preco > 0 ? preco : null;
}
