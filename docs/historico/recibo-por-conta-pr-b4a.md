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
- `--falsificar`: 10 sabotagens, uma camada por vez, todas vermelhas no assert declarado em `C` **e** `pt_BR.UTF-8`,
  com controle verde na mesma invocação.
- Regressão PG17: `pedido-recibo-conta` 75/75, `b1a` 44/44, `b1b` 29/29, `b1c` 34/34, `b1d` 40/40.
- Front e helper da edge: vitest (`envio-por-recibo.test.ts`) e Deno (`recibo-conta_test.ts`); 6 sabotagens vermelhas
  nos dois idiomas, com controle verde (script `2.2-B4a-falsificar-front.sh` na pasta de notas da sessão).
- Edges: `test:edges`, `edges:typecheck`, `edges:sintaxe`, `sonda:bump` e `sonda:fingerprint` verdes.

## Deploy (depois do merge) — ordem obrigatória

1. **Migration** via `db:aplicar` (pré-voo 🟢, recibo e 2ª testemunha por psql-ro). Tem de ir **antes** das edges:
   sem `recibo_exigido`, as edges novas recusam todo envio legado ("não consegui conferir").
2. **Edges** `omie-vendas-sync` v1.76 e `omie-sync` v1.26, decididas pelo `pendencias:deploy`.
3. **Sem Publish:** o front muda só atrás do gate desligado. O Publish vai no B4b, com a virada.
