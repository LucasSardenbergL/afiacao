# K5 — Integridade de lote (desenho, aguardando o founder)

> Item **K5** do plano [`2026-12-13-picking-estoque-estado-da-arte.md`](../plans/2026-12-13-picking-estoque-estado-da-arte.md), recorte de **lote**. Parte do contrato medido no [F1](2026-12-13-picking-f1-contrato-lote-omie.md) (§6, tabela de invariantes).
> Estado: **pré-requisito entregue** (#4670). **Opção A aprovada pelo founder e implementada** (2026-12-14): migration `20261214152016_omie_lote_saldo_k5_integridade.sql`, edge `omie-sync-lotes` v1.0, cron `omie-sync-lotes-diario` 09:15 UTC. Ver §7.

## 1. O que já está entregue (pré-requisito)

- `produto_lote` (`"S"`/`"N"`) e `dias_validade_lote` (inteiro) passam a ser gravados em `omie_products.metadata`. Os dois campos já vêm no `ListarProdutos`, então não há chamada nova ao Omie.
- **Ausente ≠ zero**: campo que não veio, veio vazio ou veio fora do contrato vira `null`, nunca `'N'` nem `0` (`_shared/omie-produto-lote.ts`, com teste e falsificação).
- **Dois escritores, mesmo helper.** O `metadata` é substituído inteiro em cada upsert. Há dois escritores **agendados**: o `omie-sync-metadados` (08:30 e 08:45 UTC) e o `sync-reprocess` `reprocess_strategic` (02:30 UTC, só Oben). Se só o primeiro gravasse as chaves, o segundo as apagaria todo dia entre 02:30 e 08:30, justamente na Oben, a única conta com lote. Os dois usam o helper.
- **Escritores manuais que ainda apagam as chaves**: `omie-vendas-sync` (ação de produtos) e `tint-omie-sync`. Não estão em cron. Se rodarem, a chave **some** (não vira `'N'`), e a cobertura do §3 (L9) mostra a queda até o próximo `omie-sync-metadados`. A mudança não foi estendida a eles para não forçar mais 2 deploys de edge money-path por um caminho manual. Se o K5 virar gate, o lugar certo do flag é uma **coluna dedicada** com 1 escritor (regra "sinal money-path nunca em jsonb multi-writer"), na mesma migration do §4.

Deploy: **2 edges** (`omie-sync-metadados` v1.6 e `sync-reprocess` v1.27), sem migration e sem Publish. Prova pós-deploy: no dia seguinte, `SELECT account, count(*) FILTER (WHERE metadata->>'produto_lote'='S') FROM omie_products GROUP BY 1` deve dar **Oben 60 / Colacor 0** (o conjunto medido por enumeração no F1).

## 2. Denominadores de hoje (medidos 2026-12-14, `psql-ro`)

| Recorte | Oben | Colacor |
|---|---|---|
| `omie_products` | 3.720 (985 ativos, 763 com estoque > 0) | 4.395 (2.288 ativos, 1.498 com estoque > 0) |
| `produto_lote='S'` (F1, enumeração do Omie) | 60 (49 ativos) | 0 |
| Lotes no `ListarLotes` (F1) | 43 lotes, 1 local, 1 lote/produto | 0 |

## 3. As invariantes, com numerador e denominador

Cada invariante é publicada como **violações / denominador**, nunca só "ok". Comparação decimal com tolerância de 0,0005 (há saldo fracionário, 1,62 e 0,81).

| # | Invariante | Denominador | Classe | Hoje (F1) |
|---|---|---|---|---|
| L1 | Σ `nSaldoLote` por produto = `omie_products.estoque` | produtos com ≥ 1 lote | integridade | 0 / 43 |
| L2 | `nSaldoLote = nQuantEntrada − nQuantSaida` | lotes | integridade | 0 / 43 |
| L3 | `nQuantDisponivel = nSaldoLote − nQuantReservada` | lotes | integridade | 0 / 43 |
| L4 | produto com flag e sem lote ⇒ estoque 0 | produtos com flag e sem lote | integridade | 0 / 17 |
| L8 | flag `'S'` + estoque > 0 ⇒ tem lote | produtos com flag e estoque > 0 | integridade | 0 / 43 |
| L10 | conjunto com flag (metadata) = conjunto do `ListarLotes` | união dos dois conjuntos | integridade | 0 / 60 |
| L5 | `cNumLote` placeholder (`"1"` ou vazio) | lotes com saldo > 0 | qualidade do dado | 43 / 43 |
| L6 | validade ≤ hoje com saldo > 0 | lotes com saldo > 0 | qualidade do dado | 6 / 43 |
| L7 | prazo 0 (validade = fabricação) | lotes | qualidade do dado | 1 / 43 |
| L9 | cobertura do flag: linhas com `produto_lote` não nulo | linhas de `omie_products` | sensor do próprio K5 | (medir após o deploy) |

Regras de leitura:

- **Integridade** (L1 a L4, L8, L10) ≠ 0 é divergência real entre o lote e o estoque. **Qualidade do dado** (L5 a L7) é o retrato da implantação de abril: esperado hoje, e é o que precisa zerar **antes do F3 (FEFO)**, senão o FEFO ordena por "prazo desde abril".
- **Frescor**: L1 compara duas fotos, o saldo do lote e o `omie_products.estoque`, que vêm de syncs diferentes. A edge grava, na mesma linha do snapshot, o `estoque` do produto lido no instante da captura. L1 só conta como violação se a captura do lote e o estoque forem do **mesmo dia**; fora disso é **"incomparável"**, nunca "ok".
- **Ausente ≠ zero**: flag `null` não entra no conjunto com flag nem no sem flag; conta no L9 como "não informado". `cCodAgregacao: ""` e `rastreabilidade: {}` são "não informado".
- L9 é o único que já roda hoje, sem decisão nenhuma: depende só do metadata deste PR.

## 4. A decisão do founder: o saldo por lote entra num sync diário próprio?

L1 a L8 e L10 precisam do saldo por lote, que só o `ListarLotes` dá. Hoje ele não é gravado em lugar nenhum.

**Opção A (recomendada): sync diário do `ListarLotes`, que já é a fundação do F2.**

- Tabela nova `omie_lote_saldo` (snapshot por empresa × lote × local: `nIdLote`, `nCodProd`, `nIdLocal`, `cNumLote`, fabricação, validade, entrada, saída, saldo, reservado, disponível, `estoque_produto_na_captura`, `capturado_em`), com **RLS** (leitura staff, escrita só service role). Valores numéricos como `numeric`; campo que não veio fica `NULL`.
- Edge nova `omie-sync-lotes`: `ListarLotes` paginado **até a página vazia** (não confiar em `nTotPaginas`), Oben e Colacor (Colacor responde `1010` = zero lotes, que é resposta válida, não erro). Hoje é 1 chamada por empresa por dia. Substitui o snapshot da empresa só quando a listagem fecha completa; listagem parcial **não** apaga o snapshot anterior. Gate `authorizeCron`, sonda `VERSAO` desde a v1, registro de execução server-side.
- Cron diário (sugestão 09:15 UTC, depois do metadados), `net.http_post` com `timeout_milliseconds` explícito.
- K5 vira uma **view** `estoque_lote_integridade` (`security_invoker = on`) que devolve, por invariante e empresa, numerador, denominador e classe. Sem tela nova neste passo: a leitura é a view (e o `psql-ro`).
- Custo: 1 migration (Lovable, manual), 1 edge nova (deploy), 1 cron. Ritual `lovable-db-operator` + `prove-sql-money-path` na view + `/codex` (estoque).
- Por que não é "máquina meta": a tabela é o **saldo por lote do produto** (F2), que o picking vai consumir; o K5 é só a leitura de integridade em cima dela.

**Opção B: sem sync agora.** K5 fica no L9 (contínuo, já entregue) mais uma sonda local read-only (`scripts/`) que chama o `ListarLotes` sob demanda e imprime L1 a L10. Zero migration, zero cron. Contra: não é contínuo, e o F2 vai precisar da mesma tabela logo em seguida.

**Opção C: adiar o K5 de saldo até o F2.** O F2 cria a tabela de saldo por lote pelo próprio desenho dele, e o K5 entra como a view em cima. Na prática é a A com outro nome e outro momento.

Recomendação: **A**, porque a tabela é a mesma que o F2 precisa, o custo de chamada é 1 por empresa por dia, e o próximo passo da trilha (F2) não anda sem ela.

## 5. Fora de escopo

- Qualquer escrita no Omie (incluindo `lote_validade` no `AlterarRecebimento`).
- Lote na Colacor: exige decisão de negócio (ligar `produto_lote` no Omie) ou lote só no app.
- Integridade geral do estoque físico (saldo inicial, movimentos idempotentes, estornos, contagem): o restante do K5 do plano, que não depende de lote.

## 7. Como a opção A ficou (implementação, 2026-12-14)

- **Três tabelas, não uma.** `omie_lote_captura` (cabeçalho por empresa: distingue "nunca capturado" de "capturado vazio", que é o 1010 da Colacor), `omie_lote_produto` (os 60 listados, inclusive os 17 sem lote, mais os produtos com flag `S` no cadastro que a listagem NÃO trouxe, `listado = false`) e `omie_lote_saldo` (lote × local, a fundação do F2). Flag, estoque e lotes são do **mesmo instante**: L4, L8 e L10 não misturam a foto da captura com o cadastro de hoje. Só o L9 lê o cadastro atual.
- **Escritor único**: `omie_lote_snapshot_substituir` (SECURITY INVOKER, só `service_role`), troca o snapshot da empresa numa transação, com advisory lock e guarda monotônica pelo **início da coleta** (um run velho que termina depois é recusado com 55000).
- **Frescor do L1/L4/L8**: o carimbo é o **início** do último `sync_reprocess_log` `inventory` `complete` **sem `error_message`** da mesma empresa e **sem metadata degradada** (`zeramento_*`, `falhas_chunk`, `itens_ilegiveis` > 0) — o escritor marca `complete` mesmo nesses casos. Cadastro e carimbo são lidos num único comando (uma foto só). Mesmo dia em São Paulo ou incomparável. Limite: o carimbo é por empresa, não por produto.
- **Leitura**: numerador NULL quando nada foi decidido; `incomparaveis` à parte; `situacao` só é `ok` com zero incomparáveis. L9 publica a **cobertura** (linhas com flag informado).
- **Prova**: `db/test-omie-lote-saldo-k5.sh` (87 asserts, 14 sabotagens, no `nucleo-ci`; roda em `PROVA_LOCALE=C` e `pt_BR.UTF-8`, carimbos ancorados no início do dia de SP). A fixture reproduz o F1; o núcleo da edge, rodado contra a resposta real do Omie de 2026-12-14, deu 60 produtos, 43 lotes, placeholder 43, vencidos 6, prazo 0 em 1.
- **Desfecho da gravação**: cada execução tem um `id_captura` (UUID) gravado no cabeçalho. SQLSTATE ⇒ não gravou; retorno idêntico ao esperado ⇒ gravou; qualquer outra coisa (aborto pelo relógio, retorno nulo) ⇒ lê o UUID do cabeçalho, e sem ele a execução falha como indeterminada.
- **Codex**: rodada 1 REPROVOU (12 achados), rodada 2 REPROVOU (8: fim contraditório em página >1, `faultcode` sozinho, metadata degradada, foto em dois comandos, reconciliação pelo carimbo, retorno nulo, relógio fora do deadline, prova dependente do relógio/locale) — todos tratados; rodada 3 APROVOU COM CORREÇÕES (CAS recusado/catálogo adiado no frescor, registro de execução fora do relógio, classe 08 tratada como definitiva, resumo com retorno divergente, prova atravessando a meia-noite) — todas aplicadas; ver o cabeçalho da migration e o PR.
