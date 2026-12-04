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

_(preenchido após o apply: ensaio, apply, psql-ro antes/depois, Codex)_
