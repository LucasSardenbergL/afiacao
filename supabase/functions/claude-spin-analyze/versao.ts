// Marcador de versão da edge `claude-spin-analyze`.
// Classificador da sonda (compartilhado): `_shared/sonda-versao.ts`.
//
// Nasceu no lote 8 do scanner (2026-12-22), quando o log deixou de levar o texto do modelo sobre a
// ligação. Bundle ANTERIOR a este não conhece `probe`: sondá-lo dispara uma análise paga na Anthropic.
// Só sonde depois do deploy.
export { classificarSonda, erroSondaAmbigua } from "../_shared/sonda-versao.ts";
import { criarRespostaSonda } from "../_shared/sonda-versao.ts";

/** Resposta da sonda desta edge, com a identidade embutida (ver `criarRespostaSonda`). */
export const respostaSonda = criarRespostaSonda("claude-spin-analyze");

/** Atualize a cada mudança relevante de comportamento — é o que distingue bundle novo de velho. */
export const VERSAO = "v1.1-pii-fora-do-log";

/** Efeito caro citado no 400 de `probe` ambíguo. */
export const EFEITO = "esta edge chama a Anthropic (análise paga da ligação) — sondar sem guarda gastaria uma análise";
