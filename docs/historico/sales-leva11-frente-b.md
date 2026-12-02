# /sales leva 11 — Frente B (dados com efeito em prod), 2026-12-02

Fonte: revisão final Codex + conferência em prod de 2026-12-02 (achados P2-2, P2-4 e o extra "24 totais brutos").
A Frente A (P1 da edição, e `centavos()` por linha nos writers do import/edição/releitura) é de outro PR da mesma leva.

## B1 — o mesmo PV contava duas vezes (gêmeos app + importada)

- **Fato (psql-ro):** 24 pares ativos (abr–jun/2026) com a linha do app apontando para a importada (`gemeo_importado_id`).
  `order_feed` fazia `UNION ALL` sem olhar o gêmeo e `order_feed_total` somava as duas: **R$ 13.419,56 em dobro** em "Todos";
  a folha `/sales/print` imprimia as duas com "Selecionar todos".
- **Decisão:** a importada é a autoridade (já era na contagem canônica desde `20261001100001`). A view esconde a linha do app
  quando o PV tem importada **viva**, casando pela **chave do PV**: `account` + hash canônico `omie_<conta>_<pid>` (índice único).
  Não usa o ponteiro `gemeo_importado_id`. Na prod dá os mesmos 24 pares / R$ 13.419,56. A linha do app não é apagada (é o
  recibo do envio) e, com a importada apagada, ela fica: o PV nunca some.
- **Por que não o ponteiro (revisão Codex):** `order_feed` é `security_invoker` e `sales_orders` tem grant de SELECT **por coluna**.
  Ler `gemeo_importado_id` exigiria `GRANT`, e isso mostraria ao dono do recibo o UUID da importada de **outro** cliente (3 pares
  em prod têm cliente diferente). A chave usa só colunas já legíveis e não sofre com ponteiro velho.
- **Folha (`/sales/print`):** o recibo do app cujo PV tem importada viva é descartado por uma consulta **à parte**, sem filtro de dia
  nem de status. Isso fecha o P1 do Codex: a importada *cancelada* (ou de outro dia) fazia o recibo velho sair como venda, com
  cliente e preço antigos. A leitura é registrada como `lookup` no gate de universo. Se ela falha, a página lança (não imprime o
  recibo por falta de dado).
- **"Meus" não perde nada:** nos 24 a linha do app tem `vendedor_user_id` NULL e a importada tem o vendedor.
- **Efeito colateral aceito:** a linha do app com gêmea viva sai da lista, então a edição pelo feed deixa de achá-la.
  Hoje: 0 edições na história e o app não cria pedido desde 10/06.
- **Ordem de deploy:** independentes. A migration não tem GRANT nem muda a forma da view; o Publish leva a folha.
- **Prova:** `db/test-order-feed-leva11-gemeo.sh`, 11 asserts e 7 sabotagens, verde em C e pt_BR. Ensaio `db:aplicar --ensaio` na prod: ok.
  Na 1ª falsificação, 2 asserts não tinham dente: T2 ("Meus") não dependia do filtro e a PÓS de cobertura estava com a condição
  invertida. As duas foram corrigidas antes do PR.

## B2 — totais de importados que não batiam com as linhas

- **Fato (psql-ro):** 37 importados vivos, com **todas** as linhas apuradas, tinham `total ≠ Σ round(qtd×preço − desconto_valor, 2)`:
  - **21 brutos** (desconto fora), Σ **R$ 4.092,58** a mais, o último de 30/09/2025. A causa no writer já tinha sido corrigida em
    `31039c133` (2026-09-14: lia a chave `prod.desconto`, que a API do Omie não tem). Eles nunca se corrigiram porque
    `criar_pedidos_com_itens` pula pedido completo e a reconciliação só alcança a janela recente.
  - **16 com R$ 0,01**, por arredondar a soma no fim. O Omie arredonda por linha: ex. colacor 21680, total 78,04 → 78,03, igual ao título.
    A reconciliação nunca os regrava, porque o limiar é > R$ 0,01.
  - Onde há título no financeiro (6 dos 21), ele bate **ao centavo** com a soma por linha.
- **Fora, de propósito:** 3 dos "24 brutos" do relatório (oben 10068, 10116, 12227) têm linha com `desconto_valor` NULL.
  O líquido deles não é sabido, então seguem brutos (trocar por um parcial seria fabricar). Na prod, 25.176 importados têm alguma
  linha com `desconto_valor` NULL (acervo não apurado pelo backfill de desconto); o total deles vem do writer, não daqui.
- **Correção do relatório:** o "updated_at de hoje" desses pedidos **não** é o import regravando bruto. O writer atual calcula o
  líquido e `criar_pedidos_com_itens` não regrava pedido completo. Quem tocou `updated_at` não foi apurado (provavelmente
  os backfills de condição/vendedor das levas recentes).
- **Backfill (alvo FECHADO, revisão Codex):** só os 37 `(id, total antes, total depois)` do pré-voo, fixos na migration. Com o
  pai travado e as linhas relidas num comando posterior ao lock, cada um precisa estar exatamente como medido: total = antes,
  Σ das linhas = depois, todas as linhas apuradas e 0 ≤ desconto ≤ bruto da linha. Qualquer deriva aborta o lote (`DERIVA_FALHOU`).
  A versão 1 aceitava "qualquer importado divergente" e poderia reescrever um total com frete ou com desconto inválido.
  O antes de cada pedido fica em `private.leva11_backfill_total` (RLS ligada, sem grant para cliente). A PÓS confere só os alvos
  desta migration, contra o backup.
- **Coerência:** o trigger CONSTRAINT DEFERRED dispara no UPDATE do pai. `SET CONSTRAINTS ALL IMMEDIATE` faz ele rodar dentro
  da transação, então o `--ensaio` (ROLLBACK) também o exercita (C1 prova). Por fora, os 37 já estavam coerentes.
- **O ensaio pegou o que o harness não via:** o `;` do `VALUES` tinha caído dentro do comentário da última linha. O harness troca
  esse bloco pelo alvo do teste, por isso não acusou. Lição: o ensaio na prod é a prova dos BYTES; o harness, a da lógica.
- **Prova:** `db/test-backfill-total-liquido-leva11.sh`, 15 asserts e 7 sabotagens, verde em C e pt_BR. Ensaio na prod:
  esperados = atualizados = 37.
- **Régua por linha × reconciliação (medido):** com o arredondamento por linha no writer, a reconciliação (> R$ 0,01) regravaria
  **1** PV em 32,6 mil (0 nos últimos 60 dias). O "não arredondar por linha para não reescrever em massa" do teste antigo
  não se sustenta nos dados.

## Revisão Codex (gpt-6.2-astra, `codex-async.sh -r high`)

0 P0. Corrigidos: folha com importada cancelada ou de outro dia (P1), alvo aberto do backfill (P1), corrida sobre `desconto_valor`
(P1: lock + releitura), GRANT que expunha o UUID (P2), PÓS que olhava o backup histórico (P2) e coerência só no COMMIT (P2).
Aceitos como estão: a folha pagina por offset, então um import concorrente durante a leitura pode duplicar o PV naquela impressão
(raro, sem dinheiro gravado errado); duas linhas do app com o mesmo PV e importada apagada aparecem as duas (fora do escopo).
Fica para depois: o cupom (`descontoCupom.ts`) confere o desconto arredondando a soma no fim. Com linhas fracionárias ele pode
esconder a coluna de desconto (com aviso); o total impresso segue certo.

## Fora desta frente

- Frete/ST no total (11 PVs faturados, R$ 384,98): não feito. Pede ler `total_pedido.valor_total_pedido` no import e uma coluna à
  parte (ou o rótulo "Total dos produtos").
- Trigger que recusa UPDATE de staff em `total`/`items`/`omie_payload` de importado (P2-6): não feito.
