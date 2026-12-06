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
- **Desconto do corpo no `update_order`.** Só vale em OS de recibo, e só se conferir com as linhas congeladas. O que
  sai no AlterarOS é a LINHA pareada (código, descrição, quantidade, desconto); do corpo vêm só o unitário e as notas.
- **Fronteira.** O helper fica no módulo `admin-crm` e importa a régua de `src/lib/pedido/centavos.ts` (módulo
  `vendas`). A aresta nova vai visível no baseline: duplicar a régua seria um terceiro espelho.

## Mudanças no legado (pedido sem recibo)

Com leitura saudável e chamada normal, o cálculo e o payload são os de antes (o Codex r2 comparou 8 casos do hook e 8
payloads contra `origin/main`). Diferenças observáveis, todas em entrada inválida ou falha:

- total não finito aparece como "—" no resumo;
- `update_order` com `items` ilegível passou de HTTP 500 para HTTP 200 com `success:false` e a mensagem. **Contrato de
  erro:** a recusa do AlterarOS (`DESCONTO_ALTERAR_OS_RECUSADO: …`) volta em `error`, sem chamada ao Omie;
- o save relê o espelho para conferir o vínculo do recibo. Se essa leitura falhar, o save recusa, inclusive em pedido
  legado (fail-closed: sem saber a origem, o desconto não vale nem some);
- `somente_etapa` numa OS sem recibo é ignorado: segue o envio completo de antes.

## Fora deste PR

Vira **B3** (o front):
- `OrderDetail` do cliente, `whatsappShare` e e-mail mostram linha × unitário sem o desconto. Nenhum recalcula nem grava
  total: o total exibido é `orders.total`, o líquido;
- o admin não edita o desconto. Baixar o preço abaixo dele bloqueia o save até subir o preço.

Vira **B4** (bloqueador para ligar a flag):
- `gravar_local_os_recibo` grava `items` só no INSERT (`ON CONFLICT DO NOTHING`). Um `orders` que já existia do mesmo
  titular não recebe o `desconto`. Fechar isso exige migration. É inalcançável com a flag `false`.

## Rodada do Codex (r1, com a reserva da cota) e a fronteira

O desenho original fazia `desconto` valer em **qualquer** pedido. O Codex achou o **P0**:
- sem recibo, `orders.items` vem do corpo do `sync_order` legado, e o titular pode reescrever o próprio pedido (RLS);
- um `desconto: 30` injetado zeraria o total no admin e chegaria ao Omie;
- isso era alcançável hoje, com a flag `false`.

A correção mudou a **fronteira**: o desconto só vale em **OS de recibo**.

- **Fonte única de "é de recibo":** `omie_ordens_servico.recibo_id`, gravado pelo registro local. Admin e edge leem a
  mesma coluna.
- **Pedido sem recibo:** o código de antes, idêntico.
  - Admin: `totalLegado`, float, mesmas coerções.
  - AlterarOS: byte a byte, com o desconto ignorado.
- **OS de recibo:**
  - o desconto de cada item confere com as linhas congeladas: multiconjunto por serviço, quantidade e desconto, sem o
    unitário, para o admin poder reprecificar;
  - desconto acima do bruto é recusado pela comparação **exata** (`descontoCabeNaLinha`, antes do arredondamento);
  - o zero congelado fica "0", e o autofill não precifica preço conhecido;
  - save que mudou **só o status** grava só o status e sincroniza só a etapa (`somente_etapa` → `alterarEtapaOS`). O
    valor observado no Omie não é reescrito.

Revisões independentes (subagente, sem as conclusões do autor), as duas com zero P0:
- a 1ª trouxe os P2 de quantidade em texto e de preço negativo;
- a 2ª, no redesenho, trouxe o P1 do status-only (sincronizava os serviços) e o P2 das duas fontes de "é de recibo".
Todos corrigidos.

**Lição:** um campo de dinheiro novo num JSON que vários escritores tocam (`orders.items`) só pode ter efeito quando
a ORIGEM dele está provada. Aqui a origem é o recibo congelado. Ler o campo onde ele aparece é aceitar o valor de
qualquer escritor, inclusive do cliente.

## Rodada do Codex r2 (reserva da cota, decisão do founder)

Zero P0. Os 7 P1, todos em OS de recibo (inalcançáveis com a flag `false` e 0 recibos em prod), foram corrigidos:

1. **Save de status virava reprecificação.** O autofill do histórico preenchia a linha "a orçar", e a comparação
   TEXTUAL tratava "30" ≠ "30.00". Agora o autofill não roda em OS de recibo, e "preço mudou" é comparação numérica.
2. **"Salvar Apenas Localmente" deixava o app ≠ Omie.** O save seguinte, sem mudança, mandava só a etapa e dizia
   "sincronizado". Agora o preço de OS de recibo só muda sincronizando. O Omie vai PRIMEIRO, e o app só grava depois
   do sucesso.
3. **Linha a orçar virava R$ 0.** Isso acontecia quando outra linha era editada. Agora o envio completo exige todo
   preço conhecido. A edge também valida o unitário de TODA linha de recibo: desconhecido ou negativo não vira 0.
4. **Recibo de outra OS autorizava o desconto.** Admin e edge conferem conta, pedido e OS do Omie
   (`reciboPertenceAOs`), como a RPC. O admin confere de novo NA GRAVAÇÃO.
5. **O serviço conferido ≠ o enviado.** O pareamento devolve a linha, e o envio usa o código, a descrição, a quantidade
   e o desconto dela. Código em texto confere como código nos dois lados. Na recomposição, o avulso leva a descrição
   do recibo.
6. **O ramo só-etapa mandava `"50"` para `entregue`.** Agora usa `mapearStatusEtapa`: null = não chama o Omie. O envio
   completo segue o mapa antigo, como na main.
7. **A prova do registro local parava antes da RPC.** O adaptador `depsRegistroLocalOs` foi para `recibo-os.ts`, e o
   teste captura o ARGUMENTO de `gravar_local_os_recibo`.

P2:
- o resumo mostra "—" com recibo ilegível e o total GRAVADO quando nenhum preço mudou;
- a sabotagem que só reordenava chaves foi trocada por uma que muda o valor, e a asserção agora é estrutural.

Seguem como **bloqueadores do B4** (ligar a flag):
- **Vínculo `recibo_id` gravável pelo staff.** A policy FOR ALL do espelho deixa o staff escrever o vínculo; protegê-lo
  exige migration. A identidade conferida fecha o desconto alheio. Apagar o vínculo, porém, faz a OS cair no legado,
  que ignora o desconto.
- **Unitário intocado vem de `orders.items`.** Esse campo é gravável pelo titular. Falta uma fonte de "preço vigente"
  no servidor.
- **Omie aceitou e o app não gravou.** Isso fica logado como `critical` e deixa o app com o preço antigo.

## Provas

- Deno: `recibo-os_test.ts` (60) e `servicos-alterar-os_test.ts` (9).
- Vitest: `total-os.test.ts` (26).
- Falsificação (`2.2-B2-falsificar.sh`, fora do repo, na pasta de notas da sessão-mãe): controle verde nos 3 alvos na
  mesma invocação e **49/49 sabotagens vermelhas** (36 da r1 + 13 da r2) no teste nomeado, em `C` e em `pt_BR`. Uma sabotagem que quebrava o
  typecheck do Deno "seguia verde" porque o módulo nem carregava. Foi reescrita para manter os tipos válidos: sabotagem
  que não compila não prova nada.
- Codex r1 com a reserva da cota (decisão do founder): 1 P0 e 4 P1, corrigidos (seção acima).
- Na r2, a sabotagem `alteraros_sem_conferencia` também "seguia verde" por quebrar o typecheck (`pares` possivelmente
  null). Foi reescrita com tipos válidos. Mesma lição: vermelho só conta com o módulo carregado.
- Codex r2: zero P0 e 7 P1, corrigidos (seção acima).
