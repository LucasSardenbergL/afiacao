# Revisão /sales — leva 3, fecho: L2-e, #21 e os 2 pedidos ocultos (2026-11-28)

O founder delegou à sessão as três decisões que fechavam a leva 3 ("decida você como terminar o
roadmap"). Cada uma foi decidida com evidência da prod (psql-ro) e da história do código.

## L2-e — a linha "Desconto" do cupom: uma regra para as duas vias (corrigido neste PR, só front)
- **Divergência:** o cupom avulso (`OrderPrintLayout`) mostrava a linha legada de desconto só para os CNPJs
  das 3 empresas do grupo; o lote (`buildPrintHtml`) só para 3 CNPJs de clientes.
- **Intenção original:** a regra nasceu em 2026-04-08 (`104d012e2`, "Hide discount line in print for most
  orders") com os 3 clientes — Calha Box, Delta Interiores e Saligna Móveis (261, 379 e 195 pedidos
  vivos). Em 2026-04-09 (`708099532`, "Atualizou endereços e CNPJs") o pedido era corrigir os CNPJs das
  EMPRESAS, que o bot tinha cadastrado com esses mesmos 3 valores; a troca de texto atingiu também a
  lista de desconto do avulso. O lote, extraído depois (#194), ficou com a original.
- **Decisão:** vale a regra original. `CNPJS_CLIENTES_COM_DESCONTO` + `mostraDescontoLegado()` em
  `OrderPrintLayout.tsx`, usados pelas duas vias. As empresas do grupo (1, 7 e 0 pedidos como cliente)
  deixam de ver a linha no avulso.
- **Prova:** testes nas duas vias (cliente da regra sim, empresa do grupo não) e falsificação com 3
  sabotagens (lista do grupo, avulso sem a regra, lote sem a regra) vermelhas em `LC_ALL=C` e `pt_BR.UTF-8`,
  com controle verde na mesma invocação.

## #21 — "Valor dos pedidos" conta PVs distintos (decidido; resíduo histórico registrado, sem migration)
- **Regra:** o valor do recorte conta **PVs distintos**. Na dupla recibo do app + linha importada do
  mesmo PV, a importada é a autoridade (desenho de 20261001100001).
- **Medido na prod:** 24 pares vivos, R$ 13.419,56 contados duas vezes num universo de R$ 644,7 milhões.
  Todos de 06/04 a 08/08/2026; **nenhum par nasceu depois** (nos últimos 90 dias, 1 linha do app tem
  PV, sem gêmea). Os recortes do dia a dia (Hoje, 7 dias, mês) não alcançam nenhum par.
- **Por que não há migration agora:** é um resíduo finito e parado, e corrigir exige recriar a view
  quente `order_feed` (molde TRAVA→PRE→CREATE→PÓS, prova PG17, apply). **Gatilho para fazer:** um par
  novo — `SELECT count(*) FROM sales_orders a JOIN sales_orders i ON i.id = a.gemeo_importado_id WHERE
  a.deleted_at IS NULL AND i.deleted_at IS NULL AND a.created_at > '2026-08-09'` diferente de 0. A
  correção é na view: o ramo `sales` deixa de fora a linha do app cuja gêmea importada está viva (a lista
  e o `order_feed_total` continuam batendo, porque leem a mesma view).

## Os 2 pedidos ocultos sem explicação (decidido: ficam ocultos; nada a escrever)
- **`da6c89da…` (PV 13600 da Oben, R$ 2.157,50):** a tentativa de restaurá-lo (envelope com PÓS) foi
  **barrada pelo próprio banco**: o trigger durável `trg_sales_orders_pv_excluido_omie` manteve o
  `deleted_at`. Em `omie_pv_conferencia` o Omie afirmou duas vezes que o PV está ausente (25/11, 03:17 e
  05:17 UTC) e a baixa foi aplicada. É baixa legítima de PV excluído no Omie. A transação voltou inteira
  (conferido por psql-ro: `deleted_at` igual, nenhuma marca criada).
- **`1a3c47e6…` (pedido do app, R$ 1,70):** criado às 21:10 e excluído às 21:25 de 21/11, com cara de
  teste; nenhuma conferência do Omie aponta presença. Restaurar só devolveria lixo à lista.
- **Lição:** o rótulo "sem explicação" vinha de procurar a prova só no log do reconciliador. A fonte
  durável é `omie_pv_conferencia` (`aplicado_em`), e o trigger que a respeita é a última linha de defesa:
  ele impediu que um palpite meu ressuscitasse uma baixa.
