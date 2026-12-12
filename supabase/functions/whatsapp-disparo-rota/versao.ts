// Marcador de versão da edge `whatsapp-disparo-rota` (Canal WhatsApp PR-6 — motor de disparo por rota).
// Classificador da sonda (money-path, compartilhado): `_shared/sonda-versao.ts`.
export { classificarSonda, erroSondaAmbigua } from "../_shared/sonda-versao.ts";
import { criarRespostaSonda } from "../_shared/sonda-versao.ts";

/** Resposta da sonda desta edge, com a identidade embutida. */
export const respostaSonda = criarRespostaSonda("whatsapp-disparo-rota");

/** Atualize a cada mudança relevante de comportamento — é o que distingue bundle novo de velho. */
export const VERSAO = "v1.0-motor-dormente";

/** O que um disparo (não-sonda) faz — citado no erro de sonda ambígua. */
export const EFEITO =
  "esta edge monta a fila da rota de amanhã e, com a chave ligada, envia a proposta de recompra " +
  "(template TARIFADO do WhatsApp) aos clientes do piloto e grava orçamentos";
