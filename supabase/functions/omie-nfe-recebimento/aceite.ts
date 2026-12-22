/**
 * Aceite de divergência (db/2026-12-22-recebimento-aceite-divergencia.sql): a NF que o Omie mostra RECEBIDA e
 * diferente do que o app pediu. Aqui só o que é puro: a leitura canônica, a impressão dela e o que a tela mostra.
 * Quem decide se há diferença, e se a leitura é conclusiva, é o banco (`nfe_confrontar_itens_recebimento`).
 */
import { asNum, asRecord, asStr, type EstadoConsulta, type ItemOmie, type ItemPretendido } from "./regras.ts";

/** Muda quando o conjunto de campos ou a forma canônica mudam: impressões de versões diferentes não se comparam. */
export const IMPRESSAO_VERSAO = 1;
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
export interface PropostaAceite {
  impressao: string;
  impressao_versao: number;
  itens: { nSequencia: number; pedido: ItemPretendido | null; lido: ItemLido | null }[];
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

export async function impressaoDaLeitura(itens: ItemLido[]): Promise<string> {
  const bytes = new TextEncoder().encode(JSON.stringify([IMPRESSAO_VERSAO, itens]));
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

/** Corpo do aceite: justificativa de verdade e a impressão que a tela mostrou. */
export function lerPedidoAceite(corpo: Record<string, unknown>): { justificativa: string; impressao: string } | null {
  const justificativa = typeof corpo.justificativa === "string" ? corpo.justificativa.trim() : "";
  const impressao = typeof corpo.impressao === "string" ? corpo.impressao : "";
  // Por caractere, como o `length` do banco: `.length` contaria um emoji como dois.
  return [...justificativa].length >= JUSTIFICATIVA_MIN && justificativa.length <= 1000 && /^[0-9a-f]{64}$/.test(impressao) ? { justificativa, impressao } : null;
}
