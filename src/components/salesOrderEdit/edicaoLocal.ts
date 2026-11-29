// O que a edição grava num pedido do app que ainda NÃO tem PV no Omie (rascunho/orçamento).
// Antes o UPDATE gravava `subtotal` e `total` com o MESMO número: qualquer desconto ou frete do
// cabeçalho se perdia — inclusive ao salvar só uma observação (revisão Codex+Fable 2026-11-25, P0-5).
import type { OrderItem } from './types';

/** Campos do item que definem o pedido (o resto — `valor_total` recalculado, ids de UI — não muda o
 *  que se vende). Ordem incluída: reordenar não é "mesmos itens" para o jsonb que o Omie recebe. */
function chaveDoItem(i: OrderItem): string {
  return JSON.stringify([
    i.product_id ?? null,
    i.omie_codigo_produto ?? null,
    i.quantidade ?? null,
    i.valor_unitario ?? null,
    i.tint_cor_id ?? null,
    i.tint_formula_id ?? null,
    i.tint_price_source ?? null,
  ]);
}

export function mesmosItens(a: readonly OrderItem[], b: readonly OrderItem[]): boolean {
  if (a.length !== b.length) return false;
  return a.every((item, i) => chaveDoItem(item) === chaveDoItem(b[i]));
}

export type PatchDosValores =
  | { ok: true; valores: { items: OrderItem[]; subtotal: number; total: number } | null }
  | { ok: false; motivo: string };

/**
 * Valores que o UPDATE local grava. `valores: null` = não tocar em items/subtotal/total (só a
 * observação/parcela mudou). Itens mudaram: `total = subtotal` só quando o pedido não tinha ajuste
 * de cabeçalho; COM ajuste (total ≠ subtotal), recusa — R$ 100 → R$ 90 pode ser R$ 10 fixos ou 10%,
 * e escolher uma das leituras seria fabricar o líquido (Codex 2026-11-26). Medido em 2026-11-26: os
 * 2 pedidos sem PV da prod têm total = subtotal.
 */
export function valoresDaEdicaoLocal(input: {
  itensOriginais: readonly OrderItem[];
  itensNovos: OrderItem[];
  subtotalOriginal: number | null | undefined;
  totalOriginal: number | null | undefined;
  subtotalNovo: number | null;
}): PatchDosValores {
  if (mesmosItens(input.itensOriginais, input.itensNovos)) return { ok: true, valores: null };
  if (input.subtotalNovo === null || !Number.isFinite(input.subtotalNovo)) {
    return { ok: false, motivo: 'Não consegui calcular o total do pedido. Confira preço e quantidade dos itens.' };
  }
  const sub = Number(input.subtotalOriginal);
  const tot = Number(input.totalOriginal);
  if (input.subtotalOriginal == null || input.totalOriginal == null || !Number.isFinite(sub) || !Number.isFinite(tot)) {
    return { ok: false, motivo: 'O total gravado deste pedido está ilegível — não dá para recalcular sem perder um desconto ou frete.' };
  }
  if (Math.abs(tot - sub) >= 0.005) {
    return {
      ok: false,
      motivo: 'Este pedido tem desconto ou frete no total. Mudar os itens por aqui recalcularia o valor sem saber como o ajuste foi feito — refaça o orçamento ou ajuste no envio.',
    };
  }
  return { ok: true, valores: { items: input.itensNovos, subtotal: input.subtotalNovo, total: input.subtotalNovo } };
}

export interface TotalDaTela {
  rotulo: 'Total' | 'Subtotal dos itens';
  /** `null` = não se sabe (sai "—"), nunca R$ 0,00. */
  valor: number | null;
  /** Explicação curta quando o número da tela não é o líquido do pedido. */
  nota: string | null;
}

/**
 * O que o rodapé da edição mostra (revisão /sales pós-leva 4, P2-1). Antes era SEMPRE a soma bruta dos
 * itens: num pedido com desconto ou frete no cabeçalho, a tela dizia "Total" com um número que o pedido
 * não tem. Sem mudança de itens (ou bloqueado), o líquido GRAVADO; itens mudaram e o pedido não tem
 * ajuste de cabeçalho, a soma nova É o total; com ajuste (ou total gravado ilegível), a soma é só a dos
 * itens — rotulada assim, sem inventar como o desconto/frete se recalcularia.
 */
export function totalDaTela(input: {
  bloqueado: boolean;
  itensOriginais: readonly OrderItem[];
  itensNovos: readonly OrderItem[];
  subtotalOriginal: number | null | undefined;
  totalOriginal: number | null | undefined;
  subtotalNovo: number | null;
}): TotalDaTela {
  const gravado = input.totalOriginal == null || !Number.isFinite(Number(input.totalOriginal)) ? null : Number(input.totalOriginal);
  if (input.bloqueado || mesmosItens(input.itensOriginais, input.itensNovos)) {
    return { rotulo: 'Total', valor: gravado, nota: null };
  }
  const sub = input.subtotalOriginal == null ? Number.NaN : Number(input.subtotalOriginal);
  const semAjuste = gravado !== null && Number.isFinite(sub) && Math.abs(gravado - sub) < 0.005;
  if (semAjuste) return { rotulo: 'Total', valor: input.subtotalNovo, nota: null };
  return {
    rotulo: 'Subtotal dos itens',
    valor: input.subtotalNovo,
    nota: gravado === null
      ? 'O total gravado deste pedido não se leu — a soma acima é só a dos itens.'
      : 'Sem o desconto/frete do cabeçalho do pedido — a soma acima é só a dos itens.',
  };
}

/** Base do `key` React do item: produto + cor + código (o que o vendedor vê como "o mesmo item"). */
const baseDaChave = (i: OrderItem) => `${i.omie_codigo_produto}-${i.tint_cor_id ?? ''}-${i.codigo ?? ''}`;

/**
 * `key` React de cada item, ÚNICO na lista (revisão /sales pós-leva 4, P2-6). Pela posição, remover um
 * item fazia o seguinte herdar o rascunho do removido; só pela base, a mesma base+cor duas vezes (pedido
 * do Omie que já veio assim) repetia a chave e o React casava o campo com o item errado. A repetição
 * ganha o sufixo da ocorrência (`#2`, `#3`…).
 */
export function chavesDosItens(itens: readonly OrderItem[]): string[] {
  const vistas = new Map<string, number>();
  return itens.map((i) => {
    const base = baseDaChave(i);
    const n = (vistas.get(base) ?? 0) + 1;
    vistas.set(base, n);
    return n === 1 ? base : `${base}#${n}`;
  });
}

/** A base com esta cor já está no pedido (mesma regra do produto sem cor: um item, a quantidade soma). */
export function corJaNoPedido(itens: readonly OrderItem[], omieCodigoProduto: OrderItem['omie_codigo_produto'], corId: string): boolean {
  return itens.some((i) => i.omie_codigo_produto === omieCodigoProduto && i.tint_cor_id === corId);
}
