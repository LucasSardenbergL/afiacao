// Trava da compra em dobro: reenviar um pedido em `falha_envio` cujos itens já estão em pedido mais novo.
// A regra mora no banco (RPC `reposicao_falha_recomprada`, a mesma da tela); aqui só se lê a resposta, fail-CLOSED.

export type VereditoRecompra =
  | { tipo: "livre" }
  | { tipo: "recomprado"; pedidosNovos: number[]; skus: string[] }
  | { tipo: "nao_conferido"; motivo: string };

/** "Livre" só com a linha DESTE pedido dizendo `bloqueado: false`; qualquer outra resposta não prova nada. */
export function lerRecompra(pedidoId: number, linhas: unknown): VereditoRecompra {
  if (!Array.isArray(linhas)) return { tipo: "nao_conferido", motivo: "resposta fora do formato" };
  const linha = linhas.find((l) => Number(l?.pedido_id) === pedidoId);
  if (!linha) return { tipo: "nao_conferido", motivo: "o pedido não veio na resposta" };
  if (linha.bloqueado === false) return { tipo: "livre" };
  if (linha.bloqueado !== true) return { tipo: "nao_conferido", motivo: "resposta sem o campo bloqueado" };
  return {
    tipo: "recomprado",
    pedidosNovos: Array.isArray(linha.pedidos_novos) ? linha.pedidos_novos.map(Number) : [],
    skus: Array.isArray(linha.skus) ? linha.skus.map(String) : [],
  };
}

export const listarPedidos = (ids: readonly number[]): string => ids.map((n) => `#${n}`).join(", ") || "mais novo";

export function mensagemRecomprado(pedidosNovos: readonly number[], skus: readonly string[]): string {
  return `Já recomprado no pedido ${listarPedidos(pedidosNovos)} (SKU ${skus.join(", ") || "?"}). Nada foi enviado: reenviar compraria em dobro. ` +
    `Cancele este pedido; o que ainda faltar volta no próximo ciclo.`;
}
