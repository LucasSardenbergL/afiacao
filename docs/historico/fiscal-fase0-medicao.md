# Auditoria Fiscal e de Margem — Fase 0 (medição)

Programa: [spec](../superpowers/specs/2026-12-12-auditoria-fiscal-margem-design.md) · [plano](../superpowers/plans/2026-12-12-auditoria-fiscal-margem.md).
Escopo da fase: só medir. Só Oben, só NF-e de venda, nada escrito no Omie, sem API paga, sem LLM no cálculo, sem
migration, sem edge. Todo número abaixo vem de uma consulta versionada no repo, rodada com `exit 0`.

## PR0.1 — Cobertura do espelho contra denominador independente (2026-12-12)

**Pergunta:** `venda_items_history` (OBEN, alimentada pela edge `omie-sync-vendas-items` via `ListarNF`) tem todas as
NF-e de venda do período? Só com cobertura ≥ 95% o espelho serve de base para a auditoria.

**Denominador independente:** `fin_contas_receber` da Oben (módulo financeiro do Omie, `ListarContasReceber`: outro
endpoint, outro sync, outro writer). Toda NF de venda que gera título tem ≥ 1 parcela com `numero_documento_fiscal`.
Não é o SPED (que o banco não tem). É a melhor fonte independente disponível. **Limites:** NF sem título
(bonificação, remessa, pagamento antecipado) fica fora do denominador. Título renegociado pode mudar de data.
Título apagado no Omie (`ausente_omie_desde`) fica fora.

**Chave = só o número da NF.** O cliente do título não serve de chave: título cedido ou antecipado troca o cliente.
Medido: na 1ª tentativa, com chave (número, cliente), a cobertura deu 61,9%. 1.384 NFs casavam no número, na data e
no valor e divergiam só no cliente. As séries 001 e 004 não colidem na janela (coluna `ambiguas_serie` = 0).
**Título CANCELADO sai do denominador**, porque NF cancelada mantém o título com `status_titulo = 'CANCELADO'`. Na 2ª
tentativa, sem esse filtro, sobravam 160 números "faltantes" que nem o `ListarNF` de hoje devolve. A amostra mostrou
que eram títulos cancelados (`VENR`) e lançamentos manuais (`MANR`).

**Consulta:** [`db/2026-12-12-fiscal-fase0-cobertura-nf-venda-oben.sql`](../../db/2026-12-12-fiscal-fase0-cobertura-nf-venda-oben.sql)
(`psql-ro -q -v ON_ERROR_STOP=1 -f …`, marcador `COBERTURA_FIM_OK`, `rc=0` em 2026-12-12).

| Mês | NFs no CR | No espelho | % chave | Valor CR (R$) | % valor |
|---|---:|---:|---:|---:|---:|
| 2025-10 (desde 21) | 150 | 149 | 99,3 | 181.962 | 99,3 |
| 2025-11 | 322 | 322 | 100,0 | 355.976 | 100,0 |
| 2025-12 | 223 | 222 | 99,6 | 248.118 | 96,9 |
| 2026-01 | 281 | 279 | 99,3 | 349.394 | 97,7 |
| 2026-02 | 249 | 248 | 99,6 | 244.039 | 96,8 |
| 2026-03 | 335 | 334 | 99,7 | 362.225 | 96,2 |
| 2026-04 | 287 | 285 | 99,3 | 334.861 | 98,1 |
| **2026-05** | 255 | 193 | **75,7** | 291.921 | **75,1** |

> **Re-medido em 2026-12-13, depois do backfill de maio:** 2026-05 passou a **254 de 255 (99,6% por chave, 95,1% por
> valor)** e o total a **99,3% / 98,0%**. A tabela acima é a fotografia de 2026-12-12; os números novos estão na seção
> [Re-medição depois do backfill](#re-medição-depois-do-backfill-2026-12-13).
| 2026-06 | 276 | 275 | 99,6 | 352.917 | 96,9 |
| 2026-07 | 293 | 288 | 98,3 | 321.294 | 96,5 |
| 2026-08 | 297 | 297 | 100,0 | 368.061 | 100,0 |
| 2026-09 | 327 | 325 | 99,4 | 368.759 | 99,9 |
| 2026-10 | 297 | 291 | 98,0 | 391.852 | 97,9 |
| 2026-11 | 251 | 249 | 99,2 | 372.715 | 98,4 |
| 2026-12 (até 11) | 149 | 148 | 99,3 | 172.332 | 99,7 |
| **Total** | **3.992** | **3.905** | **97,8** | **4.716.425** | **96,7** |

**Terceira coluna: o `ListarNF` de hoje** (mesma API, não é independente; serve para separar defeito do sync de
defeito da API). A listagem completa da janela foi feita com `bun scripts/fiscal-fase0-omie-nfe.ts listar 21/10/2025
11/12/2026` (4.122 NFs, `FIM_OK`, `rc=0`) e cruzada offline com `bun scripts/fiscal-fase0-cruzar-listarnf.ts <dir>`
(`TRI_FIM_OK`, `rc=0`). Só venda normal (`finNFe=1`, 4.099 NFs; ficaram fora 13 de ajuste, 6 complementares e 4
devoluções):

| Mês | NFs `ListarNF` | No espelho | % chave | % vNF |
|---|---:|---:|---:|---:|
| 2025-10 … 2026-04 (cada mês) | 149–337 | — | ≥ 99,6 | ≥ 98,8 |
| **2026-05** | 257 | 196 | **76,3** | **79,7** |
| 2026-06 … 2026-12 (cada mês) | 158–337 | — | ≥ 99,3 | ≥ 99,9 |
| **Total** | **4.099** | **4.031** | **98,3** | **98,6** (R$ 4,66 mi de R$ 4,73 mi) |

O `vProd` somado do espelho bate com o `vProd` da NF em 100% das NFs casadas. Em 201 NFs o nº de linhas difere,
porque a edge consolida SKU repetido (ver defeito 1 abaixo).

**Onde estão os faltantes.** Não estão espalhados: concentram-se em **dias inteiros sem nenhuma NF no espelho**:
2026-05-11 (12 faltantes), 05-15 (5), 05-18 (16), 05-19 (21) e 05-20 (7) têm **zero** NFs no espelho.

**Causa: o sync, não a API.** O `ListarNF` de hoje devolve 38 NFs em 18–19/05/2026, contra 0 no espelho. A edge roda
com janela móvel de 180 dias e pula as chaves já gravadas. Um dia perdido numa execução que falhou só volta se outra
execução cobrir o mesmo dia. Esses dias de maio já saíram da janela de 180 dias, então **nunca mais serão refeitos**
sem um backfill explícito.

**Veredito do PR0.1:** no total, **97,8% por chave e 96,7% por valor** contra o CR. Fora de maio, todo mês fica
≥ 98,0% por chave e ≥ 96,2% por valor. **Maio/2026 fica em 75,7%** ⇒ o critério do sinal (≥ 95% por mês contra
denominador independente) **não passa enquanto maio não for refeito**. O conserto é estreito: backfill dos 5 dias de
maio, mais os defeitos 3 e 4 abaixo. Fica **fora desta sessão**. A quantidade item a item não tem denominador
independente no banco e é medida no PR0.2 contra o XML autorizado.

**Sentido inverso (informativo).** 118 NFs do espelho não têm título no CR: 94 com CFOP 6102, 23 com 5102 e 1 com
6108 (R$ 142 mil em `vProd`). É esperado para venda à vista ou antecipada. Fica para o PR0.3 olhar se há padrão.

**Defeitos do espelho achados de passagem** (registrados para o conserto do sync, não corrigidos aqui):
1. Quando o mesmo SKU aparece em duas linhas da NF, a edge soma quantidade e valor numa linha só
   (`UNIQUE (nfe_chave_acesso, sku_codigo_omie)`), mas o `raw_data` guarda só o `prod` da 1ª linha. Os tributos
   (`vICMS`, `vIBS`, …) da 2ª linha somem do `raw_data`, e somar tributo pelo `raw_data` subestima.
2. O cabeçalho da NF (`total.ICMSTot`: `vNF`, `vST`, `vDesc`, `vFrete`) vem no `ListarNF` e é descartado. Só o item
   é gravado.

## PR0.2 — pré-registro da amostra (fixado ANTES de olhar qualquer XML da amostra)

Fixado e commitado neste PR para que a amostra não seja escolhida depois de ver o resultado.

- **Universo:** NFs válidas (não canceladas) do `ListarNF` de 2025-10-21 a 2026-12-11, presentes no espelho.
- **Estrato:** CFOP dominante da NF × família (NCM de 4 dígitos) do item de maior `vProd`. Famílias nomeadas: 3208,
  3814, 3214, 3506. O resto entra em "outras".
- **N = 100 NFs:** CFOPs raros (6108, 6202, 5101: 9 NFs) entram por censo. 5102 recebe 46 e 6102 recebe 45, repartidos
  entre as famílias em proporção ao nº de NFs, com mínimo de 4 por família.
- **Seleção determinística:** dentro do estrato, ordem de `md5(chave || 'fiscal-fase0')`, pegando as primeiras.
- **Mais 10 NFs faltantes** do espelho (dias de maio, mesma ordem md5), só para confirmar o PR0.1 contra o XML.
- **O que se mede por NF (XML × `ListarNF`/espelho):** CST/CSOSN, `vBCST`/`vICMSST`/`vICMSSTRet`, UF do destinatário
  e de entrega, `indFinal`, `indIEDest`, `idDest`, `vNF` × soma do espelho, nº de itens e `qCom` × quantidade do espelho.
- **Limiar de recorrência (fixado agora):** um padrão candidato a problema é **recorrente** se aparece em **≥ 5 NFs
  da amostra** (≥ 5%). Padrão = mesmo cenário (NCM4 × UF destino × `indIEDest` × CFOP) com tratamento divergente
  (CST ou ST diferente no mesmo cenário), ou divergência espelho × XML que distorce margem ou tributo. Quem diz se o
  problema é **acionável** é o revisor fiscal. Sem revisor, o achado fica como **candidato**.

## PR0.2 — Amostra do XML autorizado (`ObterNfe`) × `ListarNF`/espelho (2026-12-12)

**Execução:** seleção conforme o pré-registro acima, com a ordem md5 sobre o universo de venda normal (`finNFe=1`).
XML de cada NF via `bun scripts/fiscal-fase0-omie-nfe.ts xml <nIdNF…>` (`FIM_OK`, `rc=0`), analisado offline com
`bun scripts/fiscal-fase0-analisar-xml.ts <dir>` (`XML_FIM_OK`, `rc=0`).

**Desvio do pré-registro (declarado):** o censo de CFOP raro deu **5 NFs, não 9**. As 4 NFs com CFOP 6202
(devolução de compra) têm `finNFe≠1` e saem do escopo de venda normal. Por isso a amostra do espelho ficou com 96 NFs,
e não 100, mais as 10 faltantes de maio. Os demais estratos seguiram a alocação prevista: 5102 com 17/8/6/6/9 e 6102
com 15/8/6/6/10 (famílias 3208/3814/3214/3506/outras). O limiar de recorrência não mudou.

**Resultado (104 NFs com XML; 2 sem XML, ver abaixo):**

| O que se mediu | Resultado |
|---|---|
| CST/CSOSN dos itens | **CST 00 em 100%** (227 de 227 itens). Nenhum CSOSN (emitente com CRT 3). |
| ST destacada (`vBCST`, `vICMSST`) | **0 itens** e 0 NFs com `vST>0` |
| ST retida antes (`vICMSSTRet`, `vBCSTRet`) | **0 itens**. Não há CST 60 na amostra |
| Contexto de destino (do XML) | 47 NFs MA contribuinte · 45 MG contribuinte · 7 MG consumidor final não contribuinte · 2 SP e 1 SC consumidor final não contribuinte · 2 MA consumidor final contribuinte |
| DIFAL (`vICMSUFDest>0`) | 3 NFs: exatamente as 3 interestaduais para não contribuinte (coerente) |
| UF de entrega ≠ UF do destinatário | 3 NFs |
| IBS/CBS destacado | 89 de 104 NFs. R$ 39,96 de IBS e R$ 359,61 de CBS sobre R$ 105,8 mil de vNF: destaque de teste de 2026, **não é custo** |
| Tratamento divergente no mesmo cenário (NCM4 × UF × `indIEDest` × CFOP) | **0 de 39 cenários** |
| Quantidade espelho × `qCom` do XML (agregada por SKU) | **201 de 201 iguais**. `vProd` 201 de 201 igual |
| Tributo de SKU repetido no `raw_data` | 2 casos em que o `vICMS` do `raw_data` é só o da 1ª linha (confirma o defeito 1 do PR0.1) |
| `vNF ≠ vProd` | 17 de 94 NFs, **todas por desconto** (2,47% do `vProd` da amostra). O desconto está no `raw_data->'prod'->>'vDesc'` (R$ 73 mil em 1.110 itens do espelho), mas `valor_total` é o `vProd` **bruto** |
| 10 faltantes de maio | **10 de 10 existem** como NF autorizada (R$ 13,3 mil de vNF): confirma o PR0.1 |

**Duas NFs sem XML, e o achado que elas abriram.** Para 2 NFs da amostra (7083 e 7525), o `ObterNfe` responde
"documento de inutilização" (`cCodStatus 1015`). Mesmo assim, o `ListarNF` as lista como NF válida e o espelho as conta
como venda (R$ 5,4 mil). Nenhuma das duas tem título no CR. Rodei a mesma sonda nas **106 NFs do espelho sem título no
CR** que o `ListarNF` ainda lista: **33 são números inutilizados** (R$ 30,6 mil de vNF, de dez/2025 a dez/2026, 11 só
em jan/2026). Somadas às 44 canceladas do PR0.1, o espelho tem **~77 NFs (≈ R$ 84 mil, ~1,8% do valor) que não são
venda**. As outras 73 sem título são NF autorizada, 67 delas para contribuinte do MA, sem parcela no financeiro. Isso
fica para o PR0.3.

**Conclusão: a ingestão fiscal precisa guardar o XML?** **Sim, os campos do XML. O XML inteiro, como cópia
recuperável.**
1. CST/CSOSN, ST retida, `indFinal`, `indIEDest`, `idDest`, UF de destino e de entrega e os totais do cabeçalho
   **só existem no XML** (o espelho não tem nenhum deles, e o `ListarNF` não traz CST nem `indIEDest`). Sem eles,
   nenhum detector da fase 1 roda.
2. O `ObterNfe` é também o **único filtro que separa NF autorizada de número inutilizado** que o `ListarNF` lista
   como válido. A ingestão tem de gravar o status do documento, e não só a presença na listagem.
3. Guardar o XML inteiro (ou o seu hash mais os campos extraídos) permite re-extrair quando o detector mudar, sem
   depender de a Omie continuar servindo o documento.

**Hipótese exploratória H2 (aguarda o revisor fiscal; não cumpre a recorrência pré-registrada, que pedia divergência no mesmo cenário):** **CST 00 sem nenhuma ST, nem
destacada nem retida, em 100% da amostra**, incluindo tintas e vernizes (NCM 3208: 36 itens para MG e 32 para MA),
massas (3214) e solventes/thinners (3814), em venda a contribuinte em MG e no MA. É uniforme (104 de 104 NFs), por isso **não** é "tratamento divergente". Seria **acionável** se, e só se, esses NCMs estiverem sujeitos a ST na operação: em MG, a
saída interna depois de entrada com ST retida; no MA, a remessa interestadual a contribuinte por protocolo ou convênio.
Nesse caso a Oben pode estar debitando ICMS próprio onde caberia CST 60 (ICMS pago em duplicidade) ou deixando de reter
a ST do MA. Se não estiverem, o tratamento está conforme e a amostra não tem problema fiscal recorrente. **Quem decide
é o contador ou revisor fiscal** (🧭 pendente). Não há julgamento legal neste documento.

## PR0.3 — Relatório exploratório (SQL versionado), entregue ao revisor fiscal (2026-12-12)

**Consulta:** [`db/2026-12-12-fiscal-fase0-relatorio-exploratorio-oben.sql`](../../db/2026-12-12-fiscal-fase0-relatorio-exploratorio-oben.sql)
(`psql-ro -q -v ON_ERROR_STOP=1 -f …`, marcador `RELATORIO_FIM_OK`, `rc=0`). Base: 8.867 itens, 4.085 NFs, R$ 4,80 mi de
`vProd` bruto (R$ 73 mil de desconto), de 2025-10-21 a 2026-12-11. Inclui as ~77 NFs que não são venda (PR0.1/PR0.2),
porque o espelho não sabe quais são: viés de ~1,8% do valor. `vICMS` existe em 8.845 itens e CMC > 0 em 8.762
(98,7% do valor). Toda margem abaixo é só sobre os itens com CMC.

**Pareto.** 594 SKUs: **23 fazem 50%** da receita líquida, 87 fazem 80% e 213 fazem 95%. Os cenários
(CFOP × NCM4 × origem) mais pesados são tinta/verniz 3208 interna (28,7%) e interestadual (18,5%), seguidos de
solvente 3814 interno (6,4%) e interestadual (5,1%), cola 3506, massa 3214 e lixa 6805.

**Hipótese H1 — ICMS de 31% na venda interna de solventes (exploratória: nasceu olhando os dados).** 649 itens com CFOP 5102 têm
`pICMS = 31` (R$ 322 mil de `vProd`), contra 18% em 4.674 itens das outras famílias. São **31 SKUs** de thinner,
diluente PU/nitro (NCM 3814.00.90) e retardador (2915.39.99), nos 14 meses inteiros, e o XML autorizado confirma
(item 3814 com `vICMS/vProd ≈ 30%` no teste do parser). Exposição **contrafactual** se o correto fosse 18%:
**R$ 41,8 mil no período** (`Σ vICMS − 0,18 × vBC`, consulta 11 do relatório). Isso bate com a margem: a família 3814 tem **16,2%** de margem
aproximada e 22,7% de tributo sobre a receita, contra 34,9% e 16,3% da tinta 3208. **Não sei se 31% está errado.** MG
pode ter alíquota majorada para esses solventes. É a 1ª pergunta ao contador (PR0.4), e ele decide se é acionável.

**Observação — alíquota interna em operação interestadual (pequena).** CFOP 6102 com `pICMS = 18` em 47
itens (R$ 33,6 mil) e `pICMS = 31` em 5 itens (R$ 1,3 mil). Interestadual a contribuinte usaria 7% ou 12%, e 4% para
importado (421 itens com 4%, coerente se a origem for importada). Depende da amostra de XML para saber se o
destinatário é não contribuinte.

**ST:** `vBCST` e `pMVAST` são zero em 100% e não existe chave `vICMSST`/`vST` no `raw_data`. Combinado com o PR0.2
(CST 00 em 100%, sem ST retida), **a Oben não opera ST na venda**. Se isso é certo ou errado, é pergunta ao contador.

**DIFAL:** só 5 NFs (R$ 635 de ICMS da UF de destino). Coerente com 3/3 na amostra. Não há dinheiro aqui.

**IBS/CBS 2026:** alíquotas de teste 0,1% (IBS) e 0,9% (CBS) em ~99% dos itens desde jan/2026, cerca de R$ 300 de
IBS e R$ 2,6 mil de CBS por mês. É destaque, não custo (e não entra no vNF).

**Variantes de chave:** `vIBS`/`vIbsUf` (7.326), `vCbs` (7.339), `pAliqIBSUf`/`pAliqCbs` (7.341), `vBCIbsCbs`
(7.340). A grafia difere da documentação da Omie (`vIbs`, `pAliqIBSUF`). Não existe chave de IPI de valor (`vIPI`),
nem `vICMSST`. O extrator da fase 1 tem de casar sem diferenciar maiúsculas e contar as chaves que não reconhecer.

**CMC:** 105 itens com `nCMCUnitario = 0` (R$ 64 mil, sentinela "sem movimento", fora da margem). **`nCMCTotal` não
é unitário × quantidade** em 7.196 itens, e é zero com unitário positivo em 950. Por isso a margem usa
`nCMCUnitario × quantidade` e **`nCMCTotal` não deve ser usado** até a semântica dele ser documentada (PR0.4).

**NFs sem título.** 3 clientes interestaduais (CFOP 6102) concentram 93 NFs (R$ 116 mil) sem parcela no CR. Parte delas é número
inutilizado (PR0.2). O resto é questão do financeiro, não fiscal: registrado, fora do escopo.

## PR0.4 — Referência mínima do contador + o que o CMC do Omie embute de tributo (2026-12-12)

### (a) Template para o contador

[`db/2026-12-12-fiscal-fase0-referencia-contador-oben.sql`](../../db/2026-12-12-fiscal-fase0-referencia-contador-oben.sql)
gera, com `--csv`, a planilha das **30 operações do Pareto** (CFOP × NCM de 8 dígitos × origem × alíquota de ICMS
aplicada; `REFERENCIA_FIM_OK`, `rc=0`). Juntas, cobrem **85,1% da receita líquida** de 14 meses. Cada linha traz o que
se aplica hoje (alíquota, CST 00, sem ST, destino típico, produto de exemplo e receita) e **colunas em branco** para o
contador: CST esperado, alíquota, ST sim/não, MVA ou base, redução de base, FCP, fundamento legal e observação.
Gerar e enviar é com o founder. A planilha preenchida volta como fixture da fase 1 (é o gabarito do 1º detector).

**Rodada 1, às cegas (exigida pela revisão do Codex):** antes de mandar, apague as colunas `picms_aplicado`,
`cst_aplicado` e `st_aplicada`. O contador preenche o esperado só a partir de CFOP, NCM, origem, destino típico e
produto, sem ver o que se aplica hoje nem o impacto. Só na rodada 2 o gabarito é comparado com o aplicado.

**Perguntas abertas que acompanham a planilha (sem valor aplicado nem impacto):**
1. Qual é a alíquota de ICMS na venda interna em MG de thinner, diluente e retardador (NCM 3814.00.90 e 2915.39.99),
   e qual o fundamento?
2. Para tintas, vernizes, massas, colas e solventes (NCM 3208, 3214, 3506 e 3814), há substituição tributária na
   venda interna em MG e na venda interestadual a contribuinte do MA? Qual CST se espera em cada caso?
3. Venda interestadual (CFOP 6102): em que situações se aplica a alíquota interna?
4. Qual é o regime de apuração de PIS/COFINS da Oben, e o crédito de ICMS das entradas é aproveitado integralmente?
5. (Fora da fase, prazo 31/12/2026) Há crédito presumido de CBS sobre o estoque na transição para a Oben? A citação do
   Codex (LC 214/2025, art. 381, e decreto regulamentador) **não foi verificada**.

### (b) O que o CMC do Omie embute de tributo (medido)

**Fonte:** `ConsultarRecebimento` (NF de entrada) nos 40 recebimentos mais recentes da Oben, com
`bun scripts/fiscal-fase0-omie-nfe.ts receb <nIdReceb…>` (`FIM_OK`, `rc=0`; 39 encontrados, 1 apagado no Omie, 374
itens). Cada item traz `itensCustoEstoque`, a configuração do que entra no custo médio:

| Configuração por item (`itensCustoEstoque`) | Itens |
|---|---:|
| ICMS=S · IPI=S · ICMS-ST=N · PIS=S · COFINS=S · frete=N | 361 |
| ICMS=S · IPI=S · **ICMS-ST=S** · PIS=S · COFINS=S · frete=N | 11 |
| tudo N | 2 |

O nome da flag não diz se "S" **soma** o tributo ao custo ou **desconta** o crédito. Para descobrir, comparei a
mediana do `nCMCUnitario` do espelho, nas vendas até 45 dias depois da compra, com o custo de compra por unidade de
estoque (`(vTotalItem − vDesconto) / nQtdeRecebida`), em 233 pares SKU × compra (CFOP 2102):

| Compra | n | p25 | **mediana CMC ÷ custo de compra** | p75 |
|---|---:|---:|---:|---:|
| ICMS 12% | 189 | 1,004 | **1,022** | 1,027 |
| ICMS 4% (importado) | 8 | 1,000 | 1,034 | 1,049 |
| ICMS 12% + ST na entrada | 7 | 0,963 | 0,963 | 1,032 |

Se o Omie descontasse os créditos de ICMS e de PIS/COFINS (9,25%), a razão seria ~0,79 (12%) ou ~0,87 (4%). Ela é
**~1,02**. Leitura:
- **O CMC é o preço de compra cheio, mais ~2%** (IPI ou rateio). **O crédito de ICMS da entrada (CST 00, com crédito)
  está dentro do CMC.** A Oben aproveita esse crédito na apuração, mas o custo médio não o desconta.
- **PIS/COFINS:** no regime cumulativo (item 4) não há crédito, então estar no custo é correto.
- **ST na entrada:** compõe o custo quando `cICMSSTCusto=S` (11 itens, 17 com ST). Na venda não há ST destacada.
- 26 pares sem alíquota de ICMS deram razão ~40: é conversão de unidade de compra × estoque. Ficaram fora.

**Status: HIPÓTESE, não conclusão (revisão do Codex, achados 5, 6 e 9).** A razão compara um custo **médio** com a
compra **marginal**. Saldo antigo, frete, IPI, unidade e preço em alta podem produzir ~1,02 sem que o crédito esteja
no custo. Os 189 pares vêm de 106 SKUs em 20 recebimentos, quase todos do mesmo fornecedor. Para confirmar: reconstruir
o custo antes e depois de cada entrada em SKUs com saldo anterior zero, ou ver a memória de cálculo do CMC no Omie.
**Não descontar o crédito de ICMS de nenhuma margem com base só nesta medida.**

**Se a hipótese se confirmar, consequência para a fase 2:** uma margem calculada como receita − ICMS de saída −
PIS − COFINS − CMC **cobra o ICMS duas vezes**: o débito na saída e o crédito embutido no CMC. Em compra com 12%, a
margem sai subestimada em ~12% do custo. **Isso não é perda fiscal, é erro de medida**, e é exatamente o que a
alíquota única de 15% do `get_regua_preco` mistura. Antes de qualquer detector de "margem perdida", o custo teria de
ser CMC − crédito de ICMS da entrada. O `nCMCTotal` não serve para isso (PR0.3: não é unitário × quantidade).

## Veredito do SINAL da Fase 0 (2026-12-12, revisado após o Codex)

O plano exige as duas condições: **(A)** cobertura ≥ 95% contra denominador independente **e** **(B)** amostra
estratificada, com N mínimo fixado antes, com ≥ 1 problema recorrente **e acionável**, revisado pelo fiscal.

| Condição | Estado | Evidência |
|---|---|---|
| (A) cobertura ≥ 95% | ❌ **por um mês** em 12/12 → ✅ **em 13/12, depois do backfill** | Em 12/12: total de 97,8% por chave e 96,7% por valor, mas **maio/2026 em 75,7%**. Em 13/12: todo mês ≥ 98,0% por chave e ≥ 95,1% por valor (maio é o piso, por valor); total de 99,3% / 98,0%. Das NFs casadas, 98,3% batem em valor (CR × vNF, ±1%) |
| (B) recorrente pelo critério **pré-registrado** | ❌ | 0 de 39 cenários com tratamento divergente. As divergências espelho × XML (SKU repetido: 2; desconto fora do `valor_total`: 17 de 94) não somam ≥ 5 NFs com distorção de tributo demonstrada |
| (B) acionável | 🧭 sem revisor fiscal | — |

**Veredito: o sinal da Fase 0 NÃO foi atingido.** Pela regra do plano, **o programa para no relatório** (decisão
válida). Ficam **duas hipóteses exploratórias**, que **não** contam como sinal porque nasceram depois de olhar os
dados:
- **H1:** ICMS de 31% na venda interna de solventes (649 itens, 31 SKUs, 14 meses). Exposição **contrafactual** de
  R$ 41,8 mil se a alíquota correta fosse 18% (consulta 11 do relatório).
- **H2:** nenhuma ST na saída (CST 00 em 100%), embora 253 de 374 itens de compra tenham CEST do segmento 24.

**Para reabrir o programa (não é desta sessão):** (1) ✅ refazer maio no sync e re-rodar a cobertura (feito em
2026-12-13; o veredito continua parado por (B)); (2) o contador
preenche o template **às cegas** (PR0.4-a); (3) se o gabarito divergir do aplicado em H1 ou H2, **pré-registrar uma
nova amostra** só daquele cenário, com N e regra de reposição fixados antes, e medir. Só esse resultado vale como
sinal (B).

**O que já vale, independente do veredito:** o espelho conta NFs que não são venda (indícios: 44 sumidas do
`ListarNF`, 30 delas com título cancelado; 33 com "documento de inutilização" no `ObterNfe`), e a margem calculada com
o CMC do Omie **pode** estar contando o ICMS duas vezes (hipótese do PR0.4-b, não confirmada).

## Revisão adversarial do Codex (2026-12-12, `xhigh`, via `scripts/codex-async.sh`)

11 achados (3 altos). O que mudou no documento:

| # | Achado | O que mudou |
|---|---|---|
| 1 ALTO | Os candidatos não cumprem a recorrência pré-registrada (CST uniforme não é divergência; 31% veio da exploração) | **Aceito.** O veredito passou de "parcial" para **sinal não atingido**; H1 e H2 viraram hipóteses exploratórias |
| 2 ALTO | Denominador com sobreviventes (NF ausente do espelho e do CR fica invisível); excluir títulos cancelados depois de olhar | Parcial: limite declarado. A recíproca (título cancelado ⇒ NF cancelada) **não foi provada** item a item. A cobertura sem a exclusão (95,4% / 94,7%) segue no texto do PR0.1 como a 1ª medida |
| 3 ALTO | "% valor" é presença, não concordância monetária | **Medido:** das 3.963 NFs do CR casadas com o `ListarNF`, 98,3% batem em ±1% (CR × vNF) e 97,8% do valor do CR é concordante. Nenhum número casou com duas NFs |
| 4 | Amostra efetiva de 94, abaixo do mínimo | Já declarado. **Nenhuma prevalência populacional é estimada** (sem pesos de estrato) |
| 5, 6, 9 | Razão CMC/compra ≈ 1,02 não identifica a composição do CMC; descontar 12% pode fabricar margem; 189 pares vêm de **106 SKUs em 20 recebimentos** | **Aceito.** O PR0.4-b virou **hipótese**, e a recomendação de descontar o crédito foi suspensa até reconstruir o custo antes e depois de cada entrada (SKU com saldo anterior zero) |
| 7 | R$ 41,8 mil não reproduzível | **Versionado:** consulta 11 do relatório, marcada como contrafactual |
| 8 | Margens por família com risco de viés | Ficam como exploratórias. Numerador e denominador já usam só itens com CMC > 0 (cobertura na coluna) |
| 10 | As perguntas ao contador induzem a resposta | **Aceito:** 1ª rodada **cega** (PR0.4-a), perguntas reescritas sem valor aplicado nem impacto |
| 11 | Causa de maio e "~77 inválidos" menos demonstrados | Linguagem rebaixada para "indícios" no veredito. Maio: o `ListarNF` de hoje devolve as NFs, e 10 de 10 têm XML autorizado. A causa exata no sync é hipótese |

## Depois da Fase 0 — correção do sync de maio (2026-12-12)

O defeito (A) da cobertura foi atacado na edge `omie-sync-vendas-items` (v1.4) e no `omie-cron-diario` (v1.3):

- **Causa raiz:** o cron chama a edge com `dias=3`; um dia em que o sync falhou por mais de 3 dias nunca era revisto.
- **Prevenção:** revisita diária de 30 dias no tick das 06:15 UTC; leitura das chaves já gravadas paginada (a capa de
  1.000 linhas do PostgREST fazia chaves voltarem a ser "novas" numa janela larga).
- **Backfill:** janela explícita `data_inicial`/`data_final` (≤ 31 dias, dia de São Paulo), que também delimita a
  ESCRITA. Script do SQL Editor: `db/2026-12-12-backfill-vendas-items-maio-oben.sql`.
- **Endurecimento (revisão do Codex):** `completo` exige `erros=0`; NF com `dInut`/`dCan` preenchidos ou de
  homologação é rejeitada; `dias` inválido e datas `null` viram 400 em vez do default de 180.
- **Pré-conferência só leitura:** as 61 NFs faltantes de 11–20/05 têm XML autorizado de venda normal; nenhuma é
  número inutilizado.
- **Fora deste PR (defeitos 2–5 da medição):** NF cancelada depois de gravada não sai do espelho; inutilizada só
  visível no `ObterNfe`; SKU repetido na NF guarda só o `prod` da 1ª linha; `total.ICMSTot` não é gravado; NF
  gravada pela metade (item sem `nCodProd`) nunca é completada.

## Re-medição depois do backfill (2026-12-13)

**O que rodou:** as duas edges da seção acima foram deployadas em 2026-12-13 (sonda: `omie-cron-diario`
`v1.3-revisita-vendas-30d`, `omie-sync-vendas-items` `v1.4-janela-explicita-chaves-paginadas`, ambas com o `fonte` da
main; ledger `pendencias:deploy` em exit 0). O backfill foi aplicado pelo envelope `bun run db:aplicar` (ensaio antes,
tentativa 1908 no ledger), com a janela `2026-05-11 … 2026-05-20`.

**O que entrou no espelho:** exatamente as 61 NFs da pré-conferência, nos 5 dias que estavam zerados:

| Dia | NFs antes | NFs depois | Valor que entrou (R$) |
|---|---:|---:|---:|
| 2026-05-11 | 0 | 12 | 15.002,47 |
| 2026-05-15 | 0 | 5 | 4.890,25 |
| 2026-05-18 | 0 | 16 | 12.734,15 |
| 2026-05-19 | 0 | 21 | 19.726,35 |
| 2026-05-20 | 0 | 7 | 5.475,45 |

**Cobertura contra o CR** (mesma consulta, `psql-ro -q -v ON_ERROR_STOP=1 -f …`, marcador `COBERTURA_FIM_OK`, `rc=0`):

| Mês | NFs no CR | No espelho | % chave | Valor CR (R$) | % valor |
|---|---:|---:|---:|---:|---:|
| 2025-10 (desde 21) | 150 | 149 | 99,3 | 181.962 | 99,3 |
| 2025-11 | 322 | 322 | 100,0 | 355.976 | 100,0 |
| 2025-12 | 223 | 222 | 99,6 | 248.118 | 96,9 |
| 2026-01 | 281 | 279 | 99,3 | 349.394 | 97,7 |
| 2026-02 | 249 | 248 | 99,6 | 244.039 | 96,8 |
| 2026-03 | 335 | 334 | 99,7 | 362.225 | 96,2 |
| 2026-04 | 287 | 285 | 99,3 | 334.861 | 98,1 |
| **2026-05** | 255 | **254** | **99,6** | 291.921 | **95,1** |
| 2026-06 | 276 | 275 | 99,6 | 352.917 | 96,9 |
| 2026-07 | 293 | 288 | 98,3 | 321.294 | 96,5 |
| 2026-08 | 297 | 297 | 100,0 | 368.061 | 100,0 |
| 2026-09 | 327 | 325 | 99,4 | 368.759 | 99,9 |
| 2026-10 | 297 | 291 | 98,0 | 391.852 | 97,9 |
| 2026-11 | 251 | 249 | 99,2 | 372.715 | 98,4 |
| 2026-12 (até 11) | 149 | 148 | 99,3 | 172.332 | 99,7 |
| **Total** | **3.992** | **3.966** | **99,3** | **4.716.425** | **98,0** |

- **Dias inteiros sem NF no espelho:** nenhum, em toda a série (a lista de dias faltantes da consulta voltou vazia).
- **Maio por valor (95,1%)** é o piso da série e passa o limiar de 95% com pouca folga. O `% valor` é o valor dos
  títulos do CR que casaram; a diferença para os 99,6% por chave vem da **única NF de maio que segue fora do espelho**
  (62 faltavam, 61 entraram), que sozinha pesa ~4,9% do mês (≈ R$ 14 mil pela conta; não foi identificada aqui).
- **NFs do espelho sem título no CR:** 118 (CFOP 6102: 94, R$ 117 mil; 5102: 23, R$ 23 mil; 6108: 1). É efeito do
  denominador e o backfill não mexe nela.
- **Contra o `ListarNF` (2026-12-13, `scripts/fiscal-fase0-omie-nfe.ts listar 11/05/2026 20/05/2026`, `FIM_OK`):**
  o espelho de 11–20/05 tem **116 NFs, igual ao Omie em cada um dos 8 dias** (12·19·19·17·5·16·21·7, nenhuma
  cancelada), e a soma de `valor_total` bate com o `vProd` **ao centavo** em todos eles (R$ 123.774,55 no período).
  Nenhum item sem `sku_codigo_omie`. Resposta da edge: `completo=true`, `erros=0`, 61 processadas, 55 puladas,
  0 fora da janela. A NF de maio que segue fora do espelho, portanto, não é de 11–20/05.

**Efeito no veredito:** a condição (A) passa a ser atendida. O sinal da Fase 0 **continua não atingido** por causa
da (B): 0 de 39 cenários divergentes e nenhum revisor fiscal. Reabrir o programa ainda depende dos passos (2) e (3).
