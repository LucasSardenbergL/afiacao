// Saúde da coleta da fila v2 (spec 2026-12-13 §3 A8). `picking_coleta_estado` é só `service_role`,
// então a fonte é o ledger `acoes_execucoes` (staff lê), slug `picking_fila.sincronizar_<conta>`.
// JANELA, não a última linha: uma execução `sucesso` pode ter aplicado uma listagem incompleta, e
// uma falha isolada no meio de 25 execuções some se só a última for olhada. Puro.

export const JANELA_SAUDE_MS = 24 * 60 * 60 * 1000;

export const slugColeta = (conta: string) => `picking_fila.sincronizar_${conta}`;

export interface ExecucaoColeta {
  status: string;
  iniciado_em: string;
  /** `detalhes.resultado.listagem_completa` (texto do PostgREST) — `null` quando ausente. */
  completa: string | null;
  /** `detalhes.resultado.aplicada`. */
  aplicada: string | null;
}

export interface SaudeColeta {
  /** Início da última execução que aplicou uma listagem COMPLETA; `null` = nenhuma conhecida. */
  ultimaCompletaEm: string | null;
  execucoes24h: number;
  erros24h: number;
  /** Sucesso que não aplicou ou aplicou listagem incompleta/suspeita. */
  incompletas24h: number;
  /** erros / execuções; `null` sem execuções na janela (≠ 0%). */
  taxaErro24h: number | null;
}

export const ehCompleta = (e: Pick<ExecucaoColeta, "status" | "completa" | "aplicada">) =>
  e.status === "sucesso" && e.completa === "true" && e.aplicada === "true";

/**
 * `janela`: execuções iniciadas nas últimas 24 h. `ultimaCompleta`: a mais recente completa (pode
 * ser anterior à janela). `null` em `janela` = a leitura falhou → `null` (a tela mostra "—").
 */
export function saudeDaColeta(
  janela: readonly ExecucaoColeta[] | null | undefined,
  ultimaCompleta: Pick<ExecucaoColeta, "iniciado_em"> | null,
): SaudeColeta | null {
  if (janela == null) return null;
  let erros = 0;
  let incompletas = 0;
  let completaNaJanela: string | null = null;
  for (const e of janela) {
    if (e.status === "erro") erros += 1;
    else if (e.status === "sucesso" && !ehCompleta(e)) incompletas += 1;
    if (ehCompleta(e) && (completaNaJanela === null || e.iniciado_em > completaNaJanela)) completaNaJanela = e.iniciado_em;
  }
  const candidatas = [completaNaJanela, ultimaCompleta?.iniciado_em ?? null].filter((v): v is string => v != null);
  return {
    ultimaCompletaEm: candidatas.length ? candidatas.sort().at(-1)! : null,
    execucoes24h: janela.length,
    erros24h: erros,
    incompletas24h: incompletas,
    taxaErro24h: janela.length ? erros / janela.length : null,
  };
}
