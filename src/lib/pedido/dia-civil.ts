// Dia civil de um pedido (sales_orders/orders.created_at) — DOIS regimes coexistem:
// - sync Omie (omie-vendas-sync sync_pedidos): created_at é data PURA gravada como
//   meia-noite/meio-dia UTC (o Omie não fornece hora) → o dia civil correto é o dia UTC;
// - wizard/app: created_at real (now() do banco) → o dia civil é o dia de SÃO PAULO.
// O dia do pedido é SEMPRE o de São Paulo, nunca o do navegador (leva 6 /sales/print, P2-A): o cupom
// que esta folha imprime já sai no relógio de SP (`formatarDataPedido`), e um navegador fora de SP
// listava o pedido de 22:30 do dia 28 no dia 29 como "manhã" enquanto o cupom dizia 28/11 22:30.
// A QUERY usa a união das duas janelas (UTC e SP) e o pertencimento ao dia é re-decidido
// client-side por regime, com o MESMO critério de `diaDoPedido` (o agrupamento de /sales).
import { format } from 'date-fns';
import { spDayRangeUtc } from '@/lib/time/sp-day';
import { diaDoPedido, horaDoPedido } from './data-pedido';

/**
 * O dia (`yyyy-MM-dd`) que o seletor de data escolheu. O calendário do seletor devolve a meia-noite
 * LOCAL do dia clicado — os campos locais do Date são o dia escolhido, em qualquer fuso.
 */
export function diaDoSeletor(dataSelecionada: Date): string {
  return format(dataSelecionada, 'yyyy-MM-dd');
}

/** O inverso de `diaDoSeletor`: o Date que o seletor mostra para o dia `yyyy-MM-dd` (ex.: `hojeSP()`). */
export function dataDoSeletor(dia: string): Date {
  const [a, m, d] = dia.split('-').map(Number);
  return new Date(a, m - 1, d);
}

/**
 * Janela [inicio, fim] pra query de created_at: união do dia civil de SP com o dia civil UTC do
 * `dia` (`yyyy-MM-dd`). Mais larga que cada regime sozinho — pode incluir pedidos de dias vizinhos;
 * quem decide o dia é `pedidoNoDiaCivil` (client-side). Independe do fuso do navegador.
 */
export function janelaQueryDiaCivil(dia: string): { inicioIso: string; fimIso: string } {
  const inicioUtc = new Date(`${dia}T00:00:00.000Z`).getTime();
  if (Number.isNaN(inicioUtc)) throw new RangeError(`janelaQueryDiaCivil: dia inválido (${dia})`);
  const fimUtc = new Date(`${dia}T23:59:59.999Z`).getTime();
  // 12:00Z é 09:00 em SP: o dia de SP desse instante é o próprio `dia`.
  const sp = spDayRangeUtc(new Date(`${dia}T12:00:00.000Z`));
  const inicioSp = new Date(sp.startUtc).getTime();
  const fimSp = new Date(sp.endUtc).getTime() - 1; // endUtc é exclusivo; a query usa `.lte`
  return {
    inicioIso: new Date(Math.min(inicioSp, inicioUtc)).toISOString(),
    fimIso: new Date(Math.max(fimSp, fimUtc)).toISOString(),
  };
}

/**
 * O pedido pertence ao `dia` (`yyyy-MM-dd`)? Data-pura (sync) compara o calendário UTC; timestamp
 * real (wizard) compara o calendário de SÃO PAULO. Cada pedido pertence a exatamente UM dia — é o
 * que evita duplicação na borda entre dias adjacentes quando a janela de query (união) se sobrepõe.
 */
export function pedidoNoDiaCivil(createdAt: string, dia: string): boolean {
  return diaDoPedido(createdAt) === dia;
}

/**
 * Hora pra exibição em lista, no relógio de SP: data-pura não tem hora real (HH:mm fabricaria
 * "21:00") → "—"; data inválida → "—".
 */
export function horaExibicaoPedido(createdAt: string): string {
  return horaDoPedido(createdAt) ?? '—';
}
