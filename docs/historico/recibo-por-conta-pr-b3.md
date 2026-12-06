# Recibo por conta (2.2) — PR-B3: o Novo Pedido envia por recibo, o comprovante sai por conta e o cupom trava

Entrega de 2026-12-06 (Onda 3 · 2.2). O PR-B foi dividido em B1 (servidor), B2 (desconto da linha), **B3 (este, front)**
e B4 (liga a flag). **Sem migration · sem edge · Publish do front.** A flag do banco
`private.recibo_por_conta_habilitado()` continua `false`, e o front tem o **próprio gate, também desligado**: com ele
desligado, o caminho do legado é o mesmo da `origin/main` (provado em teste e na falsificação `gate_ligado`).

## Por que um gate no front, e constante

O front não lê a flag do banco. E `abrir_ou_retomar_rascunho` **não confere a flag**: grava `pedido_rascunho`. Se o
front decidisse sozinho chamar a RPC, um Publish antes do B4 criaria rascunho em produção com o servidor desligado
(`preparar_envio` daria 55000 `PREPARAR_ENVIO_DESLIGADO`, e todo pedido falharia). Por isso
`src/lib/pedido/recibo-por-conta-gate.ts` exporta `RECIBO_POR_CONTA_NO_FRONT = false`. O B4 vira os dois juntos.

## O que entrou (atrás do gate)

- **Envio por conta** (`src/services/orderSubmission/recibo/`):
  - `submitOrder` abre o rascunho com a chave do checkout. Depois, em cada conta (Oben, Colacor, Afiação),
    `preparar_envio` decide: `enviar`/`reenviar_mesma` mandam o corpo com `recibo_id`, `ja_enviado` não reenvia, e o
    resto recusa com a mensagem do recibo;
  - as linhas congeladas (`linhas.ts`) espelham o que a edge confere (código|q|u|cor, a cor por `rotuloCorItem`).
    O teste `linhas.test.ts` passa cada caso pelos **comparadores reais da edge**. Serviço a orçar vai `null`, nunca
    `0`: na edge, `0 ≠ null`;
  - o estado da conta sai **sempre do recibo RELIDO** (`estado.ts`), nunca da resposta da edge. A resposta pode se
    perder (caso dos 71.249 centavos) e a edge lança texto no divergente. Uma conta só conta como **confirmada** com
    recibo `confirmada` E o valor do ERP igual, em centavos, ao total congelado. A OS a orçar com documento fica
    "valor a confirmar". A releitura que falha deixa a conta **pendente**, nunca confirmada.
- **Comprovante por conta** (`comprovante.ts` + `OrderSuccessDialog`):
  - cada conta tem uma linha ("PV Oben 1001 — R$ 30,01 confirmado no Omie", "— já enviado, confirmado em…",
    "— valor a confirmar", "— diverge do pedido: conferir no Omie", "— não enviado");
  - o total confirmado é o do ERP;
  - conta não confirmada sai sem preço (`unitPrice: null`, `valorAConfirmar`). A tela, o cupom e o WhatsApp mostram
    "Valor a confirmar", nunca o preço do carrinho.
- **Trava do cupom** (`src/components/sales/print/travaRecibo.ts`):
  - a reimpressão (`useSalesOrders`, `SalesPrintDashboard`) só imprime quando o recibo de maior `seq` está
    `confirmada` com `valor_observado = total_enviado` em centavos;
  - leitura que falha trava todos (`MOTIVO_RECIBO_NAO_LIDO`);
  - OS a orçar despachada imprime, como no legado;
  - no envio, o cupom usa o número e o total do ERP (`buildPrintData`, param `recibo`).
- **Detalhe da OS do cliente** (`OrderDetail`): OS nascida de recibo mostra "Desconto −R$ · Líquido" pela régua exata
  (`linha-os-recibo.ts`). Desconto maior que a linha, ou um dado ausente, sai "—".
- **Admin não edita o desconto** (item 8 do roadmap): já estava na main pelo B2 (`linhaDaOs` recusa, `planoDoSave`).
  Aqui só registramos.

## Mudanças no legado (gate desligado)

Só em entrada inválida: total `NaN` no WhatsApp e no comprovante sai "—", em vez de "R$ NaN". A reimpressão ganhou um
`await` que já resolve na hora (Map vazio, sem consulta ao banco).

## Fronteira de módulo

Entrou uma aresta consciente na baseline: `src/pages/OrderDetail.tsx → src/lib/pedido/linha-os-recibo.ts`
(loja-afiacao→vendas). A régua de centavos é de vendas, e mover o helper só trocaria a ponta da aresta. O e2e deixou de
importar `whatsappShare`, que é de outro módulo: a formatação de "Valor a confirmar" ganhou teste no próprio módulo
(`src/utils/__tests__/whatsappShare.test.ts`).

## Fora do B3

- **B1c:** `cancelado_no_erp` na tela, porque o front não tem fonte legível.
- **B4:**
  - recusar envio sem recibo;
  - `pedido_por_checkout`;
  - o corte das 3 `sales_orders`;
  - o autoatendimento, que segue no legado;
  - a virada conjunta das flags (banco + `RECIBO_POR_CONTA_NO_FRONT`).
- **Fatia seguinte:** orçamento e pedido programado.

## Provas

PROVAS_AQUI
