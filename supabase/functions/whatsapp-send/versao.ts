// Marcador de versão da edge `whatsapp-send`.
// Classificador da sonda (money-path, compartilhado): `_shared/sonda-versao.ts`.
//
// Efeito desta edge: envia uma mensagem de WhatsApp de texto livre ao cliente, pela Cloud API da Meta. Mensagem entregue não se desfaz — não há caminho de diagnóstico barato.
//
// Entrou na 11ª leva (2026-09-05) pelo critério "efeito FORA do nosso banco" (#1753): o que ela
// dispara não se desfaz com rollback. Mas o motivo IMEDIATO é outro e vale registrar — ela estava
// na classe cega do Passo 3 do `/fecho`: fora do mapa de fingerprints E importando `_shared/`,
// logo invisível para as vias (a) e (b) do `edges-pendentes.sh`. A via (c) (grafo de imports)
// fechou a ENUMERAÇÃO; o `versao.ts` é o que dá SUPRESSÃO por evidência positiva servida.

export { classificarSonda, erroSondaAmbigua } from "../_shared/sonda-versao.ts";
import { criarRespostaSonda } from "../_shared/sonda-versao.ts";

/** Resposta da sonda desta edge, com a identidade embutida (ver `criarRespostaSonda`). */
export const respostaSonda = criarRespostaSonda("whatsapp-send");

/** Atualize a cada mudança relevante de comportamento — é o que distingue bundle novo de velho. */
// v1.2 (2026-12-31, revisão retroativa do Codex) — PARAR recebido e ainda não registrado (pendência do inbound) também
// barra: whatsapp_envio_veto (migration 20261231220000) colado no POST ⇒ 409 parada_pendente; não conferido ⇒ 500.
// Sem a migration, a edge não envia nada.
// v1.3 (2027-01-01) — uma intenção, no máximo um POST: a tela manda `chave` (obrigatória; sem ela 400) e a edge reserva em
// whatsapp_texto_reservar (migration 20270101180000) antes de enviar; incerto nunca reenvia. Destino sai da phone_key.
// Sem a migration, a edge não envia nada.
export const VERSAO = "v1.3-reserva-antes-do-post";

/** Efeito caro citado no 400 de `probe` ambíguo. */
export const EFEITO =
  "esta edge envia mensagem de WhatsApp ao cliente pela API da Meta";
