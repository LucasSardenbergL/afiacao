# /sales — P3 da revisão Codex: versão da tela antes do estado do pedido (2026-12-04)

**Achado (P3, clareza):** com o pedido excluído (`deleted_at`), um bundle antigo, que não manda `versao`,
receberia `pedido_excluido` antes de a edge validar a versão. Como esse front não conhece o código, ele mostraria "Tente novamente"
em vez de "Atualize o app".

**Conferido antes de implementar:** **não se reproduz.** Em `alterar_pedido` (edge `omie-vendas-sync`), a
validação `versaoDaEdicao` já vem antes da leitura de `sales_orders` e de `vereditoPedidoLocalEdicao`, de onde
sai `pedido_excluido`. Isso vale desde o #4258 (v1.54, 2026-11-27). Produção serve a v1.67 com a mesma fonte da
main: `pendencias:deploy` dá `confere`. O Codex provavelmente leu uma foto antiga do código.

**O que faltava de verdade:** nenhum teste fixava essa ordem. Inverter os blocos deixaria o CI verde e criaria
o P3. **Entrega:** uma asserção nova em `src/components/salesOrderEdit/__tests__/alterarPedidoEdge.test.ts`
(lê a edge como texto). Ela verifica que a recusa de versão é um `throw` (o front antigo só mostra o texto da edge no ramo de erro), que vem antes de
`.from("sales_orders")`, de `vereditoPedidoLocalEdicao(` e da reivindicação, e que, antes dela, o único `blocked` é
`edicao_desligada`.

**Falsificação:** commit antes, controle verde na mesma invocação e versão movida para depois do
`vereditoPedidoLocalEdicao` → vermelho (`expected 3208 to be less than 2088`). Depois, `git checkout --` restaura.

**Sem mudança de edge** ⇒ sem bump de `VERSAO`, sem fingerprint, sem deploy, sem migration, sem Publish.

**Resíduo (decisão do founder, não feito):** com o kill switch **ligado**, o bundle antigo recebe `edicao_desligada`,
que ele não conhece, e mostra "Tente novamente". Esse retorno não depende do estado do pedido, e o v1.64 o pôs
primeiro de propósito. A asserção acima fixa essa exceção explicitamente.

**Lição:** antes de "corrigir a ordem" apontada por uma revisão, procure o artefato na `origin/main` e na fonte
servida (ledger). Revisor que lê uma foto antiga aponta bug já resolvido, e o valor que sobra é **fixar** o
invariante com teste falsificado.
