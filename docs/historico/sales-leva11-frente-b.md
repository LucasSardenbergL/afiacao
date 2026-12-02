# /sales leva 11 — Frente B (dados com efeito em prod), 2026-12-02

Fonte: revisão final Codex + conferência em prod de 2026-12-02 (achados P2-2, P2-4 e o extra "24 totais brutos").
A Frente A (P1 da edição, e `centavos()` por linha nos writers do import/edição/releitura) é de outro PR da mesma leva.

## B1 — o mesmo PV contava duas vezes (gêmeos app + importada): a FOLHA

- **Fato (psql-ro):** 24 pares ativos (abr–jun/2026), **R$ 13.419,56 em dobro** em "Todos". A view `order_feed` é corrigida pela
  migration `20261202150000` do PR irmão desta leva, pela chave do PV `account` + hash `omie_<conta>_<pid>`. `gemeo_importado_id`
  segue fechada a `authenticated` por desenho; abri-la foi o P0 do Codex. Uma 1ª versão daqui que fazia o GRANT foi descartada.
- **Folha (`/sales/print`), este PR:** ela lê `sales_orders` direto, não a view. O recibo do app cujo PV tem importada **viva** é
  descartado por uma consulta **à parte** (`hash_payload IN (...)`, `deleted_at` nulo, **qualquer status e dia**), feita ANTES de o
  recorte do dia e o status valerem. Isso fecha o P1 do Codex: importada cancelada ou de outro dia fazia o recibo velho sair como
  venda, com cliente e preço antigos. A leitura fica registrada como `lookup` no gate de universo e, se falha, a página lança.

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
- **Backfill (alvo FECHADO, revisão Codex):** só **33** `(id, total antes, total depois)` do pré-voo: os 21 brutos + 12 de centavo.
  Os 4 de centavo com desconto de R$ 0,01 e total = bruto (oben 10140, 10550, 8162, 8164) ficam fora: sem título, é ambíguo se o
  centavo é desconto ou arredondamento. Os 33 estão, fixos na migration. Com o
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
  esperados = atualizados = 33 (o 1º ensaio, com o alvo aberto, deu 37).
- **Aplicado em prod (2026-12-02 20:07:32 UTC, `db:aplicar`, recibo 1691 em `db_aplicacoes`)**, depois da `20261202150000`
  (recibo 1688) e da `20261202150100` (recibo 1689) do PR irmão. Validado por psql-ro: backup com **33** linhas, e os 33
  pedidos vivos com `total = subtotal = total_depois`. Σ dos 33: R$ 37.829,50 → **R$ 33.736,96**; os 21 brutos:
  R$ 31.437,14 → **R$ 27.344,56**.
- **Régua por linha × reconciliação (medido):** com o arredondamento por linha no writer, a reconciliação (> R$ 0,01) regravaria
  **1** PV em 32,6 mil (0 nos últimos 60 dias). O "não arredondar por linha para não reescrever em massa" do teste antigo
  não se sustenta nos dados.

## Revisão Codex (gpt-6.2-astra, `codex-async.sh -r high`)

0 P0. Corrigidos aqui: folha com importada cancelada ou de outro dia (P1), alvo aberto do backfill (P1), corrida sobre
`desconto_valor` (P1: lock + releitura), PÓS que olhava o backup histórico (P2) e coerência só no COMMIT (P2). O P2 do GRANT
foi resolvido descartando a migration de view (fica a do PR irmão).
Aceito como está: a folha pagina por offset, então um import concorrente durante a leitura pode duplicar o PV naquela impressão
(raro, sem dinheiro gravado errado).
Fica para depois: o cupom (`descontoCupom.ts`) confere o desconto arredondando a soma no fim. Com linhas fracionárias ele pode
esconder a coluna de desconto (com aviso); o total impresso segue certo.

## Fora desta frente

- Frete/ST no total (11 PVs faturados, R$ 384,98): não feito. Pede ler `total_pedido.valor_total_pedido` no import e uma coluna à
  parte (ou o rótulo "Total dos produtos").
- Trigger que recusa UPDATE de staff em `total`/`items`/`omie_payload` de importado (P2-6): não feito.
