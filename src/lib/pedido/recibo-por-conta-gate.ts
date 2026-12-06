// 2.2 · PR-B3 — gate do recibo por conta NO FRONT.
//
// Por que uma constante e não a flag do banco: o front não tem como LER `private.recibo_por_conta_habilitado()` (REVOKE
// de authenticated), e a única pista seria chamar `abrir_ou_retomar_rascunho`, que NÃO confere a flag e GRAVA um
// `pedido_rascunho` mesmo desligada. Perguntar ao banco a cada envio mudaria o legado (uma escrita nova por pedido).
// Com a constante em `false`, o envio legado não toca rascunho, recibo nem leitura de recibo — idêntico a origin/main.
//
// Quem liga é o B4, NO MESMO PR que recria a flag do banco devolvendo `true` (o Publish e a migration andam juntos; o
// bundle antigo que o SW ainda serve é o "resíduo aceito" do desenho v2 §4). Autoatendimento (cliente) fica no legado
// mesmo ligado: `abrir_ou_retomar_rascunho` exige `cap_pedido_escrever`, que o cliente não tem — decisão do B4.
export const RECIBO_POR_CONTA_NO_FRONT = false;

export function reciboPorContaNoFront(): boolean {
  return RECIBO_POR_CONTA_NO_FRONT;
}
