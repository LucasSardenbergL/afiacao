/**
 * Leitura do histórico de escrita em UMA consulta com contagem EXATA (decisão da 9ª rodada, Codex + Fable): a
 * paginação trouxe superfície de dinheiro (página repetida/curta tomada como completa). Uma resposta só vale se
 * provar que está completa: `count` presente e igual ao número de linhas, abaixo do teto, ids presentes e
 * distintos. Qualquer outra coisa LANÇA: o fluxo recusa, nunca decide sobre histórico parcial.
 * Residual declarado: ao atingir o teto a NF fica bloqueada para a edge (fail-closed) — saída no PR C.
 */
const HISTORICO_TETO = 1000;

export interface RespostaHistorico {
  data: unknown;
  error: { message: string } | null;
  count: number | null;
}

export function validarHistorico<T>(r: RespostaHistorico, teto = HISTORICO_TETO): T[] {
  if (r.error) throw new Error(`nfe_efetivacao_tentativas: ${r.error.message}`);
  if (!Array.isArray(r.data)) throw new Error("nfe_efetivacao_tentativas: resposta sem linhas");
  if (r.data.length >= teto) throw new Error("nfe_efetivacao_tentativas: histórico acima do teto");
  if (typeof r.count !== "number") throw new Error("nfe_efetivacao_tentativas: contagem ausente — completude não provada");
  if (r.count !== r.data.length) throw new Error(`nfe_efetivacao_tentativas: ${r.data.length} de ${r.count} linhas — histórico incompleto`);
  const ids = new Set<unknown>();
  for (const l of r.data as { id?: unknown }[]) {
    if (l?.id == null) throw new Error("nfe_efetivacao_tentativas: linha sem id");
    if (ids.has(l.id)) throw new Error("nfe_efetivacao_tentativas: id repetido na resposta");
    ids.add(l.id);
  }
  return r.data as T[];
}
