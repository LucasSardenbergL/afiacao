// 2.2 · PR-B3 — trava da REIMPRESSÃO por conta: pedido com recibo que não confirmou (ou divergiu) não sai como cupom
// de pedido confirmado. A linha de `sales_orders`/`orders` guarda os itens do CARRINHO; só o recibo `confirmada` (valor
// do ERP = total congelado, em centavos) prova que o ERP tem aquilo. Sem a trava, a reimpressão juntaria as linhas do
// carrinho com o total que o ERP gravou (o `confirmar_recibo` escreve o total do ERP também na `despachada` — B1b).
//
// Gate do front desligado → nem consulta (o legado não muda: nenhum recibo existe em prod e nenhuma leitura nova).
// Gate ligado e a leitura falha → recusa TODOS (fail-closed: sem saber, não se imprime "confirmado").
import { reciboPorContaNoFront } from '@/lib/pedido/recibo-por-conta-gate';
import { centavosDoValor } from '@/lib/pedido/centavos';
import type { SubmitClient } from '@/services/orderSubmission/types';

export interface ReciboDoCupom {
  sales_order_id: string | null;
  os_order_id: string | null;
  seq: number | null;
  estado: string | null;
  valor_observado: number | string | null;
  total_enviado: number | string | null;
  total_completo: boolean | null;
}

export const MOTIVO_RECIBO_NAO_LIDO =
  'Não consegui conferir o recibo deste pedido no servidor — o cupom não sai como confirmado. Tente de novo em instantes.';

function centavos(v: number | string | null): number {
  if (v === null || v === undefined || v === '') return Number.NaN;
  const n = Number(v);
  return Number.isFinite(n) ? centavosDoValor(n) : Number.NaN;
}

/** Motivo para NÃO imprimir, pelo recibo de MAIOR seq do pedido; `null` = pode (sem recibo = legado, ou confirmado).
 *  OS com serviço a orçar (`total_completo` false) imprime como no legado — o cupom mostra "a orçar". */
export function motivoReciboDoCupom(recibos: ReadonlyArray<ReciboDoCupom>): string | null {
  if (recibos.length === 0) return null;
  const ultimo = [...recibos].sort((a, b) => (b.seq ?? 0) - (a.seq ?? 0))[0];
  if (ultimo.estado === 'confirmada') {
    const erp = centavos(ultimo.valor_observado);
    const congelado = centavos(ultimo.total_enviado);
    if (ultimo.total_completo === true && Number.isSafeInteger(erp) && erp === congelado) return null;
    return 'O valor do Omie não confere com este pedido — confira no Omie antes de imprimir.';
  }
  if (ultimo.estado === 'despachada' && ultimo.os_order_id && ultimo.total_completo === false) return null;
  if (ultimo.estado === 'divergente') {
    return 'Este pedido está no Omie com itens ou valor diferentes — o cupom não sai como confirmado. Confira no Omie.';
  }
  return 'Este pedido ainda não foi confirmado no Omie — o cupom não sai como confirmado.';
}

const TAMANHO_FATIA = 50;
const TETO_POSTGREST = 1000;

/** Motivo por id (de `sales_orders` ou da OS em `orders`). Ids sem recibo ficam fora do mapa. */
export async function travasReciboDoCupom(
  supabase: SubmitClient,
  ids: ReadonlyArray<string>,
): Promise<Map<string, string>> {
  const travas = new Map<string, string>();
  if (!reciboPorContaNoFront() || ids.length === 0) return travas;
  const colunas = 'sales_order_id, os_order_id, seq, estado, valor_observado, total_enviado, total_completo';
  try {
    // Fatias de ids: lote grande estouraria a URL do `.in()`; fatia que bate o teto de linhas do PostgREST
    // não é lida por inteiro → recusa (fail-closed), nunca "sem recibo".
    const lidos: ReciboDoCupom[] = [];
    for (let i = 0; i < ids.length; i += TAMANHO_FATIA) {
      const fatia = ids.slice(i, i + TAMANHO_FATIA);
      const [pv, os] = await Promise.all([
        supabase.from('pedido_recibo_conta').select(colunas).in('sales_order_id', fatia),
        supabase.from('pedido_recibo_conta').select(colunas).in('os_order_id', fatia),
      ]);
      if (pv.error || os.error) throw pv.error ?? os.error;
      for (const d of [pv.data, os.data]) {
        if (!Array.isArray(d) || d.length >= TETO_POSTGREST) throw new Error('recibos não lidos por inteiro');
        lidos.push(...(d as ReciboDoCupom[]));
      }
    }
    const porId = new Map<string, ReciboDoCupom[]>();
    for (const r of lidos) {
      const id = r.sales_order_id ?? r.os_order_id;
      if (!id) continue;
      porId.set(id, [...(porId.get(id) ?? []), r]);
    }
    for (const [id, recibos] of porId) {
      const motivo = motivoReciboDoCupom(recibos);
      if (motivo) travas.set(id, motivo);
    }
  } catch {
    for (const id of ids) travas.set(id, MOTIVO_RECIBO_NAO_LIDO);
  }
  return travas;
}
