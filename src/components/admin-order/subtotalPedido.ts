import type { OrderItem } from './types';

/** Valor da linha no recálculo do admin: preço digitado × quantidade − o DESCONTO em reais que o recibo confirmou
 *  (`orders.items[].desconto`, gravado pela edge omie-sync na OS por recibo). Sem o desconto, R$ 30 − R$ 1 voltava a
 *  R$ 30 no 1º "salvar" (Codex r2 #6 do PR-A2 do 2.2). Item legado não tem `desconto` e soma como sempre somou.
 *  Desconto maior que a linha não gera valor negativo: a linha fica em 0. */
export function valorDaLinha(preco: number, item: Pick<OrderItem, 'quantity' | 'desconto'>): number {
  const bruto = preco * (item.quantity || 1);
  const desconto = Number(item.desconto);
  if (!Number.isFinite(desconto) || desconto <= 0) return bruto;
  return Math.max(0, Math.round((bruto - desconto) * 100) / 100);
}

export function subtotalDosItens(itens: Array<Pick<OrderItem, 'quantity' | 'desconto'>>, precos: number[]): number {
  return itens.reduce((soma, item, i) => soma + valorDaLinha(precos[i] || 0, item), 0);
}
