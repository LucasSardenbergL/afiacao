// Leitura PURA do controle de lote no cadastro de produto do Omie (`geral/produtos` →
// `ListarProdutos`/`ConsultarProduto`): o flag `produto_lote` ("S"/"N") e o prazo
// `dias_validade_lote` (inteiro, dias).
//
// Pré-requisito do K5 (integridade de lote) — contrato medido em
// docs/superpowers/specs/2026-12-13-picking-f1-contrato-lote-omie.md §2 e §6.
//
// AUSENTE ≠ ZERO (docs/agent/money-path.md): campo que não veio, veio vazio ou veio fora do
// contrato vira `null` ("não informado") — NUNCA `'N'` nem `0`. O `0` só sai daqui quando o Omie
// mandou 0 de verdade (é o que ele manda para produto sem lote).
//
// Usado pelos DOIS escritores agendados de `omie_products.metadata` — `omie-sync-metadados`
// (08:30/08:45 UTC) e `sync-reprocess` `reprocess_strategic` (02:30 UTC, Oben). O upsert de
// metadata é DESTRUTIVO (substitui o jsonb inteiro): se só um deles gravasse as chaves, o outro as
// apagaria todo dia, justamente na Oben, a única conta com lote.

export interface LoteCadastro {
  /** "S" controla lote · "N" não controla · null = não informado. */
  produto_lote: "S" | "N" | null;
  /** Prazo de validade em dias (inteiro ≥ 0) · null = não informado. */
  dias_validade_lote: number | null;
}

function lerFlag(raw: unknown): "S" | "N" | null {
  if (typeof raw !== "string") return null;
  const v = raw.trim().toUpperCase();
  return v === "S" || v === "N" ? v : null;
}

function lerDias(raw: unknown): number | null {
  let n: number;
  if (typeof raw === "number") n = raw;
  else if (typeof raw === "string" && /^\s*\d+\s*$/.test(raw)) n = Number(raw);
  else return null;
  return Number.isSafeInteger(n) && n >= 0 ? n : null;
}

/** Extrai o controle de lote do produto do Omie, sem fabricar valor para campo ausente. */
export function lerLoteCadastro(
  produto: { produto_lote?: unknown; dias_validade_lote?: unknown } | null | undefined,
): LoteCadastro {
  return {
    produto_lote: lerFlag(produto?.produto_lote),
    dias_validade_lote: lerDias(produto?.dias_validade_lote),
  };
}
