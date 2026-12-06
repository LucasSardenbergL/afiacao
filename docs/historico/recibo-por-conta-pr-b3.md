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

## Revisão independente (Caminho B: Codex sem cota até 10/12)

Revisor adversarial com prova executável. **P0: nenhum** (gate desligado = `origin/main`, comparado linha a linha). Os P1
só valem com o gate ligado. Os do front entraram aqui, cada um com teste e sabotagem:

- **P1-1:** o recibo apagava o desfecho da edge. Uma OS a orçar que a edge dizia CANCELADA (recibo `despachada` com
  documento) virava "valor a confirmar" e confirmava. Agora, conta enviada só perde erro de **transporte**
  (`sync_*_omie`, `aguardar_os_afiacao`). Um desfecho específico da edge fica e a conta fica pendente.
- **P1-2:** Colacor com produto acabado confirmada pelo recibo sem passar pelo sucesso da edge (resposta perdida ou
  `ja_enviado`) não criava a OP, e não avisava. Agora sai o aviso `create_production_order`, que não desconfirma a conta.
- **P1-3:** o WhatsApp do `/sales` não tinha a trava. Ganhou a mesma trava do cupom (o `confirmar_recibo` grava o total
  do ERP também na divergente).
- **P1-5 (front):** a recusa escrevia "não enviado" sem prova. Agora relê o recibo vivo da conta (rascunho, conta) e
  distingue três casos: `ausente` ("não enviado"), `no_erp` ("já no Omie por tentativa anterior: conferir antes de
  reenviar") e `nao_conferido` (a leitura falhou, o que ≠ ausente).
- **P2:** a trava lê em fatias de 50 ids, e a fatia que bate o teto de 1.000 linhas recusa o lote todo.

**Bloqueiam o B4 (fora do front do B3):**

- **P1-4:** um envelope começado no legado e reenviado depois da virada geraria um 2º documento (`rascunhoId` novo,
  sem achar a `sales_orders` por `checkout_id`). O B4 precisa manter no legado o checkout que já tem linha/marca
  (`pedido_por_checkout`).
- **P1-5 (servidor):** `preparar_envio` compara `contas_pretendidas` antes de olhar o ocupante.
- **P2 do sensor do funil:** os eventos levam o `checkout_id` do envelope, mas `sales_orders.checkout_id` passa a ser o
  `rascunhoId`.
- **P2 bonificação:** PV com unitário 0 é recusado por `recibo_linha_canonica`. Precisa de decisão de produto.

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

- **Suíte completa (`heavy bun run test`):** 1.403 arquivos. A única falha foi o gate de fronteiras (2 arestas),
  já corrigida.
- **Depois das correções:** 61 arquivos-alvo e 903 testes verdes; gates de módulo verdes (11/85).
- **`bun run typecheck`:** exit 0 (os 2 tsc). **`bun lint`:** 0 erros, nenhum aviso nos arquivos do PR.
- **Falsificação:** 19 sabotagens, **uma camada por vez**, todas vermelhas em `LC_ALL=C` **e** `pt_BR.UTF-8`, com
  controle verde na mesma invocação (script `2.2-B3-falsificar.sh` na pasta de notas da sessão). Duas lições:
  - o 1º padrão de `cupom_total_do_carrinho` casava dentro de `subtotal:`, então sabotava a linha errada e ficava
    VERDE. Foi corrigido com âncora de início de linha;
  - `desconto_maior_passa` só era redundante para excesso ≥ 1 centavo. Com excesso abaixo de meio centavo
    (1 × 10 − 10,004), a linha arredonda a −0 e só a régua exata do desconto recusa. Ganhou o caso no teste.
- **Revisão:** Caminho B (subagente adversarial, Codex sem cota até 10/12): sem P0; os P1 do front corrigidos acima.
- **Edge:** não tocada (os 6 gates não se aplicam).
