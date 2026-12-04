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

## Fechamento (2026-12-04): leitura direta no Omie

`pedido_edicao_omie_tentativa` continuava vazia, então o sinal planejado acima nunca chegaria sozinho. Em vez de esperar, a premissa foi lida direto no Omie com `scripts/omie-consultar-cfop-pedidos.ts`: só `ConsultarPedido`, nada gravado. O script classifica cada PV pelo próprio `planoCfopDaReinclusao`, simulando duas edições: reenviar os mesmos SKUs, e incluir um SKU novo.

**Amostra:** 123 PVs do espelho `sales_orders`, das duas contas que a edição escreve (`oben` e `colacor`). Entraram todos os PVs em `importado`/`separacao` dos últimos 60 dias e os 40 faturados mais recentes de cada conta. A Colacor SC é só de leitura na edge (autocadastro) e não entra na edição.

| Conta | PVs lidos | Etapa 10 | Etapa 60 | Itens | Item sem CFOP | `pv_sem_cfop` | `sku_ambiguo` | PV com CFOPs mistos |
|---|---|---|---|---|---|---|---|---|
| Oben | 64 (+1 apagado no Omie) | 19 | 45 | 125 | 0 | 0 | 0 | 0 |
| Colacor | 58 | 18 | 40 | 105 | 0 | 0 | 0 | 4 |

- O CFOP vem em `det[].produto.cfop`, com ponto (`"5.102"`). `det[].imposto` não traz CFOP.
- Nenhum PV em etapa 20 na amostra. A edição aceita 10 e 20; o formato do `det` é o mesmo.

### N4: fechado

O `ConsultarPedido` devolve CFOP em todos os itens, nas duas contas: 230 de 230. Nenhum PV cairia em `pv_sem_cfop` ou `sku_ambiguo`. O recurso `cfop_diagnostico` fica como guarda, sem mudança.

### N5: confirmado na Oben, derrubado na Colacor

- **Oben:** nenhum PV mistura CFOPs (64 de 64). Dos 90 SKUs, os 6 que variam entre PVs só variam entre 5.102 e 6.102 (interna × interestadual). O CFOP segue a operação, então herdar o CFOP do PV no SKU novo está certo.
- **Colacor:** o CFOP segue o **produto** e também o **cliente**:
  - aparecem 5.101 (17 itens), 5.102 (45), 5.405 (36), 5.401 (1) e 6.102 (6);
  - 4 dos 40 faturados misturam CFOPs no mesmo PV (5.101+5.102, 5.405+5.101, 5.405+5.102). Com a regra antiga, 4 dos 58 PVs recusariam o SKU novo por `pv_misto`;
  - 16 faturados são só 5.405 (ST). Num PV todo 5.102, um produto em ST herdaria 5.102: **CFOP inventado**, que o `pv_misto` não pegava;
  - nem o SKU fixa o CFOP: 9 dos 76 SKUs aparecem com CFOPs diferentes em PVs diferentes (5.102 × 5.405 × 5.101). Tirar o CFOP do histórico do SKU também inventaria.

### O que mudou (edge `omie-vendas-sync`, mais o front)

- `planoCfopDaReinclusao` ganhou `skuNovoHerdaCfopDoPv`, que é obrigatório. A edge passa `editAccount === "oben"`. É uma allowlist: conta nova não herda.
- Sem herança, todo SKU novo recusa com o diagnóstico novo `sku_novo_cfop_por_produto`, antes da 1ª mutação. Motivo: "inclua este produto direto no Omie".
- `pv_sem_cfop` continua vindo antes, para manter o sinal do N4.
- Os SKUs que já estavam no PV seguem com o CFOP deles, com ou sem herança. Na Colacor, editar quantidade ou preço de um PV misto continua funcionando.
- `DIAGNOSTICOS_CFOP`, no front, ganhou o valor novo. O `alterarPedidoEdge.test.ts` confere a igualdade com a união da edge e a allowlist por conta na chamada.

**Alternativa não implementada (decisão do founder, se a Colacor precisar incluir produto pela edição):** derivar o CFOP do cadastro fiscal do produto e do cliente (ST, fabricação própria, UF). Hoje `omie_products.metadata.cfop` está vazio. Seria uma fonte nova, não um ajuste.

### Provas

- Deno `edicao-omie_test.ts`: 60 testes verdes, com 4 casos novos sem herança.
- Falsificação (`falsificar.sh`, com controle verde Deno e vitest na mesma invocação):
  - a regra na função foi sabotada e o Deno deu vermelho;
  - a allowlist na `index.ts` foi sabotada e o vitest deu vermelho;
  - as duas foram restauradas.
