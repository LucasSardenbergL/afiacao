// Marcador de versão da edge `omie-sync-metadados`.
// Classificador da sonda (money-path, compartilhado): `_shared/sonda-versao.ts`.
//
// Efeito desta edge: reescreve o catálogo `omie_products` (upsert por página) e CARIMBA o marcador
// de frescor `sync_state` com `last_sync_at`/`last_page`.
//
// Entrou na 12ª leva (2026-09-05) pelo critério "escrita money-path no NOSSO banco", e é a
// continuação direta da 11ª: ela também estava na CLASSE CEGA do Passo 3 do `/fecho` — fora do
// mapa de fingerprints E importando `_shared/`, logo invisível para as vias (a) e (b) do
// `edges-pendentes.sh`. A via (c) (grafo de imports, #2170) fechou a ENUMERAÇÃO; o `versao.ts` é o
// que dá SUPRESSÃO por evidência positiva servida.
//
// ⚠️ SONDAR O BUNDLE PRÉ-SENSOR (a triagem de `docs/agent/deploy.md` §"O CUSTO da sonda, edge a
// edge", que decide `--caro`): CARA — não sonde às cegas. Sem `accounts` no corpo o default é
// `["vendas","colacor_vendas"]`, então `{"probe":true}` sincroniza as DUAS contas inteiras. E o run
// avança `sync_state`: um run ruim apaga o sinal de que foi ruim (a mesma armadilha da
// `omie-sync-estoque`).

export { classificarSonda, erroSondaAmbigua } from "../_shared/sonda-versao.ts";
import { criarRespostaSonda } from "../_shared/sonda-versao.ts";

/** Resposta da sonda desta edge, com a identidade embutida (ver `criarRespostaSonda`). */
export const respostaSonda = criarRespostaSonda("omie-sync-metadados");

// v1.6 (2026-12-14) — grava o controle de lote do cadastro (`produto_lote`, `dias_validade_lote`) em `metadata` via `_shared/omie-produto-lote.ts`; ausente ⇒ null (pré-requisito K5, spec F1 §6).
// v1.7 (2026-12-23) — a varredura invalida o conjunto de ausentes ao ABRIR: execução morta no meio não deixa mais a 2ª tentativa do dia confirmar ausência com o conjunto de ontem.
// v1.5 (2026-12-13) — fetch do Omie com teto de relógio (`chamarComRelogio`) + retentativa da página em falha transitória: o socket pendurado matava o run em silêncio (incidente saúde-dados 13/12, products_metadados/colacor).
// v1.4 (2026-11-21) — só re-empacota `_shared/zeramento-estoque.ts` (importa `avaliarCompletudeListagem`, que NÃO mudou): a trilha NULL do zeramento não roda aqui.
/** Atualize a cada mudança relevante de comportamento — é o que distingue bundle novo de velho. */
// v1.8: só anotações de tipo (erros do build-errors.log do Lovable). O JavaScript gerado do index.ts é idêntico ao da anterior.
// v1.9 (2026-12-31): sincroniza também o catálogo de condições de pagamento da Oben (condicoes.ts).
export const VERSAO = "v1.9-condicoes-pagamento";

/** Efeito caro citado no 400 de `probe` ambíguo. */
export const EFEITO =
  "esta edge reescreve o catálogo omie_products das duas contas e o de condições de pagamento, e carimba o marcador de " +
  "frescor sync_state — o run parcial apaga o sinal de que foi parcial";
