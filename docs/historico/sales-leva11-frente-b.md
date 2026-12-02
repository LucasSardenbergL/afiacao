# /sales leva 11 — Frente B (dados com efeito em prod), 2026-12-02

Fonte: revisão final Codex + conferência em prod de 2026-12-02 (achados P2-2, P2-4 e o extra "24 totais brutos").
A Frente A (P1 da edição, e `centavos()` por linha nos writers do import/edição/releitura) é de outro PR da mesma leva.

## B1 — o mesmo PV contava duas vezes (gêmeos app + importada)

- **Fato (psql-ro):** 24 pares ativos (abr–jun/2026) com a linha do app apontando para a importada (`gemeo_importado_id`).
  `order_feed` fazia `UNION ALL` sem olhar o gêmeo e `order_feed_total` somava as duas: **R$ 13.419,56 em dobro** em "Todos";
  a folha `/sales/print` imprimia as duas com "Selecionar todos".
- **Decisão:** a importada é a autoridade (já era na contagem canônica desde `20261001100001`). A view esconde a linha do app
  **só quando a gêmea está viva** (gêmea apagada → a linha do app fica; o PV nunca some). A folha aplica a mesma régua sobre
  o que leu (`semLinhaDoAppComGemeo`). A linha do app não é apagada (é o recibo do envio).
- **Armadilha encontrada:** `order_feed` é `security_invoker` e `sales_orders` tem grant de SELECT **por coluna**:
  `gemeo_importado_id` não era legível por `authenticated`, então ler a coluna na view daria 42501 em toda a lista.
  A migration faz `GRANT SELECT (gemeo_importado_id)` (ponteiro uuid; a RLS de linha continua valendo) e a PÓS confere que
  `vendedor_user_id`/`omie_payload` seguem fechadas.
- **"Meus" não perde nada:** nos 24 a linha do app tem `vendedor_user_id` NULL e a importada tem o vendedor.
- **Efeito colateral aceito:** a linha do app com gêmea viva sai da lista, então a edição pelo feed deixa de achá-la.
  Hoje: 0 edições na história e o app não cria pedido desde 10/06.
- **Ordem de deploy:** migration **antes** do Publish (a folha nova lê a coluna).
- **Prova:** `db/test-order-feed-leva11-gemeo.sh`, 11 asserts e 8 sabotagens, verde em C e pt_BR. Ensaio `db:aplicar --ensaio` na prod: ok.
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
- **Backfill:** `total = subtotal = Σ round(linha líquida, 2)`, backup do antes em `private.leva11_backfill_total` (RLS ligada,
  sem grant para cliente), teto de 60 linhas e PÓS por execução. O trigger DEFERRED de coerência só dispara no COMMIT (o ensaio
  com ROLLBACK não o exercita), por isso foi conferido por fora: os 37 têm items × linhas coerentes.
- **Prova:** `db/test-backfill-total-liquido-leva11.sh`, 11 asserts e 7 sabotagens, verde em C e pt_BR. Ensaio na prod:
  alvo = backup = atualizados = 37.
- **Régua por linha × reconciliação (medido):** com o arredondamento por linha no writer, a reconciliação (> R$ 0,01) regravaria
  **1** PV em 32,6 mil (0 nos últimos 60 dias). O "não arredondar por linha para não reescrever em massa" do teste antigo
  não se sustenta nos dados.

## Fora desta frente

- Frete/ST no total (11 PVs faturados, R$ 384,98): não feito. Pede ler `total_pedido.valor_total_pedido` no import e uma coluna à
  parte (ou o rótulo "Total dos produtos").
- Trigger que recusa UPDATE de staff em `total`/`items`/`omie_payload` de importado (P2-6): não feito.
