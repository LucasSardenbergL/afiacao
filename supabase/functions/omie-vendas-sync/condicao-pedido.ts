// CONDIÇÃO DE PAGAMENTO de cada pedido importado do Omie (/sales leva 10).
//
// O cupom do /sales e o /sales/print liam o prazo só de `omie_payload.cabecalho.codigo_parcela`, e o pedido
// IMPORTADO nunca teve payload: em prod (2026-12-01) os 513 pedidos ativos de 30 dias saíam sem "Prazo", iguais a um
// pedido à vista. O `ListarPedidos` traz, por pedido, `cabecalho.codigo_parcela` (string: "A28", "000", "S41"…) e
// `cabecalho.qtde_parcelas` (int) — medido em 167/167 pedidos de 20/11–01/12, nas duas contas. Este módulo extrai o
// trio e monta o lote para o escritor único `sales_orders_registrar_condicao_omie` (migration 20261201223200), que
// casa só o pedido IMPORTADO da conta.
//
// Ausente ≠ chute (molde do ./vendedor-pedido.ts):
//   • pedido sem `cabecalho` (bloco inteiro ausente) → fora do lote: "não lido" fica NULL em `condicao_lida_em`;
//   • `codigo_parcela` ausente/null → `codigo_parcela: null` ("lido, Omie sem condição"); a RPC nunca apaga um código
//     já conhecido com esse null;
//   • `codigo_parcela` ILEGÍVEL (não-texto, vazio, > 20 caracteres) → fora do lote e contado em `ilegiveis`: gravar
//     "sem condição" seria fabricar, e mandar cru faria a RPC recusar o lote INTEIRO (22023) — o backfill pararia na
//     mesma página para sempre (revisão Fable do desenho, 2026-12-01);
//   • `qtde_parcelas` ilegível com código legível → `qtde_parcelas: null` (o código, que é o que o cupom imprime,
//     não cai por causa da quantidade).
//
// Separado do index.ts para ser testável no Deno sem o resto da edge (condicao-pedido_test.ts).

/** Marca ASCII estável do ramo de falha do escritor — o log e o teste casam por ela. */
export const MARCA_CONDICAO_FALHOU = "CONDICAO_REGISTRO_FALHOU";

export interface PedidoComCondicao {
  cabecalho?: { codigo_pedido?: unknown; codigo_parcela?: unknown; qtde_parcelas?: unknown } | null;
}

export interface CondicaoDoPedido {
  codigo_pedido: number;
  codigo_parcela: string | null;
  qtde_parcelas: number | null;
}

/** Inteiro positivo seguro (número ou string só de dígitos); qualquer outra coisa → null. */
function inteiroPositivo(v: unknown): number | null {
  let n: number;
  if (typeof v === "number") n = v;
  else if (typeof v === "string" && /^\d+$/.test(v.trim())) n = Number(v.trim());
  else return null;
  return Number.isSafeInteger(n) && n > 0 ? n : null;
}

/** Quantidade de parcelas 0..99 (número inteiro ou string só de dígitos); qualquer outra coisa → null. */
function quantidade(v: unknown): number | null {
  let n: number;
  if (typeof v === "number") n = v;
  else if (typeof v === "string" && /^\d+$/.test(v.trim())) n = Number(v.trim());
  else return null;
  return Number.isInteger(n) && n >= 0 && n <= 99 ? n : null;
}

/**
 * O trio do pedido; `"ilegivel"` quando o código veio num formato que não se pode gravar nem como "sem condição";
 * `null` quando ele não pode entrar no lote (sem código de pedido ou cabeçalho não lido).
 */
export function extrairCondicaoDoPedido(p: PedidoComCondicao): CondicaoDoPedido | "ilegivel" | null {
  const cab = p?.cabecalho;
  if (cab === undefined || cab === null || typeof cab !== "object") return null;
  const codigo = inteiroPositivo(cab.codigo_pedido);
  if (codigo === null) return null;
  const cru = cab.codigo_parcela;
  if (cru === undefined || cru === null) return { codigo_pedido: codigo, codigo_parcela: null, qtde_parcelas: null };
  // Só texto: o código é "000"/"S41" — número perderia os zeros à esquerda e viraria outra condição.
  if (typeof cru !== "string") return "ilegivel";
  const aparado = cru.trim();
  if (aparado === "" || aparado.length > 20) return "ilegivel";
  return { codigo_pedido: codigo, codigo_parcela: aparado, qtde_parcelas: quantidade(cab.qtde_parcelas) };
}

/**
 * Lote de uma página: um elemento por pedido. O mesmo pedido repetido na página com condições DIFERENTES sai do lote
 * (a RPC recusaria o lote inteiro por duplicado, e escolher uma seria chute) — conta em `ambiguos`.
 */
export function montarLoteCondicao(pedidos: PedidoComCondicao[]): {
  lote: CondicaoDoPedido[];
  naoLidos: number;
  ilegiveis: number;
  ambiguos: number;
} {
  const porPedido = new Map<number, CondicaoDoPedido | "ambiguo">();
  let naoLidos = 0;
  let ilegiveis = 0;
  for (const p of pedidos) {
    const c = extrairCondicaoDoPedido(p);
    if (c === null) { naoLidos++; continue; }
    if (c === "ilegivel") { ilegiveis++; continue; }
    const ja = porPedido.get(c.codigo_pedido);
    if (ja === undefined) porPedido.set(c.codigo_pedido, c);
    else if (ja !== "ambiguo" && (ja.codigo_parcela !== c.codigo_parcela || ja.qtde_parcelas !== c.qtde_parcelas)) {
      porPedido.set(c.codigo_pedido, "ambiguo");
    }
  }
  const lote: CondicaoDoPedido[] = [];
  let ambiguos = 0;
  for (const c of porPedido.values()) {
    if (c === "ambiguo") ambiguos++;
    else lote.push(c);
  }
  return { lote, naoLidos, ilegiveis, ambiguos };
}

/** Resposta do escritor `sales_orders_registrar_condicao_omie`. */
interface ResultadoRegistroCondicao {
  recebidos: number;
  casados: number;
  atualizados: number;
  fora_do_banco: number;
}

/** Acumulador por run — vai para o corpo da resposta e para o `fin_sync_log`. */
export interface ContadoresCondicao {
  condicao_lidos: number;
  condicao_atualizados: number;
  condicao_nao_lidos: number;
  condicao_ilegiveis: number;
  condicao_ambiguos: number;
  condicao_falhas: number;
}

export function contadoresCondicaoZerados(): ContadoresCondicao {
  return {
    condicao_lidos: 0,
    condicao_atualizados: 0,
    condicao_nao_lidos: 0,
    condicao_ilegiveis: 0,
    condicao_ambiguos: 0,
    condicao_falhas: 0,
  };
}

/**
 * O cliente Supabase (ou um dublê no teste). O nome da RPC fica LITERAL aqui dentro — não chega por parâmetro — para
 * o `preflight:rpcs` enxergá-lo (nome vindo de fora é indireção).
 */
interface ClienteRpc {
  rpc(
    fn: "sales_orders_registrar_condicao_omie",
    args: { p_account: string; p_pedidos: CondicaoDoPedido[] },
  ): PromiseLike<{ data: unknown; error: { message: string } | null }>;
}

/**
 * Registra a condição de UMA página. Falha do escritor NÃO derruba o import do pedido (o pedido é dinheiro; a condição
 * é o que o cupom imprime) — mas fica LEGÍVEL: conta em `condicao_falhas`, que vai para a resposta e o `fin_sync_log`,
 * e loga com a marca. A próxima leitura do mesmo pedido (2h depois, por 5 dias; ou o backfill) refaz — idempotente.
 */
export async function registrarCondicoesDaPagina(
  cliente: ClienteRpc,
  account: string,
  pedidos: PedidoComCondicao[],
  acc: ContadoresCondicao,
  log: (msg: string) => void = console.error,
): Promise<void> {
  const { lote, naoLidos, ilegiveis, ambiguos } = montarLoteCondicao(pedidos);
  acc.condicao_nao_lidos += naoLidos;
  acc.condicao_ilegiveis += ilegiveis;
  acc.condicao_ambiguos += ambiguos;
  if (lote.length === 0) return;
  const { data, error } = await cliente.rpc("sales_orders_registrar_condicao_omie", {
    p_account: account,
    p_pedidos: lote,
  });
  if (error || !data) {
    acc.condicao_falhas += lote.length;
    log(`[sync_pedidos][${account}] ${MARCA_CONDICAO_FALHOU}: ${lote.length} pedido(s) — ${error?.message ?? "resposta vazia"}`);
    return;
  }
  const r = data as ResultadoRegistroCondicao;
  acc.condicao_lidos += r.casados ?? 0;
  acc.condicao_atualizados += r.atualizados ?? 0;
}
