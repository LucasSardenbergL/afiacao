# Edição de pedido em /sales — leva 7 da revisão: recibo da releitura, CFOP, quantidade (2026-11-29)

> Continuação de [edicao-pedido-leva1-concorrencia.md](edicao-pedido-leva1-concorrencia.md). Money-path.
> Edge `omie-vendas-sync` **v1.59**, migration `20261129120000` (manual, antes da edge), Publish depois.
> Origem: revisão final Fable de /sales em `a3527dcff` (3 P1 + 9 P2; os de `/sales/print` foram para a sessão de print).

## Achados fechados

| # | o que era | o que ficou |
|---|---|---|
| P1-1 | liberar a divergência só encerrava a tentativa: `items`/`total`/`order_items` ficavam os de antes da edição que tocou o Omie — cupom e WhatsApp com o valor velho | "Liberar edição" chama a action `resolver_divergencia_edicao`: `ConsultarPedido` → `reciboDaReleitura` (puro) → `pedido_edicao_omie_resolver_com_recibo`, que grava o recibo pela função de 8 args e encerra a tentativa na MESMA transação. Leitura sem item/qtd/preço, ou com desconto → nada é liberado. A RPC antiga recusa (`0A000`, "atualize o app") |
| P1-3 | a reinclusão mandava o CFOP do 1º item (ou `"5102"` inventado) para todos | `cfopPorSkuDaLeitura`: o SKU que já estava no PV leva o CFOP dele; SKU novo ou ambíguo vai SEM o campo — como a criação do PV, que nunca mandou CFOP (o Omie deriva do cenário fiscal) |
| P2-4 | fault definitivo no 1º `AlterarPedidoVenda` travava o PV como divergente sem nada mudar no ERP | `FaultDefinitivoOmie` (faultstring não-transitória ou `codigo_status ≠ 0`, sem tentativa ambígua antes) → desfecho `recusada` (encerrada; libera o índice). Falha da RPC mantém o fail-closed (divergente). A tela lê `recusada` como "não alterado" |
| P2-5 | a edge não validava quantidade: 0/negativa excluía os itens e o `IncluirItemPedido` falhava | `recusaDaQuantidade` na entrada, antes da reserva e de qualquer leitura do Omie |
| P2-6 | `subtotalDaEdicao` confiava no `valor_total` gravado | sempre quantidade × preço; quantidade ausente → `null` (o helper leria 1) |
| P2-7 | a suíte passava sem o `break` depois das recusas | teste estrutural: toda `result = { success: false, … }` do `alterar_pedido` termina em `break;` (falsificado) |
| P2-10 | um 55P03 derrubava o lote de 100 | 55P03 no lote → refaz pedido a pedido; só o pedido em edição fica de fora (a recusa é do próprio comando — nada gravou, sem rollback) |
| P2-11 | afiação com total 0 de padrão mandava "Total: R$ 0,00" | o par subtotal/total nos dois sentidos (e 0/0 com linha de valor apurado) vira `null`; `motivoSemDocumento` recusa cupom e WhatsApp sem total apurado |
| residual | `sales_order_excluir_sem_envio` viva; overload de 8 args gravava sem posse para qualquer `service_role` | DROP da primeira (sem chamador: pré-voo `prosrc` + `git grep`); a de 8 args perde o EXECUTE de todo papel, e quem a chama (9 args, resolver com recibo) vira SECURITY DEFINER |

## Decisões

- **Reconciliar em vez de bloquear o cupom.** Bloquear imprimir/compartilhar até alguém reeditar deixaria o recibo velho
  morando no banco (e em todo leitor de `order_items`). Reler o PV é a fonte que conhece o fato; a gravação reusa a régua
  do write-back (total = Σ qtd×preço, desconto 0, compare-and-set do `lido_em`, coerência jsonb × linhas).
- **PV com desconto não se libera pelo app.** A gravação recusa desconto ≠ 0 (fórmula do total é decisão de produto).
  Preferimos a trava durável a gravar um total que o ERP desmente. 0 tentativas em prod no pré-voo.
- **A nota fica a do app** (o cupom imprime a do app; o ERP recebeu a mesma na edição).

## Evidência

- PG17 `db/test-pedido-edicao-recibo.sh`: 30 asserts (SQLSTATE exata, atomicidade, ACL), idempotência (re-aplica);
  `--falsificar`: 18 sabotagens × 2 locales (C e pt_BR.UTF-8) = 36 vermelhas no assert certo, controle verde na mesma invocação.
- Deno: `recibo-da-releitura_test.ts` + 4 testes novos em `edicao-omie_test.ts`.
- Revisão adversarial: subagente Fable sobre o diff (`sem-codex`: cota do Codex até 02/12).

## Deploy

Ordem: **🟣 migration `20261129120000` → 💬 edge v1.59 → 🖱️ Publish.** Até o Publish, "Liberar edição" da tela antiga
mostra "atualize o app" (fail-closed). A edge v1.59 sem a migration: a liberação e o cabeçalho recusado caem em erro
de RPC (a recusa vira divergente — fail-closed).
