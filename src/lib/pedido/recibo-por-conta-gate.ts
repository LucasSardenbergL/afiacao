// 2.2 · PR-B3 — gate do recibo por conta NO FRONT.
//
// Por que uma constante e não a flag do banco: o front não tem como LER `private.recibo_por_conta_habilitado()` (REVOKE
// de authenticated), e a única pista seria chamar `abrir_ou_retomar_rascunho`, que NÃO confere a flag e GRAVA um
// `pedido_rascunho` mesmo desligada. Perguntar ao banco a cada envio mudaria o legado (uma escrita nova por pedido).
// Com a constante em `false`, o envio legado não toca rascunho, recibo nem leitura de recibo — idêntico a origin/main.
//
// LIGADO no B4b (2026-12-07), no MESMO PR da migration 20261207230000 que recria a flag do banco devolvendo `true`.
// Ordem da virada: a migration vai ANTES do Publish (front ligado com banco desligado = PREPARAR_ENVIO_DESLIGADO em
// todo envio do Novo Pedido). O bundle antigo que o SW ainda serve é o "resíduo aceito" do desenho v2 §4.
// Autoatendimento (cliente) fica no legado mesmo ligado: `abrir_ou_retomar_rascunho` exige `cap_pedido_escrever`.
// Rollback: esta constante volta a `false` + Publish, junto do db/2026-12-07-recibo-b4b-rollback-flag.sql.
const RECIBO_POR_CONTA_NO_FRONT = true;

export function reciboPorContaNoFront(): boolean {
  return RECIBO_POR_CONTA_NO_FRONT;
}
