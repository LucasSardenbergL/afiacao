# Recibo por conta — PR-B1a do 2.2 (edição, cancelamento observado, exclusão)

> Fatia do PR-B do 2.2, que o Lucas dividiu em 4 ("Sim, 4 PRs"); o B1 virou B1a + B1b depois do Codex r1 do desenho (AJUSTAR, 8 P0).
> A flag `private.recibo_por_conta_habilitado()` **segue desligada** — quem liga é o B4, depois do B1b, do B2 e do B3.

## O que entrega

Migration `20261205200000_recibo_b1a_edicao_cancelamento_exclusao.sql` + edge `omie-vendas-sync` v1.72 (r2).

| P0 (Codex r4 do PR-A / r1 do desenho) | Como fecha |
|---|---|
| **1a** edição conclui entre o `ConsultarPedido` e a confirmação | cada leitura do ERP é registrada ANTES do HTTP (`pedido_recibo_leitura`, `iniciar_leitura_recibo`) com o `updated_at` do pedido; `confirmar_recibo` (PV) exige `prova.leitura_id` desta chave, aberta e com menos de 10 min; sob `sales_orders FOR UPDATE` recusa versão mudada e edição reservada/em voo/divergente — antes do ATP |
| **1b** `aberta` com PID de aba legada presa; edição com recibo pendente | trigger `edicao_omie_respeita_recibo` (BEFORE INSERT na posse, só `desfecho IS NULL` — a lápide `abandonada` segue livre); a edge reconcilia o `aberta` com PID local pela chave (nunca `IncluirPedido`) |
| **2a** cancelamento só com prova; a aba que viu `S` e não gravou | `registrar_cancelamento_observado` exige `cancelado='S'` ou etapa 80; leitura em aberto mais nova barra a confirmação (`CONFIRMAR_RECIBO_LEITURA_CONCORRENTE`) por 10 min |
| **2b** observação sobrevive ao terminal e à troca de seq | `pedido_recibo_cancelamento` PK `(account, chave_externa)`, só INSERT; `confirmar_recibo` recusa e `resolver_recibo` devolve `cancelado_no_erp` |
| **4** exclusão contorna a prova do recibo | trigger BEFORE DELETE em `sales_orders` (sem PID local + prova de documento no recibo = recusa, salvo cancelamento observado); `excluir_pedido` (`exclusaoComPvAchado`): pedido **sem** recibo = o legado de main, idêntico; **com** recibo nunca vincula, e só o `S` com chave, PID e cliente ecoados vira fato e libera o DELETE |

Confirmação recusada → a edge fecha o despacho como `duplicidade` (o documento existe; o resolver diz `consultar`) e encerra a leitura.

## Prova

- PG17 `db/test-recibo-b1a.sh`: 44 asserts sobre o PR-A REAL (r1: 38); negativos casam SQLSTATE + marca; 3 corridas com barreira (S1 cancelamento × confirmação, S2 confirmação × posse da edição com a versão ATUAL, S3 importador do gêmeo × confirmação).
- `--falsificar`: 28 sabotagens (r1: 19), uma camada por vez, nos dois locales (`C` e `pt_BR.UTF-8`), controle verde na mesma invocação.
- Medido na 1ª falsificação do r1: o lock explícito do `registrar_cancelamento_observado` é **redundante** com o KEY SHARE que a FK `recibo_id` toma no INSERT — a sabotagem tira as duas camadas (no r2, tirando o recibo só do INSERT, porque a RPC agora exige recibo da chave).
- Medido na 1ª falsificação do r2: o C10 era **verde falso** — o JSON com vírgulas como palavra entre aspas dentro de `$( )` sofreu brace expansion (4 chamadas com JSON inválido, 22P02, e argumentos deslocados no `eq`, que comparou lixo com lixo). Reescrito com o JSON em variáveis; só a sabotagem `identidade_ignorada` revelou.
- Deno: 30 testes; 6 sabotagens da edge do r2 vermelhas com controle verde (identidade sempre verdadeira, legado sem vínculo, recibo vinculando, ilegível sem documento, exclusão ignorando o PID do recibo, P1-a).

## Revisão

- **Codex — desenho:** r1 deu AJUSTAR com 8 P0; foi isso que dividiu o B1.
- **Revisão independente (Claude, sem ancoragem):** AJUSTAR, zero P0 (resolver respeita leitura em aberto; X6 e C9).
- **Codex — código r1:** AJUSTAR, 5 P0 e 4 P1. Rodada 2 (esta):

| Achado | Desfecho |
|---|---|
| **P0-1** exclusão legada mudava com a flag desligada | **Corrigido.** A anotação anterior ("mudança aceitável") estava errada. Pedido **sem** recibo segue o legado de main byte a byte (vincula e recusa, mesmo com `S`); a duplicidade do envio legado voltou a não gravar nada. Única diferença residual: se a leitura de `pedido_recibo_conta` falhar, a exclusão recusa sem vincular (não dá para saber se é legado). Deno: o caso `S`/`N`/ilegível sem recibo exige a mensagem de main e 1 vínculo |
| **P0-2** cancelamento de B autorizava apagar A | **Corrigido em 3 camadas.** Edge (`identidadeEcoada`): o fato só nasce com a chave ecoada EXPLÍCITA, o mesmo PID e o cliente do recibo. RPC: `CANCELAMENTO_OBSERVADO_IDENTIDADE` (prova sem a chave, o PID ou o cliente de todo recibo da chave, ou recibo com outro PID) e `…_SEM_RECIBO`. Tabela: CHECK `pedido_recibo_cancelamento_prova` (S/80 + `chave_ecoada`/`pid` da própria linha). PG17 C10/M6; Deno P0-2 |
| **P0-3a** exclusão lê `N`, outra aba grava `S`, a primeira vincula | **Corrigido por remoção:** com recibo, a exclusão nunca chama `atp_confirmar_pv` — o vínculo do recibo é do reenvio, que confere tudo sob os locks. Sem recibo, o legado (P0-1) |
| **P0-3b** reenvio de `despachada` sem PID, EOF → `IncluirPedido` com a chave liberada pelo cancelamento | **Corrigido:** trigger `recibo_despacho_respeita_cancelamento` (BEFORE INSERT em `pedido_recibo_despacho`) recusa `DESPACHO_CHAVE_CANCELADA`; todo `IncluirPedido` do recibo passa antes por `registrar_despacho`, que trava o recibo — o mesmo lock do registro do cancelamento. Residual aceito: um cancelamento observado DEPOIS do commit do despacho e antes do HTTP (a corrida com o ERP externo não tem lock). PG17 X7 |
| **P0-4** recuperação com marca ilegível não registrava o documento | **Corrigido:** documento identificado (chave e cliente) com marca ilegível → despacho fechado como `duplicidade`, sem HTTP (resolver → `consultar`; DELETE recusado). Deno |
| **P0-5** tabela aberta a `sandbox_exec*` | **Corrigido:** REVOKE por grantee nas duas tabelas novas (desenho da lápide da OS), só SELECT para a service_role, postcondição que recusa qualquer escrita além do dono, CHECK da prova. PG17 M5 (papel com BYPASSRLS e o default ACL da prod) e M6 |
| **P1-1** recuperação do `aberta` trocava o payload enviado e travava a edição | **Corrigido no banco:** com PID já local, `confirmar_recibo` preserva o `omie_payload` da linha e grava `payload_origem` pela origem dela. PG17 E9 |
| **P1-2** `40P01` com o importador do gêmeo; ciclo no deploy | **Corrigido:** advisory do gêmeo antes do `sales_orders FOR UPDATE`; a migration trava `sales_orders` → tentativa → despacho no início, com `lock_timeout` 10s. PG17 S3 (importador × confirmação, com barreira) |
| **P1-3** DELETE bloqueado para sempre se o PV foi excluído fisicamente no Omie | **Recusado (fail-closed).** Recusar a exclusão não fabrica número nem orfana PV; liberar exigiria uma prova de ausência DEPOIS da prova de existência, que este PR não tem. Saída hoje: manual, pelo founder. Vira critério do B4 |
| **P1-4** asserts teatrais | **Corrigido:** S2 reivindica com a versão ATUAL (lida depois do lock) → só o trigger barra; C2/E6 rodam com um `atp_confirmar_pv`-sentinela que lança (recusa depois do ATP casaria `ATP_CHAMADO`); a exclusão no Deno passa pelo orquestrador real (`exclusaoComPvAchado`) |

- **Revisão independente do r2 (Claude, subagente sem ancoragem):** APROVAR, zero P0. Corrigido aqui o **P1-a**: na recuperação, `S` visto que NÃO virou fato (gravação falhou, chave não ecoada) agora também registra o documento existente — antes só a marca ilegível registrava. Deno + sabotagem.
- **Ficam para o B1b/B3, como critério do B4:** saída do recibo `divergente` (edição barrada); `cancelado_no_erp` sem transição; P1-3 acima; **P1-b da revisão do r2** — a aba LEGADA (sem recibo) usa a mesma chave `PV_<so>` e grava pelo `atp_confirmar_pv`, que não lê `pedido_recibo_cancelamento`: com a flag ligada, chave cancelada e liberada no Omie viraria PV novo `enviado`. Antes do B4: recusar o legado em pedido com recibo, ou o ATP conferir o cancelamento.

## Fora deste PR

- **B1b:** P0-3a/3b/3c (TTL e cobertura da reserva, total do ERP com pendência de estoque) e os P1 (avisos de estoque/previsão, parcela, resposta estruturada da divergência para o B3).
- **Recibo com PV cancelado no Omie:** fica `despachada`, e o `resolver_recibo` responde `cancelado_no_erp`. A chave é fixa por pedido, então o caminho é um pedido novo. Isso é do B3 (tela).
- **Edição de PV com recibo `divergente`:** fica barrada de forma permanente, por precisão > recall. O operador corrige no Omie.

## Deploy (depois do merge, pelo ritual)

1. A migration vai ANTES da edge: a edge nova chama `iniciar_leitura_recibo`.
2. A edge `omie-vendas-sync` vai em seguida, decidida pelo `pendencias:deploy`.
3. Sem Publish: nada muda no front.

Com a flag desligada, o caminho por recibo não é alcançável e o legado não muda (não há recibos na prod: o DELETE e a exclusão só divergem de main para pedido COM recibo). A migration trava `sales_orders` no início (SHARE ROW EXCLUSIVE, `lock_timeout` 10s): aplique fora de pico; se o teto estourar, ela desfaz inteira e é só reaplicar.
