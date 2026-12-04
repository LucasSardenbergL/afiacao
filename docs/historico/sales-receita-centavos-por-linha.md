# Receita da linha e cupom em centavos por linha (#4426)

> 2026-12-03. Follow-up 1 da leva 11 de `/sales` (Frente A). Edge `fin-valor-cockpit` v1.10 · sem migration · Publish.
> Fan-out de fonte (sem mudança de comportamento): `omie-vendas-sync`, `sync-reprocess`, `omie-desconto-backfill`.

## O defeito

O cabeçalho do pedido já somava as linhas arredondadas em centavos (leva 11). Três lugares ainda arredondavam em double:

- `receitaLiquidaItem`: o canônico em `_shared/desconto-omie.ts` (que alimenta a receita do `fin-valor-cockpit`) e o
  espelho em `src/lib/pedido/desconto-item.ts`. A conta era `Math.round((p×q − d) × 100) / 100`, e 0,5 × 2,01 =
  1.0049999… dava R$ 1,00, contra 1,01 no cabeçalho.
- A linha do cupom de reimpressão em `/sales` (`buildPrintHtml`) e a da 1ª via do Novo Pedido
  (`orderSubmission/buildPrintData`): `q × v` em double. Com 1,5 × 2,01 o papel mostrava R$ 3,01, e a 1ª via divergia
  da reimpressão.
- O bruto da conferência de desconto do cupom (`descontoCupom`): Σ(q × u) em double, arredondado uma única vez.

## O que entrou

- As três pontas usam `centavosDaLinhaExata` (BigInt sobre o decimal exato, igual ao `valor_da_linha` do SQL). Linha
  fora do inteiro seguro → `null` ("não sei"), nunca um número arredondado pelo double. É o 1º leitor de edge de
  `_shared/centavos-exato.ts`.
- Conferência do cupom (achado P1 do Codex): bruto − desconto = total deixou de bastar. Com todas as linhas apuradas,
  a soma dos líquidos impressos também tem de fechar com o total. Caso: 0,5 × 20,25 com 100% de desconto. O Omie
  grava 10,13, a linha vale −0,01 e Σ linhas = 30,79, mas 40,93 − 10,13 = 30,80. Se uma das duas contas não fecha,
  o cupom sai sem quebra e com aviso.
- O subtotal do carrinho do Novo Pedido (`useCart` → `subtotalDosProdutos`) soma as linhas em centavos. Tela, pedido
  gravado e 1ª via mostram o mesmo número, e as linhas do papel somam o total (Codex, 2ª rodada: 31,23 na tela contra
  31,24 nas linhas).
- A conferência também soma os descontos como impressos. Com 0,004 + 0,004, a coluna imprimia 0,00 + 0,00 sob um
  rodapé de 0,01 (Codex, 2ª rodada).

## Provas

- Paridade src × edge × cabeçalho numa grade de 31³ triplas (`desconto-item.test.ts`): receita × 100 é exatamente
  `centavosDaLinhaExata`.
- Falsificação: com controle verde na mesma invocação, uma camada sabotada por vez (receita no src, receita na edge,
  bruto do cupom, linha do cupom, soma das linhas, desconto como impresso, linha da 1ª via, subtotal do carrinho). As 8
  ficaram vermelhas. O 1º caso do
  bruto não discriminava: com uma linha de R$ 10, o double acerta por sorte (1100.5). Ficou a linha sozinha.
- Codex: 2 rodadas via `scripts/codex-async.sh` (diff e delta).

## Follow-ups (fora deste PR)

1. ✅ **Resolvido na fatia dos escritores (2026-12-04, abaixo).** Os escritores do cabeçalho (`omie-pedido.ts` `apurarSubtotalPedido`, `omie-vendas-sync`) ainda usam o `centavos()`
   de `toFixed(9)` sobre o double de `q×p − d`. Em 3 milhões de amostras realistas houve 4 divergências com o exato,
   todas em linhas acima de R$ 2 milhões (ex.: 1.000,3 × 2.096,95 = 2.097.579,085; o escritor grava ,08, o exato dá ,09).
   A migração dos escritores para o `centavos-exato` é a "fatia dos escritores", já prevista no cabeçalho do helper.
2. ✅ **Resolvido (2026-12-04, abaixo).** Quebra com ajuste de arredondamento (−R$ 0,01) para explicar o cabeçalho do P1 no papel: hoje o cupom sai sem
   quebra e com aviso.

## Fatia dos escritores e ajuste do cupom (2026-12-04, os dois follow-ups)

> Edges `omie-vendas-sync` v1.66 e `sync-reprocess` v1.25 · fan-out de `_shared/` · sem migration · Publish (cupom).

**Escritores.** Os cinco pontos que gravavam ou comparavam centavos de linha passaram para `_shared/centavos-exato.ts`, e o
`_shared/centavos.ts` (`toFixed(9)`) foi removido:

- `apurarSubtotalPedido` (ingestão e reprocess);
- o write-back da edição (`valor_total` e subtotal);
- o recibo da releitura;
- a chave da linha da edição;
- o `totalCentavos` do gate de crédito.

A conta recebe quantidade e preço **separados**, nunca o double de `q × p`. Linha fora do inteiro seguro (NaN) nunca vira
número:

- na ingestão, o pedido não se publica (conta como líquido ilegível);
- a edição e o recibo recusam;
- o `edicaoExigeGate` passou a tratar total NaN como "exige gate". Antes, `NaN > x` era false e liberaria a edição.

**Cupom.** Com todas as linhas apuradas e as linhas líquidas impressas somando o TOTAL, a quebra sai com "Ajuste de
arredondamento" (cupom, WhatsApp e painel) em vez de sumir. O caso é o P1: Subtotal 40,93 − Desconto 10,13 + Ajuste
−0,01 = 30,79.

- O ajuste é **derivado** (total − (bruto − desconto)), nunca folga. O teto de "±1 centavo por linha" foi testado e
  removido: com as linhas fechando no centavo ele é inalcançável, e a mutação ficava verde.
- Com linha não apurada ("—" no papel) segue valendo só bruto − desconto = total.

**Provas.**

- Contrato `omie-pedido-subtotal.mut`: 14/14, incluindo a volta do `toFixed(9)` e NaN → 0.
- Contrato `desconto-cupom.mut`: 16/16.
- Sabotagem com controle verde no recibo (double e overflow), no `totalCentavos` e no gate NaN: os quatro casos ficaram
  vermelhos.
- Casos reais: 1.000,3 × 2.096,95 → 2.097.579,09 (antes ,08); 1,0229 × 1,080262 → 1,10 (antes 1,11).

## O log da reconciliação conta o centavo (2026-12-04, Codex P2 do #4448)

**O defeito.** A `reconciliar_pedidos_omie` decidia "o total mudou" com tolerância `abs(coalesce(atual, 0) − novo) >
0,01`. Depois da fatia dos escritores, o reprocess passa a corrigir cabeçalhos com 1 centavo histórico. O UPDATE
gravava o valor certo, porque o carimbo do CAS (`p_lido_em`) muda a cada leitura e dispara a escrita. Mas `upserts` e
`divergences` ficavam em 0: o log afirmava "nenhuma alteração monetária" numa execução que alterou dinheiro.

**O que entrou.** A migration `20261204124013_reconciliar_pedidos_omie_conta_centavo.sql` troca os 3 predicados por
comparação exata (`IS DISTINCT FROM`). O resto do corpo é o canônico da PROD (md5 `4b16bbb…` → `2772bef…`).

- `numeric` compara por valor: 100,10 = 100,1, então não há contagem fantasma a cada ciclo.
- Ausente nunca casa com 0.
- Molde TRAVA → PRE → CREATE → PÓS. A PRE aceita só o canônico ou este corpo. A PÓS confere md5, contrato, ACL, executa
  com lote vazio e exige os 3 predicados exatos.

**Provas** (`db/test-desconto-valor-escritores.sh`, seções L e FL; 167 ok / 0 fail):

- L1: 1 centavo no total grava e conta 1/1.
- L2: só o subtotal torto conta 1/0.
- L3: mesma quantia em outra escala conta 0/0.
- L4: correção de R$ 2 segue contando.
- L5: os eventos de desconto da canônica seguem iguais.
- L6–L8: reaplicação, corpo estranho e DR fora de ordem.
- FL1: o MESMO evento no corpo antigo grava 100,01 e conta 0/0 (o bug reproduzido).
- FL2/FL3: a PÓS aborta com a tolerância devolvida, inclusive com o md5 cegado.

**Deploy.** Migration manual (SQL Editor). Sem edge, sem Publish.
