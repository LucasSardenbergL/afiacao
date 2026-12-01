# DRE caixa por baixa — a parte paga do PAGTO PARCIAL entra no mês da baixa (2026-12-01)

Follow-up de [pagto-parcial-pago-atestado-no-sync.md](pagto-parcial-pago-atestado-no-sync.md) (linha "DRE caixa").
Edge `omie-financeiro` **v1.25** · sem migration · sem Publish · recálculo dos 25 snapshots de caixa de 2026.

## Sintoma

A DRE caixa era por TÍTULO: uma data (baixa derivada de `v_titulo_baixas`, senão vencimento) e um valor
(documento). O filtro de status (`RECEBIDO/PAGO/PARCIAL/LIQUIDADO`) excluía `PAGTO PARCIAL`, então:

1. a parte já paga de um parcial nunca entrava no caixa;
2. quando o título liquidava, o DOCUMENTO INTEIRO caía no mês da baixa derivada.

Medido em prod (psql-ro, 01/12): a oben teve 2 títulos liquidados em 01/12 que já tinham 63% e 39% recebidos
em meses anteriores. A regra velha punha 100% em dezembro.

## O nó: a DATA

O pago atestado do sync (v1.24) diz QUANTO, não QUANDO. A data vem da linha BANCÁRIA da baixa
(`CONTA_CORRENTE_REC`/`_PAG` com `omie_ncodbaixa`). O CHECK `fin_movimentacoes_chave_baixa` + UNIQUE garantem
uma linha por baixa; é a mesma ótica do DFC realizado. Medido em 01/12, nos 49 parciais com pago atestado:

| | CR | CP |
|---|---|---|
| parciais | 46 | 3 |
| soma das baixas datadas casa ±2 centavos com o pago | 37 | 3 |
| soma menor (baixa sem identidade/não lida) | 3 | 0 |
| sem baixa datada (colacor, 2020) | 8 | 0 |
| pago NULL (não atestado) | 1 | 0 |

Baixas com `nCodBaixa`: só BAXR/BAXP/APBR, todas com valor > 0 (0 = linha de inclusão), nenhuma EXTP/EXTR
(sem sobreposição com o extrato sem título da v1.18).

## Regra (`supabase/functions/omie-financeiro/caixa-por-baixa.ts`)

Um mês recebe a soma das baixas DATADAS nele. O único valor que não é baixa é o RESTANTE da liquidação, e só
quando o título está conciliado. Nunca entra o documento cheio depois de uma baixa anterior.

- **PAGTO PARCIAL**: cada baixa entra no mês dela se a soma não passa do pago atestado + 2 centavos. Soma menor:
  entram as datadas, com ressalva. Soma maior (fantasma), pago NULL ou nenhuma baixa: fica FORA, contado.
  Nunca vencimento, emissão ou hoje.
- **Liquidado** (RECEBIDO/PAGO/LIQUIDADO) com ≥ 2 baixas, ou com 1 baixa NÃO conciliada: cada mês recebe as suas
  baixas, com teto acumulado igual ao documento. O mês da última baixa recebe `documento − anteriores` só se
  estiver **conciliado**: a última versão relida da ótica do título (`CONTA_A_*`) diz `resumo_liquidado` E a soma é
  igual ao líquido dela ±1 centavo (régua do DFC `pendente_conciliacao`). Se não estiver conciliado, recebe só as
  próprias baixas, com ressalva.
- **1 baixa conciliada, ou outro status**: comportamento de antes.
- O detalhamento grava `caixa_por_baixa` (contrato `caixa-por-baixa-v1`), por lado: `titulos_por_baixa`,
  `valor_por_baixa`, `parciais_por_baixa`, `parciais_fora{motivo}` e `com_ressalva{motivo}`.

Por que não há dupla contagem: o valor de cada mês depende das DATAS das baixas, não do que um snapshot antigo
gravou. Enquanto o título é parcial, o mês recebe o mesmo valor que receberá depois da liquidação. Por isso o mês
congelado (o cron só refaz o mês corrente e o anterior) não diverge.

### Degradações que a revisão adversária pegou (e o teste que morde cada uma)

| Defeito | Correção | Teste |
|---|---|---|
| Liquidado degradado voltava ao documento cheio, dobrando o que já tinha entrado como parcial | Degradação fica por baixa, com teto | C5 |
| Baixa final ainda não lida: o mês da última parcial ficava com o restante e congelava inflado | Restante só se conciliado | C3c |
| Ótica do título tão defasada quanto a CC (soma = líquido, mas não liquidado) | Conciliado exige `resumo_liquidado` | C3d |
| 1 baixa (a parcial) com status já RECEBIDO: o documento cheio ia para o mês dela | 1 baixa não conciliada vai por baixa | C3e |
| Fantasmas anteriores somavam mais que o documento | Teto acumulado | C5 |

Medido para o C3e: só 17 títulos de 1 baixa não estão conciliados (5 CR + 12 CP). O resto (~56,9 mil) segue
pelo caminho de antes. Liquidados com ≥ 2 baixas: 1.115 CR + 90 CP, dos quais 2 CR não conciliados.

### Ressalvas aceitas (contadas, não corrigidas)

- Parcial que ficou FORA (`baixa_excede_pago`, `pago_nao_atestado`) num mês hoje congelado: na liquidação, a baixa
  dele conta como "anterior" e aquela parte não aparece em mês nenhum, até um novo recálculo do histórico.
- Estorno de parcial (a linha fica `ausente`) seguido de baixa única cheia conciliada: o mês da parcial, se
  congelado, mantém o valor dela. É raro e não detectável sem histórico de snapshot.
- Fantasma sem `ausente` num liquidado não conciliado: o valor cai no mês do fantasma (é timing; o total fica
  limitado ao documento).

## Prova

- `caixa-por-baixa_test.ts`: 14 testes (C1–C7: planejador puro, decisão por mês e leitura sobre um banco em memória
  que avalia os filtros).
- Falsificação: controle verde + 10 sabotagens, uma por camada, todas vermelhas em `LC_ALL=C` e `pt_BR.UTF-8`
  (commit antes de sabotar). Uma 11ª (`Math.max(0, …)`) ficou VERDE porque, com o teto mês a mês, o acumulado nunca
  passa do documento: a camada redundante foi removida.
- Gates de edge: `test:edges`, `edges:typecheck`, `edges:sintaxe`, `sonda:bump`, `sonda:fingerprint` e `bun run test`.

## 2ª opinião

Codex sem cota (exit 75, janela reabre 02/12 10:54) → **Caminho B**. Foram 2 rodadas de revisão adversária
independente (subagente, sem a minha conclusão). A 1ª bloqueou (P1 transição + P2 degradação para o documento
cheio); a 2ª bloqueou de novo (1 baixa não conciliada; ótica defasada). Ambas foram corrigidas, com teste que
morde. **REVISÃO INDEPENDENTE DO CODEX PENDENTE.**

## Transição e recálculo (obrigatório)

Os meses congelados gravados antes da v1.25 não têm a parte paga dos parciais, e a v1.25 a desconta na liquidação.
Sem recálculo, essa parte some. Só 2026 tem snapshot de caixa (25 linhas: colacor 1–12, oben 4–12, colacor_sc
9–12). Scripts: `db/2026-12-01-dre-caixa-por-baixa-recalculo-{colacor_sc,oben,colacor}.sql`, uma empresa por vez,
conferindo `net._http_response`.

1. **Base (v1.24, 01/12, antes do deploy):** os 25 regravados (request 9191–9193, todos 200). Assim a medição
   isola o efeito da v1.25 das mudanças de motor v1.18–v1.20 que os meses antigos carregavam.
2. **Depois do deploy atestado da v1.25:** rodar os mesmos 3 scripts; o efeito é a diferença entre as duas rodadas.

## Medido

_(preencher após a 2ª rodada: Δ% da receita e da despesa de caixa por empresa/mês e os contadores de
`caixa_por_baixa`.)_
