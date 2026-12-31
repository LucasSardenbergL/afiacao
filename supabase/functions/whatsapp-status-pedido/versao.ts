// Marcador de versão da edge `whatsapp-status-pedido` (PR-5 do programa Canal WhatsApp).
// Classificador da sonda (money-path, compartilhado): `_shared/sonda-versao.ts`.
//
// Efeito desta edge: por cron, reivindica eventos de status de pedido e manda o template
// `colacor_status_pedido` (mensagem TARIFADA e irreversível) pela edge `whatsapp-send-template`.
// Nasceu instrumentada pelo critério "efeito FORA do nosso banco" (#1753).

export { classificarSonda, erroSondaAmbigua } from "../_shared/sonda-versao.ts";
import { criarRespostaSonda } from "../_shared/sonda-versao.ts";

/** Resposta da sonda desta edge, com a identidade embutida (ver `criarRespostaSonda`). */
export const respostaSonda = criarRespostaSonda("whatsapp-status-pedido");

/** Atualize a cada mudança relevante de comportamento — é o que distingue bundle novo de velho. */
// v1.1 (2026-12-22) — 429 virada_do_dia da send-template (reserva, WT432) ⇒ motivo próprio, retentável.
// v1.2 (2026-12-23) — 500 com `nada_reservado` da send-template ⇒ libera para o próximo ciclo, em vez de desistir do aviso.
export const VERSAO = "v1.3-humano-so-master";

/** Nome do diretório da function — o `edge` que o ECO carrega. */
export const EDGE = "whatsapp-status-pedido";

/** Fingerprint da FONTE para o ECO — derivado de `respostaSonda`, nunca transcrito. */
export const FONTE = respostaSonda(VERSAO).fonte;

/** Efeito caro citado no 400 de `probe` ambíguo. */
export const EFEITO =
  "esta edge dispara avisos de status de pedido por WhatsApp (mensagem tarifada) aos clientes";
