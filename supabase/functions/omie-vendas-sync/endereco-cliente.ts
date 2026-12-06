// Endereço/telefone do cliente só para pedido NOVO.
//
// `customer_address`/`customer_phone` só entram no INSERT do pai em `criar_pedidos_com_itens`
// (`ON CONFLICT … DO NOTHING`): para pedido que já existe, a RPC descarta o valor. O sync incremental
// relê 6 dias de pedidos a cada 2h, quase todos já gravados (05/12/2026: 156 lidos, 0 novos), e ainda
// assim fazia um `ConsultarCliente` no Omie por cliente da página, a cada run. A duração da run da Oben
// cresceu linear com o volume da janela (~0,8 s por pedido) até passar de 150 s em dezembro e a pág 4
// esbarrar no picking (alertas 801/802).

interface PedidoComCliente {
  cabecalho?: { codigo_cliente?: number | null; codigo_pedido?: number | null } | null;
}

/** O hash determinístico do pai importado — o mesmo que o sync grava e a RPC usa no ON CONFLICT. */
function hashDoPedido(account: string, codigoPedido: number): string {
  return `omie_${account}_${codigoPedido}`;
}

/** Hashes dos pais da página, sem repetição, na ordem em que aparecem. */
export function hashesDaPagina(account: string, pedidos: PedidoComCliente[]): string[] {
  const vistos = new Set<string>();
  for (const p of pedidos) {
    const pid = p.cabecalho?.codigo_pedido;
    if (pid) vistos.add(hashDoPedido(account, pid));
  }
  return [...vistos];
}

/**
 * Clientes cujo endereço vale consultar: os que têm ao menos um pedido da página que AINDA NÃO
 * existe no banco, e para os quais `precisa(c)` (sem endereço em cache, cliente resolvido).
 *
 * `hashesExistentes = null` quer dizer "não sei quais existem" (a leitura falhou): consulta todos,
 * o comportamento de antes. O custo é só tempo, nunca dado perdido.
 */
export function clientesParaConsultarEndereco(
  account: string,
  pedidos: PedidoComCliente[],
  hashesExistentes: ReadonlySet<string> | null,
  precisa: (codigoCliente: number) => boolean,
): number[] {
  const clientes = new Set<number>();
  for (const p of pedidos) {
    const c = p.cabecalho?.codigo_cliente;
    const pid = p.cabecalho?.codigo_pedido;
    if (!c || !pid) continue;
    if (hashesExistentes?.has(hashDoPedido(account, pid))) continue;
    if (precisa(c)) clientes.add(c);
  }
  return [...clientes];
}
