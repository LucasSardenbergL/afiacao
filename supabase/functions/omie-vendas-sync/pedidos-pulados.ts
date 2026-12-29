// Pedidos que o `sync_pedidos` pula sem gravar e que antes não deixavam rastro em `fin_sync_log.results`.
// Quem lê: db/consultas/agente-pedido-sombra.sql — pedido pulado em silêncio deixa de contar como `faltou` e infla o acerto.

/** Máximo de ids guardados por execução, o mesmo das amostras de ilegível. */
export const TETO_AMOSTRA_PULADOS = 20;

export interface PedidosPulados {
  /** Sem `codigo_cliente` ou sem `codigo_pedido`: não há como gravar. */
  pedidosSemCodigo: number;
  /** `codigo_pedido`, ou o número do pedido quando é o código que falta. */
  amostraSemCodigo: Array<number | string>;
  /** Pedido sem nenhum item com código de produto (`skipped_no_items` da RPC). `null` = a RPC não informou, que não é zero. */
  pedidosSemItem: number | null;
  /** Pedidos do lote enviados sem item, quando a RPC pulou algum. */
  amostraSemItem: number[];
}

export function puladosZerados(): PedidosPulados {
  return { pedidosSemCodigo: 0, amostraSemCodigo: [], pedidosSemItem: 0, amostraSemItem: [] };
}

export function contarSemCodigo(acc: PedidosPulados, codigoPedido: unknown, numeroPedido: unknown): void {
  acc.pedidosSemCodigo++;
  const id = codigoPedido || numeroPedido;
  if ((typeof id === "number" || typeof id === "string") && acc.amostraSemCodigo.length < TETO_AMOSTRA_PULADOS) acc.amostraSemCodigo.push(id);
}

/** Soma o `skipped_no_items` da resposta da RPC. Resposta sem o número deixa o total `null`, e ele não volta a ser número. */
export function contarSemItem(
  acc: PedidosPulados,
  respostaRpc: unknown,
  lote: ReadonlyArray<Record<string, unknown>>,
): void {
  const n = (respostaRpc as { skipped_no_items?: unknown } | null | undefined)?.skipped_no_items;
  if (typeof n !== "number" || !Number.isInteger(n) || n < 0) {
    acc.pedidosSemItem = null;
    return;
  }
  if (acc.pedidosSemItem !== null) acc.pedidosSemItem += n;
  if (n === 0) return;
  for (const p of lote) {
    if (acc.amostraSemItem.length >= TETO_AMOSTRA_PULADOS) break;
    if (Array.isArray(p.itens) && p.itens.length === 0 && typeof p.omie_pedido_id === "number") acc.amostraSemItem.push(p.omie_pedido_id);
  }
}
