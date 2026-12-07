# Recibo por conta: PR-B4b do 2.2 (a virada: flag do banco + gate do front + sensor)

> Continuação do B4a (`recibo-por-conta-pr-b4a.md`), que fechou os bloqueadores com as flags desligadas.
> O B4b liga `private.recibo_por_conta_habilitado()` (migration `20261207230000_recibo_b4b_liga_flag.sql`) e
> `RECIBO_POR_CONTA_NO_FRONT`. O Publish leva junto o front do B4a, que foi mergeado sem Publish.
> **Dois portões de OK explícito do founder:** (a) antes de aplicar a migration; (b) antes do Publish.

## Entregáveis

| Peça | Arquivo |
|---|---|
| Migration da virada (`B4B_LIGADA`) | `supabase/migrations/20261207230000_recibo_b4b_liga_flag.sql` |
| Rollback irmão (`B4B_DESLIGADA`), fora de `migrations/` de propósito: um replay de DR ligaria e desligaria na mesma passada | `db/2026-12-07-recibo-b4b-rollback-flag.sql` |
| Corte do legado: atestação read-only | `db/2026-12-07-recibo-b4b-corte-legado.sql` |
| Sensor de uso com denominador e veredito "quando medir" | `db/sensor-recibo-por-conta.sql` |
| Gate do front ligado | `src/lib/pedido/recibo-por-conta-gate.ts` |
| Prova PG17 | `db/test-recibo-b4b.sh` |

## Decisões

- **O corte das 3 virou atestação, sem escrita.** O desenho v2 §4 previa converter as `sales_orders` com `checkout_id` em
  rascunho+recibo "legado". O `B4A_LEGADO` já mantém no legado todo checkout com documento legado (inclusive apagado).
  Criar o rascunho agora faria o `recibo_exigido` recusar esses documentos e o `abrir` cair em
  `indeterminado/checkout_legado_e_rascunho`.
  - Inventário (psql-ro, 2026-12-07): 3 PVs Oben, todos com PV no Omie: 1 faturado (06/2026) e 2 apagados (08 e 11/2026).
  - `afiacao_os_envio` = 0. Nenhum checkout legado é rascunho. Veredito `CORTE_OK`.
- **A âncora da postcondição executa `exclusao_os_modo()`**, que é o que a `omie-sync` lê. A função exige
  `service_role`, e o papel é simulado só naquela transação: `set_config('request.jwt.claim.role', …, true)` é limpo
  logo depois, porque o `db:aplicar` roda como `postgres`.
- **ACL:** o `REPLACE` preserva o ACL, mas o REVOKE é repetido nomeando as roles (inclusive `service_role`, que hoje não
  executa) e por grantee (o default ACL da prod dá EXECUTE a `sandbox_exec`). A postcondição exige que só o owner apareça
  no ACL.
- **Os testes do legado fixam o gate em `false` explicitamente** (`submitOrder.test.ts`, `useCart.renegociar.test.ts` e
  o 1º caso do `travaRecibo.test.ts`). O legado continua sendo o caminho do rollback, do autoatendimento e do bundle
  antigo. O caminho ligado tem a suíte própria (`envio-por-recibo.test.ts`), que agora também cobre o default do gate.

## Onde mais a virada aparece (mapa por leitura de código, conferido no ponto mais forte)

- **Novo Pedido (staff):** abre rascunho, `preparar_envio` e manda `recibo_id`. O autoatendimento (cliente) segue no
  legado: `abrir_ou_retomar_rascunho` exige `cap_pedido_escrever`.
- **Exclusão de OS** (decisão do founder de 2026-12-04, `omie-sync/index.ts:2163`): com a flag ligada, o app **não chama
  mais `ExcluirOS`**. Ele consulta o Omie e só grava a lápide com a ausência provada. A OS viva no Omie, mesmo cancelada
  ou faturada, recusa com "Pedido NÃO excluído".
  - O botão Excluir do admin passa a exigir que a OS já tenha sido excluída no Omie (prod: 7 espelhos).
  - A autolimpeza ao abrir o detalhe pode falhar na 1ª tentativa ("tente de novo em 1 minuto": o Omie recusa
    consulta repetida em menos de 60 s).
  - DELETE manual no espelho `omie_ordens_servico` sem lápide passa a falhar com 55000.
- **Reimpressão de cupom** (`travaRecibo.ts:58`): consulta `pedido_recibo_conta` antes. É fail-closed: se a leitura
  falhar, o lote inteiro fica sem cupom, inclusive os legados.
- **`OrderDetail`:** passa a ler `omie_ordens_servico.recibo_id`; a OS de recibo mostra a linha líquida.
- **Crons:** nenhum chama função gateada.
- **Edges:** nenhuma muda; `recibo_exigido` não lê a flag.

## Base de uso (psql-ro, 2026-12-07)

~24 `sales_orders`/dia, mas elas vêm do sync do Omie (criadas às 9h, `origem` NULL, sem autor). Pelo app saiu **1**
pedido `web_staff` em 60 dias, e o funil do Novo Pedido só tem jornadas do founder (master). A virada praticamente não
atinge vendedor real hoje. Por isso o sensor deve ficar em `SEM_DADO_DE_USO` por algum tempo, e isso é dado, não
falha (`fase-sem-sinal.md`).

## Plano de virada

| # | Camada | Quem | Verificação | Rollback da camada |
|---|---|---|---|---|
| 0 | Atestação do corte | sessão (psql-ro) | `CORTE_OK` | — (não escreve) |
| 1 | **Portão (a)** → migration da flag | sessão: `db:aplicar --ensaio`, depois aplicar (recibo); 2ª testemunha psql-ro | `B4B_LIGADA` no corpo, ACL só do owner, sensor em `virada=ligada` | `db:aplicar db/2026-12-07-recibo-b4b-rollback-flag.sql` |
| 2 | Tirar o PR do draft → auto-merge | sessão | `git log -S RECIBO_POR_CONTA_NO_FRONT origin/main` (reversão do Lovable) | revert do PR |
| 3 | **Portão (b)** → Publish | founder (clique) | `lovable-deploy-verify` por bytes | constante `false` + Publish |
| 4 | Sensor | sessão | `db/sensor-recibo-por-conta.sql` + funil | — |

- **Por que a migration vai ANTES do merge**, e não depois como no B4a: com o banco ligado e o front publicado ainda
  desligado, o legado funciona igual. Só a exclusão de OS muda, e por desenho.
  - O contrário quebra: front ligado com banco desligado = `PREPARAR_ENVIO_DESLIGADO` em todo envio do Novo Pedido.
  - Merge ≠ Publish, mas um Publish pedido por outra sessão depois do merge levaria o front ligado. Aplicar antes do
    merge fecha essa janela.
  - O arquivo aplicado é o do branch; o sha do recibo é conferido contra a `main` depois do merge.
- **Janela:** fora do expediente comercial (depois das 18h BRT ou antes das 8h), sem cron de sync do Omie no minuto
  (`37 */2` da `omie-vendas-sync`). O uso do app é quase nulo, então a janela importa pouco.
- **Ordem do rollback (espelho):** front `false` + Publish primeiro, depois o rollback do banco.
  - Com urgência no banco, o rollback do banco primeiro também é seguro: o front ligado falha FECHADO
    (`PREPARAR_ENVIO_DESLIGADO`, sem 2º documento).
  - O rollback não desfaz o que já nasceu: `recibo_exigido` não lê a flag, e a OS com recibo fica inexcluível até
    religar. A NOTICE do rollback conta os recibos vivos.
- **Resíduo aceito:** o SW só troca de build quando o cliente clica. O bundle antigo segue no legado, porque não cria
  rascunho, e `recusaSemRecibo` só recusa documento nascido de rascunho.

## Prova

- **PG17 `db/test-recibo-b4b.sh`:** cópia da prova do B4a. B1a→B1d→B4a REAIS na base; a flag é ligada pela migration
  REAL (o atalho manual foi removido) e G/L/F/C/E/X do B4a viram regressão do caminho ligado.
  - **M (virada):** M0 base com o md5 lido na prod. Depois: liga, idempotente, ACL com deriva (PUBLIC, `authenticated`,
    `sandbox_exec`) revogada. Negativos: pré-voo com corpo divergente e sem B4a; postcondição com dente em FLAG, ACL e ÂNCORA.
  - **D (rollback):** desliga, `preparar_envio` volta a 55000, religar passa e o rollback recusa corpo desconhecido.
  - **Resultado:** 76 asserts verdes em `C` e em `pt_BR.UTF-8`.
- **`--falsificar`** (10 sabotagens, uma camada por vez, com controle verde na mesma invocação): ver a seção do PR.
- **Front:** vitest dos módulos tocados, 169 arquivos verdes.

## Feito (2026-12-07)

- **Banco:** migration `20261207230000_recibo_b4b_liga_flag.sql` aplicada por `db:aplicar` (ensaio ok, recibo
  `db_aplicacoes` #1828), com o OK (a) do founder. 2ª testemunha por psql-ro: corpo `/* B4B_LIGADA */ SELECT true`,
  ACL `{postgres=X/postgres}`. Rollback ensaiado em prod pelo founder (`--ensaio` ok), não aplicado.
- **Merge:** PR #4551, squash `0716ddbf6` (17:51Z). O Lovable não reverteu o merge.
- **Publish:** OK (b) do founder. O vigia publicou sozinho: `lovable-publish.sh --esperar` → `NO_AR=5204c16fc`.
  `monitor-deploy.sh --pr 4551` → `PR_NO_AR` (exit 0): o ar serve `5204c16f`, descendente de `0716ddbf6`. O gate segue
  `true` em `5204c16fc` e nenhum commit posterior tocou o arquivo dele.
- **Sensor** (`db/sensor-recibo-por-conta.sql`, exit 0, `FIM_SENSOR_RECIBO_OK`): `virada=ligada`,
  `veredito=SEM_DADO_DE_USO` (0 rascunhos). É ausência de dado, não sinal: a fase seguinte espera ≥1 envio por recibo
  com denominador. O SW só troca de build no clique do cliente, então a adoção demora.
- **Quando medir:** rodar de novo o mesmo sensor; o veredito sai de `SEM_DADO_DE_USO` no 1º rascunho.
