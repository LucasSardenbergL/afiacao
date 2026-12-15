// Marcador de versão da edge `process-nfe`.
// Classificador da sonda (money-path, compartilhado): `_shared/sonda-versao.ts`.
//
// DESLIGADA no PR 1.4 (efetivação única): todo disparo responde 410 e NADA vai ao Omie. Antes era a
// gêmea da `omie-nfe-recebimento` (a tríade AlterarRecebimento → AlterarEtapaRecebimento →
// ConcluirRecebimento, sem lock nem gate). A sonda segue para provar que este bundle está no ar.

export { classificarSonda, erroSondaAmbigua } from "../_shared/sonda-versao.ts";
import { criarRespostaSonda } from "../_shared/sonda-versao.ts";

/** Resposta da sonda desta edge, com a identidade embutida (ver `criarRespostaSonda`). */
export const respostaSonda = criarRespostaSonda("process-nfe");

/** Atualize a cada mudança relevante de comportamento — é o que distingue bundle novo de velho. */
export const VERSAO = "v3.0-desligada-efetivacao-unica";

/** Efeito caro citado no 400 de `probe` ambíguo. */
export const EFEITO =
  "nenhum: esta edge foi desligada (410) — a efetivação de NF-e no Omie é só pela omie-nfe-recebimento";
