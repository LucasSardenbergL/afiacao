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

## No ar (2026-12-01)

- #4376 mergeado 16:32Z. Pacote `07070d0751ff` (27/27 sha256 conferidos pelo Lovable, `No files were edited`) →
  sonda request 9255: **DEPLOY CONFIRMADO** `v1.25-dre-caixa-por-baixa`.
- Recálculo dos 25 snapshots: colacor_sc 9258, oben 9259 → 200. Colacor com 12 meses numa chamada (9260) →
  **546 `WORKER_RESOURCE_LIMIT`** depois de gravar jan–out; nov–dez de novo (9264) → 200. 25/25 em v1.25.
- A foto "antes" (v1.24) foi reconstruída das próprias respostas HTTP da 1ª rodada (`net._http_response`
  9191–9193 trazem os snapshots inteiros) — o arquivo local se perdeu com o reinício da sessão.

## Medido (v1.25 − v1.24, mesmos 25 snapshots, % do caixa do mês)

| Empresa | Receita no ano | Despesa no ano | Meses que mais mudam |
|---|---|---|---|
| oben | +0,78% | −0,36% | dez −10,6% (2 liquidados com 63%/39% já recebidos antes), abr +6,4%, mai −4,1%, jul +3,4% |
| colacor | +0,03% | 0,00% | dez +39,8% (base de 1 dia: 4 baixas bancárias de 01/12 cuja data na ótica do título é nov), out −2,4% |
| colacor_sc | +0,18% | 0,00% | out/nov +0,2% |

Contadores (`caixa_por_baixa`): oben set 23 títulos por baixa (4 parciais), out 21 (5 parciais); parciais
fora sempre por `sem_baixa_datada`/`pago_nao_atestado` (colacor: os 8 de 2020).

### Regressão achada na medição → v1.27

Despesa da oben −1,7% (set) e −0,9% (out): 2 CP por mês, **PAGO com 1 baixa** identificada, ótica do título
LIQUIDADA (aberto 0), soma da baixa < líquido (31,7% e 92,2% do documento). O resto foi pago numa baixa SEM
`nCodBaixa`. A regra da 2ª revisão ("1 baixa não conciliada → por baixa") punha só o observado: perda
permanente, não atraso — CC e ótica chegam no MESMO `ListarMovimentos`, então ótica liquidada ⇒ não há baixa
por vir. **v1.27:** 1 baixa com a ótica liquidada volta ao caminho de antes (documento); por baixa só quando a
ótica NÃO diz liquidado (o atraso que a revisão queria cobrir). Em ≥ 2 baixas o caso "ótica liquidada e soma
< líquido" não existe (medido: 0 de 1.205). Testes C3e; sabotagens S8/S8b/S8c.

### No ar v1.27 e medição final (2026-12-01)

- #4380 mergeado; pacote combinado com o #4377 (sessão da refoto, v1.26 dentro): `omie-financeiro` + `fin-cashflow-engine`,
  52/52 sha256, `No files were edited`. Sonda 9306/9307: **DEPLOY CONFIRMADO** nas duas
  (`v1.27-caixa-uma-baixa-liquidada`; `fin-cashflow-engine` v2.13 com a fonte nova).
- Recálculo dos 25 snapshots: 9308 (colacor_sc), 9309 (oben), 9310 + 9311 (colacor em 2 lotes de 6 meses) → todos 200;
  25/25 com o motor v1.27.
- **v1.27 − v1.24**: receita igual à da v1.25 (oben +0,78% no ano, colacor +0,03%, colacor_sc +0,18%); **despesa 0,00% em
  todos os meses das 3 empresas** — a perda de set/out da oben (−1,7%/−0,9%) sumiu.
- Base v1.24 = respostas HTTP 9191–9193 (snapshots inteiros no corpo). `net._http_response` expira em horas: quem
  quiser refazer esta conta depois precisa de outra base.

### 3ª revisão (Fable, independente, sobre a v1.27 em prod) → v1.28

Veredito "não bloqueia"; nenhum P1. Ação por achado:

- **P2-1 (corrigido na v1.28):** parcial bancária num mês congelado + resto quitado FORA do caixa (COMP/DEV/MAN de
  valor 0, ou baixa sem `nCodBaixa`) num mês POSTERIOR. O título fica com 1 baixa e ótica liquidada, e a regra da
  v1.27 o mandava ao caminho de antes, que põe o documento INTEIRO no mês da quitação: dobra a parcial. Regra
  nova: se o mês da data derivada é posterior ao da baixa bancária, a baixa fica no mês dela e o resto
  (documento − baixa) vai para o mês da quitação, com a ressalva `resto_quitado_fora_do_caixa`. Mesmo mês ou
  anterior → caminho de antes. Alcance medido: 77 títulos na história, 6 com quitação nos últimos 13 meses.
  Teste C3f; sabotagens S15–S17.
- **P3-1 (corrigido):** o C6 não mordia os filtros da leitura. Agora tem ruído que só um filtro exclui (tipo,
  categoria, empresa, valor 0, sem `nCodBaixa`); sabotagens S10–S14.
- **P2-2 (pendência, classe pré-existente):** baixa que chega (ou é lida) depois de o mês dela congelar nunca entra
  naquele mês, e na liquidação conta como "anterior" — some. Antes da v1.25 o mesmo acontecia com o título inteiro;
  aqui a classe se estende à parte parcial. Medido pelo `created_at` das baixas criadas desde 14/10: colacor 9/243,
  colacor_sc 6/115, oben 21/797 com data em mês já congelado (2,5%–7,4% do valor). Mitigação possível: o cron
  recalcular mais meses de caixa, ou um sensor de mês congelado defasado — decisão separada.
- **P2-3 (pendência, já registrada abaixo):** custo do "recalcular ano"; o Fable acrescenta que `fin_movimentacoes`
  não tem índice em `omie_codigo_lancamento` (cada lote de 150 varre a empresa: 60 ms, 4,7 mil buffers).
- **P3-2 (aceito):** sync de movimentos paginado entre execuções pode deixar 1 baixa + ótica liquidada por uma rodada;
  autocorrige enquanto o mês está na janela do cron.

### No ar v1.28 (2026-12-01, noite)

- #4385 mergeado; pacote `8956501847e5` (só `omie-financeiro`). Sonda 9661: `v1.28-caixa-quitacao-posterior`, fonte
  `dc918195…` = a do mapa → **DEPLOY CONFIRMADO**.
- Recálculo dos 25 snapshots: 9665 (colacor_sc), 9666 (oben), 9667 + 9668 (colacor, 2 lotes) → todos 200; 25/25 com
  o motor v1.28.
- **Regra nova (`resto_quitado_fora_do_caixa`) pegou 3 títulos:** colacor jun, oben abr, oben out — de −0,3% a
  +0,6% no mês.
- **v1.28 − v1.24 no ano:** receita oben +0,77%, colacor −0,01%, colacor_sc +0,18%; despesa 0,00% nas 3 empresas.
- Colacor dez −42% e nov +1,6% contra a v1.27 é **dado novo, não regra**. Entre os dois recálculos o sync releu 498
  versões da ótica de CR da colacor. As 4 baixas bancárias de 01/12, antes "liquidação não conciliada", ficaram
  conciliadas e voltaram ao caminho de antes, na data do título (nov). É a virada de mês da CC (+1 dia útil)
  resolvendo como desenhado.

### 4ª revisão (Fable, independente, sobre a v1.28 em prod)

Nenhum P1/P2. Conferiu os 4 invariantes no código e em prod (psql-ro): plano por título independe do mês
avaliado; teto acumulado = documento em todo ramo `por_baixa`; datas comparadas como string `YYYY-MM-DD`.

- **P3-1 (corrigido, só teste):** nenhum teste passava `baixaDerivada` não vazia ao leitor — trocar o repasse
  por `null` (ou errar a chave) voltava a dobra da v1.27 com a suíte verde (conferido: a suíte antiga passa
  com a sabotagem). Teste C6c; sabotagens `null`, `get(c + 1)` e "primeiro valor do mapa" vermelhas em
  `LC_ALL=C` e `pt_BR.UTF-8`, controle verde na mesma invocação. Limite: a escolha `baixaMapCR`/`CP` em
  `index.ts` continua sem teste (só leitura de código).
- **P3-2 (aceito):** a ressalva `resto_quitado_fora_do_caixa` também marca títulos cujo banco cobriu o
  documento inteiro (68 de 73 no ramo, plano `{mesCC: doc, mesDerivado: 0}`): valor certo, contador inflado.
- **P3-3 (aceito):** com 2+ baixas e resto fora do caixa, o título fica não conciliado e o resto não entra —
  subconta, nunca dobra (2 títulos em 2026, falta R$ 0).

### Risco aberto: limite de recurso no "recalcular ano"

A v1.25 lê, por mês, todos os PAGTO PARCIAL e as baixas do universo — custo por mês maior que a v1.24 (a mesma
chamada de 12 meses da colacor passou na v1.24, 9193, e estourou na v1.25, 9260). O cron de caixa pede 1 mês por
chamada (sem risco). O botão `calcular_dre_year` (`src/hooks/useFinanceiro.ts:376`) pede 12 meses × 2 regimes
numa chamada só: na colacor, pode estourar a partir de agora. Mitigação: ler parciais/baixas UMA vez por
chamada (cache por empresa/lado entre meses) — follow-up. Uso medido (`fin_sync_log`): `calcular_dre_year` 7 vezes
na história, nenhuma nos últimos 120 dias — pendência, não bloqueio. Recálculo manual: até ~10 meses por chamada.
