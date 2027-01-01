// Marcador de versão da edge `whatsapp-send-template`.
// Classificador da sonda (money-path, compartilhado): `_shared/sonda-versao.ts`.
//
// Efeito desta edge: dispara um template de WhatsApp ao cliente pela Cloud API da Meta. Além de irreversível, template é mensagem TARIFADA: o disparo às cegas custa dinheiro por unidade.
//
// Entrou na 11ª leva (2026-09-05) pelo critério "efeito FORA do nosso banco" (#1753): o que ela
// dispara não se desfaz com rollback. Mas o motivo IMEDIATO é outro e vale registrar — ela estava
// na classe cega do Passo 3 do `/fecho`: fora do mapa de fingerprints E importando `_shared/`,
// logo invisível para as vias (a) e (b) do `edges-pendentes.sh`. A via (c) (grafo de imports)
// fechou a ENUMERAÇÃO; o `versao.ts` é o que dá SUPRESSÃO por evidência positiva servida.

export { classificarSonda, erroSondaAmbigua } from "../_shared/sonda-versao.ts";
import { criarRespostaSonda } from "../_shared/sonda-versao.ts";

/** Resposta da sonda desta edge, com a identidade embutida (ver `criarRespostaSonda`). */
export const respostaSonda = criarRespostaSonda("whatsapp-send-template");

// v1.3 (PR-6, 2026-12-12) — tier comum e vaga do motor na reserva (migration 20261213120000); a conversa é
// achada pela MESMA chave do inbound (waChaveTelefone: estrangeiro '+dígitos') e o `to` sai da chave (+55 no
// BR — antes, um telefone sem 55 ia para outro país); recusa do provedor só com error.code/errors[].code.
// v1.4 (PR-6 r6, 2026-12-13) — retry pago só com código da ALLOWLIST de recusas síncronas da Cloud API
// (recusa.ts; código desconhecido = incerto) e a chave da conversa = a da tabela única de consentimento
// (formato inteiro validado; DDI estrangeiro e tab em volta não viram número BR).
/** Atualize a cada mudança relevante de comportamento — é o que distingue bundle novo de velho. */
// v1.5 (2026-12-21, follow-up do PR-6) — o vínculo conversa→cliente vem da RPC whatsapp_cliente_do_telefone (a
// MESMA do inbound): titular ÚNICO pela chave estrita do cadastro, numa só consulta; ambíguo ⇒ sem vínculo; falha
// de leitura ⇒ 500 antes de reservar. Antes: 1º casamento por variante larga numa leitura capada em 1000 linhas.
// v1.6 — mesmo comportamento da v1.5; o nome da RPC fica literal no call-site (o pré-flight de deploy o enxerga).
// v1.7 (2026-12-21) — proposta não posta se o dia de SP virou entre a reserva e o POST (virada.ts): a linha
// reservada vira failed com retry_seguro e a resposta é 409 vaga_recusada/data_divergente (P2 do Codex no #4716).
// v1.8 (2026-12-22) — resultado 'virada_do_dia' da reserva (WT432, migration 20261222030000) ⇒ 429 virada_do_dia;
// antes a virada na reserva das origens não-proposta saía como teto_excedido ("teto diário atingido — tente amanhã").
// v1.9 (2026-12-23, revisão do Fable) — na virada do dia, a liberação da reserva é tentada 2× e a resposta diz se ela
// ficou presa (reserva_liberada); falha ao ler a carteira ou reler a conversa ⇒ 500 antes de reservar (antes a conversa
// nascia sem operador, em silêncio); falhas de vínculo, carteira e conversa vão para o log.
// v1.10 (2026-12-23, 2ª revisão do Fable) — falha nossa antes da reserva responde 500 com `nada_reservado: true` (motor e
// status-pedido liberam o cliente em vez de tratar como "talvez saiu"); erro ao ler template/conversa deixa de sair como
// 404; reserva presa só é declarada depois de reler a linha.
// v1.11 (2026-12-24, revisão do Fable) — o POST ao provedor tem limite de 15 s; vencido, é send_incerto (nunca reenvia).
// v1.12 (2026-12-31, revisão retroativa do Codex) — o PARAR é reconferido no banco colado no POST (whatsapp_envio_veto,
// migration 20261231220000): vetado ou não conferido (3 s) ⇒ nada sai e a reserva volta com retry_seguro. Resposta: 409
// opt_out, 500 nada_reservado (não conferido, reserva desfeita) ou 409 vaga_recusada com o motivo. Sondado também antes da reserva: veto fora do
// ar (ou migration não aplicada) ⇒ 500 nada_reservado, sem gastar o teto diário.
export const VERSAO = "v1.12-parar-colado-no-post";

/** Efeito caro citado no 400 de `probe` ambíguo. */
export const EFEITO =
  "esta edge dispara um template de WhatsApp (mensagem tarifada) ao cliente";
