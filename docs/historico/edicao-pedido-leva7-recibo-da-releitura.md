# Edição de pedido em /sales — leva 7 da revisão: recibo da releitura, CFOP, quantidade (2026-11-29)

> Continuação de [edicao-pedido-leva1-concorrencia.md](edicao-pedido-leva1-concorrencia.md). Money-path.
> Edge `omie-vendas-sync` **v1.59**, migration `20261129120000` (manual, antes da edge), Publish depois.
> Origem: revisão final Fable de /sales em `a3527dcff` (3 P1 + 9 P2; os de `/sales/print` foram para a sessão de print).

## Achados fechados

| # | o que era | o que ficou |
|---|---|---|
| P1-1 | liberar a divergência só encerrava a tentativa: `items`/`total`/`order_items` ficavam os de antes da edição que tocou o Omie — cupom e WhatsApp com o valor velho | "Liberar edição" chama a action `resolver_divergencia_edicao`: `ConsultarPedido` → `reciboDaReleitura` (puro) → `pedido_edicao_omie_resolver_com_recibo`, que grava o recibo pela função de 8 args e encerra a tentativa na MESMA transação. Leitura sem item/qtd/preço, ou com desconto → nada é liberado. A RPC antiga recusa (`0A000`, "atualize o app") |
| P1-3 | a reinclusão mandava o CFOP do 1º item (ou `"5102"` inventado) para todos | `planoCfopDaReinclusao`, ANTES do despacho: SKU existente leva o CFOP dele; SKU novo, o CFOP único do PV; PV misto ou SKU ambíguo → recusa (`cfop_ambiguo`) sem tocar o Omie. Nunca omite (sem prova de que o `IncluirItemPedido` aceita) nem inventa (o catálogo não tem CFOP: 0/8.107). Medido: CFOP em 8.443/8.443 itens lidos do Omie; 0/3.898 notas com CFOP misto |
| P2-4 | fault definitivo no 1º `AlterarPedidoVenda` travava o PV como divergente sem nada mudar no ERP | `faultDefinitivoOmie` por ALLOWLIST: só `SOAP-ENV:Client-NNNN` sem tentativa ambígua antes → `FaultDefinitivoOmie` → desfecho `recusada` (encerrada; libera o índice). Servidor, faultcode ausente e `codigo_status ≠ 0` seguem ambíguos (divergente). Falha da RPC mantém o fail-closed. A tela lê `recusada` como "não alterado" |
| P2-5 | a edge não validava quantidade: 0/negativa excluía os itens e o `IncluirItemPedido` falhava | `recusaDaQuantidade` na entrada, antes da reserva e de qualquer leitura do Omie |
| P2-6 | `subtotalDaEdicao` confiava no `valor_total` gravado | sempre quantidade × preço; quantidade ausente → `null` (o helper leria 1) |
| P2-7 | a suíte passava sem o `break` depois das recusas | teste estrutural: toda `result = { success: false, … }` do `alterar_pedido` termina em `break;` (falsificado) |
| P2-10 | um 55P03 derrubava o lote de 100 | 55P03 no lote → refaz pedido a pedido; só o pedido em edição fica de fora (a recusa é do próprio comando — nada gravou, sem rollback) |
| P2-11 | afiação com total 0 de padrão mandava "Total: R$ 0,00" | o par subtotal/total nos dois sentidos vira `null` (0/0 fica: pode ser cortesia); `motivoSemDocumento` recusa cupom e WhatsApp sem total apurado |
| P2-12 | `/vista/i` casava "À vista/30/60" e calava o "a definir no faturamento" | só a condição exatamente "à vista" (sem acento/caixa) |
| P2-9 parcial | `unidade \|\| 'UN'` inventava unidade no cupom | ausente → "—" |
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
- Revisão adversarial: subagente Fable sobre o diff (`sem-codex`: cota do Codex até 02/12). 7 achados, 0 P0; corrigidos:
  total do recibo arredondado por linha (a gravação compara com a soma CRUA → liberação impossível com 3 × 1,005),
  denylist de transitório virando "nada mudou" num erro de servidor (→ allowlist de fault de cliente), SKU novo sem
  CFOP (→ CFOP único do PV ou recusa), mensagem "tente de novo" sem saída, 0/0 legítimo anulado.

## Residuais (fora desta leva)

- Divergência sem saída pelo app quando o PV foi excluído no Omie, tem desconto ou voltou sem itens: o master não
  libera (a mensagem aponta o suporte). Saída hoje: SQL do founder. 0 tentativas em prod.
- A lista (card, busca, cabeçalho) ainda mostra o `total` da view `order_feed` — R$ 0,00 na afiação com total no
  DEFAULT. Cupom e WhatsApp bloqueiam; a view é outra camada.
- A action `resolver_divergencia_edicao` não tem teste executado ponta a ponta (as peças puras, a RPC no PG17 e a
  tela, sim).

## Deploy

Ordem: **🟣 migration `20261129120000` → 💬 edge v1.59 → 🖱️ Publish.** Até o Publish, "Liberar edição" da tela antiga
mostra "atualize o app" (fail-closed). A edge v1.59 sem a migration: a liberação e o cabeçalho recusado caem em erro
de RPC (a recusa vira divergente — fail-closed).
