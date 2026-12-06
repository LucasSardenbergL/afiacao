// Total da OS de afiação no ADMIN (2.2 · PR-B2 — desconto da linha). Antes o detalhe do pedido recalculava
// `Σ unitPrice × quantity` em float e IGNORAVA o desconto que o recibo confirmou: R$ 30 − R$ 1 (OS de R$ 29 no Omie)
// virava R$ 30 ao salvar só o status (Codex r2 #6 do PR-A2).
//
// FRONTEIRA (Codex r1 do B2, P0): o desconto só vale em OS DE RECIBO. Sem recibo, `orders.items` vem do CORPO do
// `sync_order` legado e o titular pode atualizar o próprio pedido — um `desconto: 30` ali não foi autorizado por ninguém.
// Por isso o pedido SEM recibo segue o cálculo antigo, idêntico (`totalLegado`: float, sem desconto, mesmas coerções), e
// o desconto de OS de recibo tem de CONFERIR com as linhas congeladas (`descontosConferemComRecibo`) antes de valer.
//
// OS de recibo: linha = `centavosDaLinhaExata(q, u, desconto)` = round(q × u − desconto, 2) no decimal exato, total = Σ
// centavos; desconto > bruto recusado pela comparação EXATA (`descontoCabeNaLinha`, antes do arredondamento).
// Contrato do `desconto` do item (R$ da LINHA inteira): o registro local do recibo SEMPRE o materializa (inclusive 0);
// ausente vale 0; presente e ilegível (null, string, NaN, negativo) → recusa, nunca 0.
import { centavosDaLinhaExata, centavosDoValor, descontoCabeNaLinha, reaisDosCentavos } from '@/lib/pedido/centavos';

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
  const q = Number(item.quantity) || 1;
  const cabe = descontoCabeNaLinha(q, preco, desconto);
  if (cabe === null) return { ok: false, motivo: 'valor da linha ilegível' };
  if (!cabe) return { ok: false, motivo: 'desconto maior que a linha' };
  const c = centavosDaLinhaExata(q, preco, desconto);
  if (!Number.isSafeInteger(c) || c < 0) return { ok: false, motivo: 'valor da linha ilegível' };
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

/** Cálculo do pedido SEM recibo, IDÊNTICO ao de antes do B2 (float, `parseFloat || 0`, `quantity || 1`, sem desconto):
 *  o legado não muda de comportamento (Codex r1 do B2, P1 — 2 × R$ 1,005 segue R$ 2,01; `"0"` segue zero). */
export function totalLegado(
  itens: ReadonlyArray<{ quantity?: number }>,
  precos: Record<number, string>,
  taxaEntrega: number | null | undefined,
): { subtotal: number; total: number } {
  const subtotal = itens.reduce((sum, item, index) => sum + (parseFloat(precos[index] || '0') || 0) * (item.quantity || 1), 0);
  return { subtotal, total: subtotal + (taxaEntrega || 0) };
}

/** Linha do recibo congelado como o admin a lê (`pedido_recibo_conta.linhas`). */
export interface LinhaReciboAdmin {
  codigo: string | null;
  descricao: string | null;
  quantidade: number | string;
  desconto: number | string;
}

function decimalCanonico(x: unknown): string | null {
  const n = typeof x === 'number' ? x : typeof x === 'string' && x.trim() !== '' ? Number(x) : Number.NaN;
  return Number.isFinite(n) ? String(n) : null;
}

/** Código do serviço do item como a EDGE o lê (`servicos-alterar-os.ts`): número > 0 ou texto não vazio. As duas
 *  conferências usam a mesma chave — senão o admin aceita o que a edge recusa (ou o contrário). */
function codigoDoItem(c: unknown): string | null {
  if (typeof c === 'number') return Number.isFinite(c) && c > 0 ? String(c) : null;
  if (typeof c === 'string' && c.trim() !== '') return c.trim();
  return null;
}

/** O desconto de cada item é o da linha congelada do recibo? Multiconjunto por (serviço — código, ou descrição do
 *  avulso —, quantidade, desconto), SEM o unitário: o admin pode reprecificar, nunca mexer no desconto (Codex r1 do B2,
 *  P0 — o titular pode reescrever `orders.items`). Item com desconto ilegível ou sem par → false. */
export function descontosConferemComRecibo(
  itens: ReadonlyArray<{ omie_codigo_servico?: unknown; category?: unknown; quantity?: unknown; desconto?: unknown }>,
  linhas: ReadonlyArray<LinhaReciboAdmin>,
): boolean {
  if (!Array.isArray(linhas) || itens.length !== linhas.length || itens.length === 0) return false;
  const chave = (cod: string | null, desc: string | null, q: unknown, d: unknown): string | null => {
    const qn = decimalCanonico(q);
    const dn = decimalCanonico(d);
    if (qn === null || dn === null) return null;
    return [cod === null ? '-' : cod, cod === null ? (desc ?? '').trim() : '-', qn, dn].join('|');
  };
  const contagem = new Map<string, number>();
  for (const l of linhas) {
    const cod = l.codigo === null || String(l.codigo).trim() === '' ? null : String(l.codigo).trim();
    const k = chave(cod, l.descricao, l.quantidade, l.desconto);
    if (k === null) return false;
    contagem.set(k, (contagem.get(k) ?? 0) + 1);
  }
  for (const i of itens) {
    const d = descontoDoItem(i);
    if (d === null) return false;
    const cod = codigoDoItem(i.omie_codigo_servico);
    const k = chave(cod, cod === null ? String(i.category ?? '') : null, i.quantity, d);
    if (k === null || !contagem.get(k)) return false;
    contagem.set(k, (contagem.get(k) ?? 0) - 1);
  }
  return true;
}

export type PlanoDoSave<T> =
  | { ok: false; motivo: string }
  | { ok: true; somenteStatus: true }
  | { ok: true; somenteStatus: false; itens: Array<T & { unitPrice: number }>; subtotal: number; total: number };

/** Preço do campo como NÚMERO ("30" e "30.00" são o mesmo preço); vazio ou ilegível = desconhecido (null). */
function precoNumerico(texto: string | undefined): number | null {
  if (texto === undefined || texto.trim() === '') return null;
  const n = Number(texto.replace(',', '.'));
  return Number.isFinite(n) ? n : null;
}

/** Algum preço da OS de recibo mudou de VALOR em relação ao carregado? (comparação numérica — Codex r2 #1) */
export function precoMudou(precos: Record<number, string>, precosIniciais: Record<number, string>, n: number): boolean {
  for (let i = 0; i < n; i++) {
    if (precoNumerico(precos[i]) !== precoNumerico(precosIniciais[i])) return true;
  }
  return false;
}

/** O que o "Salvar" do detalhe grava. `linhasDoRecibo` = null → pedido SEM recibo: o cálculo de antes, idêntico.
 *  OS de recibo (o desconto tem de conferir com as linhas congeladas):
 *  - nenhum preço mudou de VALOR → SÓ o status (o valor confirmado/observado do Omie nunca é recalculado por um save
 *    de status). O autofill do histórico não roda em OS de recibo, então "mudou" é sempre gesto do funcionário;
 *  - preço mudou → só SINCRONIZANDO (salvar local deixaria o app ≠ Omie e o próximo save, sem mudança, mandaria só a
 *    etapa — Codex r2 #2), com TODO preço conhecido (vazio não vira 0 — Codex r2 #3) e a régua da linha. */
export function planoDoSave<T extends { quantity?: number; category?: string; omie_codigo_servico?: number }>(args: {
  itens: ReadonlyArray<T>;
  precos: Record<number, string>;
  precosIniciais: Record<number, string>;
  taxaEntrega: number | null | undefined;
  linhasDoRecibo: ReadonlyArray<LinhaReciboAdmin> | null;
  sincronizar: boolean;
}): PlanoDoSave<T> {
  const { itens, precos, precosIniciais, taxaEntrega, linhasDoRecibo, sincronizar } = args;
  const comPreco = () => itens.map((item, index) => ({ ...item, unitPrice: precoDigitado(precos[index]) }));
  if (linhasDoRecibo === null) {
    const { subtotal, total } = totalLegado(itens, precos, taxaEntrega);
    return { ok: true, somenteStatus: false, itens: comPreco(), subtotal, total };
  }
  if (!descontosConferemComRecibo(itens, linhasDoRecibo)) {
    return { ok: false, motivo: 'os descontos do pedido não conferem com o recibo — reabra o pedido' };
  }
  if (!precoMudou(precos, precosIniciais, itens.length)) return { ok: true, somenteStatus: true };
  if (!sincronizar) {
    return { ok: false, motivo: 'em OS de recibo o preço só muda com "Salvar e sincronizar" (o Omie e o app ficariam diferentes)' };
  }
  const desconhecido = itens.findIndex((_, i) => precoNumerico(precos[i]) === null);
  if (desconhecido >= 0) {
    return { ok: false, motivo: `item ${desconhecido + 1} (${itens[desconhecido]?.category ?? ''}): sem preço — digite o preço de todos os itens` };
  }
  const conta = totalDaOs(itens, precos, taxaEntrega);
  if (!conta.ok) {
    const qual = conta.indice >= 0 ? `item ${conta.indice + 1} (${itens[conta.indice]?.category ?? ''}): ` : '';
    return { ok: false, motivo: `${qual}${conta.motivo}` };
  }
  return { ok: true, somenteStatus: false, itens: comPreco(), subtotal: conta.subtotal, total: conta.total };
}

/** Itens da troca de preço de OS de recibo (2.2 · B4-pré): os itens CRUS do banco (como `orders.items` está) com SÓ o
 *  unitário digitado — a RPC `os_recibo_preparar_alteracao` recusa qualquer outra diferença, e o enriquecimento da tela
 *  (fotos, specs) não é do pedido. Tamanho diferente ou item cru que não é objeto = null (nunca troca às cegas). */
export function itensDaTrocaDePreco(
  crus: ReadonlyArray<unknown>,
  itens: ReadonlyArray<{ unitPrice?: number }>,
): Record<string, unknown>[] | null {
  if (crus.length !== itens.length || crus.length === 0) return null;
  const out: Record<string, unknown>[] = [];
  for (const [i, c] of crus.entries()) {
    if (c === null || typeof c !== 'object' || Array.isArray(c)) return null;
    out.push({ ...(c as Record<string, unknown>), unitPrice: itens[i].unitPrice });
  }
  return out;
}

/** O recibo lido é DESTA OS? `recibo_id` do espelho é gravável pelo staff: sem conferir conta, pedido e OS do Omie, o
 *  recibo de outra OS autorizaria o desconto dela (Codex r2 #4). Mesma identidade que a edge e a RPC conferem. */
export function reciboPertenceAOs(
  rec: { account?: unknown; os_order_id?: unknown; erp_id?: unknown } | null | undefined,
  orderId: string,
  codigoOs: unknown,
): boolean {
  if (!rec) return false;
  return rec.account === 'afiacao' && rec.os_order_id === orderId && rec.erp_id !== null && rec.erp_id !== undefined &&
    codigoOs !== null && codigoOs !== undefined && String(rec.erp_id) === String(codigoOs);
}

/** Preço inicial do campo do admin. OS de recibo: o unitário congelado como está — 0 é gratuidade EXPLÍCITA e fica "0"
 *  (vazio deixava o autofill do histórico precificar um serviço confirmado grátis — Codex r1 do B2, P1). Sem recibo: o
 *  de antes (0 → vazio). */
export function precoInicial(unitPrice: number | undefined, deRecibo: boolean): string {
  if (deRecibo) return typeof unitPrice === 'number' && Number.isFinite(unitPrice) ? unitPrice.toString() : '';
  return unitPrice ? unitPrice.toString() : '';
}
