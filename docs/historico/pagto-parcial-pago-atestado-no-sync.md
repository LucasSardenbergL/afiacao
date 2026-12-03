# PAGTO PARCIAL — o sync grava o valor pago atestado (2026-11-29)

## Sintoma

O Omie marca o título pago em parte como `PAGTO PARCIAL`, mas o `ListarContasReceber`/`ListarContasPagar` não
manda o valor já pago. `syncContasReceber`/`syncContasPagar` (`omie-financeiro`) gravavam
`valor_recebido`/`valor_pago` = 0, e o `saldo` — coluna GERADA, `valor_documento − COALESCE(pago, 0)` — saía
CHEIO. Medido em prod via `psql-ro` em 29/11: CR colacor 13, colacor_sc 4, oben 31; CP colacor 3 — todos com pago 0.
Em todo o espelho, ZERO linhas com pago > 0 e zero com pago NULL: a coluna não carregava informação.

A A1 (`fin-cashflow-engine` v2.12) já resolvia esses títulos EM MEMÓRIA pela foto de `fin_movimentacoes`
(`resumo_val_aberto` da leitura mais recente). Os outros leitores viam o saldo cheio.

## Correção (`omie-financeiro` v1.24 · `fin-cashflow-engine` v2.13 · sem migration · sem Publish)

- A regra mudou de casa para `supabase/functions/_shared/pagto-parcial.ts` (import entre pastas de função não entra
  no bundle do Lovable). A1 e sync usam a MESMA avaliação: foto lida por último, ≤ 7 dias no dia de SP, aberto em
  (0, documento) com folga de centavo.
- O sync resolve por PÁGINA, antes do upsert (`atestarPagoDaPagina` → `aplicarPagoAtestado`). Escritor único da
  coluna é o próprio sync — o subagente de varredura confirmou que nenhum outro writer (TS ou SQL) toca
  `valor_recebido`/`valor_pago`; um 2º writer seria sobrescrito pelo upsert seguinte.
- Resolvido → pago = documento − aberto, em centavos; o `saldo` gerado passa a ser o aberto do Omie.
- Não resolvido → **NULL** ("indeterminado"), nunca 0 ("nada pago" — o status desmente). Por que NULL e não omitir a
  coluna: omitir manteria, no UPDATE, o pago de uma foto que já venceu os 7 dias — valeria para sempre. O sync é o
  dono da coluna, então NULL não apaga trabalho de ninguém. Limite aceito: com `COALESCE` no `saldo` gerado, o
  não resolvido segue com saldo cheio (como antes). O sinal novo para leitores é
  `status_titulo = 'PAGTO PARCIAL' AND valor_pago IS NOT NULL` = aberto atestado.
- O **status fica `PAGTO PARCIAL`** no espelho (a A1 troca para `PARCIAL` só em memória). É pelo status que a trava
  de crédito trata o valor como desconhecido — trocá-lo afrouxaria a trava. Teste S4 da falsificação morde isso.
- Leitura das fotos que falha LANÇA: a página não é gravada e o cursor não avança. Tratar como "sem foto" gravaria
  NULL em massa por um erro transitório.
- Contagem por run em `fin_sync_log.results -> <empresa> -> 'pagto_parcial'` (`titulos`, `resolvidos`,
  `nao_resolvidos`, `por_motivo`), no full do CP/CR e no incremental do CR.
- A1: continua resolvendo pela foto e SUBSTITUI o saldo pelo aberto — com o pago já gravado não há desconto duplo
  (teste "pago JÁ gravado pelo sync", sabotagem S5).

Medição antes do deploy (29/11, mesmas regras): os 51 títulos resolveriam — fotos com 1–2 dias, aberto na faixa.

## Leitores — decisão por leitor

| Leitor | Hoje com PAGTO PARCIAL | Com o pago gravado | Decisão |
|---|---|---|---|
| `fin_aging_receber`/`fin_aging_pagar` (e telas de aging, `kpi-gestao`) | inclui, saldo cheio | saldo = aberto | melhora sozinho |
| `v_grupo_contas_receber`(`_por_doc`) | inclui, saldo cheio | saldo = aberto | melhora sozinho |
| `credito_painel_resumo` | inclui, `greatest(saldo,0)` | saldo = aberto | melhora sozinho |
| `fin_analise_cr/cp_dimensoes` | soma pago 0 | soma o pago real | melhora sozinho |
| `fin-valor-cockpit` (ramo aberto) | saldo cheio | saldo = aberto | melhora sozinho |
| `venda_gate_credito_grupo`, `credito_limite_lastro`, `credito_sombra_pv_atual`, `credito_portao`, `useExcecaoCredito`/`submitOrder` | valor desconhecido PELO STATUS | igual | **neutro — não afrouxar** (status mantido) |
| `credito_ficha` | usa `valor_documento` | igual | neutro |
| A1 `fin-cashflow-engine` (projeção, NCG, NBA herda) | resolve pela foto em memória | igual, sem desconto duplo | coerente |
| `cobranca_regua_hoje`, `cobranca_fila`, `cobranca_quitacao_ok`, `venda_prazo_aviso`, `v_ciclo_*` | excluem por status | igual | neutro neste PR |
| `OPEN_TITLE_STATUSES` (`src/lib/financeiro/titulo-status.ts`) e seus leitores em `src/` (alerta de crédito, UTI, concentração, `getFluxoCaixa`, `somarSaldoAberto`) | exclui (`classifyTituloStatus` → `unknown`) | igual | neutro neste PR |
| `fin_projecao_13_semanas` | exclui por status | igual | neutro |
| `fin_conferencia_saldo_mes`, `banco_extrato_omie_dia` | excluem de propósito | igual | neutro |
| DRE competência (`titulos-dre.ts`, `fin_dre_competencia_base`) | `valor_documento` | igual | **sem impacto** (competência = documento) |
| DRE caixa (`ST_CR`/`ST_CP` = RECEBIDO/PAGO/PARCIAL/LIQUIDADO) | exclui | igual | sem impacto; a parte já recebida do parcial segue fora do caixa (pré-existente) → **resolvido na v1.25: [dre-caixa-por-baixa.md](dre-caixa-por-baixa.md)** |

Incluir `PAGTO PARCIAL` nos leitores que excluem por status (régua, `OPEN_TITLE_STATUSES`, projeção SQL, DRE caixa) é
decisão por leitor, com o sinal `valor_pago IS NOT NULL` separando o atestado do indeterminado — não entra aqui.

## Prova

- `supabase/functions/_shared/pagto-parcial_test.ts` (11) + `fin-cashflow-engine/pagto-parcial_test.ts` (13): 24 testes.
- Falsificação com controle verde antes e depois, na mesma invocação, em `LC_ALL=C` e `pt_BR.UTF-8`: S1 NULL→0
  (3 testes), S2 sem centavos, S3 o `index.ts` ignora o atestado (a ligação, que o #4349 deixou sem teste), S4 o sync
  troca o status, S5 a A1 desconta duas vezes — todas vermelhas só no teste declarado.

## 2ª opinião (Caminho B, subagente independente — Codex sem cota até 02/12)

Sem P0/P1. Conferidos OK: sem desconto duplo na A1; trava de crédito inalterada (decide pelo status); NULL aceito
por colunas, triggers (`service_role` sai cedo do lock de período e do audit) e leitores; o modo estrito do CR e a
reconciliação de exclusões não mudam (o atestado não remove linhas); nenhum outro writer. Aceitos e registrados:
- **P2-1** os crons rodam CP 08:00/14:00 → CR 08:20/14:20 → movimentações 08:40/14:40: a foto usada é sempre a do
  ciclo anterior (a mais velha dos 51 tinha ~2,4 dias). Um 2º pagamento parcial fica com o aberto anterior (pago
  subestimado) até o ciclo seguinte; pagamento recente com só a foto da emissão cai em `aberto_fora_da_faixa` → NULL.
  Os dois erram para o lado conservador. Encurtaria mover o cron de movimentações para antes dos títulos.
- **P2-2** falha ao ler `fin_movimentacoes` deixa a página inteira sem gravar (e o incremental do CR falha): é
  fail-closed, mas é dependência nova do espelho. A consulta mede ~25 ms.
- Nits: `fin-cashflow-engine/index.ts` faz `Number(c.valor_recebido ?? 0)` (NULL → 0; inofensivo hoje, só roda em
  liquidado); os comentários "baixa = 0 em 100%" de `src/lib/financeiro/procedencia-baixa.ts` e
  `CockpitDrillDown.tsx` deixam de valer para o PAGTO PARCIAL (a coluna segue escondida por `baixaIndisponivel`).

**Números que CAEM** nos 51 títulos (direção correta, só exibição): aging de CR/CP, aba do grupo
(`v_grupo_contas_receber`), `credito_painel_resumo.aberto_conhecido` e o AR médio do `fin-valor-cockpit`.

## No ar (2026-11-29)

- #4355 mergeado 21:12Z (`e7600e3a5`). Pacote `39912774fcf5` (exit 0, 2 edges, sem `deploy-ordem.json`: o sync e a A1
  não dependem um do outro — a A1 v2.13 é coerente com o pago 0 antigo e com o atestado novo).
- Colagem enviada 22:04:25Z: o agente conferiu 50/50 hashes (42 arquivos únicos) e deployou as duas numa chamada só; 1
  crédito. A plataforma o reacordou 2× pelo `build-errors.log` (10× `TS2578` pré-existentes em
  `fin-cashflow-engine/index.ts`, mais dívida de outras edges); ele só reportou. `No files were edited.`
- Sonda (`db/2026-11-29-sonda-pagto-parcial-v1.24-v2.13.sql`, `db:aplicar` tentativa #1627 → passo 2 no `psql-ro`):
  `fin-cashflow-engine` v2.13 e `omie-financeiro` v1.24 — **DEPLOY CONFIRMADO**, HTTP 200, versão e fonte esperadas.
- Sensor de edição a 5,1 min do envio: **SEM_EDICAO** (0 commits `gpt-engineer-app` na `main`, confirmação presente);
  `pendencias:deploy` saiu **0** depois da sonda.
- 1º ciclo com o atestado: CP 30/11 08:00Z, CR 08:20Z (crons UTC); a A1 recomputa sozinha às 10:00Z
  (`fin-cashflow-snapshot-diario*`) sobre a fonte já atestada.

## Quando medir

Depois do deploy, no 1º ciclo do CR e do CP:

```sql
SELECT 'CR' t, company, count(*) titulos, count(*) FILTER (WHERE valor_recebido > 0) atestados,
       count(*) FILTER (WHERE valor_recebido IS NULL) indeterminados
  FROM fin_contas_receber WHERE status_titulo = 'PAGTO PARCIAL' GROUP BY 2
UNION ALL
SELECT 'CP', company, count(*), count(*) FILTER (WHERE valor_pago > 0), count(*) FILTER (WHERE valor_pago IS NULL)
  FROM fin_contas_pagar WHERE status_titulo = 'PAGTO PARCIAL' GROUP BY 2;
-- e o resumo do run: fin_sync_log (action IN ('sync_contas_receber','sync_contas_pagar')) → results -> <empresa> -> 'pagto_parcial'
```

Esperado: `atestados` = `titulos` (51 em 29/11) e `indeterminados` perto de 0. Depois, recomputar a A1.

## Medido (2026-11-30, 1º ciclo com a v1.24)

Medido às 09:34Z pelo `psql-ro -v ON_ERROR_STOP=1` (exit 0, marcador `FIM-OK`), com a query acima e mais uma coluna
`valor = 0`:

| Lado | Empresa | Títulos | Atestados (> 0) | Indeterminados (NULL) | Zero |
|---|---|---|---|---|---|
| CR | colacor | 13 | 13 | 0 | 0 |
| CR | colacor_sc | 4 | 4 | 0 | 0 |
| CR | oben | 31 | 31 | 0 | 0 |
| CP | colacor | 3 | 3 | 0 | 0 |

**51/51 atestados (100%)**, 0 indeterminados, 0 zeros. As contagens por empresa batem com a base de 29/11.

`fin_sync_log.results -> <empresa> -> 'pagto_parcial'` dos runs `complete` desde 08:00Z:

- `sync_contas_pagar` 08:00Z: colacor `titulos 3 · resolvidos 3 · nao_resolvidos 0`; oben e colacor_sc `0/0/0`.
  O run colacor de 08:10Z é a página seguinte (com `reconciliacao`) e conta `0` — o contador é por página, não por
  empresa no dia.
- `sync_contas_receber` 08:20Z: colacor `13/13/0`, colacor_sc `4/4/0`, oben `31/31/0`.
- `por_motivo` zerado em todos (`sem_foto`, `foto_velha`, `sem_codigo`, `aberto_fora_da_faixa`): **nenhum
  não-resolvido**, então o P2-1 (foto do ciclo anterior) não apareceu neste ciclo.
- **A1 recomputou sozinha** sobre a fonte atestada: `fin_projecao_snapshots` tem 3 snapshots novos por empresa (os 3
  cenários), oben 10:00Z, colacor 10:05Z, colacor_sc 10:10Z; os anteriores eram de 29/11, no mesmo horário. **Recompute
  manual não foi preciso.**

## P2-1 — reordenar o cron de movimentações? Não (diagnóstico 2026-12-01)

Pergunta: mover `fin-sync-mov-2x` (08:40/14:40Z) para antes de `fin-sync-cp-2x` (08:00/14:00Z) e `fin-sync-cr-2x`
(08:20/14:20Z), para o sync de títulos usar a foto do mesmo ciclo. **Veredito: não vale a pena agora.** Nada foi
alterado em prod. Medições pelo `psql-ro -v ON_ERROR_STOP=1` (exit 0, marcador `FIM-OK`), 01/12 ~15h UTC.

**Ganho medido é pequeno.** Desde 30/11, 22 registros run×empresa de CP/CR com PAGTO PARCIAL: **1 não-resolvido**
(`aberto_fora_da_faixa`), oben CR 01/12 14:30Z. É o P2-1 puro: a foto usada era a das 09:40Z (aberto = documento); o
movimento do pagamento só apareceu na run de mov das 14:40Z, com o aberto menor às 15:40Z. O pagamento entrou no Omie
entre 09:40 e 14:40Z, então um cron de mov mais cedo só o pegaria se o pagamento fosse anterior ao novo horário. Ficou
NULL (conservador) e se cura no CR de 02/12 08:20Z. Em título-ciclos: ~1 em ~200.

**Custo é real.** O lease é por empresa (`fin_sync_lease`, `20260704150000`): colisão = `skipped_busy` + retry tick.
O ciclo de mov não é uma chamada, é uma paginação longa pela continuação `*/10`: colacor ~5h (08:40→~13h e 14:40→~19h,
~30 invocações), oben ~1h20, colacor_sc 1 invocação. Pôr o mov antes dos títulos coloca as continuações dele disputando
o lease exatamente às 08:00/08:20/14:00/14:20, atrasando CP/CR (e, se escorregar, a A1 das 10:00Z). Hoje o CP das
08:00 roda sem disputa. O que importa para o P2-1 são só as páginas mais recentes (a 1ª invocação), mas separar isso
exige mudar a edge, desproporcional para ~1 título.

**O problema de frescor que pesa é outro, e a reordenação não o toca.** Dos 49 PAGTO PARCIAL de hoje, 23 têm a foto
mais recente de **27/11** — um backfill que fotografou ~135 mil linhas fora da janela de 3 meses (colacor 27/11
20h–22h, oben e colacor_sc 27/11 10h). A última movimentação desses 23 tem `data_movimento` anterior a hoje − 3 meses
(2020 a ago/2026), e o incremental filtra `data_movimento >= hojeSP − 3 meses` (`syncMovimentacoes`), então **nunca
mais reescreve essas linhas**. Com `FOTO_MAX_DIAS = 7` por dia SP (`_shared/pagto-parcial.ts`), a projeção é:

| Dia SP | `foto_velha` | Total |
|---|---|---|
| 02/12 a 04/12 | 0 | 49 |
| **05/12** | **23** | 49 |
| 07/12 | 24 | 49 |

A partir do CP de 05/12 08:00Z, o sync (CP varre tudo; CR também passa por todos) grava pago NULL nesses 23, e a A1
(`fin-cashflow-engine`, mesmas fotos e regra) degrada junto. Erra para o lado conservador (ausente ≠ zero), mas leva
o atestado de 49/49 para ~26/49. Correções possíveis, a decidir com Codex no money-path: relaxar `foto_velha` quando a
janela incremental cobre todo o período desde a foto (um pagamento novo cria movimento novo, dentro da janela, que vence
por ser mais recente — falta provar estorno/cancelamento de baixa antiga e alteração do documento), ou re-fotografar
os títulos PAGTO PARCIAL fora da janela.

**2ª opinião:** `sem-codex: cota esgotada` (`codex-async.sh` exit 75, janela reabre 02/12 10:54). Caminho B: conferi
por SQL o prazo (tabela acima, pela regra de dia SP), a varredura completa de CP/CR por run e o lease por empresa.
Revisão independente feita em 02/12, na leva da v1.30: o Codex revisou a re-foto herdada em 4 rodadas, e a 4ª APROVA (ver § v1.30).

## Leitores TS incluem o parcial ATESTADO (2026-12-01, PR 1 de 2 — só front)

Decisão do founder (01/12, com os dados): **régua e fila cobram o restante**; o **alerta de crédito e o aviso de
prazo mostram o restante vencido**. Painéis (capital de giro, DSO, concentração, UTI, fluxo, projeção 13s, ciclo)
entram pelo saldo, coerentes com o aging e com a A1.

- `titulo-status.ts`: `contaNoAberto(status, pago)` = aberto canônico OU `PAGTO PARCIAL` com pago **> 0**.
  Pago NULL **e pago 0** = indeterminado (o status desmente o zero). `OPEN_TITLE_STATUSES` **intacto** — a trava de
  crédito e a paridade com o gate decidem pelo status.
- Leitores: `getCapitalDeGiro`, `somarSaldoAberto` (Gestão, DSO, ciclo), `getFluxoCaixa` (entrada e saída),
  `useAlertaCreditoCliente` (só acrescenta vencido; não decide), `useUtiContas`, concentração
  (`titulosAbertosPorEmpresa`, atraso do parcial pela DATA de SP), `getTopInadimplentes` (parcial vencido pela data).
- Fora deste PR: `fin-funding` (antecipar título já pago em parte é outra decisão); `classifyTituloStatus`
  (telemetria, sem consumidor em `src/`).
- Medido em 01/12 (`psql-ro`, exit 0, `FIM-OK`): CR atestados colacor 13 · colacor_sc 4 · oben 28 (+1
  indeterminado); CP colacor 3. Peso no aberto: CR colacor 1,7% · colacor_sc 17,1% · oben 3,9%; CP colacor 1,3%.
  Peso no vencido: colacor 2,3% · colacor_sc 28,7% · oben 9,4%. 30 clientes, 9 sem outro vencido.
- Prova: testes por leitor (atestado entra pelo restante, NULL/0 fora, outros status iguais). Falsificação com
  controle verde antes e depois, na mesma invocação, em `LC_ALL=C` e `pt_BR.UTF-8`: 12/12 sabotagens vermelhas
  no teste declarado (S1 NULL→atestado, S2 zero→atestado, S3 parcial no canônico, S4–S12 um leitor por vez).
- 2ª opinião (Caminho B — Codex sem cota até 02/12): sem P0/P1. P2 aceito: o resumo do cockpit
  (`fin_saldo_titulos_por_status`) ainda não conta o parcial e diverge da Gestão por ele até o PR 2.

**PR 2 (SQL, pendente):** `cobranca_regua_hoje`, `cobranca_fila` (coorte), `v_ciclo_cr_titulos`/`v_ciclo_cp_titulos`,
`fin_projecao_13_semanas`, `venda_prazo_aviso` (+ re-pin do md5 em `credito_vinculo_aviso` e repontar o
`titulo-status-paridade.test.ts`), `fin_saldo_titulos_por_status`. `cobranca_quitacao_ok` **não muda** (o parcial
com restante continua impedindo a quitação). Assimetria achada: `fin_cr_marcar_ausentes`/`fin_cr_excluir_confirmados`
não reconciliam CR `PAGTO PARCIAL` (o par CP já reconcilia).

## P2-1 corrigido — re-foto dirigida (v1.26, 2026-12-01)

**Escolha: (b) reler, não (a) relaxar.** Relaxar `foto_velha` presumiria que a foto antiga ainda vale enquanto
nenhum movimento novo aparece na janela. Não é provável: estorno de baixa antiga e alteração do documento mudam o
aberto sem criar movimento datado dentro da janela, e o erro sairia para CIMA (pago maior que o real), o lado
proibido. Reler do Omie deixa a regra dos 7 dias como está e a foto volta a ser fresca porque foi lida de novo.

**O que mudou** (`omie-financeiro` v1.26, `refoto-pagto-parcial.ts` + `codigosComFotoVencendo` em
`_shared/pagto-parcial.ts`): no início de cada ciclo **novo e incremental** de `sync_movimentacoes` (cron 08:40 e
14:40Z; as continuações `*/10` não repetem; backfill e `filtro_data_ate` manual ficam de fora), antes da varredura e
dentro do lease, o sync seleciona os PAGTO PARCIAL (CR e CP) da empresa cuja foto vigente tem mais de **2 dias SP**
(ou nenhuma foto legível) e relê cada um com `ListarMovimentos {nCodTitulo}`. A gravação usa o **mesmo caminho do
incremental** (`montarItemMovimento` + `gravarItensMovimento`, extraídos sem mudar comportamento: chave final,
re-chave do legado, dedupe, upsert). Desfecho em `fin_sync_log.results -> <empresa> -> 'pagto_parcial_refoto'`.

Fail-closed e nunca lança: Omie sem resposta, filtro ignorado (movimento de outro título na resposta), título sem
movimento ou mais de 30 páginas → **não grava o título** (nem as páginas já lidas), conta o motivo, e a foto velha
degrada sozinha para NULL pela regra de sempre. Tetos: 60 títulos e 40 s do budget por passe; o que sobrar é
selecionado de novo no ciclo seguinte (a seleção vem da foto no banco).

**Medido no Omie real antes de escrever** (chamadas só de leitura): o filtro `nCodTitulo` funciona (2–3
registros contra ~96 mil sem filtro); devolve 1–2 movimentos por página, com `nTotPaginas` sem relação com o
`nRegPorPagina`; a página além do fim volta lista vazia sem fault. Por isso o passe pagina até a 1ª página vazia.

**Leitores conferidos:** `v_titulo_baixas` pega uma linha de ótica de título por (empresa, código, tipo) com
`DISTINCT ON`, então uma linha de título a mais (chave por hash muda com `nValPago`/`cStatus`) não dobra; baixas têm a
chave estável `-nCodBaixa`; a DRE-extrato só lê natureza EXTP/EXTR, e a re-foto só escreve movimento de título.
Risco residual aceito: linha de título antiga (hash de um estado anterior) fora da janela nunca é marcada ausente,
mas isso já valia para o backfill. A foto vigente é a lida por último, então ela perde.

**Provas:** 15 testes Deno novos (seleção: borda de 2 dias inclusiva, dia SP e não UTC, foto vigente, sem foto e
categoria errada → relê, teto `aposDias` < 7; orquestrador: pagina até vazia, sem gravação parcial, filtro
ignorado, sem movimento, teto de páginas, erro de gravação contado, `deveParar`, teto de títulos). Falsificação com
controle verde na mesma invocação: 11 sabotagens, uma camada por vez, todas vermelhas por asserção.

**2ª opinião:** `sem-codex: cota esgotada` (`codex-async.sh` exit 75 em 01/12, reabre 02/12 10:54). Caminho B
acima. Revisão independente feita em 02/12, na leva da v1.30 (Codex, 4 rodadas, a 4ª APROVA; ver § v1.30).

**Deploy:** o fingerprint muda em `omie-financeiro` **e** `fin-cashflow-engine` (a A1 importa
`_shared/pagto-parcial.ts`; comportamento idêntico). Pacote com as duas edges, como no #4355.

## Re-foto no fim do ciclo (v1.29, 2026-12-02)

**Incidente.** A v1.26 estava no ar dentro da v1.27/v1.28, mas ainda não tinha rodado nenhum ciclo novo. Em 02/12 entre 03:32 e 03:36Z disparei à mão um ciclo novo de `sync_movimentacoes` (mesmo corpo do cron), uma empresa por vez. O que voltou:

| empresa | HTTP | re-foto CR (relidos / falhas / adiados) | re-foto CP | incremental |
|---|---|---|---|---|
| oben | 200 | 1 / 2 / 5 de 8 | 0 pedidos | ok, seguiu para a continuação |
| colacor | 200 | 1 / 2 / 8 de 11 | 0 / 0 / 3 de 3 | ok, seguiu para a continuação |
| colacor_sc | **500** | — | — | **morto aos 44 s**: `Consumo redundante detectado. Aguarde 48 segundos (REDUNDANT)` |

O `fin_sync_log` mostra 4 `rate_limits_hit` em cada uma das três empresas.

**Causa.** Cada título relido termina numa página vazia, e depois de uma vazia o Omie trava o método da conta por alguns segundos. A política espera `RESFRIAMENTO_POS_VAZIA_MS` (10 s) antes da próxima chamada, então cada título custa mais de 10 s e o orçamento de 40 s cobre uns 3. Quando a trava dura mais que isso, a recusa vira REDUNDANT, que lança. Na colacor_sc a recusa caiu na 1ª chamada do incremental, que vem logo depois da re-foto e usa o mesmo `ListarMovimentos`, e derrubou o sync de movimentos daquela empresa. Os testes não pegaram porque o Omie de mentira não modela a trava entre títulos.

**Correção (v1.29).**
- A re-foto roda na invocação que **fecha** o ciclo incremental (`r.complete === true`, sem backfill e sem `filtro_data_ate`), **depois** do incremental gravado e do `writeCursor`. O pior caso passa a ser a re-foto parar, nunca o incremental cair.
- O orçamento é o que sobra da invocação, sem o teto fixo de 40 s: só começa um título se restarem pelo menos `REFOTO_MARGEM_MS` (30 s). Nos últimos 10 dias, a invocação que fecha o ciclo usou mediana de 12 s (colacor), 18 s (oben) e 44 s (colacor_sc) dos 100 s.
- A **1ª falha encerra o passe**, e o resto conta em `adiados`, porque insistir dentro da trégua renova a trava e escala para bloqueio. Uma falha no CR também segura o CP, que usa o mesmo método. `sem_movimento` e `filtro_ignorado` não encerram o passe, porque não são recusa do Omie.

**Provas.**
- Deno: 10 testes da re-foto.
- Falsificação com controle verde no mesmo laço: 4 sabotagens vermelhas (falha do Omie não encerra, erro de gravação não encerra, `sem_movimento` ou filtro encerram, adiados não contados).
- Canária textual em `edge-money-path-invariants.test.ts`: a chamada fica depois de `syncMovimentacoes` e do `writeCursor`, sob `r.complete === true`. Duas sabotagens vermelhas (re-foto antes do incremental, sem a condição de ciclo fechado).

**Vazão até o prazo.** Os títulos com foto de 27/11 precisam ser relidos até o dia SP 04/12. Até lá são 6 fechamentos de ciclo por empresa (2 por dia em 02, 03 e 04/12), a 4–6 títulos cada se não houver recusa. A maior fila é a da colacor, com 14 títulos (11 CR e 3 CP). A medição de cada ciclo diz se coube. Se a 1ª falha cortar os passes cedo demais, a próxima alavanca é o resfriamento da re-foto, não insistir.

## Re-foto para no fim declarado (v1.30, 2026-12-02)

**Medido.** A v1.29 releu **0** títulos em seis passes seguidos (oben 05:00Z e 10:00Z, colacor 08:10Z, colacor_sc 08:40Z): o 1º título já falhava. O log da edge estava inacessível (PAT 401), então fiz um disparo controlado, só de leitura, de `ListarMovimentos {nCodTitulo}` contra o Omie da oben, fora de qualquer ciclo:
- **Paginação.** A p1 traz o próprio título (1 movimento) e a p2 traz as baixas. Nos 3 títulos lidos, `nPagina` é a página pedida, `nTotPaginas = 2` nas duas páginas, `nTotRegistros` é igual nas duas, a soma de `nRegistros` dá `nTotRegistros` e `nRegistros` é o tamanho da página. A nota da v1.26 dizia "nTotPaginas errado", mas a medição não confirma isso.
- **A página além do fim** volta HTTP 200 com os quatro `n*` em 0 e lista vazia.
- **A trava depois dessa vazia:** a chamada a +0,6 s, a +15 s e a +20 s é recusada com "Já existe uma requisição desse método" (Client-1880); a +30 s e a +61 s é aceita.

**Causa raiz.** O `respostaVazia` só reconhecia `total_de_registros`/`registros`. Para o `ListarMovimentos`, que declara `nTotRegistros`/`nRegistros`, o resfriamento pós-vazia **nunca foi armado**, nem na v1.29. Cada título terminava na vazia, e o título seguinte caía na trava. O 1º título também caía, porque o incremental que desce até a p1 termina na **sonda** do topo+1, que é uma vazia real. Em seguida, o retry de concorrência repetia o corpo idêntico, o que dava REDUNDANT e lançava.

**Correção (v1.30, PR #4401, sem migration, sem Publish).**
- `lerTitulo` para no **fim declarado** (`nPagina = nTotPaginas`) **sem pedir a vazia**, mas só aceita a declaração se ela for coerente em todas as páginas:
  - `nPagina` é a página pedida;
  - `nRegistros` é o tamanho da página;
  - `nTotPaginas` e `nTotRegistros` são inteiros ≥ 0 (número ou string) e iguais entre as páginas;
  - no fim, a soma dá `nTotRegistros`;
  - o filtro por título vale em cada movimento.

  Qualquer divergência conta como `contagem_divergente`, e nada é gravado. A p1 com zero explícito é `sem_movimento` e segue, porque o resfriamento já está armado. Uma vazia sem zero explícito, ou o Omie sem resposta, marcam `interrompido` e **encerram** o passe, e uma ótica interrompida segura a outra.
- `respostaVazia` passa a reconhecer `nTotRegistros`/`nRegistros` igual a 0, sempre com zero explícito (ausente não é zero).
- O resfriamento pós-vazia é **por método**: 35 s para o `ListarMovimentos` (teto medido de 30 s mais folga) e 10 s para os outros. Na `syncMovimentacoes`, um resfriamento que não cabe no budget vira pausa retomável, não throw.
- O budget é conferido **por página**, com reserva de 5 s, e uma página que não cabe adia este título e os seguintes (`SEM_TEMPO`). Uma opção ligada **só pela re-foto** (`cortarTentativaAposBudget`) impede que um retry comece depois do budget; ela não vale para o backfill, para não mudar a retomada dele. O teto fica em 100 + 30 s, abaixo dos 150 s do cron.
- `REFOTO_APOS_DIAS` cai de 2 para 1: a foto do dia D é relida em D+2, dentro da regra de 2 dias SP.
- A fila e a ótica que vai primeiro são **sorteadas** a cada passe (`crypto.getRandomValues`), para que um título problemático não bloqueie os outros.
- `relidos` só conta quando a linha da ótica, com aberto finito, **foi ao upsert**; caso contrário, conta `sem_foto_renovada`.
- `REFOTO_MARGEM_MS` cai de 30 s para 10 s, porque um título agora custa 2 chamadas sem espera.

O CLAUDE.md manda "paginar até a vazia + guard" porque o Omie sub-reporta `total_de_paginas`. Aqui a vazia é exatamente o que trava, então a troca é por uma declaração com coerência em todas as pernas, e qualquer dúvida não grava. A foto velha degrada para NULL pela regra de 7 dias, como antes.

**Provas.**
- Deno: 227 testes. O Omie de mentira tem a forma medida e cobre 10 casos fail-closed, um por perna da coerência, além de `SEM_TEMPO`, rotação, prazo D+2 e o `"00"`.
- Canária vitest da fiação no `index.ts` (`edge-money-path-invariants.test.ts`).
- Falsificação numa cópia, com controle verde na mesma invocação, nos dois locales (`C` e `pt_BR.UTF-8`): **22 de 22 sabotagens vermelhas** no módulo e **10 de 10** na canária.
- 6 gates de edge, lint, knip e vitest, todos com `exit 0`.
- **Codex, 4 rodadas.** A 1ª reprovou com 3 P1 (budget por página, prazo D+2, fila bloqueada). A 2ª reprovou com 3 (retry depois do budget, aliasing da rotação, CR bloqueando CP). A 3ª reprovou com 2: o corte genérico do retry quebrava a retomada do backfill, e por isso virou opção só da re-foto. A 4ª **APROVA**, sem regressão em `sync_all`, na conferência de saldo ou no backfill frente à main.

**Deploy (02/12).** Pacote pelo ledger (`pendencias:deploy`). O Passo 2 foi enviado ao Lovable às 12:45Z, que conferiu 28 de 28 hashes de `24ea9810` e não editou nenhum arquivo. A sonda devolveu `v1.30-refoto-fim-declarado` com a `fonte` igual ao mapa. O sensor do bot deu `SEM_EDICAO`.

**Medição (02/12, 14:50Z).**
- **1º passe completo (colacor, 13:30Z):** CR com 10 pedidos e 9 relidos (1 `filtro_ignorado`); CP com 3 pedidos e 3 relidos. Nenhum interrompido, nenhuma `contagem_divergente`, nenhum `sem_foto_renovada`. A v1.29 tinha relido 0 em seis passes.
- **colacor_sc, 14:40Z:** 1 título adiado por budget (`SEM_TEMPO`), sem falha.
- **`foto_velha = 0`** em todos os 5 runs de CP e CR desde o deploy (colacor, colacor_sc e oben).
- **Foto ≤ 2 dias SP: 41 de 50** títulos PAGTO PARCIAL. Por grupo: CP colacor 3/3, CR colacor 12/13, CR colacor_sc 3/4 e CR oben 23/30. Os 9 que faltam têm foto de 5 dias (um de 3). O passe da oben só roda quando a cadeia `*/10` fechar o ciclo (às 14:40Z ela estava na página 349).
- **Atestado:** 50 de 50, com 0 indeterminados.
- **Falta:** fechar os 50 antes do CP de 05/12 08:00Z. Ainda há os ciclos de 02/12 (fim da cadeia), 03/12 e 04/12. A medição seguinte confirma ou reabre o assunto.

## Parcela irmã (v1.33, 2026-12-03)

**Medição de 02/12 21:26Z:** 48 de 50 títulos com foto ≤ 2 dias SP. Por grupo: oben 30/30, CP colacor 3/3, CR colacor 12/13, CR colacor_sc 3/4.

Os dois que faltavam travaram por motivos diferentes:
- **CR colacor_sc `4016717813`:** adiado por budget. Deve ser relido nos ciclos seguintes.
- **CR colacor `4751581844`:** caiu em `filtro_ignorado` em **todo** passe (13:30Z e 19:20Z). A foto, de 27/11, venceria no CP de 05/12 08:00Z e o título iria para pago NULL.

**Causa.** Leitura read-only feita pelo founder em 03/12 no `ListarMovimentos {nCodTitulo: 4751581844}`, com 6 registros declarados em 2 páginas:
- A p1 trouxe o título (parcela 001/002, `nCodTitRepet` = ele mesmo) e a parcela **002/002**, com `nCodTitulo` `4751581845` e `nCodTitRepet` `4751581844`, ATRASADO.
- A p2 trouxe as 4 baixas do título.

A parcela 1 de um parcelamento usa o próprio código como `nCodTitRepet` do grupo, e o filtro casa o **grupo**.

**Correção.**
- `lerTitulo(…, { aceitarIrmas: true })`, só na re-foto, trata como irmã um movimento com outro `nCodTitulo` (inteiro positivo declarado) e `nCodTitRepet` igual ao código pedido.
- A irmã conta na conferência Σ = `nTotRegistros` e nunca é gravada.
- A mesma irmã repetida é divergente.
- É preciso pelo menos 1 linha do próprio título.
- Qualquer outro título continua `filtro_ignorado`.
- A **confirmação de ausência continua estrita**, como na v1.32: lá a irmã é prova de vida por empresa + chave, e descartá-la confirmaria a ausência de uma baixa viva (Codex P0). Canária: `edge-money-path-invariants`, "parcela irmã só na RE-FOTO".

**Codex, 2 rodadas.**
- A 1ª reprovou com 1 P0 (prova de vida na ausência), 2 P1 (`nCodTitulo` nulo ou vazio virava irmã; corrida entre páginas) e 1 P2 (irmã repetida). As correções estão acima.
- A 2ª **APROVA** e pede cobertura pelo chamador de produção, que é a canária acima.

**Resíduo aceito (P1).** Uma baixa trocada entre a p1 e a p2, preservando as contagens, pode renovar um aberto contradito pelas próprias baixas.
- O Codex reproduziu o caso na v1.30 e na v1.32 sem irmã: é uma corrida de toda leitura de 2 páginas, não desta mudança.
- A v1.33 só estende a exposição aos grupos antes recusados.
- A correção candidata é a âncora de `duvidaDaAncora` (líquido do título = Σ `nValPago`) também na re-foto. Ela muda o critério de todos os títulos e pode recusar títulos legítimos (juros/desconto), por isso fica para uma leva própria, com medição.

**Provas.**
- `test:edges` passou com 8 testes novos.
- Falsificação: 10 sabotagens, uma camada por vez, todas vermelhas, com controle verde antes e depois na mesma invocação.
- `edges:typecheck`, `edges:sintaxe`, `sonda:bump`, `sonda:fingerprint`, `lint` e vitest (18.110) terminaram com exit 0.

**Fechado (03/12 23:05Z).**
- **Deploy:** a v1.33 está no ar desde 13:28Z. O ledger marca `CONFERE`, e a v1.32 do #4417 subiu junto.
- **Re-foto:** o passe da colacor às 19:20Z releu o CR `4751581844` (1 relido, 5 linhas: o título e as 4 baixas, sem a irmã) e ficou com `filtro_ignorado = 0`.
- **Foto ≤ 2 dias SP: 50 de 50.** Por grupo: CP colacor 3/3, CR colacor 13/13, CR colacor_sc 4/4 e CR oben 30/30. A idade máxima é 1 dia.
- **`foto_velha = 0`** nos runs de CP e CR de 03/12 14:00–14:20Z, nas três empresas, todos com `resolvidos = titulos`.
- **Prazo:** o CP de 05/12 08:00Z passa com folga, e os ciclos de 04/12 ainda releem os títulos.
