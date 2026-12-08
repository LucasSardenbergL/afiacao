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

## Revisão adversarial (Caminho B, 2026-12-07)

Codex sem cota até 10/12. Um subagente recebeu o código, sem a conclusão. Veredito: **nenhum caminho cria um 2º documento** no Omie. Nenhum P0.

- **P2-a, corrigido (`B5_EOF_RECENTE`).** O IncluirPedido estoura o relógio e o despacho fecha como `erro_transporte`, mas o Omie ainda grava. Se o vendedor tira a conta e reenvia em segundos, o EOF de agora daria `sem_efeito`, a conta sairia do pedido e o PV tardio da chave ficaria órfão. Agora o `resolver_recibo` responde `aguardar_omie` enquanto o erro de transporte tiver menos de 10 minutos, o mesmo horizonte da leitura em aberto. A edge pede para aguardar 10 minutos.
- **P3-b, corrigido.** O `preparar_envio` encerra o rascunho quando toda conta que fica já é terminal (a regra do B1C_ENCERRA).
- **P3-c, corrigido.** As mensagens dizem o fato: conta cancelada no Omie ≠ "já está no Omie"; `contas_mudaram` sem bloqueio = pedido já concluído ou descartado.
- **P3-d, aceito.** A régua do total 0 no banco vale também para a OS com total > 0. É conservadora: fica `despachada`, nunca terminal. O comentário da edge foi corrigido.
- **P3-e, aceito.** A linha legada recusada continua em `sales_orders` como linha-fantasma. Reenviá-la pelo legado segue recusado (`recibo_exigido`).

## Prova

- **PG17 `db/test-recibo-b5.sh`:** cópia da prova do B4b, com B1a→B1d→B4a→B4b **reais** na base.
  - **B0:** md5 das funções da base = o lido na prod por psql-ro (repo = prod).
  - **Seções:** **B** (migration: aplica, idempotente, pré-voo, postcondição com dente em MARCA e ACL), **K** (contas), **Q** (o contrato do resolver que a edge usa), **Z** (total 0), **W** (legado recusado). Q3a e G1c cobrem os consertos da revisão. C/E/A/R/D/F/G/L/X do B4a/B1c/B1d viram regressão.
  - **Resultado:** 95 asserts verdes em `C` e em `pt_BR.UTF-8`.
- **`--falsificar`:** 14 sabotagens, uma camada por vez, todas vermelhas no assert declarado, com controle verde na mesma invocação (ver o PR).
- **Edge:** `recibo-pv-resolver_test.ts` (13 casos Deno, com a ordem das chamadas), `test:edges` e os outros 5 gates.
- **Front:** `estado.test.ts` e `envio-por-recibo.test.ts`: resolve e envia com um documento só; resolução que não destrava recusa sem repetir; bloqueio terminal não resolve.

## Deploy (ordem)

1. **Migration** via `db:aplicar`, com OK (a) do founder: pré-voo 🟢, ensaio, recibo e 2ª testemunha por psql-ro. Pode ir antes do merge: o front publicado hoje não manda nada novo, e o banco novo só aceita mais.
2. **Edge** `omie-vendas-sync` v1.77, decidida pelo `pendencias:deploy`. Independe da migration: as RPCs que ela chama já existem.
3. **Publish**, com OK (b), por **último**: o front chama a action nova e lê `bloqueios`. Front sem edge = "ação desconhecida" na resolução, que recusa. Fail-closed, sem 2º documento.

## Feito (2026-12-08)

- **Migration:** `db:aplicar` tentativa **#1834**, com recibo. O pré-voo das 5 funções e o ensaio deram 🟢. A 2ª testemunha por psql-ro conferiu as 5 marcas, SECURITY DEFINER, `search_path` e ACL (anon fechado; authenticated só no preparar e no abrir).
- **Merge:** #4555 → `0c62f111a`.
- **Edge:** `omie-vendas-sync` **v1.77-recibo-b5-resolver**, pelo `send_message`. Os 54 hashes bateram com `0c62f111a`. O `pendencias:deploy` dá **CONFERE**, vista pela sonda do cron.
- **Sensor de edição:** saiu com `EDICAO_DETECTADA`, porque a resposta trouxe `edit_id`/`commit_sha`. O único commit do bot, `6615e9cf6`, toca só o `types.ts` regenerado, que é tolerado. Nenhuma edge nem código foi editado, então não houve reversão.
- **Publish:** o vigia reteve até a atestação e depois publicou. `lovable-publish.sh --esperar` → `NO_AR=6615e9cf6`, que contém o merge.
- **Uso:** o sensor do recibo segue `SEM_DADO_DE_USO` (0 rascunhos). Os consertos só se provam em uso quando o 1º pedido por recibo passar por `contas_mudaram`/`resolver_antes`.
