# /sales — leva 9 da revisão: a liberação relê o cabeçalho (N1), a impressão espera a condição (N2), linha = qtd × preço (N3) — 2026-12-01

Fonte: revisão final do Fable em 2026-12-01 (main `27b6cf38d`), sem P0: 1 P1 (N1) e 2 P2 (N2, N3). N4/N5 (CFOP) e o kill switch ficam fora desta leva.

## O que mudou

| # | Achado | Correção |
|---|---|---|
| N1 (P1, money-path) | A edição manda `codigo_parcela` e `obs_venda` no 1º `AlterarPedidoVenda`, ANTES dos itens (`index.ts`, step 2). Cabeçalho entra, itens falham de forma ambígua → divergente com o prazo NOVO no Omie. A liberação (leva 7) gravava `{ ...payloadAtual, det }` e a RPC mantinha `notes` do app: o cupom e o /sales/print imprimiam o prazo e a observação de ANTES da edição. O pull do sync não corrige (`criar_pedidos_com_itens` só insere/repara órfão). | A liberação lê parcela e observação do MESMO `ConsultarPedido` (`recibo-da-releitura.ts` `cabecalhoDaReleitura` + `payloadDaLiberacao`). Sem parcela (ausente, vazia ou não-texto) → `releitura_incompleta`, nada liberado. Observação lida → vira a nota (`NULL` se for só o `obs_prefix` da conta, o mesmo que criação/edição mandam sem observação); ausente → a nota do app fica (leitura inconclusiva ≠ "PV sem nota", régua de `observacaoParaOmie`). RPC nova `pedido_edicao_omie_resolver_com_recibo` de 11 args (`p_notes_relida`, `p_notes`; `NULL` na flag → 22023); a de 9 args recusa 0A000. Edge `omie-vendas-sync` **v1.60-liberacao-le-cabecalho**. |
| N2 (P2) | Com a RPC do payload falhando, a via saía sem "Prazo"/"Vencimentos" — igual à de um pedido à vista — e o aviso era um toast depois de impresso. | `payloadFalhou` entra no `bloqueioImpressao` (como os nomes): nada vai ao papel; aviso `aviso-leitura-condicao` com "recarregar" (refaz a query do dia, que relê o payload). O toast pós-impressão saiu. Efeito colateral aceito: trava também as OS de afiação do dia enquanto não lê (mesma régua do bloqueio de nomes). |
| N2' (revisão independente) | O mesmo defeito em outra superfície: o cupom AVULSO do /sales (`useSalesOrders.printOrder`) imprimia sem payload e avisava depois; e no /sales/print um pedido que a RPC não devolveu ficava com `omie_payload` `undefined` sem marca. | Avulso: staff com `payloadIndisponivel` → janela fechada, "Cupom não impresso", detalhe sai do cache. Print: a RPC devolve uma linha por pedido existente (conferido na PROD: `WHERE so.id = ANY(...)`), então id ausente = leitura incompleta → `payloadIndisponivel`; payload NULL (pedido sem envio) segue legítimo. |
| N1' (revisão independente) | O padrão da Oben tem várias linhas: se o Omie devolvesse `\r\n` ou outro espaçamento, a igualdade crua viraria o recibo fiscal em "nota" (impresso duas vezes). Em PROD 0 notas contêm o padrão — sem como medir. | Comparação por forma (CRLF→LF, espaços colapsados). |
| N3 (P2, latente) | `buildPrintHtml.ts` usava `it.valor_total ?? qtd × preço` sem quebra de desconto. | Sempre `totalLinhaOuAusente(quantidade, valor_unitario)` (régua do `priceGuard`, achado 6); quantidade ausente → "—". |

## Deploy (ordem)

1. 🟣 migration `20261201113627_pedido_edicao_omie_liberacao_le_cabecalho.sql` (manual, SQL Editor) — ANTES da edge. Entre a migration e a edge, liberar recusa (0A000) — fail-closed, 0 tentativas em prod desde 27/11.
2. 💬 edge `omie-vendas-sync` v1.60 (sem a migration, a de 11 args não existe → a liberação recusa).
3. 🖱️ Publish (N2, N3 e o texto do diálogo do master).

## Prova

- PG17: `db/test-pedido-edicao-cabecalho.sh` — 17 asserts; `--falsificar` 8 sabotagens × 2 locales = 16 vermelhas no assert certo, controle verde na mesma invocação.
- Deno: `recibo-da-releitura_test.ts` (+4 testes); sabotagens de parcela vazia aceita, payload sem parcela, padrão virando nota e observação ausente virando lida → todas vermelhas NA ASSERÇÃO (duas primeiras versões ficavam vermelhas por erro de tipo — refeitas para compilar).
- Vitest: `buildPrintHtml.test.ts` (+2), `SalesPrintDashboard.leituras.test.tsx` (N2 reescrito: trava + recarregar destrava); sabotagens vermelhas.
- Codex: sem cota até 02/12 10:54 (exit 75) → `sem-codex`, Caminho B: revisão adversária independente por subagente (sem P0/P1; 2 P2 tratados acima como N1'/N2').
- `universo-pedidos-sql-gate` lê o ÚLTIMO `CREATE` de cada nome: a de 9 args (que só recusa) vem ANTES da de 11 na migration.

## Lições

- **Sabotagem de Deno vermelha por TYPE-CHECK não prova a asserção**: o `deno test` checa tipos; uma sabotagem que não compila fica vermelha por outro motivo. Refaça a sabotagem para compilar e confira a mensagem da asserção.
- **Não commitar com laço de falsificação em voo**: o `git add -A` pegou um arquivo sabotado (restaurado no commit seguinte). O laço restaura com `git checkout --`, que também colide com o `index.lock`.
- **`sed '0,/re/'` é GNU**: no macOS não muda nada e, somado a outra substituição na mesma cópia, passa no `cmp` — sabotagem que não sabota. Use range por âncora.
- O guard `migration-collision-guard` acusou 🔴 a migration da leva 7 "em voo" em 14 worktrees: todas idênticas à da main (já aplicada em prod) — falso positivo de worktrees atrás da main.

## Deploy (2026-12-01)

- PR [#4374](https://github.com/LucasSardenbergL/afiacao/pull/4374) mergeado em `53fa814a9` (16:26Z).
- 🟣 Migration aplicada pela sessão via MCP (envelope: transacional + PRE/PÓS), validada por fora (psql-ro: 11 args SECURITY DEFINER, só `service_role`; a de 9 recusa 0A000) e atestada (`db:aplicar --atestar --pos db/pos-20261201113627-liberacao-le-cabecalho.sql`, recibo #1652). A 1ª tentativa de apply caiu com a sessão — psql-ro mostrou que nada tinha entrado (transação), e a 2ª aplicou.
- 💬 Edge `omie-vendas-sync` pela colagem do `pendencias:prompt` (`origin/main@10975a715`): 48/48 sha256 OK, `No files were edited.`. O `lovable-sensor-edicao` deu `EDICAO_DETECTADA` pelos sinais `edit_id`/`commit_sha` da resposta, mas o único commit do bot (`8932de5b0`) é o `types.ts` regenerado com a sobrecarga nova (tolerado; 0 suspeitos) — nada a reverter.

## Pós-leva 9 — cupom do pedido importado sem prazo (P1 do adversarial Fable)

- Fato (psql-ro, 2026-12-01): 513/513 `sales_orders` importados do Omie em 30 dias têm `omie_payload` NULL. O cupom lia o prazo só do cabeçalho — sem ele a seção "CONDIÇÃO DE PAGAMENTO" sumia e a via de um pedido a prazo saía igual à de um à vista.
- Decisão do founder: **(b) agora** — `buildPrintData` marca `condicaoNaoInformada` (venda Oben/Colacor sem condição nem código de parcela) e o cupom imprime "Prazo: Não informada no sistema — confira no Omie antes de entregar", sem "Vencimentos" (não se sabe se há parcelas). Vale para o lote (/sales/print) e o avulso (lista de vendas), que passam pelo mesmo builder. **(a) depois**: gravar `codigo_parcela` no sync de import (edge + backfill + recompute) — fase própria.
- P2 junto: `useSalesOrderDetail` marca `payloadIndisponivel` quando a RPC responde sem erro mas sem a linha do pedido (o painel do lote já tratava). P3 junto: toast da liberação cita condição e observação. `itemTotal` NÃO é código morto (o painel de detalhe usa).
- Ficam para outra sessão (P3): prefixo antigo da Oben ("…via App ColaCor…") não reconhecido por `cabecalhoDaReleitura`; observação fail-open fora da transação; fiação `p_notes`/`p_notes_relida` sem teste executável.
- Caminho B (Codex sem cota até 02/12 10:54): adversarial Fable sem P1/P2. P3 fechado: teste da via avulsa (`openPrintOrder`). P3 latente registrado: venda na conta `colacor_sc` mapeia para o cupom `'afiacao'` e não ganharia o aviso — 0 linhas na PROD (psql-ro, 2026-12-01); o discriminador certo seria a origem, não a empresa. P3 antigo: o avulso não preenche `cond_pagamento` (sai só "Vencimentos" sem a descrição da condição) — fica para a fase (a).
