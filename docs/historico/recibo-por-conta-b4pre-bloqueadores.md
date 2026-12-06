# Recibo por conta — B4-pré: os 4 bloqueadores da OS de recibo (2026-12-06)

**Entrega:** migration `20261206140000_os_recibo_b4pre_vinculo_preco_alteracao.sql` + edge `omie-sync` v1.25
(`troca-por-intencao`) + front (`useAdminOrderDetail`). A flag `private.recibo_por_conta_habilitado` **continua false**:
nada disto liga o recibo, só tira os bloqueadores do caminho.

## O que fecha

| # | Bloqueador | Como |
|---|---|---|
| 1 | vínculo `recibo_id/seq/versao/total` do espelho gravável pelo staff (policy FOR ALL) | trigger `os_recibo_vinculo_protegido` (BEFORE INSERT/UPDATE): mexer no vínculo — e, em linha carimbada, em `order_id`/`omie_codigo_os` — exige **escrita controlada**; senão 42501 `OS_RECIBO_VINCULO_PROTEGIDO` |
| 2 | o unitário intocado vinha de `orders.items`, que o titular grava | trigger `os_recibo_dinheiro_protegido` em `orders`: pedido com recibo só muda `items/subtotal/total/delivery_fee/id/user_id` sob escrita controlada (42501 `OS_RECIBO_DINHEIRO_PROTEGIDO`). Status segue livre; sem recibo, inerte |
| 3 | `gravar_local_os_recibo` gravava `items` só no INSERT | coluna `omie_ordens_servico.recibo_itens` (o que o recibo gravou por último): reescreve `items` junto com o total **só** se `orders.items` ainda é o que o recibo gravou (reajuste do admin nunca é desfeito); itens conferidos com as linhas do recibo (`GRAVAR_LOCAL_OS_ITENS`); na 1ª adoção materializa o desconto por pareamento 1:1 não ambíguo |
| 4 | "Omie aceitou e o app não gravou" era só log | tabela de intenção `os_recibo_alteracao` (preparada → aplicada \| descartada): a edge grava a intenção ANTES do AlterarOS, resolve depois; o que sobra pendente é reconciliado pelo ConsultarOS (= intenção → aplicada; = base com desfecho conhecido → descartada; senão fica pendente e recusa a próxima edição) |

**Escrita controlada** (`private.os_recibo_escrita_controlada()`): GUC transaction-local `afiacao.os_recibo_escrita='on'`
ligado só pelas RPCs SECURITY DEFINER (e desligado antes do RETURN) **e** papel/JWT fora de `authenticated/anon`. Escape:
o dono das tabelas sem `SET ROLE` (SQL Editor do founder; o harness). NULL fechado com `coalesce`/`IS TRUE`.

## Saída manual (founder, SQL Editor)

Intenção `divergente` (o Omie não tem nem o preço novo nem o antigo) **fica pendente** de propósito — precisão > recall.
Conferir a OS no Omie e resolver no SQL Editor:
`SELECT public.os_recibo_resolver_alteracao('<id>', 'aplicada'|'descartada', true);` (a carência de 15 min vale).

## Decisões

- Falha **indeterminada** do AlterarOS (timeout, HTTP, transitória, ou recusa de negócio que `classificarFaultstring`
  não marca permanente) **não descarta na hora**: o Omie pode ter gravado depois da consulta. Fica pendente 15 min e a
  próxima edição reconcilia. Custo: uma edição bloqueada por até 15 min após um erro — aceito.
- O `update_order` legado **não** ganhou checagem de `pedido_recibo_conta` (seria regressão do legado); o trigger de
  `orders` já cobre o fluxo do front.
- O front manda os itens **crus** do banco com só o unitário novo (`itensDaTrocaDePreco`): a RPC recusa qualquer outra
  diferença, e o enriquecimento da tela (fotos, specs) não é do pedido. Na OS de recibo o front grava só o status.

## Prova

- PG17 `db/test-os-recibo-local.sh`: seção B (B0–B6c), modo normal e `--falsificar` com controle verde na mesma
  invocação, nos dois locales (números colados no PR).
- Deno `omie-sync/alteracao-os_test.ts` (decisão pura, permanente vs indeterminada, carência, adaptador capturando os
  argumentos das RPCs); vitest `total-os.test.ts` (`itensDaTrocaDePreco`).

## Notas de processo

- **Codex indisponível** (cota 99%, exit 79) → **Caminho B**: revisor independente (subagente) que provou fatos num PG17
  (trigger SECDEF vê o `role`/`auth.role()` do chamador; BEFORE INSERT dispara com ON CONFLICT DO NOTHING). Achados
  incorporados: NULL fechado, conferência de itens, sem descarte na falha indeterminada, carência, unitário ≤ 2 casas,
  proteção de `omie_codigo_os`/`user_id`, INSERT de id existente passa, `recibo_itens` NULL não reescreve.
- O hook `wt:preflight` acusou colisão em `gravar_local_os_recibo` ("EM VOO — 21 worktrees"): **falso positivo** — ele
  lê o HEAD de outras pastas; a A2 (#4461) já estava na main e na PROD (pré-flight `pg_get_functiondef` = repo).
