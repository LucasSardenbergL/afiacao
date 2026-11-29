# NCG: folha e tributos 0 afirmados — fonte vazia (engine v2.6)

**Incidente (25/11/2026):** o 1º snapshot medido da `fin-cashflow-engine` v2.5 (10:00–10:10 UTC, 3 empresas × 3 cenários) gravou `ncg_folha_30d = 0` e `ncg_tributos_a_pagar = 0` em `fin_projecao_snapshots`. Não era NULL: era um zero afirmado. O card "Como a NCG se forma" (PR #4170) mostrou isso fielmente.

## Causa raiz (psql-ro, só contagens)

| Fonte que `calcularNCG` lê | Estado nas 3 empresas |
|---|---|
| tributos = CP aberto com `categoria_codigo LIKE '3.99%'` | **0 linhas** (o prefixo não existe no plano Omie do grupo) |
| folha = `fin_eventos_recorrentes` (`is_folha`) | **0 linhas** |
| folha = CP de `fin_config_cashflow.folha_categorias_codigos` na janela de 30 d | **config vazia** |

O plano real (`fin_categorias`, igual nas 3) tem **2.03 Despesas com Pessoal** e **2.06 Impostos e Taxas**, com títulos abertos: 2.06 nas 3 empresas e 2.03 sobretudo na colacor_sc, onde vive a folha do grupo. Esses títulos caíam em `cp_fornecedor`. O **total** da NCG estava certo; a **composição** é que estava errada, com o 0 nascendo de um filtro que nunca casa. É o `Number(null) === 0` em forma de filtro.

## O que a v2.6 faz (só medida)

`NCG.fontes = { folha, tributos }`: a parcela só é medida se a regra achar obrigação **aberta** (ou, na folha, um recorrente). Histórico pago não atesta a janela (achado Codex). Fonte vazia → `colunasComposicaoNcg` grava as **6** `ncg_*` NULL, porque o CHECK `fin_projecao_snapshots_ncg_composicao_coerencia_ck` não aceita só a parcela NULL. `ncg`, PCO, semanas, saldos e `saldo_tesouraria` ficam **idênticos** à v2.5. Efeito esperado em prod: a composição das 3 empresas passa a "não medida" até a fonte ser trocada.

## Desenho descartado: reclassificar por família 2.03/2.06

A v1 deste PR lia tributos de `2.06*` e folha de `2.03*`. O Codex reprovou (5 achados P1):

1. **Dupla contagem:** uma categoria configurada como folha e também em 2.06 entrava duas vezes no PCO.
2. **Histórico como atestado:** um único 2.03 pago "media" folha 0.
3. **Exceções nas famílias:** na colacor, 2.03.76 é distribuição de lucros. 2.06.94 é ICMS-ST de fornecedor e 2.06.98 é licença ambiental. ISS, IPTU e IPVA ficam em 2.04.
4. **Janela sem limite inferior:** folha vencida havia 120 d entrava em `folha_30d`, e o recorrente ignora a vigência (`fim`).
5. **A4:** `saldo_tesouraria` alimenta `financiar_ja` × `financiar_condicional`, e a resposta ao vivo segue com `folha_30d = 0` mesmo quando o snapshot diz "não medido".

## v2.7 — a fonte passa a ser o mapa por empresa + código (26/11)

A pendência abaixo foi resolvida com o founder em 26/11 e com evidência de prod (psql-ro, só contagens). Lógica em `supabase/functions/fin-cashflow-engine/ncg-folha-tributos.ts`. A edge lê `fin_categoria_fluxo_mapping` (linhas `op_pessoal`, `op_impostos`, `op_impostos_lucro`) por `exigirLeitura`, e falha de leitura **lança**.

| Parcela | Regra v2.7 | Por quê |
|---|---|---|
| tributos a pagar | CP aberto de `op_impostos` + `op_impostos_lucro`, sem janela | decisão 1. Parcelamento fica em `cp_fornecedor`, então o total não muda |
| folha 30d | CP aberto de `op_pessoal` com vencimento em [hoje − 30, hoje + 30], mais o recorrente **vigente** (max) | decisão 2. Limite inferior abaixo |
| fonte da folha | colacor_sc: ≥ 1 título na janela ou recorrente. colacor e oben: zero **medido** se o mapa tem código de pessoal | decisão 3: a folha é centralizada |
| fonte dos tributos | ≥ 1 título aberto classificado | regra da v2.6 (histórico pago não atesta) |
| não atesta | título aberto com código de 2.03 (folha) ou 2.04/2.06 (tributos) **ausente** do mapa da empresa, ou folha sem vencimento → parcela não medida + motivo | achados Codex v2.7: o mapa foi semeado com códigos que já tiveram caixa, e o plano tem 22–28 códigos por empresa nessas famílias fora dele (0 com título aberto em 26/11) |

**Limite inferior de 30 dias.** Na colacor_sc foram pagos 393 títulos de folha em 18 meses. O p99 de atraso é 11 d e o máximo 19 d: nenhum foi pago com mais de 30 dias. Título de folha vencido há mais de 30 dias não tem precedente de pagamento. Ele **fica em `cp_fornecedor`** (o total da NCG não muda) e entra como motivo em `confianca_dados.motivos`, com a contagem.

**Os 5 P1 do desenho por família:**

1. Dupla contagem: cada título cai em um balde só (adiantamento > tributo > folha na janela > fornecedor), e o mapa é UNIQUE(company, código). Teste "nada conta duas vezes": PCO = Σ CP aberto não-adiantamento.
2. Histórico pago: tributo continua exigindo título aberto. Na folha, o zero só é afirmado onde ela não é paga (decisão 3).
3. Exceções nas famílias: o mapa é curado (2.03.76, 2.06.94 e 2.06.98 não estão em pessoal/impostos; ISS, IPTU e IPVA 2.04.* estão em `op_impostos`).
4. Janela sem limite inferior: agora há [−30, +30], e o recorrente só conta com **ocorrência** em [hoje, hoje + 30], pela mesma expansão da projeção semanal (`recorrente.ts`).
5. A4: veja os achados abaixo.

**INSS/IRRF retidos não duplicam o salário.** Cada título de CP é um desembolso distinto: a guia é paga à parte do líquido. Em 26/11, na colacor_sc, havia 0 títulos abertos de INSS/IRRF. Na oben havia 2, vencidos há mais de 60 d, que ficam em `cp_fornecedor`.

**Achado para o founder (contagens):** desde 2026-07, os títulos de folha da colacor_sc deixaram de ser baixados no Omie. Antes de 2026-04 havia 0 abertos por mês. Depois foram 10, 13, 16, 20 e 26 abertos por mês (jul–nov), e nenhum dos abertos vencidos tem movimento financeiro (os pagos têm 100%). Duas leituras são possíveis, atraso real ou baixa não lançada, e só o financeiro sabe qual vale. Isso decide se os títulos vencidos há mais de 30 d são dívida ou lixo de cadastro.

**Efeito esperado em prod:** a composição volta a ser medida nas 3 empresas, e o total `ncg` fica idêntico, porque não há recorrente de folha em prod. `saldo_tesouraria` (saldo − folha_30d) passa a descontar a folha medida da colacor_sc, e a A4 (`financiar_ja` × `financiar_condicional`) lê esse número. A resposta ao vivo leva `ncg.fontes` e o motivo "Folha … sem fonte" em `confianca_dados.motivos` quando a fonte está vazia. O `NcgDecomposicao.tsx` ainda mostra 0 nesse caso, e isso continua fora (front).

**Codex (v2.7, `codex-async.sh` high):** sem P0. Estes achados foram corrigidos no mesmo PR:

- **P1** mapa incompleto atestava (folha/tributos medidos com código fora do mapa);
- **P1** folha sem vencimento virava zero medido na oben;
- **P2** recorrente vigente sem ocorrência na janela;
- **P2** corpo nulo e página cheia aceitos como mapa;
- **P2** o PostgREST falso ignorava a empresa.

O **P1 residual da A4** ficou fora. A A4 não lê `ncg.fontes` e, com folha sem fonte, ainda decide `financiar_ja` com confiança alta. É outra edge (`fin-next-best-action`), e a v2.7 deixa a fonte vazia rara.

**Falsificação** (26/11, `ncg-folha-tributos_test.ts` + `ncg-composicao_test.ts`). O controle ficou verde antes e depois, na mesma invocação, e cada sabotagem foi obrigada a casar exatamente 1 vez. Foram **17 sabotagens, 17 vermelhas**:

- sem limite inferior
- fronteira superior exclusiva
- sem centralização
- centralização sem exigir pessoal no mapa
- parcelamento como tributo
- recorrente sem ocorrência
- tributo contado duas vezes
- tributo medido por histórico pago
- motivo da folha velha omitido
- mapa incompleto não acusa folha
- mapa incompleto não acusa tributos
- 2.04 fora das famílias
- folha sem vencimento medida
- mapa sem filtro de empresa
- corpo malformado aceito
- truncamento aceito
- mapa lido sem `exigirLeitura`

A última ficou **verde** na 1ª rodada: a checagem "não é lista" também lançava, então a camada era inalcançada. O teste do timeout passou a exigir a SQLSTATE, que só `exigirLeitura` propaga.

## Pendência original (resolvida na v2.7)


A fonte certa é o mapa curado por empresa e código `fin_categoria_fluxo_mapping`: `op_pessoal`, `op_impostos`, `op_impostos_lucro`, `op_impostos_parcelamento`. Antes de ligá-lo, é preciso decidir:

- se parcelamento e IRPJ/CSLL entram em "tributos a pagar";
- se a reserva de folha da tesouraria inclui atrasados;
- se INSS/IRRF retidos duplicam o salário bruto em CP aberto;
- se colacor e oben têm folha própria ou centralizada na colacor_sc.

Também está fora deste PR a resposta ao vivo, que ainda devolve `folha_30d = 0` quando a fonte está vazia (consumida por `NcgDecomposicao.tsx` e pela A4).

## Fora de escopo da v2.7, fechado (27/11)

- **A4 v1.2** (`fin-next-best-action`): `caixaDaA1` passou a ler `ncg.fontes.folha`, porque o `saldo_tesouraria` da A1 é `saldo_cc − folha_30d`.
  - Com `false` (folha sem fonte), o saldo está superestimado. O caixa da empresa fica com confiança **baixa**, leva o haircut de 50% e ganha um motivo. Pela regra de `montarFilaAcoes`, só o caixa de confiança alta decide, então `crescer` cai em `falta_dado` e não vai para `financiar_ja`.
  - Com o campo ausente ou inválido (A1 anterior à v2.6), o desconto não é atestado: confiança **média**, sem haircut. É o mesmo padrão do `saldo_inicial`.
  - Os tributos não entram no `saldo_tesouraria`, então não mexem no caixa da A4.
  - Fonte em `src/lib/financeiro/next-best-action-helpers.ts`, com espelho verbatim em `fila.ts`.
  - Falsificação: 5 sabotagens, uma camada por vez, com controle verde antes e depois nos dois locales (`C` e `pt_BR.UTF-8`). Resultado: 5/5 vermelhas.
- **`NcgDecomposicao.tsx`:** com `fontes.x === false`, a barra da parcela some (`null`, não R$ 0), o rótulo passa a dizer "(sem fonte)" e o card de PCO vira "⚠ Parcial — sem fonte: …". O motivo já chegava em `confianca_dados.motivos`.
- **`src/lib/financeiro/ncg-helpers.ts` removido** (ainda com a regra `3.99`). Só o próprio teste o importava.
- **Ficam com o founder, não com código:** tirar o parcelamento da NCG, que muda o total, e saber por que os títulos de folha da colacor_sc não são baixados no Omie desde julho.
- **Revisão adversarial** (subagente independente; o Codex ficou sem cota até 02/12, exit 79): **sem P0**. Neste PR também entraram a marca "NCG parcial" no card da NCG e os testes de folha sem fonte com saldo datado, de valor não-booleano e de `montarFilaAcoes` no vitest.
- **`fin-funding` v1.4 (28/11), o antigo P1 confirmado e fechado em parte.** Os saldos semanais da A1 só têm a folha se houver título de pessoal ou recorrente de folha. Sem `ncg.fontes.folha === true`, o `fin-funding` decidia "sobra" no escuro.
  - Agora "sobra" vira `falta_dado` com a flag `folha_sem_fonte`. O "gap" segue decidido, porque a folha só o aprofundaria e lá a comparação é custo × custo por título. A confiança cai para baixa.
  - É fail-closed: `fontes` ausente conta como sem fonte. A edge expõe `folha_sem_fonte` no topo, e a tela troca "sem gap" por "gap não medido" e mostra um banner.
  - O helper e a edge têm paridade vigiada (`funding-helpers.test.ts`), e o mutcheck pega 23/23.
  - Revisão: Caminho B (subagente independente; o Codex sem cota até 02/12, exit 75). Sem P0.
- **A1 v2.9 + `fin-funding` v1.5 (28/11): folha por semana — fecha o P1 da janela de 30 dias.** `fontes.folha = true` atestava a **janela de 30 dias da NCG**, não as 13 semanas. Na `colacor_sc` (contagens em prod, 28/11), a folha aberta rareia depois de 30 dias e `fin_eventos_recorrentes` está vazio: as semanas 5 a 13 saíam sem folha com `true`.
  - A A1 calcula `ncg.folha_coberta_ate` (`folha-cobertura.ts`) pelo **tamanho** da folha do mês: Σ `valor_documento` dos títulos de pessoal do mapa (qualquer status) + recorrentes de folha. Referência = mediana dos 6 meses fechados (≥ 3 com folha). Mês coberto se chega a **60%** dela; a cobertura vai do mês corrente até o fim do último mês coberto em sequência. Cada semana ganha `folha_coberta` (fim ≤ cobertura). Fonte da janela não atestada ou sem referência → nada coberto; empresa fora da central → horizonte todo.
  - A 1ª versão (corrente de "existe pagamento a cada ≤ 35 dias") foi **derrubada pela medição em prod antes do PR**: a `colacor_sc` tem 1 título de pessoal por mês até jul/2027, que cobriria as 13 semanas. Razão mês/mediana em prod (28/11): meses fechados 0,72–1,26; nov e dez 0,83; jan 0,43; fev em diante 0 → cobertura até 31/12 (5 de 13 semanas).
  - Semana descoberta com a janela atestada vira motivo de confiança da A1 (contagem).
  - O `fin-funding` trata como "folha sem fonte" o título cuja sobra depende de semana descoberta (semanas com início ≤ vencimento), rebaixa a confiança e expõe `folha_semanas_descobertas`; a tela mostra banner e "gap não medido". Fail-closed: semana sem o campo (A1 < v2.9) = descoberta → **deploy da A1 ANTES do `fin-funding`**.
  - A reserva do `fin-funding` (burn × dias) passa a usar só as semanas cobertas (`semanasDoBurn`): com as descobertas, a régua saía baixa e um título em semana coberta virava "sobra" (achado da revisão). A tela das 13 semanas marca cada semana sem folha.
  - Revisão: Caminho B (subagente independente; Codex sem cota até 02/12). Ela confirmou o P0 da 1ª versão (já derrubada pela medição) e trouxe o P1 da reserva, consertado.
  - Os P2 desta revisão foram fechados na A1 v2.10 + A4 v1.3 (abaixo).
- **A1 v2.10 + A4 v1.3 (28/11): os P2 da cobertura por semana.**
  - **Alertas:** `dias_cobertura` (alerta `cobertura_baixa` e reserva da A4) sai do burn só das semanas cobertas (`semanasDoBurn`, o mesmo do `fin-funding`); nenhuma coberta → todas, como antes. Sem `caixa_negativo` na janela, semana descoberta nela abre `caixa_nao_atestado` (aviso, contagem de semanas, sem R$), escopado em `TIPOS_AVALIADOS` e marcado pelo saldo datado.
  - **Valor nulo:** a leitura de CP guarda `valor_documento_ausente`; na cobertura, mês de referência com título de pessoal de valor desconhecido sai da mediana (a soma seria piso e baixaria a régua). No horizonte o piso só descobre o mês.
  - **Fora do mapa:** código de pessoal fora do mapa só derruba `fontes.folha` se puder cair na janela (vencimento em [hoje−30, hoje+30] ou sem vencimento). Fora dela, conta em `fora_do_mapa.folha_fora_da_janela` com motivo; a cobertura não o conta (o mês fica menor: conservador). Título de folha **sem vencimento** no mapa segue derrubando o `true` (não há como posicioná-lo) — aceito.
  - **A4:** a A1 expõe `ncg.folha_30d_coberta` (a cobertura chega a hoje+30). Com `fontes.folha = true` e `folha_30d_coberta = false`, o caixa da A4 cai para baixa com haircut (o saldo_tesouraria descontou só parte da folha); ausente (A1 < v2.10) → média. Ordem de deploy: A1 antes da A4 (`deploy-ordem.json`).
- **P2 aceitos:** folha vencida há mais de 30 dias fica em `cp_fornecedor` com `fontes.folha = true` (por desenho, com motivo). O `caixa_livre` do `fin-funding` e o snapshot gravam o saldo sem o rótulo de confiança.
- **A1 v2.11 + `fin-valor-engine` v1.3 (28/11): o parcelamento de impostos SAI da NCG.** Decisão delegada pelo founder ao Fable: dívida fiscal renegociada (vencimentos até 2031) não é passivo do ciclo operacional; dentro do PCO ela fazia dívida parecer prazo de fornecedor e baixava a NCG. Medição de prod (28/11, razões): peso no total da NCG de 6% na colacor e 27% na oben; colacor_sc sem parcelamento.
  - `op_impostos_parcelamento` vira `parcelamento_tributario` (saldo, títulos, vencidos, até 12 m, `medido`), fora do PCO. A NCG sobe exatamente esse valor; o card da NCG mostra o bloco "Parcelamento de impostos — dívida, fora da NCG".
  - Snapshot: coluna nova `passivo_parcelamento_tributario` (migration `20261128204952`, aplicada pelo `db:aplicar` antes do merge, recibo #1607). NULL = regra antiga ou não medido (mapa sem a linha, ou código de impostos fora dele); 0 = medido.
  - ROIC incremental: com o atual na regra nova e o −12m na antiga, compara a NCG atual menos o parcelamento (exatamente a NCG na regra antiga) — sem isso o delta de capital levava o parcelamento como crescimento. Resposta: `incremental.base_ajustada_parcelamento`.
  - **Decisão registrada:** a liquidez operacional líquida também sobe o parcelamento (o mesmo conceito: não é operacional), inclusive as parcelas vencidas; o alerta `ncg_deficit` não muda (NCG − LOL = −saldo). **Aceito:** valor fora de faixa (teto 1e10) grava NULL.
  - Fora desta entrega: somar o parcelamento na tela de endividamento (lê só `fin_dividas`, vazia em prod) e os 3 títulos `PAGTO PARCIAL` fora de `OPEN_TITLE_STATUSES`.
  - Revisão: Caminho B (subagente independente; Codex sem cota até 02/12). Sem P0. P1 da ordem migration → edges resolvido aplicando a migration antes do merge; P2 do 0 fabricado sem a linha no mapa consertado (`medido`).

## A1 v2.12 — títulos 'PAGTO PARCIAL' pelo aberto do Omie (29/11/2026)

- **Furo:** o Omie marca o título pago em parte como `PAGTO PARCIAL`, mas o `ListarContas*` não manda o valor pago; o sync grava `valor_recebido`/`valor_pago` = 0 e o `saldo` (coluna gerada) sai cheio. O status ficava fora de `OPEN_TITLE_STATUSES` de propósito, e por isso o título sumia da projeção e da NCG. Em 28/11: 48 CR + 3 CP; em proporção do aberto, ~17% do CR da colacor_sc, ~6% da oben, ~2% da colacor; ~1% do CP da colacor.
- **Fonte do aberto:** `fin_movimentacoes`, linhas da ótica de título (`CONTA_A_RECEBER`/`CONTA_A_PAGAR`): `resumo_val_aberto` é o estado do título **no momento da leitura** (`resumo_lido_em`), não do movimento. Prova (revisão Caminho B): 99,6% das fotos de títulos liquidados relidas depois da baixa mostram aberto 0; nos 51 parciais, pago + aberto = documento.
- **Regra:** a foto lida por último (desempate: movimento mais recente) vira saldo e o título entra como `PARCIAL`. Fica **fora** e é contado em `pagto_parcial` + motivo de confiança quando: não há foto, a foto tem mais de 7 dias (dia de SP), ou o aberto está fora de (0, documento). Aberto ≈ documento num parcial é contradição (estorno não refletido), então nunca entra pelo saldo cheio. Leitura com erro lança.
- **Risco residual aceito:** um 2º pagamento parcial ainda não relido pelo sync deixa a foto com o aberto anterior por até 7 dias.
- **Fora (consciente):** `src/lib/financeiro/titulo-status.ts` e as telas que leem CR direto (aging, régua, NBA) continuam ignorando `PAGTO PARCIAL`. O `cr_aberto` da A1 passa a ser maior que o total dessas telas. Consertar na origem (sync gravar o pago parcial) mexe no `omie-financeiro`, na DRE e na trava de crédito, e fica para uma entrega própria.
- Falsificação: 14 sabotagens, uma camada por vez, todas vermelhas nos locales `C` e `pt_BR.UTF-8`, com controle verde antes e depois.
