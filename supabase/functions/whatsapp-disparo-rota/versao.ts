// Marcador de versão da edge `whatsapp-disparo-rota` (Canal WhatsApp PR-6 — motor de disparo por rota).
// Classificador da sonda (money-path, compartilhado): `_shared/sonda-versao.ts`.
export { classificarSonda, erroSondaAmbigua } from "../_shared/sonda-versao.ts";
import { criarRespostaSonda } from "../_shared/sonda-versao.ts";

/** Resposta da sonda desta edge, com a identidade embutida. */
export const respostaSonda = criarRespostaSonda("whatsapp-disparo-rota");

// v1.1 (2026-12-13, PR-6 r6) — destino pela chave da tabela única de consentimento (waChaveTelefone: '0055 …'
// e '+55' sem DDD não divergem mais do helper da edge) e os novos motivos de agenda da reserva final
// (rota_fora_de_amanha/rota_inativa) param o lote.
/** Atualize a cada mudança relevante de comportamento — é o que distingue bundle novo de velho. */
export const VERSAO = "v1.1-chave-tabela-unica";

/** O que um disparo (não-sonda) faz — citado no erro de sonda ambígua. */
export const EFEITO =
  "esta edge monta a fila da rota de amanhã e, com a chave ligada, envia a proposta de recompra " +
  "(template TARIFADO do WhatsApp) aos clientes do piloto e grava orçamentos";
