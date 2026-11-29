# Revisão /sales — leva 5: os 7 P2 da revisão final + 2 itens de migration (2026-11-28)

A revisão final Fable sobre a main `4827c65` (pós-leva 4) não achou P0 nem P1. Sobraram 7 P2 de front e 2
itens que só uma migration resolve. Antes de corrigir, cada item foi re-verificado na main
`4827c65f1`: **nenhum estava resolvido**. A leva saiu em dois PRs: um **só de front** (Publish) e um **só de
migration** (`20261128212140`, colada pelo founder ou pelo envelope).

## Front (P2-1 … P2-7)

| # | Antes | Agora |
|---|---|---|
| 1 | O rodapé da edição dizia "Total" com a soma BRUTA dos itens, mesmo em pedido com desconto ou frete no cabeçalho. | `totalDaTela` (`salesOrderEdit/edicaoLocal.ts`). Sem mudança de itens (ou bloqueado), mostra o líquido GRAVADO. Itens mudaram num pedido sem ajuste: a soma é o Total. Itens mudaram num pedido com ajuste (ou total ilegível): rótulo "Subtotal dos itens" + nota. |
| 2 | Se `staff_get_sales_order_payload` falhasse, só havia `console.warn`. O cupom saía sem a condição de pagamento e sem aviso. | `fetchOrderDetail` marca `payloadIndisponivel`. O imprimir avisa a EQUIPE com um toast e tira o detalhe do cache, para o "tente de novo" ler de novo. O cliente não lê esse canal (é staff-only por desenho), então não é avisado. |
| 3 | Com o contato não lido, o documento ficava vazio. A regra do desconto legado (por CNPJ) sumia com Subtotal/Desconto, e o papel imprimia "CPF/CNPJ: N/A". | `DOCUMENTO_NAO_LIDO` → `documentoNaoLido` no cupom. A regra não decide pelo CNPJ que não se leu: com desconto de cabeçalho > 0, a quebra aparece, porque é o único papel que fecha itens − desconto = TOTAL. O documento sai "—". "N/A" fica só para o cliente lido e sem documento. |
| 4 | `mapAfiacaoDetail` fabricava `quantity ?? 1` (e o total da linha) e `subtotal \|\| total`. O dado ia para o painel, o cupom e o WhatsApp do cliente. | Quantidade ausente = `null` ("—", e no WhatsApp "(qtd. não informada)", sem total da linha). Subtotal 0 com total ≠ 0 = `null`. O cupom em lote perdeu o `subtotal \|\| 0`. `totalLinhaOuAusente` lê quantidade ausente como 1, então os pontos da afiação (`mapAfiacaoDetail`, `itemTotal`, `whatsappShare`) checam o `null` antes de chamá-lo. O helper global ficou como estava. |
| 5 | Erro com a lista vazia trocava a tela inteira pelo estado de erro, sem toolbar. Um erro determinístico do recorte (filtros na URL) voltava a cada "Tentar de novo". | O estado de erro ganha "Limpar filtros" quando há filtro. |
| 6 | A `key` do item era produto + cor + código. A mesma base+cor duas vezes repetia a chave, e o React casava o campo com o item errado. | `chavesDosItens` acrescenta o sufixo da ocorrência (`#2`). `handleTintConfirm` recusa a mesma base+cor, com a mesma regra do produto sem cor. |
| 4b | Irmãos no painel de impressão em lote: `itemDaOsParaImpressao` imprimia quantidade ausente como 1, e `SalesPrintDashboard` gravava `subtotal: o.total \|\| 0` na afiação. | Mesma régua de `mapAfiacaoDetail`: quantidade `null`, subtotal do DEFAULT `null`. |
| 7 | "Hoje", 7d/30d, o agrupamento por dia, a hora da linha e a data do cupom usavam o fuso do navegador. | Tudo em America/Sao_Paulo: `diaDoPedido`/`horaDoPedido`/`formatarDataPedido` (via `paredeSP`), `corteDoPeriodoDoDia` (meia-noite de SP), `useDiaDeHoje` (`hojeSP`) e `ultimoDiaAberto`. A data-pura do Omie continua no dia UTC. |

**Lição (P2-7):** dois testes antigos de `useSalesOrders.test.tsx` calculavam o esperado no fuso do processo.
Passavam no Mac (SP) e no CI (UTC) só porque código e teste erravam juntos. O controle da falsificação, que
rodou em 4 fusos (SP, Tóquio, Los Angeles, UTC), pegou os dois. Teste de data agora usa instante ISO
explícito. A sabotagem de fuso roda em `TZ=Asia/Tokyo`: em SP ela ficaria verde por coincidência.

## Migration `20261128212140_order_feed_quantidade_e_busca_sem_fabricar.sql`

- **M1** `private.busca_base_pedido` fazia `COALESCE(p_total, 0)`, então buscar "0,00" achava total nulo. Agora
  total nulo deixa as linhas do total vazias. Para total não nulo o texto é idêntico, e a coluna gerada
  `sales_orders.busca_base` (STORED) não precisa de recálculo. Assert B3: STORED = função nova em toda linha.
- **M2** `order_feed.item_quantity` usava um padrão para o item ilegível: afiação contava 1, venda contava 0.
  A soma parcial saía com cara de total. Agora qualquer item sem quantidade numérica (ou `items` que não é
  lista) deixa a soma NULL. Lista vazia segue 0, e o cast só roda no item legível (sem 22P02).
- psql-ro 2026-11-28: **0 linhas afetadas hoje** (0 itens ilegíveis, 0 totais nulos). A correção é a régua.
- **Ordem: Publish do front ANTES da migration.** O rótulo já tratava `item_quantity` nulo, mas a borda
  (`COLUNAS_FEED_EXIGIDAS` → `exigirColunas`) LANÇAVA, e uma linha nula derrubaria a página inteira. Quem
  pegou foi a revisão independente (subagente), não o autor: o cabeçalho da 1ª versão da migration dizia
  "o front já trata nulo". O PR de front tira a coluna das exigidas.
- Molde TRAVA → PRE (md5 do corpo vivo `7f74…`/`9664…` conferido na prod) → CREATE → PÓS (md5 novo,
  `security_invoker`, colunas+tipos, e asserts por EXECUÇÃO da busca). Prova: `db/test-order-feed-leva5.sh`
  (16 asserts, 8 sabotagens, `LC_ALL=C` e `pt_BR.UTF-8`).

## Segunda opinião

Codex sem cota até 02/12. Itens 2, 3, 4 e a migration são money-path, então seguiram o **Caminho B**: PG17 com
falsificação e vitest com falsificação por camada. A revisão Codex retroativa fica pendente (`sem-codex:` no PR).

## Fora desta leva (anotado)

- `/sales/print` ainda usa o fuso do navegador em `getPeriod` (`sales/print/types.ts`) e em `lib/pedido/dia-civil.ts`, e o cupom desse painel já imprime a data de SP. Isso só diverge num navegador fora de SP.
- `SalesPrintDashboard` só dá `console.warn` quando o payload staff falha. É o mesmo padrão do P2-2, mas noutra tela.
- `paredeSP`: num navegador num fuso COM horário de verão, um horário de SP que caia no buraco local sai deslocado 1 h. Só afeta máquina fora do Brasil, 1 h por ano.

## Pós-deploy (2026-11-29)

- Front publicado (`monitor-deploy --pr 4336` → `PR_NO_AR`, ar = `a3527dcf`). A migration `20261128212140` foi aplicada pelo envelope (MCP), DEPOIS do Publish, e validada por psql-ro (`✅`). `order_feed`: 0 de 32.565 linhas com `item_quantity` nulo. `orders` (afiação) tem 0 linhas na prod.
- Revisão adversarial Fable sobre os dois squash. Nenhum P0 ou P1.
  - **Teste sem dente** em `sales/print/__tests__/leva5.test.ts`: `not.toContain('R$ 0,00')` usava espaço ASCII, e o pt-BR emite NBSP, então o teste passava mesmo com `fmt(subtotal ?? 0)`. Corrigido com assert positivo (`Subtotal:…—`) e um controle, falsificado em `C` e em `pt_BR`.
  - Os irmãos em `/sales/print` (fuso e payload calado) confirmam a seção acima.
  - O risco do PWA com build antigo diante de `item_quantity` nulo fica hoje em 0 linhas (sales 0 nulas, afiação 0 linhas).
  - Nits não corrigidos: `frete`/`total || 0` no `buildPrintHtml` (o tipo é `number`); string JSON `"2"` conta como legível na view; Q4 e PQ do harness sem sabotagem pareada.
