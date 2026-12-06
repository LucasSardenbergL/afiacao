# Recibo por conta — PR-B1a do 2.2 (edição, cancelamento observado, exclusão)

> Fatia do PR-B do 2.2, que o Lucas dividiu em 4 ("Sim, 4 PRs"); o B1 virou B1a + B1b depois do Codex r1 do desenho (AJUSTAR, 8 P0).
> A flag `private.recibo_por_conta_habilitado()` **segue desligada** — quem liga é o B4, depois do B1b, do B2 e do B3.

## O que entrega

Migration `20261205200000_recibo_b1a_edicao_cancelamento_exclusao.sql` + edge `omie-vendas-sync` v1.71.

| P0 (Codex r4 do PR-A / r1 do desenho) | Como fecha |
|---|---|
| **1a** edição conclui entre o `ConsultarPedido` e a confirmação | cada leitura do ERP é registrada ANTES do HTTP (`pedido_recibo_leitura`, `iniciar_leitura_recibo`) com o `updated_at` do pedido; `confirmar_recibo` (PV) exige `prova.leitura_id` desta chave, aberta e com menos de 10 min; sob `sales_orders FOR UPDATE` recusa versão mudada e edição reservada/em voo/divergente — antes do ATP |
| **1b** `aberta` com PID de aba legada presa; edição com recibo pendente | trigger `edicao_omie_respeita_recibo` (BEFORE INSERT na posse, só `desfecho IS NULL` — a lápide `abandonada` segue livre); a edge reconcilia o `aberta` com PID local pela chave (nunca `IncluirPedido`) |
| **2a** cancelamento só com prova; a aba que viu `S` e não gravou | `registrar_cancelamento_observado` exige `cancelado='S'` ou etapa 80; leitura em aberto mais nova barra a confirmação (`CONFIRMAR_RECIBO_LEITURA_CONCORRENTE`) por 10 min |
| **2b** observação sobrevive ao terminal e à troca de seq | `pedido_recibo_cancelamento` PK `(account, chave_externa)`, só INSERT; `confirmar_recibo` recusa e `resolver_recibo` devolve `cancelado_no_erp` |
| **4** exclusão contorna a prova do recibo | trigger BEFORE DELETE em `sales_orders` (sem PID local + prova de documento no recibo = recusa, salvo cancelamento observado); `excluir_pedido` não vincula mais PV cancelado (grava o fato e segue para o DELETE) |

Confirmação recusada → a edge fecha o despacho como `duplicidade` (o documento existe; o resolver diz `consultar`) e encerra a leitura.

## Prova

- PG17 `db/test-recibo-b1a.sh`: 38 asserts sobre o PR-A REAL; negativos casam SQLSTATE + marca; 2 corridas com barreira.
- `--falsificar`: 19 sabotagens, uma camada por vez, nos dois locales (`C` e `pt_BR.UTF-8`).
- Medido na 1ª falsificação: o lock explícito do `registrar_cancelamento_observado` é **redundante** com o KEY SHARE que a FK `recibo_id` toma no INSERT. A sabotagem passou a tirar as duas camadas.
- Deno: 8 testes novos; 5 sabotagens da edge vermelhas com controle verde.

## Revisão

- **Codex — desenho:** r1 deu AJUSTAR com 8 P0; foi isso que dividiu o B1.
- **Codex — código:** não consultado. A cota estava em 93%, acima do teto de 85%, e reabre em 10/12.
- **Revisão independente (Claude, sem ancoragem):** AJUSTAR, zero P0. Corrigidos aqui:
  - o `resolver_recibo` respeita leitura em aberto;
  - a decisão da exclusão virou função pura com teste Deno;
  - a mensagem do PID local ficou honesta;
  - entraram os asserts X6 e C9.
- **Ficam para o B1b/B3, como critério do B4:**
  - (P1-1) saída do recibo `divergente`: hoje a edição pelo app fica barrada para sempre;
  - (P1-2) `cancelado_no_erp` não tem transição: o rascunho não encerra;
  - (P1-3) cancelamento visto no envio LEGADO e não gravado: ele não registra leitura, então não barra a outra aba.

## Fora deste PR

- **B1b:** P0-3a/3b/3c (TTL e cobertura da reserva, total do ERP com pendência de estoque) e os P1 (avisos de estoque/previsão, parcela, resposta estruturada da divergência para o B3).
- **Recibo com PV cancelado no Omie:** fica `despachada`, e o `resolver_recibo` responde `cancelado_no_erp`. A chave é fixa por pedido, então o caminho é um pedido novo. Isso é do B3 (tela).
- **Edição de PV com recibo `divergente`:** fica barrada de forma permanente, por precisão > recall. O operador corrige no Omie.

## Deploy (depois do merge, pelo ritual)

1. A migration vai ANTES da edge: a edge nova chama `iniciar_leitura_recibo`.
2. A edge `omie-vendas-sync` vai em seguida, decidida pelo `pendencias:deploy`.
3. Sem Publish: nada muda no front.

Com a flag desligada, o caminho por recibo não é alcançável. O que muda no legado:
- (a) o DELETE de pedido com recibo-prova — não há recibos na prod;
- (b) a exclusão sem PID local de PV **cancelado** no Omie, que deixa de vincular `enviado` e passa a apagar.
