// Marcador de versão da edge `pedido-programado-extrair`.
// Classificador da sonda (money-path, compartilhado): `_shared/sonda-versao.ts`.
//
// Efeito desta edge: extrai o PDF do pedido de compra com o Claude (token pago) e, só para pedido
// 'extraindo'/'erro_extracao', troca os itens (recusa se algum já foi enviado) e ativa o header — numa transação, pelas RPCs
// `pedido_programado_extracao_*` (migration 20270101200300; a edge v1.3 depende dela aplicada).
//
// Entrou na 12ª leva (2026-09-05) pelo critério "escrita money-path no NOSSO banco", e é a
// continuação da 11ª: ela também estava na CLASSE CEGA do Passo 3 do `/fecho` — fora do mapa de
// fingerprints E importando `_shared/`, logo invisível para as vias (a) e (b) do
// `edges-pendentes.sh`. A via (c) (grafo de imports, #2170) fechou a ENUMERAÇÃO; o `versao.ts` é o
// que dá SUPRESSÃO por evidência positiva servida.
//
// ⚠️ SONDAR O BUNDLE PRÉ-SENSOR (a triagem de `docs/agent/deploy.md` §"O CUSTO da sonda, edge a
// edge", que decide `--caro`): BARATA e INEQUÍVOCA. `{"probe":true}` não traz
// `pedido_programado_id`, e o guard devolve 400 antes do Storage, antes da Anthropic e antes do
// delete dos itens.

export { classificarSonda, erroSondaAmbigua } from "../_shared/sonda-versao.ts";
import { criarRespostaSonda } from "../_shared/sonda-versao.ts";

/** Resposta da sonda desta edge, com a identidade embutida (ver `criarRespostaSonda`). */
export const respostaSonda = criarRespostaSonda("pedido-programado-extrair");

/** Atualize a cada mudança relevante de comportamento — é o que distingue bundle novo de velho. */
export const VERSAO = "v1.3-so-em-extracao-gravacao-atomica";

/** Efeito caro citado no 400 de `probe` ambíguo. */
export const EFEITO =
  "esta edge paga tokens da Anthropic para extrair o PDF e, num pedido em extração, TROCA os " +
  "itens ainda sem envio (delete + insert em pedidos_programados_itens) e ativa o pedido " +
  "programado";
