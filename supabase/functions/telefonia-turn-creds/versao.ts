// Marcador de versão da edge `telefonia-turn-creds` (Fase 7, F3 — plano 2026-12-13-telefonia-fase-7-infra).
// Classificador da sonda (compartilhado): `_shared/sonda-versao.ts`.
//
// Efeito desta edge: pede à Cloudflare uma credencial TURN efêmera (12 h) e a entrega ao navegador
// da vendedora com ramal próprio. Custo: tráfego de relay na conta Cloudflare do founder.

export { classificarSonda, erroSondaAmbigua } from "../_shared/sonda-versao.ts";
import { criarRespostaSonda } from "../_shared/sonda-versao.ts";

/** Resposta da sonda desta edge, com a identidade embutida (ver `criarRespostaSonda`). */
export const respostaSonda = criarRespostaSonda("telefonia-turn-creds");

/** Atualize a cada mudança relevante de comportamento — é o que distingue bundle novo de velho. */
export const VERSAO = "v1.1-dormente-responde-200";

/** Efeito caro citado no 400 de `probe` ambíguo. */
export const EFEITO =
  "esta edge emite uma credencial TURN efêmera na conta Cloudflare (relay de mídia da telefonia)";
