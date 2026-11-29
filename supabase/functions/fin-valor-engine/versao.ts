// Marcador de versão da edge `fin-valor-engine`.
// Classificador da sonda (money-path, compartilhado): `_shared/sonda-versao.ts`.
//
// A2 — Retorno & Valor (ROIC/WACC/EVA), master-only. Leitura pura: não escreve.
// Ficou sem sonda até 2026-10-14: sem ela, nenhum deploy desta edge tinha prova de estar no ar
// (plano de melhorias 2026-09-05, §0.4 Lote C — as 4 do financeiro de leitura).
//
// O gate desta edge é `authorizeMaster (Bearer + role master)`, que NÃO aceita `x-cron-secret` — o caminho do SQL Editor
// (`net.http_post`) morreria nele (o furo da `recommend`, #1882). A sonda entra com gate PRÓPRIO
// (`authorizeCronOrStaff`) antes do gate normal e de qualquer IO — GATE_PROPRIO.

export { classificarSonda, erroSondaAmbigua } from "../_shared/sonda-versao.ts";
import { criarRespostaSonda } from "../_shared/sonda-versao.ts";

/** Resposta da sonda desta edge, com a identidade embutida (ver `criarRespostaSonda`). */
export const respostaSonda = criarRespostaSonda("fin-valor-engine");

/** Atualize a cada mudança relevante de comportamento — é o que distingue bundle novo de velho. */
// v1.0 → v1.1: NCG lido por DUAS leituras pontuais (o snapshot mais recente + os vizinhos do alvo
// −12m) em vez de `order desc limit 400` sem janela e com o `error` descartado — o limite cortava o
// ponto −12m do ROIC incremental para sempre; falha de leitura agora é 500/motivo (plano v3, item 3).
// v1.1 → v1.2: carga tributária do Simples soma os tributos pagos FORA do DAS (ICMS-ST/DIFAL…),
// antes ignorados (colacor_sc 2025: ICMS R$ 10,3k > DAS R$ 9,1k).
export const VERSAO = "v1.3-roic-incremental-mesma-base-ncg";

/** Efeito citado no 400 de `probe` ambíguo. */
export const EFEITO =
  "esta edge calcula ROIC/WACC/EVA lendo a DRE TTM e os inputs sensíveis de valor (master-only); não escreve, mas devolve o número que a gestão usa para decidir alocação de capital — e uma leitura incompleta não vira erro, vira número com a mesma cara de certo";
