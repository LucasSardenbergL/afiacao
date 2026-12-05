# Recibo por conta (2.2) — PR-B2: o desconto da linha chega a `orders.items`, ao admin e ao AlterarOS

Entrega de 2026-12-05 (Onda 3 · 2.2). O PR-B foi dividido em 4: B1 (servidor), **B2 (este)**, B3 (front) e B4 (liga a
flag). A flag `private.recibo_por_conta_habilitado()` continua `false`. Fecha o bloqueador B4 da nota
`2.2-PR-A2-bloqueadores-do-PR-B.md` (Codex r2 #6 e r4 #5/#6/#7/P1 do PR-A2). **Sem migration.**

## O defeito

O recibo confirmava a OS **líquida** (serviço de R$ 30 com R$ 1 de desconto = OS de R$ 29 no Omie), mas:

- `orders.items` não levava o desconto. A edge gravava os itens do CORPO, ou `itensDoRecibo`, e nenhum dos dois o tinha;
- o detalhe do admin descartava o campo na whitelist do `loadOrder`. O `handleSave` recalculava `Σ unitPrice × quantity`
  em float, então salvar só o status gravava R$ 30;
- o AlterarOS mandava o serviço cadastrado sem desconto e o avulso com `nValorDesconto: 0` fixo. O "Salvar e sincronizar"
  devolvia a OS a R$ 30 no Omie.

## O que entrou

- **Contrato do `desconto`** (R$ da LINHA inteira, em `orders.items[].desconto`):
  - **chave ausente** = item do legado, que nunca teve desconto de linha → vale 0 **por construção**;
  - **item nascido de recibo** sempre materializa a chave, inclusive com 0;
  - **chave presente e ilegível** → recusa. Nunca vira 0: `Number(null) === 0` daria o total cheio.
- **Edge `omie-sync` v1.24** (`recibo-os.ts`):
  - `itensParaRegistroLocal` pareia cada item do corpo a uma linha do recibo pela chave de conferência e **consome** a
    linha (multiconjunto: duas linhas iguais nunca dão o mesmo desconto a dois itens);
  - as chaves de dinheiro do corpo (`desconto`, `discount`, `desconto_valor`, `lineTotal`, `unitPrice`) somem; unitário e
    desconto são os DA LINHA;
  - `validarReciboOs` recusa, antes de qualquer efeito, desconto ilegível, desconto > 0 em serviço "a orçar" (o SQL
    aceita) e linha negativa.
- **AlterarOS** (`servicos-alterar-os.ts`, função pura): desconto > 0 vai como `cTpDesconto: "V"` + `nValorDesconto`, no
  serviço cadastrado e no avulso. Sem desconto, o payload sai **byte a byte** como antes. Desconto ilegível ou maior que a
  linha lança, e o `update_order` devolve `success:false` **sem chamar o Omie**.
- **Admin** (`src/components/admin-order/total-os.ts`):
  - linha = `centavosDaLinhaExata(q, preço, desconto)`, a régua única do pedido; total = Σ centavos (BigInt) + taxa;
  - o `loadOrder` preserva o campo (`campoDesconto`);
  - o `handleSave` recusa com toast ANTES de gravar e de sincronizar;
  - o resumo mostra "—" para total recusado, e cada item mostra o desconto.

## Decisões

- **Pareamento por ordem dentro de um grupo de chave repetida.** Os itens do grupo têm q e u iguais. Qualquer permutação
  dos descontos dá as mesmas linhas em centavos, o mesmo total e o mesmo AlterarOS somado. Só muda em qual ferramenta o
  desconto aparece.
- **Desconto do corpo no `update_order`.** O staff autenticado já manda o unitário e grava `orders.items` direto. O
  desconto é validado na fronteira com a mesma régua, não relido do banco.
- **Fronteira.** O helper fica no módulo `admin-crm` e importa a régua de `src/lib/pedido/centavos.ts` (módulo
  `vendas`). A aresta nova vai visível no baseline: duplicar a régua seria um terceiro espelho.

## Fora (vira B3, o front)

Superfícies que mostram linha × unitário sem o desconto: `OrderDetail` do cliente, `whatsappShare`, e-mail de
notificação. Nenhuma recalcula nem grava total: o total exibido é o de `orders.total`, que é o líquido.

## Provas

- Deno: `recibo-os_test.ts` (55, 5 novos) e `servicos-alterar-os_test.ts` (3).
- Vitest: `total-os.test.ts` (11).
- Falsificação (script fora do repo, `2.2-B2-falsificar.sh` na pasta de notas da sessão-mãe): controle verde na mesma
  invocação, em `C` e em `pt_BR`.
- Codex: ver o corpo do PR (cota no teto até 10/12 — regra do money-path para exit 79).
