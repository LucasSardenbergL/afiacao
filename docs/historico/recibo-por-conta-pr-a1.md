# Recibo por conta (2.2) — PR-A1: a fundação sai DESLIGADA

Entrega de 2026-12-04 (Onda 3 · 2.2). O PR-A original foi dividido por decisão do Lucas: o **PR-A1** leva a
migration inteira mais o caminho do PV (edge `omie-vendas-sync`). O **PR-A2** leva o caminho da OS (edge
`omie-sync`), a partir da branch `claude/2.2-pr-a2-os-wip`. O **PR-B** leva o front e liga a flag.

## O que entrou

- Migration `20261203230000_pedido_recibo_por_conta.sql`:
  - tabelas `pedido_rascunho`, `pedido_recibo_conta` e `pedido_recibo_despacho`;
  - 7 RPCs: `abrir_ou_retomar_rascunho`, `preparar_envio`, `registrar_despacho`, `concluir_despacho`,
    `confirmar_recibo`, `resolver_recibo` e `recibo_para_envio`;
  - trigger que fixa a chave da reserva da OS enquanto existir recibo.
- Caminho do PV por `recibo_id`:
  - o payload sai do recibo e o valor é lido do ERP (`ConsultarPedido`);
  - a confirmação é atômica com `atp_confirmar_pv`;
  - a recuperação do recibo despachado roda antes dos gates de venda nova.
- `private.recibo_por_conta_habilitado()` devolve **false**. Com a flag desligada:
  - `preparar_envio`, `recibo_para_envio` e qualquer INSERT de recibo (inclusive da `service_role`) recusam
    com 55000;
  - a postcondição exige a flag false e zero recibos.

## Por que nasce desligado

O Codex rodou 6 rodadas sobre o código, além das 2 do desenho. A cada rodada ele achou P0 novos em
superfícies vizinhas: edição do PV divergente, cupom, cancelamento observado por outra aba, reserva expirada
na recuperação. A rodada 4 mostrou que a entrada já era alcançável pela API autenticada, mesmo com o front
sem mandar `recibo_id`. Desligar no servidor separa duas coisas:

1. **a fundação**, que o PR-A1 entrega provada. A rodada 6 do Codex não achou P0 e confirmou que, com a flag
   false, a única escrita alcançável é o rascunho, que o legado não lê, e que o caminho antigo do PV é idêntico
   byte a byte à main;
2. **o comportamento ligado**, cujos P0 restantes viram BLOQUEADORES do PR-B:
   - `alterar_pedido` barra o PV com recibo divergente ou despachado antes da 1ª mutação;
   - o cancelamento observado fica gravado com o PID sob o lock do recibo e é conferido antes do ATP;
   - a recuperação só confirma com cobertura da reserva (nunca com `reservas_firmadas=0`);
   - a trava de impressão do PV divergente: o cupom não pode misturar as linhas do carrinho com o total do
     Omie.

Lição: quando a revisão adversarial não converge porque cada correção abre uma superfície vizinha, a fundação
pode ser entregue **fechada no servidor**. O "nasce desligado" tem de ser provado em todas as entradas: RPC,
edge e escrita direta de qualquer papel. Os P0 do comportamento ligado viram critério de pronto do PR que liga
a flag.

## Provas

- PG17 `db/test-pedido-recibo-conta.sh`: 75 asserts e 25 sabotagens vermelhas no assert declarado, em
  `C` e em `pt_BR`.
- Deno `_shared/recibo-conta` e `omie-vendas-sync/recibo-pv`: 29 testes e 15 sabotagens vermelhas nos dois
  locales.
- Codex (r1–r6):
  - parecer cru: `2.2-PR-A-codex-rodada{1..6}.txt`, na pasta de notas da sessão-mãe;
  - triagens: `2.2-PR-A-triagem-codex-r{1,2}.md`, na mesma pasta.
