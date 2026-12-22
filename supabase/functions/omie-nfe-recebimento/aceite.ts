/**
 * Aceite de divergência (db/2026-12-22-recebimento-aceite-divergencia.sql): a NF que o Omie mostra RECEBIDA e
 * diferente do que o app pediu. Aqui só o que é puro: a leitura canônica, a impressão dela e o que a tela mostra.
 * Quem decide se há diferença, e se a leitura é conclusiva, é o banco (`nfe_confrontar_itens_recebimento`).
 *
 * Leitura INCOMPLETA (db/2026-12-24-recebimento-saida-nf-travada.sql): recebida, mas o Omie não informou tudo. Tem
 * impressão própria, com os ausentes explícitos, e só vira aceite com ciência e depois de se repetir por 60 min.
 */
import { asNum, asRecord, asStr, type EstadoConsulta, type ItemOmie, type ItemPretendido } from "./regras.ts";

/** Muda quando o conjunto de campos ou a forma canônica mudam: impressões de versões diferentes não se comparam. */
export const IMPRESSAO_VERSAO = 1;
/** Impressão da leitura incompleta: nunca se compara com a da completa. */
export const IMPRESSAO_VERSAO_INCOMPLETA = 2;
/** Quanto tempo o Omie tem de mostrar a mesma coisa antes de encerrar ou aceitar. Quem decide é o banco (RCB34). */
export const ESPERA_SAIDA_MS = 60 * 60_000;
export const JUSTIFICATIVA_MIN = 15;

/** Item ATIVO lido do Omie, com todos os campos que a régua confronta — nenhum ausente. */
export interface ItemLido {
  nSequencia: number;
  nIdProduto: number;
  nQtdeNFe: number;
  nQtdeRecebida: number;
  cUnidadeNfe: string;
  cUnidadeEstoque: string;
  cIgnorarItem: "N";
  cNaoGerarMovEstoque: "S" | "N";
  codigoLocalEstoque: number;
}
/** O que o Omie mostrou do item, com `null` no que faltou — nunca o valor do pedido. */
export type ItemLidoParcial = Omit<ItemOmie, "nSequencia"> & { nSequencia: number };
export interface PropostaAceite {
  impressao: string;
  impressao_versao: number;
  itens: { nSequencia: number; pedido: ItemPretendido | null; lido: ItemLido | ItemLidoParcial | null }[];
  /** Presente só na leitura incompleta: o que faltou ou diferiu, e quando o banco passa a aceitar (`null` = não sei). */
  incompleta?: { avisos: string[]; liberado_em: string | null };
  /** O app pediu a conclusão e não teve resposta que a prove: pode haver DUAS entradas no Omie. */
  concluir_sem_desfecho: boolean;
}

function canonico(o: ItemOmie): ItemLido | null {
  const uNfe = asStr(o.cUnidadeNfe)?.toUpperCase() ?? null;
  const uEst = asStr(o.cUnidadeEstoque)?.toUpperCase() ?? null;
  if (o.nSequencia == null || o.nIdProduto == null || o.nQtdeNFe == null || o.nQtdeRecebida == null || uNfe == null ||
      uEst == null || o.codigoLocalEstoque == null || (o.cNaoGerarMovEstoque !== "S" && o.cNaoGerarMovEstoque !== "N")) return null;
  return {
    nSequencia: o.nSequencia, nIdProduto: o.nIdProduto, nQtdeNFe: o.nQtdeNFe, nQtdeRecebida: o.nQtdeRecebida,
    cUnidadeNfe: uNfe, cUnidadeEstoque: uEst, cIgnorarItem: "N", cNaoGerarMovEstoque: o.cNaoGerarMovEstoque,
    codigoLocalEstoque: o.codigoLocalEstoque,
  };
}

/** Itens ativos por sequência, ou `null` se QUALQUER parte da leitura é inconclusiva (fail-closed). */
function lerItensConclusivos(itensOmie: ItemOmie[]): ItemLido[] | null {
  const out: ItemLido[] = [];
  const vistos = new Set<number>();
  for (const o of itensOmie) {
    if (o.nSequencia == null || !Number.isSafeInteger(o.nSequencia) || o.nSequencia < 1) return null;
    if (o.cIgnorarItem === "S") continue;
    if (o.cIgnorarItem !== "N" || vistos.has(o.nSequencia)) return null;
    vistos.add(o.nSequencia);
    const c = canonico(o);
    if (!c) return null;
    out.push(c);
  }
  return out.length > 0 ? out.sort((a, b) => a.nSequencia - b.nSequencia) : null;
}

/** Recebida, não cancelada (os dois EXPLÍCITOS) e com itens conclusivos. */
export function leituraConclusiva(est: EstadoConsulta): ItemLido[] | null {
  return est.cRecebido === "S" && est.cCancelada === "N" ? lerItensConclusivos(est.itensOmie) : null;
}

/** Recebida e não cancelada (EXPLÍCITOS), mas sem itens conclusivos. Cancelamento desconhecido não entra: é `null`. */
export function leituraIncompleta(est: EstadoConsulta): ItemOmie[] | null {
  return est.cRecebido === "S" && est.cCancelada === "N" && lerItensConclusivos(est.itensOmie) === null ? est.itensOmie : null;
}

export const impressaoDaLeitura = (itens: ItemLido[]): Promise<string> => sha256([IMPRESSAO_VERSAO, itens]);

/** Todos os itens, inclusive ignorados e sem sequência, com os ausentes como `null`. A ordem do Omie não conta. */
export function impressaoIncompleta(itens: ItemOmie[]): Promise<string> {
  const un = (s: string | null) => asStr(s)?.toUpperCase() ?? null;
  const linhas = itens.map((o) => JSON.stringify([o.nSequencia, o.nIdProduto, o.nQtdeNFe, o.nQtdeRecebida, un(o.cUnidadeNfe),
    un(o.cUnidadeEstoque), o.cIgnorarItem, o.cNaoGerarMovEstoque, o.codigoLocalEstoque]));
  return sha256([IMPRESSAO_VERSAO_INCOMPLETA, linhas.sort()]);
}

/**
 * O que a evidência `omie_recebida_vista` leva da leitura. `respostaOk` = o Omie respondeu sem erro: numa resposta
 * recusada, item faltando é defeito da resposta, não do Omie, e não conta como leitura incompleta.
 */
export async function impressaoDaEvidencia(est: EstadoConsulta, respostaOk: boolean): Promise<Record<string, unknown>> {
  const itens = leituraConclusiva(est);
  if (itens) return { impressao: await impressaoDaLeitura(itens), impressao_versao: IMPRESSAO_VERSAO };
  const incompleta = respostaOk ? leituraIncompleta(est) : null;
  return incompleta ? { impressao: await impressaoIncompleta(incompleta), impressao_versao: IMPRESSAO_VERSAO_INCOMPLETA, leitura_incompleta: true } : {};
}

async function sha256(v: unknown): Promise<string> {
  const bytes = new TextEncoder().encode(JSON.stringify(v));
  const h = new Uint8Array(await crypto.subtle.digest("SHA-256", bytes));
  return Array.from(h, (b) => b.toString(16).padStart(2, "0")).join("");
}

/** O recebido gravado no aceite (`detalhe.lido` do ledger), na forma canônica; ilegível = `null`. */
export function lidoDoAceite(detalhe: unknown): ItemLido[] | null {
  const lido = asRecord(detalhe).lido;
  if (!Array.isArray(lido)) return null;
  return lerItensConclusivos(lido.map((raw): ItemOmie => {
    const r = asRecord(raw);
    return {
      nSequencia: asNum(r.nSequencia), nIdProduto: asNum(r.nIdProduto), nQtdeNFe: asNum(r.nQtdeNFe), nQtdeRecebida: asNum(r.nQtdeRecebida),
      cUnidadeNfe: asStr(r.cUnidadeNfe), cUnidadeEstoque: asStr(r.cUnidadeEstoque), cIgnorarItem: asStr(r.cIgnorarItem),
      cNaoGerarMovEstoque: asStr(r.cNaoGerarMovEstoque), codigoLocalEstoque: asNum(r.codigoLocalEstoque),
    };
  }));
}

/** O Omie ainda mostra exatamente o que foi aceito? Inconclusivo nunca é "igual". */
export function mesmaLeitura(a: ItemLido[] | null, b: ItemLido[] | null): boolean {
  return a !== null && b !== null && JSON.stringify(a) === JSON.stringify(b);
}

export function proposta(impressao: string, pedidos: ItemPretendido[], lidos: ItemLido[], concluirSemDesfecho: boolean): PropostaAceite {
  const seqs = [...new Set([...pedidos.map((p) => p.nSequencia), ...lidos.map((l) => l.nSequencia)])].sort((a, b) => a - b);
  return {
    impressao, impressao_versao: IMPRESSAO_VERSAO, concluir_sem_desfecho: concluirSemDesfecho,
    itens: seqs.map((s) => ({
      nSequencia: s, pedido: pedidos.find((p) => p.nSequencia === s) ?? null, lido: lidos.find((l) => l.nSequencia === s) ?? null,
    })),
  };
}

/** Lista quebrada (item sem sequência, repetido, ou nenhum ativo): nenhum item casa, e o lido de todos é `null`. */
export function propostaIncompleta(impressao: string, pedidos: ItemPretendido[], itensOmie: ItemOmie[], concluirSemDesfecho: boolean, avisos: string[], liberadoEm: string | null): PropostaAceite {
  const ativos = itensOmie.filter((o) => o.cIgnorarItem !== "S");
  const seqs = ativos.map((o) => o.nSequencia);
  const integra = ativos.length > 0 && new Set(seqs).size === seqs.length && ativos.every((o) => o.cIgnorarItem === "N") &&
    itensOmie.every((o) => o.nSequencia != null && Number.isSafeInteger(o.nSequencia) && o.nSequencia >= 1);
  const lidos = integra ? ativos as ItemLidoParcial[] : [];
  const todas = [...new Set([...pedidos.map((p) => p.nSequencia), ...lidos.map((l) => l.nSequencia)])].sort((a, b) => a - b);
  return {
    impressao, impressao_versao: IMPRESSAO_VERSAO_INCOMPLETA, concluir_sem_desfecho: concluirSemDesfecho,
    itens: todas.map((s) => ({ nSequencia: s, pedido: pedidos.find((p) => p.nSequencia === s) ?? null, lido: lidos.find((l) => l.nSequencia === s) ?? null })),
    incompleta: { avisos, liberado_em: liberadoEm },
  };
}

/** Por caractere, como o `length` do banco: `.length` contaria um emoji como dois. `null` = curta ou longa demais. */
export function lerJustificativa(corpo: Record<string, unknown>): string | null {
  const j = typeof corpo.justificativa === "string" ? corpo.justificativa.trim() : "";
  return [...j].length >= JUSTIFICATIVA_MIN && j.length <= 1000 ? j : null;
}

/** Corpo do aceite: justificativa de verdade, a impressão que a tela mostrou e a ciência da leitura incompleta. */
export function lerPedidoAceite(corpo: Record<string, unknown>): { justificativa: string; impressao: string; cienteIncompleta: boolean } | null {
  const justificativa = lerJustificativa(corpo);
  const impressao = typeof corpo.impressao === "string" ? corpo.impressao : "";
  return justificativa !== null && /^[0-9a-f]{64}$/.test(impressao) ? { justificativa, impressao, cienteIncompleta: corpo.ciente_incompleta === true } : null;
}
