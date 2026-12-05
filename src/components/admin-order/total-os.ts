// Total da OS de afiação no ADMIN (2.2 · PR-B2 — desconto da linha). Antes o detalhe do pedido recalculava
// `Σ unitPrice × quantity` em float e IGNORAVA o desconto que o recibo confirmou: R$ 30 − R$ 1 (OS de R$ 29 no Omie)
// virava R$ 30 ao salvar só o status (Codex r2 #6 do PR-A2). Agora a linha é a régua única do pedido —
// `centavosDaLinhaExata(q, u, desconto)` = round(q × u − desconto, 2) no decimal exato — e o total soma os centavos.
//
// Contrato do `desconto` do item (`orders.items[].desconto`, R$ da LINHA inteira):
//   - chave AUSENTE = item do legado, que nunca teve desconto de linha (o IncluirOS/AlterarOS legado sempre mandou 0)
//     → vale 0 POR CONSTRUÇÃO; item nascido de recibo SEMPRE materializa a chave (inclusive 0);
//   - chave PRESENTE com valor que não é número finito ≥ 0 (null, string, NaN, negativo) = ilegível → recusa. Nunca vira
//     0: `Number(null) === 0` devolveria o total CHEIO, idêntico ao "sem desconto", e a fabricação sumiria da tela.
// Preço e quantidade mantêm a semântica de antes: preço vazio/ilegível = 0 (o campo do admin), quantidade ausente = 1.
import { centavosDaLinhaExata, centavosDoValor, reaisDosCentavos } from '@/lib/pedido/centavos';

/** O desconto da linha como o item o declara: número ≥ 0, ou `null` = ilegível (o chamador recusa). */
export function descontoDoItem(item: object): number | null {
  if (!Object.prototype.hasOwnProperty.call(item, 'desconto')) return 0;
  const d = (item as { desconto?: unknown }).desconto;
  return typeof d === 'number' && Number.isFinite(d) && d >= 0 ? d : null;
}

/** O `desconto` do item cru de `orders.items` COMO ESTÁ, para a leitura do detalhe (whitelist do loadOrder): ausente fica
 *  ausente (legado = 0) e ilegível fica ilegível (o totalDaOs recusa). Antes a whitelist o descartava e o save gravava o
 *  total cheio (Codex r2 #6). */
export function campoDesconto(raw: Record<string, unknown>): { desconto?: number } {
  return Object.prototype.hasOwnProperty.call(raw, 'desconto') ? { desconto: raw.desconto as number } : {};
}

/** Preço digitado no admin (`itemPrices[i]`), com a semântica de sempre: vazio/ilegível = 0. */
export function precoDigitado(texto: string | undefined): number {
  return parseFloat(texto || '0') || 0;
}

export type LinhaOs = { ok: true; centavos: number } | { ok: false; motivo: string };

/** Centavos de UMA linha: round(q × preço − desconto, 2). Desconto ilegível ou maior que a linha → recusa. */
export function linhaDaOs(item: { quantity?: number | string }, preco: number): LinhaOs {
  const desconto = descontoDoItem(item);
  if (desconto === null) return { ok: false, motivo: 'desconto ilegível' };
  if (preco < 0) return { ok: false, motivo: 'preço negativo' };
  // `Number(...) || 1`: item antigo com quantidade em texto ("2") salvava antes (`"2" * 30`) e segue salvando.
  const c = centavosDaLinhaExata(Number(item.quantity) || 1, preco, desconto);
  if (!Number.isSafeInteger(c)) return { ok: false, motivo: 'valor da linha ilegível' };
  if (c < 0) return { ok: false, motivo: 'desconto maior que a linha' };
  return { ok: true, centavos: c };
}

export type TotalOs =
  | { ok: true; subtotal: number; total: number; linhas: number[] }
  | { ok: false; indice: number; motivo: string };

/** Subtotal (Σ linhas em centavos) e total (+ taxa de entrega) da OS. Uma linha recusada → `ok:false` com o índice:
 *  nada se grava nem se envia ao Omie (o chamador recusa ANTES do UPDATE). */
export function totalDaOs(
  itens: ReadonlyArray<{ quantity?: number | string }>,
  precos: Record<number, string>,
  taxaEntrega: number | null | undefined,
): TotalOs {
  const linhas: number[] = [];
  let soma = 0n;
  for (let i = 0; i < itens.length; i++) {
    const l = linhaDaOs(itens[i], precoDigitado(precos[i]));
    if (!l.ok) return { ok: false, indice: i, motivo: l.motivo };
    linhas.push(l.centavos);
    soma += BigInt(l.centavos);
  }
  const taxa = centavosDoValor(taxaEntrega || 0);
  if (!Number.isSafeInteger(taxa) || taxa < 0) return { ok: false, indice: -1, motivo: 'taxa de entrega ilegível' };
  const subtotalC = Number(soma);
  const totalC = Number(soma + BigInt(taxa));
  if (!Number.isSafeInteger(totalC)) return { ok: false, indice: -1, motivo: 'total fora da faixa' };
  const subtotal = reaisDosCentavos(subtotalC);
  const total = reaisDosCentavos(totalC);
  if (!Number.isFinite(subtotal) || !Number.isFinite(total)) return { ok: false, indice: -1, motivo: 'total ilegível' };
  return { ok: true, subtotal, total, linhas };
}
