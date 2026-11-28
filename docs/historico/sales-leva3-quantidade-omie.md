# /sales leva 3, fatia C — quantidade do Omie sem fabricar (L2-a)

**Data:** 2026-11-28 · **Edges:** `omie-vendas-sync` v1.58, `sync-reprocess` v1.23 · **Sem migration · sem Publish** · **Revisão:** Caminho B (sem-codex: cota do Codex esgotada até 02/12), adversarial por subagente.

## O defeito

Cinco escritores liam a quantidade do item Omie como `prod.quantidade || 1`: o `sync_pedidos` e o
`reparar_orfaos_itens` da `omie-vendas-sync`, a reconciliação da `sync-reprocess`, o
`apurarSubtotalPedido`/`construirItemsJson` de `_shared/omie-pedido.ts` e a base do desconto da
edição (`_shared/edicao-desconto-omie.ts`). Com isso, "o Omie não informou" e "o Omie informou 0"
viravam a mesma coisa: **uma unidade inventada**, que ia para o subtotal do pedido, para
`order_items.quantity`, para o items-jsonb (cupom) e para a base do desconto.

## Por que `null` não basta (medido na prod, 2026-11-28, `psql-ro`)

- `order_items.quantity` é `numeric NOT NULL DEFAULT 1`.
- `criar_pedidos_com_itens` e `reconciliar_pedidos_omie` fazem `coalesce((it->>'quantity')::numeric, 1)`.

Mandar `null` à RPC fabricaria o mesmo 1, só que no servidor. Não há onde gravar "não sei".

## A decisão

Mesmo precedente do desconto ilegível (2026-09-10): **fail-closed por PEDIDO**.

- `quantidadeOmie(raw)` (régua igual à de `precoUnitarioOmie`, com corpo próprio): ausente, `''`,
  negativo, NaN ou Infinity → `null`; **0 → 0** (é dado); finito ≥ 0 → o número.
- `apurarSubtotalPedido` ganha `itensQuantidadeIlegivel`: item **com código** (vira linha) e
  quantidade `null` → `subtotal: null`. O teste vem antes do teste de preço, porque o item sem preço
  também vira linha e grava `quantity`.
- Os escritores pulam o pedido **com motivo próprio**, separado do desconto ilegível:
  `pedidosQuantidadeIlegivel`/`amostraQuantidadeIlegivel` (sync), `quantidadeIlegivel`/`…Amostra`
  (reparo), `quantidade_ilegivel`/`…_amostra` no metadata e linha no `error_message` (reprocess).
- Depois do guard, os laços leem `quantidadeSabidaOmie`, que **lança** se o guard sumir, em vez de
  inventar a unidade.
- O items-jsonb grava `quantidade: null` (só sobra em item sem código, que não vira linha); a base
  do desconto da edição sem quantidade é `null` → a régua degrada → item acusado (fail-closed).

**Efeito medido no acervo:** 0 de 74.119 linhas com quantity 0 ou nula. O acervo não distingue o 1
fabricado do real (37.463 linhas com 1). Quem mede daqui para a frente são os contadores novos no
`fin_sync_log`/`sync_reprocess_log`.

## Provas

- Deno, executando: `_shared/omie-pedido_test.ts` (régua, zero = 0, ausente/negativa/NaN/sem preço
  derrubam, controle legível na mesma rodada, sem código fora, os dois motivos independentes,
  items-jsonb) e `sync-reprocess/apuracao-pedidos_test.ts` (registro, consolidação, teto de amostra,
  null quando não montou).
- Vitest textual (fiação): `src/__tests__/edge-money-path-invariants.test.ts`, describe `L2-a`. Os
  dois guards da `omie-vendas-sync` vêm antes da leitura sabida e do guard do desconto; o guard do
  reprocess vem antes do subtotal; nenhum escritor contém `quantidade || 1`/`?? 1`, com calibração.
- **Falsificação:** 9 sabotagens, uma camada por vez, nos dois locales (`LC_ALL=C` e
  `pt_BR.UTF-8`), com controle verde das duas suítes na mesma invocação antes de sabotar. 18/18
  ficaram vermelhas no ramo certo (marcador ASCII casado): ausente→1, zero→1, apurar não conta,
  sabida inventa 1, reprocess não registra, amostra sem teto, reparo sem guard, edição volta ao `|| 1`,
  reprocess sem guard.

## Deploy

Duas edges, **sem ordem entre elas**: as duas só RECUSAM publicar o pedido, e nenhuma reescreve o
que a outra gravou. Uma no ar sem a outra mantém o comportamento antigo só nela. Quem decide o que
falta é `bun run pendencias:deploy`. Toca `_shared/`, então a prova do bundle é a sonda de `fonte`.

## Fora do escopo (pontos que o grep achou)

Leitores no front com `quantity || 1` / `?? 1`: `OrderCard.tsx`, `OrderItemsPricing.tsx`,
`salesOrders/feed.ts` (itens de OS), `useAdminOrderDetail.ts`, `scoring/margin.ts`. Também
`analyze-unified-order` (prompt da IA de ferramentas). Não são escritores do pedido Omie. Ficam
para uma entrega própria, se o founder quiser.

## Revisão adversarial (Caminho B, sem-codex)

Veredito do subagente: **aprovar com ressalvas**, nenhuma ALTO. Foram aplicadas no PR:

- o pin agora vigia a classe (`Number(prod.quantidade) || 1`, `qtd ?? 1`), com calibração;
- o oráculo legado do teste "bit a bit" voltou à forma literal (`|| 1`);
- a prosa da edição foi corrigida: sem base, desconto percentual sai "ilegivel", em valor sai "desconto", e sem desconto não há o que acusar.

Ficaram registradas, sem correção:

- O reparo de órfão (`reparar_orfaos_itens`) não grava `fin_sync_log`. O contador dele fica na resposta e no console, como o `descontoIlegivel`.
- Nenhum leitor consulta ainda os contadores de "não publicado". Para medir, basta uma query em `fin_sync_log.results->'pedidosQuantidadeIlegivel'` e em `sync_reprocess_log.metadata->'quantidade_ilegivel'`.
- `omie-vendas-sync/revisao-credito.ts` faz `Number(it.quantidade) || 0` sobre o PV lido. O erro vai para o lado conservador: dispara a revisão de crédito e não grava dinheiro.
- Pedido antigo com o 1 fabricado e quantidade hoje ausente fica congelado na revisão anterior pelo reprocess. Isso é inerente à coluna NOT NULL, e o caso fica registrado na amostra.
