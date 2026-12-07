// 2.2 · PR-B3 — a linha da OS DE RECIBO na tela do cliente (`OrderDetail`). O registro local do recibo grava em
// `orders.items[].desconto` o R$ da LINHA (contrato do B2) e em `orders.total` o líquido observado no ERP. Sem isto a
// tela mostrava "q × unitário" bruto ao lado de um total líquido — as linhas não somavam o total.
//
// Fronteira (lição do B2): o `desconto` só vale em OS de RECIBO — sem recibo, `orders.items` vem do corpo do envio
// legado e o titular pode reescrevê-lo. Quem diz "é de recibo" é `omie_ordens_servico.recibo_id` (o cliente lê o
// espelho da própria OS); e no recibo o `orders.items` é protegido pelo trigger do B4-pré. Gate do front desligado →
// nem consulta: a tela segue a de sempre.
import { centavosDaLinhaExata, descontoCabeNaLinha } from './centavos';
import { reciboPorContaNoFront } from './recibo-por-conta-gate';

export { reciboPorContaNoFront };

/** O desconto do item cru, só número finito ≥ 0; o resto (ausente, texto, negativo) → `undefined` = não mostra. */
export function descontoDoItemDeRecibo(item: Record<string, unknown>): number | undefined {
  const d = item.desconto;
  return typeof d === 'number' && Number.isFinite(d) && d >= 0 ? d : undefined;
}

/** Líquido da linha em R$ pela régua exata (centavos da linha); ilegível ou desconto > linha → `null` ("—"). */
export function liquidoDaLinhaOsRecibo(quantidade: number | undefined, unitario: number | undefined, desconto: number): number | null {
  if (quantidade === undefined || unitario === undefined) return null;
  if (!descontoCabeNaLinha(quantidade, unitario, desconto)) return null;
  const c = centavosDaLinhaExata(quantidade, unitario, desconto);
  return Number.isSafeInteger(c) && c >= 0 ? c / 100 : null;
}
