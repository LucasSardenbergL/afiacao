# DRE v1.13 — mapa próprio por empresa e a linha `nao_resultado` (2026-11-22)

Desenho: `docs/superpowers/specs/2026-11-22-dre-fluxo-caixa-mapa-proprio-design.md`. Prova: `db/test-fin-dre-nao-resultado.sh` (47 asserts, C e pt_BR). Script: `db/2026-11-22-fin-dre-mapa-proprio.sql`.

## O que estava errado (medido em prod, 12m 2025-11..2026-10, competência)

- Só a colacor tinha mapa próprio. oben (65,6% do CP explícito, só CMV via `_default`) e colacor_sc (0,2%) viviam de heurística — e a heurística está **morta**: `categoria_descricao` é NULL em 100% dos títulos de CP, então todo código sem mapa caía em `despesas_operacionais`.
- oben: R$ 612k de **pagamento de empréstimo** e R$ 154k de parcelamento como despesa operacional; R$ 348k de impostos sobre venda (ICMS, PIS, COFINS, DIFAL) fora das deduções; IRPJ/CSLL (R$ 59k) como despesa operacional; aumento de capital como receita bruta.
- colacor_sc: folha do grupo (R$ 382k) e empréstimo como despesa operacional genérica; INSS/IRRF retidos contados por cima do salário bruto.

## Decisões

- **`nao_resultado` ≠ `fora_dre`.** `fora_dre` = composição PENDENTE (parcela de empréstimo/parcelamento mistura principal e juros; venda de bem sem valor contábil) ⇒ resultado provisório. `nao_resultado` = patrimonial DEFINITIVO (aporte, distribuição, imobilizado, empréstimo tomado, adiantamento de cliente, retenção já no bruto) ⇒ sai de todo subtotal SEM provisório. Usar `fora_dre` para patrimonial deixava a DRE provisória para sempre por motivo falso (achado Codex no desenho).
- **Mapa só das contas COM USO** (232 pares), por (empresa, código) — código Omie NÃO é global (2.01.99, 1.04.04, CSLL). Grupo ambíguo, slot `<Disponível>` e conta nunca usada ficam sem decisão (Codex: cobrir o plano inteiro dá falsa confiança).
- **Duas classificações independentes** (Claude por regra+exceção; Fable às cegas, sem ver o mapa vigente): 26 divergências nas contas usadas, quase todas adm×operacional sem efeito no resultado.
- **Toda linha respeita a direção do dinheiro** — o motor soma sem sinal (`totais[linha] += val`). Inverter sinal por natureza quebraria PE/orçamento (Codex P0), então devolução de compra (CR) vai para `outras_receitas` (margem bruta ~0,4% subestimada na oben), e código de uso misto CR/CP fica sem decisão nova.
- **Descrição guardada na decisão** (`notas`) e conferida na postcondição: código renomeado/reaproveitado no Omie aborta o apply.
- Mantidos sem decisão, de propósito (ambíguos da fase 2, exigem conciliação): colacor 2.03.78, 2.06.93, 2.06.94.

## Pendências registradas (não fabricadas)

- **Regime por competência:** a colacor foi do Simples até 2022; o motor fixa Presumido para todos os anos (rótulo e imposto teórico errados em 2020–2022; o realizado com DAS em `das` já fica certo).
- **Linha redutora de CMV** (devolução de compra) e sinal por natureza com contrato versionado da composição.
- **Extrato sem título na DRE** (tarifa/juros: colacor_sc ~R$ 80k) — exige reconciliação por identidade para não dobrar.
- **Rateio da folha OBEN↔SC na DRE** (input humano, `fin_custo_rateio`).
- `fin-suggest-mapping` sugere por código puro (1.02.99 = "Estorno" na colacor, "Entrada de Aplicação" na oben) — exigir descrição igual.
- `fin-valor-engine`: carga do Simples ignora ICMS fora do DAS. DRETab/CSV não mostram `outras_receitas`/`outras_despesas`.
- colacor_sc 1.04.04 "Empréstimos/Financiamentos" (R$ 259k em 24m) pode ser mútuo intercompany — se confirmado, cruzar com `fin_ic_matches`.

## Ordem de deploy

migration `20261122140000` → edges `omie-financeiro` v1.13 **e** `fin-suggest-mapping` v1.2 atestadas → `db:aplicar` do script (precondição confere as duas) → recálculo: competência de todos os anos em ordem cronológica, **depois** os dois regimes de novo (o imposto teórico lê o trimestre já persistido — Codex) → Publish.

## Deploy (2026-11-22, pela sessão)

- **Migration** `20261122140000` aplicada pelo conector (envelope: idempotente + transacional + postcondição; pré-voo psql-ro 🟢; `wt:preflight` 🟢). 2ª testemunha psql-ro: CHECK com `nao_resultado`, `_default` recusa, 0 linha de prova.
- **Edges** `omie-financeiro` v1.13 e `fin-suggest-mapping` v1.2 pelo MCP (colagem do `pendencias:prompt`, 22/22 hashes contra `fa9c2647d`, "No files were edited."). Sonda `db/2026-11-22-sonda-dre-v1.13-2edges.sql` (recibo #1321): **DEPLOY CONFIRMADO** nas duas. O `lovable-sensor-edicao` saiu 1 por SINAL na resposta (`edit_id`/`commit_sha`), mas o único commit do bot (`b72833eee`) só regenerou `types.ts` (colunas de NCG de outra entrega) — tolerado, nada a reverter.
- **Mapa** `db/2026-11-22-fin-dre-mapa-proprio.sql` (recibo #1323): psql-ro confere 232/232 pares, mapa 157 → 268 linhas, 121 notas com descrição.
- **Recálculo** em 3 passos (recibos #1324–#1327): competência de todos os anos com snapshot; competência de novo + caixa 2026 (o teórico lê o trimestre persistido); o caixa 2026 de colacor (57014) e oben (`WORKER_RESOURCE_LIMIT`) falhou FECHADO por carga com 13 requisições simultâneas e foi refeito um por vez — 200 nos dois. 139/139 snapshots regravados, todos com `detalhamento.nao_resultado`.
- **Publish SEGURADO:** `pendencias:deploy` sai 1 por `fin-cashflow-engine` v2.5 e `omie-sync` v1.16 (entregas de OUTRAS sessões, sem deploy) — publicar agora subiria o front delas sem o backend. O front desta entrega (rótulo no mapeamento, card do PE) só é cosmético sobre dados já corretos.

### Antes → depois (competência, 12m nov/25–out/26, R$ mil)

| Empresa | Resultado | Deduções | Despesa operacional | fora_dre | Provisório | Confiança alta |
|---|---|---|---|---|---|---|
| oben | 237 → **996** | 0 → 361 | 1.296 → 0 (adm 104, com 6, IRPJ/CSLL 59) | 0 → 766 | 0 → 12 meses | 1 → 0 |
| colacor_sc | −304 → **−277** | 0 → 2 | 463 → 0 (adm 434) | 0 → 26 | 0 → 2 meses | 0 → 10 |
| colacor | −141 → −141 | 238 → 238 | 54 → 54 | 382 → 372 | 12 → 12 | 0 → 0 |

⚠️ O salto da oben é o **principal + juros** de empréstimo (R$ 612k) e de parcelamento (R$ 154k) saindo da despesa: o lucro operacional agora está certo, mas os 12 meses ficam **provisórios** porque os juros dentro da parcela são despesa financeira que o Omie não separa. A captação registrada é quase nula (R$ 18,9k em 1.04.03) contra R$ 612k pagos — vale conciliar a dívida da oben (mútuo? antecipação não lançada?).

## Andamento das pendências técnicas (2026-11-28)

| # | Pendência | PR | Deploy | Evidência |
|---|---|---|---|---|
| 2 | Linha redutora de CMV + sinal por natureza + `composicao_cmv` versionada (`cmv-v1`) | #4302 | edge `omie-financeiro` **v1.17** · mapa `db/2026-11-27-fin-dre-cmv-redutora.sql` (recibo #1554) · recálculo `db/2026-11-28-dre-v1.17-recalculo-*.sql` · Publish | sonda `DEPLOY CONFIRMADO` (fonte `a18c0d00…`); 1.03.01 = `cmv` em colacor e oben; antes→depois abaixo |
| 3 | `fin-suggest-mapping` só sugere entre empresas com a mesma descrição | #4299 | edge **v1.3** | sonda `DEPLOY CONFIRMADO` (fonte `3bab9de0…`) |
| 4 | `fin-valor-engine`: carga do Simples = DAS + ICMS/ISS/IPI/PIS/COFINS pagos fora | #4298 | edge **v1.2** | sonda `DEPLOY CONFIRMADO` (fonte `a683b68b…`) |
| 5 | DRETab, CSV e comparativo mostram outras receitas/despesas e o resultado antes dos impostos | #4295 | Publish (só front) | Lovable publish `success` em `248ab2418` |
| 1 | Extrato sem título na DRE (Onda B): EXTP/EXTR entram pela `data_movimento` só com mapa EXATO, sem dobra contra título do mesmo lado (±5 d; ±60 d em receita/deduções/CMV) e abaixo do teto de R$ 1.000 em tarifa/rendimento (2.05.04 · 2.05.99 · 1.02.02); o resto fica em `detalhamento.extrato` + motivo de confiança | #4314 | edge `omie-financeiro` **v1.18** · mapa `db/2026-11-28-fin-dre-mapa-extrato-onda-b.sql` (15 pares, decisão do founder 2026-11-28; recibo db:aplicar #1571) · recálculo `db/2026-11-28-dre-v1.18-recalculo-passo{1..6}-*.sql` (recibos #1572–#1577, 13 chamadas HTTP 200) · sem Publish (não há front) | sonda `DEPLOY CONFIRMADO` (fonte `d4f0820f…`, 2026-11-28 ~16:58Z) · sensor Lovable `SEM_EDICAO` · 139/139 snapshots com `detalhamento.extrato.versao = extrato-v1` |
| 6 | CMV gerencial = Σ qtd faturada × CMC do mês (`cmv-gerencial-v1`), ao lado do CMV por compras; `cmc_snapshot.saldo` = `nSaldo` histórico | #4322 · #4325 | função+coluna `db/2026-11-28-fin-cmv-gerencial.sql` (recibo #1581) · edges `cmc-snapshot-backfill` **v1.1** + `omie-financeiro` **v1.20** · backfill `db/2026-11-28-cmc-snapshot-backfill-out26-saldo.sql` (#1589) · recálculo 2026 `db/2026-11-28-dre-v1.20-recalculo-*.sql` · Publish | sonda `DEPLOY CONFIRMADO` v1.20 (fonte `febbefd6…`, recibo #1587) e v1.1 (ledger); 41/41 snapshots 2026 com `cmv-gerencial-v1`, DRE por compras idêntica antes×depois; saldo de 15/09 ≠ 15/10 em 224 de 1.136 produtos; Publish `f1d27e20` no ar |
| 7 | Conferência de saldo do mês fechado: N1 Omie (`nSaldoAnterior` do ListarExtrato no 1º do mês e do seguinte) × espelho realizado (regra v1 da tela de extrato + transferência interna); N2 banco (extrato CONFERIDO ou saldo de referência) × Σ Omie das contas ligadas; tolerância R$ 0,01 (founder) | #4333 | tabela `fin_saldo_omie_leitura` (RLS, 1 escritor) + RPC `fin_conferencia_saldo_mes` `db/2026-11-28-fin-conferencia-saldo.sql` (recibo #1605) · edge `omie-financeiro` **v1.21** (`conferir_saldo_omie`) · leitura ago–out/26 `db/2026-11-28-conferencia-saldo-leitura-ago-out26.sql` (#1609) · card em `/financeiro/extrato-bancario` · Publish | sonda `DEPLOY CONFIRMADO` v1.21 (fonte `85378311…`, recibo #1608); 248 leituras, 0 falha; **N1 confere em 175 de 186 conta-mês** (colacor ago 35/35); N2 nasce `sem_extrato` (os 2 OFX de out/oben não estão conferidos); Publish `39f4835f` no ar |

### Item 6 — CMV gerencial = Σ qtd faturada × CMC do mês (2026-11-28)

- **Onde mora:** `fin_cmv_gerencial_mes(company, ano, mes)` (`db/2026-11-28-fin-cmv-gerencial.sql`, prova `db/test-fin-cmv-gerencial.sh`: 30 asserts + 11 falsificações com controle verde na mesma invocação, C e pt_BR) → edge `omie-financeiro` v1.19 grava `detalhamento.cmv_gerencial` (contrato `cmv-gerencial-v1`) com `margem_itens` = 1 − CMV ÷ venda dos MESMOS itens (nunca sobre a receita da DRE, que tem serviço e, no caixa, outra data). A coluna `cmv` (por compras) **não muda** e segue sendo a linha da DRE; a gerencial aparece no `DRETab` por empresa (consolidado não — somaria meses parciais).
- **Regras:** itens de `sales_orders` `faturado` não excluídos por `order_date_kpi` (data do PEDIDO ≈ data da nota: cobre 89–103% da receita da oben em 2026; na colacor 58–84%, o resto é serviço sem item) × CMC do `cmc_snapshot` do **dia 15** (oben = `vendas`, colacor = `colacor_vendas`; colacor_sc não se aplica). Baldes: `sem_quantidade` · `fora_giro` (`_fin_estoque_classe` — imobilizado tipo 08 / uso e consumo) · `fora_teto` (linha > R$ 200 mil) · `sem_cmc` · `incluido`. `valor` só com cobertura ≥ 95% da venda (arredondada a 4 casas antes do gate); abaixo, NULL e o parcial em `incluido.cmv`; itens todos a preço 0 ⇒ `sem_venda_valorada`.
- **Falha da RPC não derruba a DRE** (revisão adversarial): o laço de `calcular_dre` não isola empresa/mês, e o gerencial é REFERÊNCIA — erro ou resposta fora do contrato viram `valor` NULL com motivo `falha_leitura` (+ motivo de confiança), nunca número. O CMV por compras segue gravado.
- **Deploy medido (2026-11-28):** o pacote de deploy recusou a v1.19 — `db.rpc(FONTE_CMV_GERENCIAL, …)` por constante deixa o pré-flight de RPCs "INCOMPLETO" (exit 3); #4325 passou o nome literal (v1.20, mesmo comportamento). Backfill grade: oben 15/09 = 1.136 e 15/10 = 1.147 linhas, colacor 15/01 = 3.987, todas com `saldo` (HTTP 200 `ok:true`). **`nSaldo` é histórico:** 224 de 1.136 produtos mudam de saldo entre 15/09 e 15/10 (ex.: 31 → 912, hoje 862) e 183 diferem de `inventory_position` de hoje nas duas datas. O re-backfill de 15/09 mudou o CMV gerencial da oben em set/26 de R$ 184.013,87 (pré-voo) para R$ 186.087,39 — o Omie devolveu outro CMC para a mesma data; o snapshot é retrato do dia em que foi baixado, não imutável.
- **Competência 2026 depois do recálculo:** oben jan–out com valor (cobertura 98–100%, margem dos itens 48–53%; out/26 = R$ 179.012,72); colacor com valor em 8 de 10 meses — abr (93,1%) e mai (92,5%) ficam "—" por `cobertura_insuficiente`; nov sem snapshot nas duas. Anos anteriores a 2026 não foram recalculados (o `cmc_snapshot` começa em 2026-01-15): a tela mostra "recalcule", e recalcular só trocaria por "sem snapshot".
- **Item 7 — semântica medida, não suposta:** `nSaldoAnterior` com `dPeriodoInicial = dPeriodoFinal = D` é o saldo realizado ao fim de D−1. Prova: a variação Omie × espelho fecha no centavo em 175 de 186 conta-mês (ago–out/26, as 3 empresas; colacor ago 35/35). A data de crédito × pagamento NÃO explica as divergências: trocar a ordem do `COALESCE` dá o mesmo resultado, porque nas óticas `CONTA_CORRENTE_*` as duas datas coincidem.
- **Item 7 — as 11 divergências do N1** (o selo funcionando; investigar é o próximo passo): o maior valor é o Itaú da oben (set +R$ 31.677,31; ago +2.394,00; out +3.954,61 — o Omie sobe mais que o espelho). Depois vêm o Cheque da oben (set −1.350,10, out −1.265,00), o Itaú da colacor (out −451,80) e caixinhas e cartão de R$ 2 a R$ 100. No Itaú/oben de setembro há 2 BAXP sem data (R$ 23.100,28) fora do espelho, como na regra v1. Incluí-los PIORA a diferença, então não são a causa. Leitura × espelho em momentos diferentes também aparece como divergência: a tela mostra a data da leitura.
- **Item 7 — N2 nasce `sem_extrato`, nunca R$ 0:** só compara com extrato aceito E conferido que termine no último dia do mês, ou com o saldo de referência manual do dia. Os 2 OFX de out/oben estão aceitos mas não conferidos, e `banco_conta_ancora` está vazia.
- **Medido (pré-voo psql-ro do corpo):** oben 2026-09 R$ 184.013,87 (754 itens, 100%) vs CMV por compras R$ 219.555; oben 2026-02 R$ 117.499,77 (99,2%) vs R$ 242.063; colacor 2026-02 R$ 19.693,58 (99,6%); colacor 2026-05 cobertura 92,5% ⇒ NULL. Por compras oscila com o calendário de compra; o gerencial acompanha a venda (~50% na oben).
- **Snapshot oben 2026-10 ausente:** o cron `cmc-snapshot-backfill-mensal` (2 posts no mesmo job) gravou a colacor em 2026-11-02 04:01 e nada da oben; `net._http_response` já tinha expirado, causa não medida. Reposto por `db/2026-11-28-cmc-snapshot-backfill-out26-saldo.sql` (junto com colacor 2026-01, nunca gravado). Antes de 2026-01/02 não há snapshot: esses meses ficam `sem_snapshot_cmc` (backfill histórico em grade é passo à parte, ~1 min/mês/conta).
- **nSaldo:** a `cmc-snapshot-backfill` v1.1 grava o `nSaldo` da mesma `dDataPosicao` em `cmc_snapshot.saldo` (NULL nas linhas antigas). ⚠️ Só para produto com CMC > 0 (é a linha que a edge grava): não some estoque histórico por essa coluna sem tratar o catálogo sem CMC. Uso só depois da prova de que é histórico.
- **Registrado, fora do escopo:** `inventory_position` tem as 886 linhas `oben` repetidas como `vendas` (psql-ro 2026-11-28; mesma conta Omie em duas grafias) — quem somar estoque precisa escolher uma.

### Item 1 — decisão e medição (2026-11-28)

- **Fora por decisão:** oben 1.02.02 R$ 337.689,76 e colacor 1.01.99 "Receitas Diretas" R$ 139.519,33, ambos lançamentos únicos de 31/03/2025 no Itaú (cara de ajuste, não de receita) — o primeiro cai no teto, o segundo segue sem mapa. colacor 2.06.93 (R$ 3, sem nome) também.
- **Cauda que não é tarifa:** colacor 2.05.04 21 lanç. ≥ R$ 1k = R$ 150.577 (máx R$ 50k) · colacor_sc 2.05.04+2.05.99 R$ 179k (PIX de até R$ 18k em out–nov/26) · oben 2.05.04 R$ 34.515 ⇒ teto.
- **Códigos já mapeados entram com a v1.18, antes do script** (revisão adversarial, ≥2024): receita_bruta 241 lanç. R$ 204.897 (sc 1.01.02 Prestação de Serviços R$ 159k em 2026) · despesas_financeiras R$ 258.869 · cmv R$ 40.270 · deduções R$ 37.550. 29 EXTR de receita (R$ 15,4k) tinham título CR de mesmo valor a 6–60 dias ⇒ janela de dobra de 60 dias nas linhas de título.
- **Pendências registradas:** oben cheques devolvidos R$ 73,5k × reapresentados R$ 29,5k (~R$ 44k que não voltou segue baixado na DRE de caixa) · colacor sem extrato desde 2025-11-19 e oben desde 2026-09-28, com baixas até 2026-11-27 (mudança de prática no Omie, não falha do sync) · EXTR em `cmv` (colacor 1.03.01, R$ 28,9k em 2024) vai para `composicao_receitas` e o PE (`universoOperacional`) só fecha `composicao_despesas` contra `cmv` ⇒ PE do mês degrada para "inconsistente" (mesma classe do CR 1.03.01 desde a v1.17; tratar no item 8, que mexe no PE).

Registradas, **sem decisão** (founder): rateio da folha OBEN↔SC · colacor_sc 1.04.04 mútuo × empréstimo · oben R$ 612k de amortização sem captação · principal × juros.

Codex fechado até 02/12 (exit 75) ⇒ os PRs #4298, #4299 e #4302 levam `sem-codex:` e revisão adversarial por subagente (Caminho B). **Revisão Codex independente segue pendente** nos três.

### Item 1 — antes → depois do recálculo (Δ soma anual, R$; psql-ro 2026-11-28)

Antes = snapshots da v1.17 (nenhum com `extrato`); depois = v1.18 + mapa. `incluído`/`dobra`/`sem mapa`/`teto` = baldes de `detalhamento.extrato`
(valor absoluto; `incluído` conta também o que o mapa manda para `nao_resultado`/`fora_dre`). Dumps completos ficaram nas notas da sessão.

| empresa · regime · ano | Δ receita bruta | Δ desp. financeiras | Δ outras receitas | **Δ resultado** | incluído | dobra | sem mapa | teto |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| colacor · comp · 2023 | 0 | +67.179 | +3.607 | **−72.356** | 1.233.598 | 11.217 | 141 | 18.345 |
| colacor · comp · 2024 | +1.631 | +39.462 | +525 | **−16.858** | 567.140 | 30.172 | 0 | 100.062 |
| colacor · comp · 2025 | +2.073 | +68.805 | +823 | **−72.784** | 376.946 | 20.036 | 139.519 | 40.515 |
| colacor · 2026 (comp e caixa) | 0 | 0 | 0 | **0** | 0 | 0 | 0 | 0 |
| oben · comp · 2024 | +5.571 | +8.612 | +3.535 | **−8.251** | 161.844 | 16.862 | 0 | 2.497 |
| oben · comp · 2025 | +4.898 | +14.801 | +2.443 | **−34.803** | 112.924 | 14.332 | 0 | 369.708 |
| oben · 2026 (comp e caixa) | 0 | +243 | 0 | **−248** | 248 | 1.462 | 0 | 0 |
| colacor_sc · comp · 2024 | 0 | +83 | 0 | **−119** | 132 | 0 | 0 | 0 |
| colacor_sc · comp · 2025 | 0 | +2.277 | 0 | **−16.226** | 16.229 | 0 | 0 | 21.162 |
| colacor_sc · comp · 2026 | +163.796 | +2.774 | +2 | **+144.247** | 202.459 | 7.576 | 0 | 158.299 |
| colacor_sc · caixa · 2026 (set–nov) | +163.796 | +2.774 | +2 | **+144.465** | 202.230 | 7.576 | 0 | 158.299 |

Leitura:
- O grosso é o que a revisão adversarial já tinha antecipado: códigos JÁ mapeados passaram a contar no extrato — tarifas/juros
  (2.05.04/2.05.98) baixam o resultado da colacor (2023–2025) e da oben; e na colacor_sc 2026 a receita de serviço recebida por
  extrato sem CR (1.01.02, R$ 159k + revenda R$ 12k) SOBE o resultado em ~R$ 144k. Vale o founder confirmar que essa receita não tem título CR em outra data (a dobra só olha ±60 d).
- O que ficou fora segue visível: oben 2025 teto R$ 369,7k (inclui o lançamento único de R$ 337.689,76); colacor 2025 sem mapa
  R$ 139,5k (1.01.99, lançamento único de 31/03/2025); colacor_sc 2026 teto R$ 158,3k (PIX ≥ R$ 1.000 em tarifa/despesa bancária).
- colacor 2026 não muda: sem extrato desde 2025-11-19.
- Meses com confiança alterada (motivo de extrato pendente): colacor 34, oben 15, colacor_sc 16.

### Item 2 — antes → depois do recálculo (soma anual, R$)

Anos fechados: o CMV cai e as outras receitas caem o mesmo valor (= `composicao_cmv.devolucoes_compra`), o lucro bruto e o resultado operacional sobem esse valor, e o **resultado antes dos impostos não muda**.

| empresa · regime · ano | Δ CMV | Δ outras receitas | Δ lucro bruto = Δ res. operacional | Δ res. antes dos impostos |
|---|---:|---:|---:|---:|
| colacor · competência · 2023 | −101.619,34 | −101.619,34 | +101.619,34 | 0,00 |
| colacor · competência · 2024 | −59.058,35 | −59.058,35 | +59.058,35 | 0,00 |
| colacor · competência · 2025 | −4.296,00 | −4.296,00 | +4.296,00 | 0,00 |
| colacor · competência · 2026 | −533,51 | −533,51 | +1.375,01 | +841,50 ¹ |
| colacor · caixa · 2026 | 0,00 | 0,00 | +1.397,83 | +1.397,83 ¹ |
| oben · competência · 2024 | −2.729,16 | −2.729,16 | +2.729,16 | 0,00 |
| oben · competência · 2025 | −7.861,70 | −7.861,70 | +7.861,70 | 0,00 |
| oben · competência · 2026 | −9.951,82 | −9.951,82 | +10.150,72 | +198,90 ¹ |
| oben · caixa · 2026 | −548,83 | −548,83 | +31.326,64 | +30.777,81 ¹ |

¹ Em 2026 o "antes" era o snapshot do cron de 27/11 15:30; até o recálculo o sync atualizou 1.040 CR e 2.274 CP de 2026 nas duas empresas. A diferença além do mapa é **dado novo**, não efeito da v1.17 — a prova do efeito está nos anos fechados. Caixa só tem snapshot em 2026 (série não estendida). colacor_sc não foi recalculada (mapa inalterado; o sinal não muda número publicado — medido no #4302).

### Achado para a DFC (vindo da sessão-mãe)

BAXP caiu de 195 (jun/26) para 96 (out) e 1 (nov), e TRAP está ~0 desde jul: a DFC recente **subestima as saídas**. Não é efeito desta leva — registrar e medir antes de usar a DFC de jul/26 em diante.
