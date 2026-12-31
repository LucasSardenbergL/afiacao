// Pedidos que o `sync_pedidos` pula sem gravar e que antes não deixavam rastro em `fin_sync_log.results`.
// Quem lê: db/consultas/agente-pedido-sombra.sql — pedido pulado em silêncio deixa de contar como `faltou` e infla o acerto.

/** Máximo de ids guardados por execução, o mesmo das amostras de ilegível. */
export const TETO_AMOSTRA_PULADOS = 20;

export interface PedidosPulados {
  /** Sem `codigo_cliente` ou sem `codigo_pedido`: não há como gravar. */
  pedidosSemCodigo: number;
  /** `codigo_pedido`, ou o número do pedido quando é o código que falta. */
  amostraSemCodigo: Array<number | string>;
  /** Pedido gravado sem um item, porque o item veio sem código de produto (os outros itens entraram). */
  pedidosItemSemCodigo: number;
  amostraItemSemCodigo: number[];
  /** Pedido sem nenhum item com código de produto (`skipped_no_items` da RPC). `null` = a RPC não informou, que não é zero. */
  pedidosSemItem: number | null;
  /** CANDIDATOS: pedidos do lote enviados sem item quando a RPC pulou algum. Ela não diz quais; os já completos entram junto. */
  amostraSemItem: number[];
  /** Pedido já gravado, sem itens, que a RPC recusou completar porque total ou cliente diverge (`divergence`). `null` = idem. */
  pedidosDivergentes: number | null;
  amostraDivergentes: Array<number | string>;
}

export function puladosZerados(): PedidosPulados {
  return {
    pedidosSemCodigo: 0, amostraSemCodigo: [], pedidosItemSemCodigo: 0, amostraItemSemCodigo: [],
    pedidosSemItem: 0, amostraSemItem: [], pedidosDivergentes: 0, amostraDivergentes: [],
  };
}

function amostrar<T>(amostra: T[], id: T): void {
  if (amostra.length < TETO_AMOSTRA_PULADOS) amostra.push(id);
}

export function contarSemCodigo(acc: PedidosPulados, codigoPedido: unknown, numeroPedido: unknown): void {
  acc.pedidosSemCodigo++;
  const id = codigoPedido || numeroPedido;
  if (typeof id === "number" || typeof id === "string") amostrar(acc.amostraSemCodigo, id);
}

/** `lidos` = itens que vieram do Omie; `aproveitados` = os que têm código. Zero aproveitado é `pedidosSemItem`, que a RPC conta. */
export function contarItemSemCodigo(acc: PedidosPulados, codigoPedido: number, lidos: number, aproveitados: number): void {
  if (aproveitados === 0 || aproveitados >= lidos) return;
  acc.pedidosItemSemCodigo++;
  amostrar(acc.amostraItemSemCodigo, codigoPedido);
}

/** Soma o que a RPC pulou no lote. Resposta sem o número deixa o total `null`, e ele não volta a ser número. */
export function contarPuladosDaRpc(
  acc: PedidosPulados,
  respostaRpc: unknown,
  lote: ReadonlyArray<Record<string, unknown>>,
): void {
  const r = respostaRpc as { skipped_no_items?: unknown; divergence?: unknown } | null | undefined;
  const n = r?.skipped_no_items;
  if (typeof n !== "number" || !Number.isInteger(n) || n < 0) {
    acc.pedidosSemItem = null;
  } else {
    if (acc.pedidosSemItem !== null) acc.pedidosSemItem += n;
    if (n > 0) {
      for (const p of lote) {
        if (Array.isArray(p.itens) && p.itens.length === 0 && typeof p.omie_pedido_id === "number") amostrar(acc.amostraSemItem, p.omie_pedido_id);
      }
    }
  }
  const divs = r?.divergence;
  if (!Array.isArray(divs)) {
    acc.pedidosDivergentes = null;
    return;
  }
  if (acc.pedidosDivergentes !== null) acc.pedidosDivergentes += divs.length;
  for (const d of divs) {
    const id = (d as { codigo_pedido?: unknown } | null)?.codigo_pedido;
    if (typeof id === "number" || typeof id === "string") amostrar(acc.amostraDivergentes, id);
  }
}
