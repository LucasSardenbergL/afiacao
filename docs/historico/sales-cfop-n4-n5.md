# /sales: CFOP na edição, N4 e N5 da revisão final (2026-12-02)

Achados PLAUSÍVEIS da revisão final Fable (2026-12-01) sobre `planoCfopDaReinclusao` (`supabase/functions/omie-vendas-sync/edicao-omie.ts`).

## Medição antes de mexer (psql-ro, 2026-12-02)

- **Nenhuma edição pelo fluxo novo rodou em prod:** `pedido_edicao_omie_tentativa` está vazia. Não existe leitura real do `ConsultarPedido` guardada.
- **`sales_orders.omie_payload.det` não serve de prova:** guarda o que FOI enviado ao Omie. O app não manda CFOP, então 0 de 27 têm CFOP, e isso não diz nada sobre o que o Omie devolve.
- **`omie_products.metadata.cfop` está vazio:** 0 de 8.107 produtos, nas duas contas. O cadastro não tem CFOP por produto.
- **`venda_items_history` (NFs da Oben, de 2025-10-21 a 2026-12-02):** nenhuma das 3.970 NFs mistura CFOPs.
  - Aparecem 5102 (5.181 itens), 6102 (3.431), 6108 (14), 6202 (5) e 5101 (1). Nenhum ST (5405).
  - Nenhum item de NF dos últimos 30 dias está sem CFOP. Foram 285 NFs no período, contra 417 PVs da Oben criados pelo app.
  - Leitura: o Omie preenche o CFOP no PV conforme a operação (interna ou interestadual), não conforme o produto.

## O que mudou (edge v1.63-cfop-diagnostico, mais o front)

- **N5:** a herança do CFOP do PV para um SKU novo fica como está. É o que o Omie faz na Oben, e a evidência foi documentada no código.
  - A Colacor não tem NF nessa tabela, então lá a herança segue sem prova.
  - Um PV da Colacor com CFOPs mistos já é recusado (`pv_misto`).
- **N4:** a recusa passou a devolver `diagnostico`, e a edge o repassa no resultado como `cfop_diagnostico`.
  - `pv_sem_cfop`: o Omie não trouxe CFOP em nenhum item. Tem motivo próprio, em vez do genérico "CFOPs diferentes".
  - `pv_misto`: SKU novo num PV com CFOPs diferentes.
  - `sku_ambiguo`: o mesmo SKU aparece com CFOPs diferentes.
  - A tela leva o diagnóstico ao `track('pedido.edicao_bloqueada')`, só com valores da allowlist `DIAGNOSTICOS_CFOP`.
  - O `alterarPedidoEdge.test.ts` confere que a lista do front e a união do tipo na edge são iguais.
  - O comportamento continua fail-closed: nada novo vai ao Omie.

## Quando medir o N4

O sinal é o evento `pedido.edicao_bloqueada` com `cfop_diagnostico='pv_sem_cfop'`, comparado com as edições concluídas (`pedido_edicao_omie_tentativa` com `desfecho='concluida'`):

- Se as primeiras edições reais recusarem com `pv_sem_cfop`, o `ConsultarPedido` não devolve CFOP. A próxima fase é decidir de onde vem o CFOP.
- Se concluírem, o `omie_payload.det` relido pela liberação (`recibo.det`) passa a mostrar o CFOP que o Omie devolve.

## Provas

- Deno `edicao-omie_test.ts`: 54 testes verdes.
- Vitest, 2 arquivos: 78 testes verdes.
- Falsificação: 3 sabotagens, uma por camada (regra pvSemCfop, spread do track, união do tipo). As três deram vermelho e foram restauradas.
