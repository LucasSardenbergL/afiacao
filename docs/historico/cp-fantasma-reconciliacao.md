# CP fantasma — o sync de contas a pagar nunca reconciliou exclusões (2026-11-29)

## Sintoma

Medido em prod via `psql-ro` em 29/11/2026: títulos de `fin_contas_pagar` em aberto (A VENCER, ATRASADO,
VENCE HOJE, PAGTO PARCIAL) com `updated_at` de mais de 3 dias — colacor 34 de 330 (~11% do saldo aberto),
colacor_sc 66 de 170 (~40%), oben 63 de 545 (~14%). Em `fin_contas_receber`, zero. Na colacor_sc, 65 dos 66 eram
provisões de folha (`2.03.*`) com status `A VENCER` e vencimento já passado — se o Omie ainda devolvesse o título,
o status teria virado ATRASADO.

## Causa (provada)

- **Não é janela incremental.** `syncContasPagar` lista o CP INTEIRO sem filtro (os parâmetros de data não chegam
  ao `ListarContasPagar`), pagina até a página vazia e o ciclo completa 6–12×/dia (`fin_sync_cursor.next_page`
  nulo; 24 runs `complete` em 3 dias). 99%+ dos títulos têm `updated_at` < 1 dia; dos 169 parados, 163 são abertos.
- **É exclusão sem reconciliação.** O sync só faz upsert: o título que o Omie deixa de listar fica no espelho
  com o último status visto. O CR ganhou a reconciliação de exclusões em nov/2026 (#3525,
  `fin_cr_marcar_ausentes`/`fin_cr_excluir_confirmados`); o CP nunca teve.
- **Amostra no Omie** (`ListarContasPagar` por fornecedor, 1 página, `total_de_registros` = itens): colacor_sc,
  2 fornecedores de folha — 49 e 51 títulos no Omie (todos PAGO), 15 + 15 parados no espelho, **nenhum** dos 30
  no Omie, e nenhum título fresco faltando; oben, 1 fornecedor — 0 no Omie, 1 parado; colacor, 1 fornecedor —
  4 no Omie (= os 4 frescos), o parado ausente. Controle positivo: outro fornecedor, 13 títulos. O filtro
  `filtrar_por_emissao_de/ate` é respeitado no CP como no CR (controle 1/1; vazio volta `p0 r0` sem fault).

## Impacto

A A1 (`fin-cashflow-engine`) somava esses CPs nas saídas da projeção e no PCO da NCG; o aging de CP
(`fin_aging_pagar`) e a DRE por competência (`fin_dre_competencia_base`, data de emissão) também os contavam.

## Correção (migration 20261129190000 + `omie-financeiro` v1.23)

- **Nunca DELETE** (≠ CR). O título provado ausente vira `status_titulo = 'CANCELADO'` com `excluido_omie_em` e a
  linha original em `fin_contas_pagar_excluidos_omie` (status anterior, linha inteira, evidência). `CANCELADO`
  porque é o único terminal que TODO leitor de CP já exclui; um status novo seria contado como aberto pelos
  leitores que só negam PAGO/CANCELADO. Reversível: se o Omie voltar a listar, o upsert regrava o status e o
  ciclo limpa as marcas.
- "Visto" = `updated_at` >= início do ciclo full (marcador `sync_state` `fin_cp_full_inicio`, gravado antes da
  página 1; o ciclo atravessa invocações pelo cursor). Ausente em 1 ciclo = marca; em 2 ciclos = candidato; a
  mudança de status exige prova de UMA resposta do Omie (fornecedor inteiro; se não couber em 1 página, a janela
  de emissão ±1 dia).
- Teto `max(5, 10%)` dos abertos sobre os ausentes vistos DEPOIS de um corte FIXO (2026-11-29 00:00 UTC): só o
  acervo medido é isento (passaria de 10% na colacor_sc). Emissão em período fechado não muda nem volta como
  candidato (o `service_role` pula o lock; a guarda é da função).
- Prova: `db/test-fin-cp-reconciliacao.sh` (PG17, falsificação na mesma invocação) e
  `supabase/functions/omie-financeiro/cp-reconciliacao_test.ts`.

## 2ª opinião (Caminho B, subagente independente — Codex sem cota até 02/12)

Sem P0. Corrigido antes do PR: **P1** o teto era janela móvel de 3 dias — uma ocultação em massa sairia do teto
sozinha e seria marcada de uma vez → corte fixo. **P2** cursor do CP lido/gravado engolindo erro (início do ciclo
podia ficar mais novo que páginas lidas) → leitor/gravador estritos; prova vazia sem controle positivo → a prova
pelo fornecedor inteiro exige os títulos dele regravados no ciclo; falha de uma prova derrubava o run → inconclusivo
contado; candidato de período fechado gastava prova todo run → filtrado e contado; `ABERTO`/`VENCIDO` fora do
universo → dentro; sabotagens da guarda de status (2 camadas) e do teto envelhecido acrescentadas. Não coberto por
teste: a ligação no `index.ts` (marcador só com `startPage === 1`, reconciliação só com `complete`).

## No ar (2026-11-29)

- PR #4349 mergeado (`c2b8d19`). Migration `20261129190000` aplicada por `db:aplicar` (recibo #1623) e validada
  por fora (`psql-ro`: colunas, registro com RLS, 2 funções com ACL `service_role`, corte no corpo).
- Edge `omie-financeiro` v1.23-cp-reconciliacao: deploy verbatim pelo MCP do Lovable (25/25 hashes conferidos,
  nenhum arquivo editado); sonda (recibo #1625) **DEPLOY CONFIRMADO**; ledger `CONFERE`.
- Medição de base logo após o deploy (abertos parados há 3+ dias / abertos / % do saldo aberto):
  colacor 34/330/11% · colacor_sc 66/170/40% · oben 63/545/14% — ainda o acervo inteiro, porque o 1º ciclo completo
  depois do deploy só MARCA. A mudança de status começa no 2º (cron `fin-sync-cp-2x`, 08:00 e 14:00 UTC → a
  partir de 2026-11-30 14:00 UTC), até 10 provas por run e empresa.

**Quando medir de novo** (depois de 2026-12-01 14:30 UTC, 4 ciclos):

```sql
SELECT company,
       count(*) FILTER (WHERE status_titulo IN ('A VENCER','ATRASADO','VENCE HOJE','PARCIAL','PAGTO PARCIAL')
                          AND updated_at < now() - interval '3 days') AS parados_abertos,
       count(*) FILTER (WHERE excluido_omie_em IS NOT NULL) AS cancelados_atestados,
       count(*) FILTER (WHERE ausente_omie_desde IS NOT NULL AND excluido_omie_em IS NULL) AS marcados_sem_prova
  FROM fin_contas_pagar GROUP BY 1 ORDER BY 1;
-- e o que cada run fez: fin_sync_log (action='sync_contas_pagar', status='complete') → results -> <empresa> -> 'reconciliacao'
```

Esperado: `parados_abertos` caindo para perto de 0 e `cancelados_atestados` subindo no mesmo tanto; o que sobrar
em `marcados_sem_prova` é inconclusivo (filtro, controle positivo, falha de prova) ou período fechado — ler o
`reconciliacao` do log antes de concluir. Depois de limpar, recomputar a A1 (`fin-cashflow-engine`): snapshot
derivado não se regenera sozinho.

## Medido (2026-12-01 14:30Z, 4 ciclos depois do deploy)

Rodado no `psql-ro -v ON_ERROR_STOP=1` (exit 0, marcador `FIM-OK`), com a query acima e mais `abertos` e % do saldo
aberto parado. O saldo usado é `valor_documento − valor_pago` dos abertos, e só entra a proporção, nunca R$:

| Empresa | Parados abertos (29/11 → 01/12) | Abertos | % do saldo aberto parado | Cancelados atestados | Marcados sem prova |
|---|---|---|---|---|---|
| colacor | 34 → **14** | 330 → 311 | 11% → **6%** | 20 | 14 (todos abertos) |
| colacor_sc | 66 → **0** | 170 → 104 | 40% → **0%** | 66 | 0 |
| oben | 63 → **8** | 545 → 490 | 14% → **1%** | 55 | 8 (todos abertos) |

**141 CPs fantasmas viraram CANCELADO atestado** (20 + 66 + 55), e cada queda de `parados_abertos` bate com
`cancelados_atestados` na mesma empresa. Os que sobram em `marcados_sem_prova` são exatamente os parados restantes.

`fin_sync_log.results -> <empresa> -> 'reconciliacao'` dos runs `sync_contas_pagar` complete (todos
`reconciliacao: ok`; `inconclusivos`, `falhas_prova`, `limpos` e `bloqueados_fechamento` = 0 em **todos**):

| Run | colacor (candidatos/provas/confirmados/adiados) | colacor_sc | oben |
|---|---|---|---|
| 30/11 08:00 (só marca) | 34 marcados | 66 marcados | 63 marcados |
| 30/11 14:00 | 34 / 4 / 14 / 20 | 66 / 9 / 66 / 0 | 63 / 10 / 42 / 21 |
| 01/12 08:00 | 20 / 5 / 6 / 14 | 0 | 21 / 10 / 9 / 12 |
| 01/12 14:00 | 14 / **0** / 0 / 14 | 0 | 12 / 5 / 4 / 8 |

**Por que sobrou: é adiamento, não defeito.** Nenhum candidato saiu inconclusivo nem falhou na prova. O resto é
`adiados`, o `null` do desenho (`cp-reconciliacao.ts`: teto `MAX_PROVAS_CP_POR_RUN = 10` **ou** orçamento abaixo de
`RESERVA_FECHAMENTO_CP_MS = 25 s`). No run colacor de 01/12 14:20Z, a página de continuação sincronizou 5.685 linhas em
76 s e não sobrou orçamento para nenhuma prova (0 provas, 14 adiados). Nos runs anteriores a página foi de 2.784 a
4.684 linhas e houve de 4 a 5 provas. O resto fica para os próximos ciclos (02/12 08:00 e 14:00Z). **Fica de olho:**
se a página de continuação da colacor seguir pesada, as provas dela ficam sem orçamento ciclo após ciclo, e o sintoma
é `provas = 0` com `adiados > 0` repetido no log.

**A1:** o cron de 01/12 10:00/10:05/10:10Z já gerou os 3 snapshots por empresa depois dos ciclos de 30/11 14:00Z e
01/12 08:00Z, que fizeram 137 das 141 baixas. As 4 da oben no ciclo de 01/12 14:00Z entram no cron de 02/12 10:00Z.
Não fiz recompute manual porque a diferença é pequena e o cron do dia seguinte já cobre.
