# Recibo por conta: PR-B1d do 2.2 (correções da revisão Fable do B1c)

> Origem: revisão independente do B1c (PR #4535) com o Fable, feita depois do deploy, no lugar da revisão retroativa do Codex enquanto não há cota. Não houve P0 nem P1. Este PR fecha os P2 que valiam a pena antes do B4.
> A flag `private.recibo_por_conta_habilitado()` **continua desligada**.
> Entregáveis: a migration `20261207100000_recibo_b1d_recomposicao_nao_faturado_edicao_cancelada.sql` e a prova `db/test-recibo-b1d.sh`. Não há edge nem Publish.

## O que fecha

| Achado | Fecho |
|---|---|
| **P2-3:** a recomposição (`B1C_RECOMPOE`) reservava estoque para PV já **faturado** (etapa 60/70). O Omie já tinha baixado o saldo no faturamento, então a unidade contava duas vezes até alguém resolver a reserva. Isso subestimava o disponível, mas não fabricava venda. Acontece **hoje** na aba legada. | `B1D_NAO_FATURADO`: a recomposição usa **lista branca** de etapas anteriores ao faturamento, `10/20/50`, a mesma régua de `omieEtapaToStatus`. Etapa ausente ou desconhecida não recompõe (precisão > recall). |
| **P2-1:** a tentativa `confirmada`/`divergente` com cancelamento observado **depois** liberava a posse da edição pelo app. O `AlterarPedido` morria no Omie com um erro opaco. | `B1D_CANCELAMENTO`: o **fato** em `pedido_recibo_cancelamento` (unido pela conta e pela chave da tentativa do pedido) barra a posse com `EDICAO_RECIBO_CANCELADO`. Fica dormente com a flag desligada, porque só existe fato para chave que tem recibo. |
| **P2-5:** lacunas da prova. | F4 cobre as recomposições concorrentes. F5/F6 cobrem o cancelamento depois de confirmada/divergente. |

## Fica para o B4 (P2 aceitos)

- **P2-2:** uma tentativa `despachada` que já tem PID e é cancelada depois vira `cancelado_no_erp`. Mesmo assim, `sales_orders` segue `enviado` e a reserva firmada fica presa até o `atp_reconciliar_job` ver o cancelamento na linha canônica. Isso depende da flag.
- **P2-4:** a recomposição ignora a intenção local, como uma reserva liberada de propósito ou o backorder. Na aba legada, o sinal `recomposta` só vai para o ledger (`avisoPvReconciliado` não o lê). É coerente com o "PV existe, firma sempre" do B1b.
- O `esperar_bloqueada … || true` do A3 não afirma o bloqueio. O assert final tem dente, porque sem o `KEY SHARE` o vínculo passaria.

## Prova

- PG17 `db/test-recibo-b1d.sh` é uma cópia da prova do B1c aplicada sobre o B1c **real**. Os asserts do B1c viram regressão, e a zona F cobre o que o B1d muda.
- O pré-voo compara o md5 das duas funções da prod, lidas por psql-ro em 2026-12-07, com as versões do B1c (recibo #1810).
- `--falsificar`: 4 sabotagens, uma camada por vez, com controle verde na mesma invocação:
  - `recompoe_faturado:F1`
  - `lista_negra:F2`
  - `edicao_sem_fato:F5,F6`
  - `edicao_fato_qualquer:E2`
- O F4 (recomposições concorrentes) é **regressão sem sabotagem própria**. Na 1ª corrida, `recompoe_sem_lock_checkout` ficou vermelha no R7 e não no F4, porque os advisories do checkout e do SKU serializam cada um sozinho. O lock do checkout tem dente no R7.
- Na 1ª corrida, `lista_negra` **abortou** (1 de 40). A postcondição exigia o literal `'10', '20', '50'`, que a sabotagem apagava. A checagem saiu: a marca `B1D_NAO_FATURADO` já é a âncora.

## Deploy

**Feito em 2026-12-07** (PR #4543, merge `de80e369`):
- **Pré-voo:** psql-ro achou os md5 da prod iguais ao base (B1c), e o `--ensaio` rodou inteiro e fez ROLLBACK.
- **Aplicação:** `db:aplicar` gerou o **recibo #1818**, com sha256 `cbb2e16f…6f70`.
- **2ª testemunha (psql-ro, outra conexão):**
  - as duas funções têm as marcas B1D e B1C, são SECURITY DEFINER e pertencem ao `postgres`;
  - a lista `IN ('10', '20', '50')` está no `atp_confirmar_pv`;
  - o acesso não mudou: anon e authenticated fechados, `service_role` só no `atp_confirmar_pv`;
  - o trigger segue ativo em `pedido_edicao_omie_tentativa`.
- Não há edge nem Publish.
