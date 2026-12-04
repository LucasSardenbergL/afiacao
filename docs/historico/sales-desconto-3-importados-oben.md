# /sales: desconto dos 3 importados da Oben (10068, 10116, 12227)

Follow-up 3 da leva 11 ([sales-leva11-frente-a.md](sales-leva11-frente-a.md)). Os três pedidos ficavam brutos porque 2 das 7 linhas de cada um tinham `order_items.desconto_valor` NULL. Ausente ≠ zero, e por isso a receita da linha (omie-vendas-sync, sync-reprocess, fin-valor-cockpit) e o total do cabeçalho (migration `20261202160000`, caso B3) não descontavam nada.

## Por que estavam NULL (psql-ro, 2026-12-04)

Nos três pedidos as duas linhas NULL são **gêmeas**: mesmo SKU, quantidade e preço no mesmo pedido.

| Pedido | Linhas gêmeas | Demais 5 linhas |
|---|---|---|
| 10068 (cancelado) e 10116 | 8689743841 ×1 a R$ 830 | apuradas (uma com 69,50) |
| 12227 | 8690087234 ×1 a R$ 153,90 | apuradas |

O `omie-desconto-backfill` (v1.6) concilia linha local e item do Omie pela **unicidade do trio** (SKU, qtd, preço) e recusa `ambiguo` quando duas linhas compartilham o trio. Isso está certo por desenho: sem identidade, ele não sabe qual desconto vai em qual linha. Re-rodar o backfill não resolveria, porque a recusa é determinística. Mudar a regra seria código novo na edge, com deploy e sonda, para resolver 6 linhas.

## O que o Omie diz (ConsultarPedido, só leitura)

Lido por `scripts/omie-consultar-desconto-pedidos.ts`, que usa a **mesma régua** da edge (`descontoItemOmie` + `conferirTotalPedido`):

- **10068 e 10116:** os dois itens gêmeos vêm `tipo_desconto P`, 0 %, `valor_desconto 0`, ou seja, um zero **informado**. `total_pedido.valor_descontos` = 69,50, que é só a linha 8689776554 (10 %). `valor_total_pedido` = 4.580,50. Conferência: `confere`.
- **12227:** os dois itens gêmeos vêm `P`, 10 %, 15,39 cada. `valor_descontos` = 161,72, igual à soma das 7 linhas. `valor_total_pedido` = 2.085,88. Conferência: `confere`.

Como os gêmeos de cada pedido têm desconto **igual**, qualquer atribuição dá o mesmo multiconjunto. A ambiguidade que o backfill evita (trocar o desconto de um irmão) não existe aqui.

## A correção

Arquivo: `db/2026-12-04-sales-desconto-3-importados-oben.sql`, aplicado pelo envelope `bun run db:aplicar`.

- As 6 linhas são gravadas pela RPC do próprio backfill, `desconto_backfill_aplicar`, que faz compare-and-set na base (SKU, qtd, preço) e só escreve onde o valor ainda é NULL.
- O cabeçalho passa para total = subtotal = Σ round(qtd × preço − desconto, 2), a mesma convenção que a leva 11 aplicou aos outros 33 importados. O resultado bate com o `valor_total_pedido` do Omie.
- Valores **antes**, para desfazer: total = subtotal = 4.650 · 4.650 · 2.247,60, e as 6 linhas NULL.
- A deriva é fail-closed: um pedido fora do estado medido aborta tudo. Há postcondição com `SET CONSTRAINTS ALL IMMEDIATE`, e o arquivo é idempotente: re-rodar dá `ja_apuradas=6` e 0 cabeçalhos.

Não há derivado a regenerar. A receita da linha é calculada na leitura a partir de `desconto_valor`, e o cockpit relê as tabelas a cada execução.

## Evidência

- **Antes** (psql-ro, 2026-12-04): total = subtotal = 4650 · 4650 · 2247,6. Em cada pedido, 2 das 7 linhas (as gêmeas) estavam com `desconto_valor` NULL.
- **Codex** (`scripts/codex-async.sh`, uma rodada sobre o SQL): **sem P1**. Ele confirmou que a atribuição às gêmeas é segura, que o zero informado é prova suficiente e que o total do cancelado 10068 segue a convenção. Os três P2 e o P3 foram incorporados:
  - as 21 linhas ficaram fixadas como medidas, não só as 6, porque só a soma aceitaria descontos trocados entre SKUs ou preço NULL;
  - o hash completo é comparado com `IS DISTINCT FROM`, porque um hash NULL escapava do `NOT LIKE`;
  - as 21 linhas são travadas com `FOR UPDATE` antes da pré-condição;
  - o retorno da RPC é comparado de forma null-safe.
- **Falsificação da guarda de deriva** (psql-ro, numa só invocação): o controle deu verde. Quatro sabotagens deram vermelho, cada uma no pedido certo: desconto de linha não-alvo 69,5→69,4 (10068), hash trocado (12227), linha a menos (12227) e desconto-alvo 15,39→15,38 (12227).
- **Ensaio:** `db:aplicar --ensaio` verde, com `aplicadas=6, ja_apuradas=0, cabecalhos_atualizados=3`.
- **Apply:** `bun run db:aplicar`, tentativa **#1744**, que virou recibo. sha256 `538bcee3…`, commit `00e3cb7d8`. Mesma saída do ensaio. Depois do apply, o gate `assert-verde-por-ausencia` exigiu `IS DISTINCT FROM` em vez de `<>` nos dois `count(*)` da postcondição. É uma troca sem efeito semântico, porque `count(*)` nunca é NULL, mas ela muda os bytes do arquivo no repo: os bytes aplicados são os do sha `538bcee3…`. O arquivo editado foi re-ensaiado contra a prod já corrigida e deu `aplicadas=0, ja_apuradas=6, cabecalhos=0`, o que confirma a idempotência.
- **Depois** (psql-ro, outra conexão): 10068 e 10116 com total = subtotal = líquido = **4.580,50** e Σ desconto 69,50; 12227 com **2.085,88** e Σ desconto 161,72. Nenhuma linha NULL. As gêmeas ficaram com 0 · 0 · 0 · 0 · 15,39 · 15,39. Os valores são iguais aos do Omie (`valor_descontos` e `valor_total_pedido`).

## Um reprocesso futuro desfaz isso?

Não. As 21 linhas não têm `omie_codigo_item`. Por isso o `reconciliar_pedidos_omie` não consegue parear as gêmeas pelo SKU (o SKU repete), então apaga as duas e as reinsere com o desconto da leitura. Essa leitura usa a mesma régua `descontoItemOmie` e devolve 0 e 15,39, nunca NULL. O resultado é o mesmo valor, sem regressão.

## Lição

`ambiguo` no backfill é recusa **por desenho** e não se resolve re-rodando. Quando os itens gêmeos do Omie têm desconto igual e o total do pedido confere, a atribuição não depende do pareamento e pode ser feita por envelope dirigido, pela RPC do próprio writer. Se algum dia aparecer um caso com gêmeos de desconto **diferente**, a soma por pedido continua decidível, mas o valor por linha não, e aí o certo é manter NULL.
