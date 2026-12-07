# Recibo por conta: PR-B4a do 2.2 (os bloqueadores de servidor da virada, com as flags desligadas)

> O B4 foi dividido por decisão do founder (2026-12-07): o **B4a** fecha os bloqueadores e vai a produção com as duas
> flags **desligadas** (`private.recibo_por_conta_habilitado()` = false e `RECIBO_POR_CONTA_NO_FRONT` = false); o
> **B4b** faz o corte das 3 `sales_orders` com `checkout_id` e vira as flags, com OK explícito.
> Entregáveis: migration `20261207200000_recibo_b4a_ocupante_terminal_checkout_legado.sql`, edges `omie-vendas-sync`
> v1.76 e `omie-sync` v1.26, front (atrás do gate) e a prova `db/test-recibo-b4a.sh`.

## O que fecha (os bloqueadores de `recibo-por-conta-pr-b3.md` §"Bloqueiam o B4")

| Bloqueador | Fecho |
|---|---|
| **P1-5 (servidor):** `preparar_envio` comparava `contas_pretendidas` antes de olhar o ocupante. O vendedor que tirava uma conta do carrinho e reenviava via "indeterminado" num PV já confirmado no Omie. | `B4A_OCUPANTE`: com as contas mudadas, a conta que tem tentativa **terminal** (confirmada, divergente, cancelada no ERP) responde pelo estado (`ja_enviado`, `ja_enviado_diverge`, `ja_cancelado`). A tentativa não terminal (aberta, despachada) segue `contas_mudaram`: nunca envia nem reenvia um pedido cuja composição mudou. |
| **P1-4:** o envelope começado no legado e reenviado depois da virada geraria um 2º documento (rascunho novo, sem achar a `sales_orders` pelo `checkout_id`). | `B4A_LEGADO`: `abrir_ou_retomar_rascunho` devolve `decisao: 'legado'` quando o checkout já tem documento legado (`sales_orders.checkout_id`, inclusive apagada; OS em `orders.id`; reserva em `afiacao_os_envio.order_id`). Nenhum rascunho nasce e o front segue no legado com o MESMO checkout. Quem decide é o servidor, sob o lock do vendedor+titular, numa só ida. |
| **Recusar envio sem recibo** (desenho v2) | `recibo_exigido` (nova, só `service_role`): o PV cujo `checkout_id` é um rascunho e a OS cujo `order_id` é um rascunho **nasceram do recibo**. As duas edges recusam esse documento quando ele chega sem `recibo_id`, antes de qualquer efeito; erro ou resposta ilegível também recusam (fail-closed). |
| **P2 do sensor do funil:** os eventos levavam o `checkout_id` do envelope, mas o banco grava o rascunho. | `envio_confirmado`/`envio_falhou` levam também `rascunho_id`; a ponte com o servidor em `db/sensor-novo-pedido-funil.sql` usa o rascunho quando ele vem. |

## Decisões

- **Bonificação (P2 do B3):** o founder manteve a recusa de unitário 0 (`recibo_linha_canonica`), igual ao legado.
- **A recusa sem recibo pergunta ao banco, não a uma marca do front.** O handoff falava em a edge recusar a chamada de
  staff "marcada como Novo Pedido" sem `recibo_id`. Uma marca é a palavra do próprio front; o que gera o 2º documento é
  um documento do recibo sair pelo legado. Por isso a edge pergunta ao banco se o documento nasceu de um rascunho. O
  resíduo que o founder aceitou fica igual: o bundle antigo nunca cria rascunho e segue no legado até o cliente
  atualizar. O que muda é que orçamento, pedido programado e reenvio genérico não precisam de nenhuma marca: eles
  passam porque o documento deles não é de rascunho.
- **`recibo_exigido` não lê a flag.** Documento de rascunho é do recibo sempre, inclusive num rollback da flag
  (precisão > disponibilidade).
- **O B1c "Fica para o B4" não bloqueia a virada:** o texto genérico do `cancelado_no_erp` na edge é coberto pelo front
  (mensagem pelo recibo relido); a reimpressão do PV divergente corrigido falha fechada; a expiração entre a 1ª
  leitura e o lock vira `todas_expiradas` e não fabrica número.

## Prova

- PG17 `db/test-recibo-b4a.sh`: cópia da prova do B1d aplicada sobre o B1d **real** (os asserts do B1c/B1d viram
  regressão). Pré-voo por md5 das 2 funções da prod (lidas por psql-ro em 2026-12-07, iguais ao repo) e recusa de
  aplicar com a flag já ligada. Seções **G** (P1-5), **L** (P1-4) e **X** (`recibo_exigido`, com o ACL padrão da prod
  para função nova simulado). Os negativos casam SQLSTATE + marca.
- 68 asserts. `--falsificar`: 14 sabotagens, uma camada por vez, todas vermelhas no assert declarado em `C` **e**
  `pt_BR.UTF-8`, com controle verde (68) na mesma invocação.
- Regressão PG17: `pedido-recibo-conta` 75/75, `b1a` 44/44, `b1b` 29/29, `b1c` 34/34, `b1d` 40/40.
- Front e helper da edge: vitest (`envio-por-recibo.test.ts`) e Deno (`recibo-conta_test.ts`); 6 sabotagens vermelhas
  nos dois idiomas, com controle verde (script `2.2-B4a-falsificar-front.sh` na pasta de notas da sessão).
- Suíte completa (`heavy bun run test`): 1.403 arquivos verdes. Os gates do universo de pedidos (as duas leituras
  novas de `sales_orders` são lookups registrados: qualquer linha, inclusive apagada, prende) e da limpeza de fonte
  (a nota de versão entrou numa linha existente) pegaram o 1º corte e foram ajustados.
- Edges: `test:edges`, `edges:typecheck`, `edges:sintaxe`, `sonda:bump` e `sonda:fingerprint` verdes.

## Revisão independente (Caminho B; Codex sem cota até 10/12)

Revisor adversarial com o código e um PG17 próprio, sem a minha conclusão. **Nenhum P0.**
- **P1 (corrigido):** rascunho PRIMEIRO e legado DEPOIS com a mesma chave (aba de bundle antigo, rollback do gate do
  front, envelope no localStorage). `abrir` olhava o legado antes do rascunho existente e `recibo_exigido` só via o id
  do rascunho: o legado criava um 2º PV/OS. Agora `abrir` devolve `indeterminado/checkout_legado_e_rascunho` (o front
  manda conferir no Omie) e `recibo_exigido` também reconhece a CHAVE do comando de um rascunho como checkout/OS
  (L8, L9, X8–X10, 4 sabotagens).
- **P2 (aceito, com guarda no ritual):** edge antes da migration recusa TODO envio legado (PGRST202). Antes de mandar
  as edges ao Lovable, conferir por psql-ro `to_regprocedure('public.recibo_exigido(uuid,uuid)') IS NOT NULL`.
- **P2 (aceito):** falha transitória do PostgREST no `recibo_exigido` recusa a venda legada (precisão >
  disponibilidade; os writes legados seguintes falhariam igual).
- Verificado correto pelo revisor: estados terminais não saem (`pedido_recibo_conta_guarda`, sem DELETE/TRUNCATE na
  prod), recusas no topo do `case` antes de efeito, chamadores legados (orçamento, programado) passam, ACL e pré-voo.

## Deploy (depois do merge) — ordem obrigatória

1. **Migration** via `db:aplicar` (pré-voo 🟢, recibo e 2ª testemunha por psql-ro). Tem de ir **antes** das edges:
   sem `recibo_exigido`, as edges novas recusam todo envio legado ("não consegui conferir"). Guarda: psql-ro com
   `to_regprocedure('public.recibo_exigido(uuid,uuid)') IS NOT NULL` antes do `send_message`.
2. **Edges** `omie-vendas-sync` v1.76 e `omie-sync` v1.26, decididas pelo `pendencias:deploy`.
3. **Sem Publish:** o front muda só atrás do gate desligado. O Publish vai no B4b, com a virada.

**Feito em 2026-12-07** (PR #4546, merge `e9600c99d`, 15:31Z):
- **Migration:** `db:aplicar` gerou o **recibo #1820**, com sha256 `4ff4427d…4c7b`. Antes de aplicar:
  - o pré-voo por psql-ro achou os 2 md5 da prod iguais aos esperados (`585031da…`, `c173d7a7…`), a flag com corpo `SELECT false` e `recibo_exigido` ausente;
  - o `--ensaio` rodou inteiro e fez ROLLBACK.
- **2ª testemunha (psql-ro, outra conexão):**
  - as 3 funções têm as marcas `B4A_OCUPANTE`/`B4A_LEGADO`/`B4A_EXIGIDO`, são SECURITY DEFINER, pertencem ao `postgres` e fixam `search_path=public, pg_temp`;
  - anon está fechado nas 3; `recibo_exigido` só tem EXECUTE de `service_role`; a flag segue `false`.
  - Guarda antes das edges: `to_regprocedure('public.recibo_exigido(uuid,uuid)') IS NOT NULL` = true.
- **Edges:** pacote `4c9142028511`, com a pré-condição de banco 🟢 e `origin/main@e9600c99d`; ordem entre edges: nenhuma.
  - Foi enviado pelo `send_message` às 15:35:10Z.
  - O agente conferiu 68/68 hashes e deployou as duas. Custo: 3,4 créditos. Resposta: "No files were edited."
  - `lovable-sensor-edicao.ts`, 5,6 min depois do envio: **SEM_EDICAO** (0 commits do bot).
  - O agente reportou um erro de typecheck que já existia no front (`src/lib/tint/release-sayersync.ts:85-86`, TS2769/TS2345) e não o tocou.
- **Atestação:**
  - `omie-sync` v1.26 não está na allowlist do cron da sonda, então teve uma sonda única pós-deploy (PR #4547, recibo #1822): **DEPLOY CONFIRMADO**, fonte `1d38bc3e…`, e `pendencias:deploy` CONFERE.
  - `omie-vendas-sync` v1.76: sonda pelo relé (OPTIONS), antecipando o cron `37 */2` (`db/2026-12-07-sonda-rele-omie-vendas-sync-v1.76.sql`, recibo #1824). CONFERE às 16:06Z.
  - `pendencias:deploy` às 16:06Z: exit 0, com 95 edges em CONFERE.
- **Sem Publish e flags desligadas:** vão no B4b, com OK explícito do founder.
