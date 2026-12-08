# Recibo por conta: B5 do 2.2 (a saída do beco, mais dois P2 da revisão retroativa)

> A revisão adversarial retroativa do recibo (Fable, 2026-12-07, sem Codex por falta de cota) achou um **P1** e vários
> **P2**, já com o recibo **ligado** em produção (B4b, #4551) e exposição medida zero (0 rascunhos). O B5 corrige o P1
> e dois P2 antes do uso real.
> Entregáveis:
> - migration `20261208120000_recibo_b5_saida_do_beco.sql`;
> - edge `omie-vendas-sync` v1.77;
> - front `src/services/orderSubmission/recibo/`;
> - prova `db/test-recibo-b5.sh`.

## O que fecha

| Achado | Fecho |
|---|---|
| **P1-1** `resolver_antes` e `contas_mudaram` sem saída. Uma tentativa falhava depois do `preparar_envio` (gate, recusa do Omie, timeout); o vendedor mudava o carrinho e o pedido travava para sempre. O único escritor de `sem_efeito` (`resolver_recibo`) não tinha chamador. Agravante achado aqui: `contas_pretendidas` era **congelado por trigger**, então resolver a tentativa não bastava. | **Edge:** action `resolver_recibo` (só o dono do rascunho). Com 0 despachos → `nao_consultada` → `sem_efeito`, sem HTTP. PV com despacho: leitura registrada → `ConsultarPedido` pela chave. Ausência **afirmada** → `ausente_eof`. Documento achado → a mesma reconciliação do reenvio, que termina em `confirmada`, `divergente` ou `despachada`. O resto → `inconclusiva`, que não muda o estado. Nunca chama `IncluirPedido`. **Banco (`B5_CONTAS`):** as contas pretendidas mudam com o rascunho aberto quando nenhuma conta **retirada** tem tentativa viva. Com tentativa viva, o `preparar_envio` devolve `bloqueios`. **Front:** resolve a tentativa da própria conta (`resolver_antes`) ou os bloqueios não terminais (`contas_mudaram`) e repete o preparo **uma** vez. O bloqueio terminal recusa: a conta já está no Omie e não sai do pedido. |
| **P2-1** total 0 do `ConsultarPedido` → `divergente` terminal e `sales_orders.total = 0` | `B5_VALOR_ZERO`: 0 com recibo de total > 0 = leitura inconclusiva (`despachada`), com a marca `valor_zero_descartado` na prova. A edge faz a mesma coisa em `leituraSemTotalZero`, que fica em `recibo-pv.ts`, não no `_shared`, para não mudar o bundle da `omie-sync`: a OS a orçar tem 0 legítimo. |
| **P2-2** linha legada recusada envenenava o envelope ("enviado por dois caminhos") | `B5_LEGADO_ENVIADO`: com o rascunho já existente, só conta como legado a linha com **evidência de envio**: PID, claim do envio (gravado antes do `IncluirPedido`), reserva da OS (gravada antes do `IncluirOS`) ou espelho da OS. A linha que a edge recusou no `recibo_exigido` não tem nenhuma delas. |

## Decisões

- **A regra das contas é "conta retirada sem tentativa viva", não "nenhuma tentativa viva no rascunho".** O conteúdo de cada conta que fica segue preso à marca da própria tentativa (`resolver_antes` se mudar). O conjunto de contas só importa para o encerramento do rascunho e para a tentativa nova, que precisa estar no conjunto. Incluir uma conta nunca bloqueia.
  - Efeito de propósito na regressão do B4a: G4/G5 (aberta/despachada com a Colacor retirada sem tentativa) passam de `contas_mudaram` para `enviar`/`reenviar_mesma`.
- **A chave fixa é a rede de segurança.** Se o Omie ainda não mostrar um PV recém-criado (EOF tardio) e o resolver der `sem_efeito`, a tentativa nova usa a **mesma** chave `PV_<so>`. O `IncluirPedido` cai em duplicidade e reconcilia. Nunca nasce um 2º PV.
- **OS de afiação com despacho não é resolvida por esta edge**, que não fala com o Omie de serviços. A resposta é `os_despachada`, e a mensagem manda voltar o carrinho e reenviar, ou conferir no Omie. Resíduo aceito: a OS só despacha depois que o PV/OS chega ao `IncluirOS`. Os gates que barram antes (crédito, ATP) deixam 0 despachos, e esse caso a ação resolve.
- **P2-3** (`despachada` com leitura que nunca fecha) tem a mesma raiz e fica coberto: a ação reconcilia (documento achado) ou prova a ausência. Se a leitura de novo não fechar, o vendedor recebe "confira no Omie" em vez do beco mudo.

## Prova

- **PG17 `db/test-recibo-b5.sh`:** cópia da prova do B4b, com B1a→B1d→B4a→B4b **reais** na base.
  - **B0:** md5 das 4 funções = o lido na prod por psql-ro (repo = prod).
  - **Seções:** **B** (migration: aplica, idempotente, pré-voo, postcondição com dente em MARCA e ACL), **K** (contas), **Q** (o contrato do resolver que a edge usa), **Z** (total 0), **W** (legado recusado). C/E/A/R/D/F/G/L/X do B4a/B1c/B1d viram regressão.
  - **Resultado:** 93 asserts verdes em `C` e em `pt_BR.UTF-8`.
- **`--falsificar`:** 12 sabotagens, uma camada por vez, todas vermelhas no assert declarado, com controle verde na mesma invocação (ver o PR).
- **Edge:** `recibo-pv-resolver_test.ts` (12 casos Deno, com a ordem das chamadas), `test:edges` e os outros 5 gates.
- **Front:** `estado.test.ts` e `envio-por-recibo.test.ts`: resolve e envia com um documento só; resolução que não destrava recusa sem repetir; bloqueio terminal não resolve.

## Deploy (ordem)

1. **Migration** via `db:aplicar`, com OK (a) do founder: pré-voo 🟢, ensaio, recibo e 2ª testemunha por psql-ro. Pode ir antes do merge: o front publicado hoje não manda nada novo, e o banco novo só aceita mais.
2. **Edge** `omie-vendas-sync` v1.77, decidida pelo `pendencias:deploy`. Independe da migration: as RPCs que ela chama já existem.
3. **Publish**, com OK (b), por **último**: o front chama a action nova e lê `bloqueios`. Front sem edge = "ação desconhecida" na resolução, que recusa. Fail-closed, sem 2º documento.
