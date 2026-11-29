# /sales/print — leva 6: fuso de SP, payload calado, formas com erro, dia paginado (2026-11-29)

Fecha os dois irmãos que a leva 5 deixou anotados em [sales-leva5-revisao-final.md](sales-leva5-revisao-final.md) ("Fora desta leva"), mais dois achados que a sessão da leva 6 de `/sales` (orçamentos) pediu para entrarem aqui, porque são do mesmo arquivo (`SalesPrintDashboard.tsx`). Só front: sem migration e sem edge.

## O que mudou

| # | Achado | Correção |
|---|---|---|
| P2-A | `/sales/print` decidia o dia, o período (manhã/tarde) e a hora pelo fuso do NAVEGADOR, mas o cupom impresso já sai no relógio de SP. Num navegador em UTC, o pedido de 22:30 de SP do dia 28 (01:30Z do dia 29) aparecia no dia 29 como "manhã", e o cupom dizia 28/11 22:30. | `lib/pedido/dia-civil.ts` passa a receber o dia como `yyyy-MM-dd` e decide por `diaDoPedido`/`horaDoPedido` (SP; a data-pura do Omie segue no dia UTC). A janela da query é a união do dia UTC com o dia de SP, via `spDayRangeUtc`. `getPeriod` usa `paredeSP`. O "hoje" do painel é `hojeSP()`. Também corrigidos os outros consumidores: `VendasFerramentas` (KPI "pedidos hoje", com `hojeSP` lido uma vez para a chave e a busca) e `SalesQuotes` (data do orçamento via `formatarDataPedido`). |
| P2-B | Se a RPC `staff_get_sales_order_payload` falhava, só havia `console.warn`. Os cupons saíam sem "Prazo"/"Vencimentos", e a falha ficava 60 s em cache na key do dia. | Espelho do `/sales` (leva 5, P2-2): a linha sai marcada `payloadIndisponivel`; no clique de impressão vai o toast à equipe "Cupom impresso sem a condição de pagamento" e `invalidateQueries(['sales-print','sales',dayStart])`. |
| (a) | O invoke `listar_formas_pagamento` RETORNA o erro em vez de lançar. `lerRespostaFormas(null)` virava "lista vazia não degradada", e a via saía com o código cru sem o aviso da conta. | `error` lido → a conta entra em `contasDegradadas` → `AvisoFormasPagamento` nomeia a conta. |
| (c) | As leituras do dia (`sales_orders`, `orders`) e a RPC de payload não paginavam. O PostgREST capa em 1.000 linhas em silêncio (o pico medido é de 68/dia; a defesa é barata). | `fetchAllPages` com `.order(created_at)+.order(id)`; RPC de payload em lotes de 500. |
| Rev. | Revisão Caminho B (Fable): data-pura das 12:00Z caía em "tarde" pelo relógio UTC. | Data-pura não tem hora real → fica em "manhã" nos dois regimes (00:00Z e 12:00Z). |

Avaliado e deixado como está: `buildPrintHtml.ts` `frete: order.frete || 0` / `total: order.total || 0`. `total` é `NOT NULL` em `sales_orders` e `orders`, e `frete` nem é selecionado nem renderizado pelo cupom (`OrderPrintLayout` só o declara no tipo). O `|| 0` não chega ao papel.

## Prova

- Testes por achado: `dia-civil.test.ts` (instantes absolutos, casos 22:30/00:30 SP, data-pura 00:00Z/12:00Z, borda sem duplicação, seletor), `print/types.test.ts` (`getPeriod` 01:30Z→tarde, 12:01Z→manhã, data-pura→manhã; `algumSemPayload`), `SalesPrintDashboard.leituras.test.tsx` (P2-B com controle; formas com erro; 1.001 pedidos → 2 páginas e payload do 1.001º com Prazo; mock de `.range` e da RPC capando em 1.000 como o PostgREST), `SalesQuotes.accountGuard.test.tsx` (10:00Z → "07:00").
- Falsificação com o código commitado, uma sabotagem por vez, controle verde na MESMA invocação, matriz TZ {America/Sao_Paulo, Asia/Tokyo, America/Los_Angeles, UTC} × `LC_ALL` {C, pt_BR.UTF-8}:
  - Rodada 1 (8 sabotagens: dia local, hora local, período local, janela só UTC, sem marcador, sem invalidate, toast trocado, SalesQuotes local): todas vermelhas fora de SP. As de fuso podem ficar verdes em SP (S2, S3, S8 ficaram), que é o esperado, porque o bug só existe fora de SP. Resultado: `falha=0`.
  - Rodada 2 (4 sabotagens: formas ignorando o erro do invoke, sem paginação, payload sem lote, data-pura pelo relógio): todas vermelhas nas 8 combinações. Resultado: `falha=0`.
- Revisão independente: Caminho B (subagente Fable, `sem-codex:` — Codex sem cota até 02/12/2026), 0 P0/P1. P3 conscientemente fora: aviso dispara mesmo com popup bloqueado (mesmo padrão pré-existente de `avisarDescontos`); invalidate refaz também a leitura de contato (registrada no ledger) a cada clique enquanto a RPC falhar.

## Fora desta leva (anotado)

- `buildPrintHtml.ts`: os defaults `'UN'` e `'Cliente'` (achado P2-9 da revisão final do Fable). O `'Cliente'` já é barrado pelo bloqueio de impressão enquanto o nome não foi lido.
- `OrderPrintLayout.tsx:68`: `/vista/i` casa "À vista/30/60" e some o "a definir no faturamento" (P2-12, outro módulo).
- `paredeSP` em navegador com horário de verão: 1 h por ano deslocada fora do Brasil (herdado da leva 5).
