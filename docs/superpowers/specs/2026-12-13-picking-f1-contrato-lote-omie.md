# F1 — Contrato de lote e validade nas APIs do Omie (medido)

> Item **F1** do plano [`2026-12-13-picking-estoque-estado-da-arte.md`](../plans/2026-12-13-picking-estoque-estado-da-arte.md) (eixo F da [spec](2026-12-13-picking-estoque-estado-da-arte-design.md)).
> Trabalho só de leitura: **1 chamada por método e por empresa**, sem retry, nenhuma escrita no Omie nem no banco. Medido em **2026-12-13**.
> Convenção: campo que não veio é **"não informado"**, nunca 0.

## TL;DR

1. **Existe saldo por lote no Omie**: `produtos/produtoslote` → `ListarLotes` / `ConsultarLote`. Devolve, por lote e por local, número, fabricação, validade, entrada, saída, saldo, reservado e disponível. É o **único** método de leitura que dá saldo por lote.
2. **Só a Oben usa lote, e isso está provado por enumeração completa do cadastro.** Oben: 60 produtos com `produto_lote = 'S'` (de 3.719), exatamente o mesmo conjunto que o `ListarLotes` lista; 43 têm lote. Colacor: **0 de 4.387** com o flag, e o `ListarLotes` volta vazio (`cCodStatus 1010`).
3. **O conteúdo dos lotes da Oben é de implantação, não de rastreabilidade.** Os 43 lotes têm `cNumLote = "1"`, e a fabricação cai em duas datas (18/04/2026 em 34 lotes, 13/04/2026 em 8). A validade é `fabricação + dias_validade_lote` do cadastro (conferido: 720 dias no produto amostrado), não a validade impressa na embalagem.
4. **A saída por lote não é legível pelo pedido nem pela NF.** O pedido amostrado, faturado em 04/12/2026, levou 1 unidade de um produto com lote. O lote registra `nQuantSaida = 1`, mas `det[].rastreabilidade` volta `{}` no `ConsultarPedido` e no `ConsultarNF`, e as chaves `lote_validade`/`lotes` nem aparecem no pedido.
5. **A entrada por lote só existe do lado de escrita.** O `ConsultarRecebimento` não devolve lote nenhum (doc e resposta real). `lote_validade` só aparece no **request** de `AlterarRecebimento` (e em `IncluirAjusteEstoque` e `ImportarNFe`).
6. **O saldo por lote é íntegro com o estoque**: Σ`nSaldoLote` por produto = `omie_products.estoque` em **43/43**. Os 17 produtos listados sem lote têm estoque 0 (17/17).

## 1. Como foi medido

- **Caminho**: o mesmo das sondas locais já usadas no repo (`scripts/fiscal-fase0-omie-nfe.ts`, `scripts/omie-consultar-*.ts`). A credencial fica em `~/.config/afiacao/omie-<conta>.env`, nunca é impressa e foi redigida do arquivo de resposta. A sonda foi um script descartável (fora do repo) que faz **uma única chamada sem retry**. Nenhuma edge nova e nenhum segredo no chat.
- **Doc pública**: baixada de `https://app.omie.com.br/api/v1/<serviço>/` e lida tipo a tipo (parser dos `<h3>` + campos). Serviços varridos: `estoque/{consulta,movestoque,resumo,ajuste}`, `produtos/{produtoslote,recebimentonfe,pedido,nfconsultar,notaentrada,nfe,pedidocompra,op}`, `geral/produtos`.
- **Banco**: `~/.config/afiacao/psql-ro` com `-v ON_ERROR_STOP=1` e marcador `FIM_OK`, exit 0 em todas as consultas.

### Chamadas feitas: amostra inicial (8, todas HTTP 200 salvo a última)

| # | Empresa | Método | Parâmetro | Resultado |
|---|---|---|---|---|
| 1 | Oben | `ListarLotes` | página 1, 500/pág | 60 produtos, **página única** (`nTotPaginas 1`): leitura completa |
| 2 | Colacor | `ListarLotes` | página 1, 500/pág | `cCodStatus 1010`, "Não existem registros": **zero lotes** |
| 3 | Oben | `ConsultarPedido` | PV faturado 04/12/2026 com produto de lote | 3 itens, `rastreabilidade = {}` |
| 4 | Oben | `ConsultarNF` | `nIdPedido` do mesmo PV | 3 itens, `rastreabilidade = {}` |
| 5 | Oben | `ConsultarRecebimento` | recebimento efetivado em 11/12/2026 | nenhum campo de lote na resposta |
| 6 | Oben | `ConsultarProduto` | produto com lote | `produto_lote "S"`, `dias_validade_lote 720` |
| 7 | Colacor | `ConsultarProduto` | produto ativo com estoque | `produto_lote "N"`, `dias_validade_lote 0` |
| 8 | Colacor | `ConsultarRecebimento` | último recebimento do armazém `CC` | HTTP 500, "Não foi possível encontrar os dados do Recebimento" |

A chamada 8 foi **erro meu de mapeamento**: no app, o armazém `CC` é a **Colacor SC** (`omie-nfe-recebimento` usa `OMIE_COLACOR_SC_*`), não a Colacor. O ID não existe na conta Colacor. Não houve efeito colateral. Consequência: **a Colacor não tem recebimento no app** (o app só recebe para `OB` = Oben e `CC` = Colacor SC). Corrigido na rodada seguinte (chamadas 11 a 13).

### Chamadas feitas: rodada que fecha as ressalvas (88)

| # | Empresa | Método | Parâmetro | Resultado |
|---|---|---|---|---|
| 9 | Oben | `ListarProdutos` × 39 | 500/pág pedidos, **o Omie devolve 100/pág**; até a página vazia | 3.719 produtos, enumeração completa |
| 10 | Colacor | `ListarProdutos` × 45 | idem; parei no meu teto de 40 páginas e retomei da 41 (5 chamadas a mais, erro meu de teto) | 4.387 produtos, enumeração completa |
| 11 | Oben | `ListarNotaEnt` | página 1, com detalhes | HTTP 500, "Não existem registros para a página [1]": **a Oben não tem nota de entrada manual** |
| 12 | Colacor | `ListarRecebimentos` × 2 | página 1 (2020) e página 77, a última (2026), com detalhes | 3.818 recebimentos no total; 68 amostrados, 233 itens, **nenhum campo de lote** |
| 13 | Colacor | `ConsultarRecebimento` | ID real da conta (2020) | HTTP 200, sem itens e sem campo de lote |

A enumeração do cadastro quebra de propósito a regra de 1 chamada por método: o founder pediu para fechar a ressalva de denominador, e só a varredura completa prova o conjunto. As páginas foram lidas em série, com 3 s entre elas, sem retry e com parada no primeiro erro (não houve nenhum). Total das duas rodadas: **96 chamadas**, todas de leitura.

## 2. Formato real dos campos

### `ListarLotes` / `ConsultarLote` (`produtos/produtoslote`), o saldo por lote

Request de listagem: `nPagina`, `nRegPorPagina`, filtros `cFiltrarApenasInclusao`/`Alteracao`, `cFiltrarPorDataDe`/`Ate`. O `ConsultarLote` aceita `nCodProd` | `cCodIntProd` e `nIdLocal`.

Por produto (`listaLotes[].ident`): `nCodProd`, `cCodIntProd`, `cCodProduto`, `cDescrProduto`. Por lote (`listaLotes[].lotes[]`):

| Campo | Tipo | Valor real (Oben) | Observação |
|---|---|---|---|
| `nIdLote` | integer | id Omie (11 dígitos) | chave do lote |
| `nIdLocal` | integer | **1 local só** nos 43 lotes | saldo por lote **e** por local |
| `cNumLote` | string(60) | **`"1"` em 43/43** | placeholder, não é o lote do fabricante |
| `dDataFabricacao` | text `dd/mm/aaaa` | 18/04/2026 (34) · 13/04/2026 (8) · 10/06/2026 (1) | data de implantação |
| `dDataValidade` | text `dd/mm/aaaa` | 9 datas distintas | = fabricação + `dias_validade_lote` |
| `nQuantEntrada` / `nQuantSaida` | decimal | fracionário aparece (1.62, 0.81) | saldo = entrada − saída em 43/43 |
| `nSaldoLote` | decimal | nenhum negativo, nenhum zero | |
| `nQuantReservada` | decimal | > 0 em 1 lote | |
| `nQuantDisponivel` | decimal | = saldo − reservado em 43/43 | |
| `cCodAgregacao` | string(20) | vazio em 43/43 | não informado |
| `cObs` | string | vazio em 43/43 | não informado |

Prazos de validade (validade − fabricação) nos 43 lotes: 365 dias (29), 540 (3), 720 (3), 180 (3), 1095 (2), 90 (1), 120 (1) e **0 (1)**, este último um lote com fabricação = validade = 10/06/2026, que é dado inconsistente.

**Vencidos com saldo** (validade ≤ 2026-12-13): **6 de 43**, todos com `nSaldoLote > 0`. Como a validade é calculada a partir da data de implantação, isso diz mais sobre o dado do que sobre o produto físico.

### Cadastro de produto (`geral/produtos`: `ConsultarProduto` / `ListarProdutos`)

- `produto_lote`: string `"S"`/`"N"`, o flag de controle de lote.
- `dias_validade_lote`: integer, o prazo usado para calcular a validade (720 no produto Oben amostrado, 0 no Colacor).
- `IncluirProdutosPorLote` / `produto_servico_lote_*` é importação **em lote** (batch, DEPRECATED), não tem relação com rastreabilidade.

### Documentos de saída: pedido (`produtos/pedido`) e NF (`produtos/nfconsultar`)

Pela doc, `det[].rastreabilidade` traz `numeroLote` (string), `qtdeProdutoLote` (decimal), `dataFabricacaoLote` / `dataValidadeLote` (string) e `codigoAgregacaoLote` (string). No pedido ainda aparecem `det[].lote_validade[]` (`nIdLote`, `nQtdLote`) e `det[].lotes[]` (`nIdLote`, `nQtdLote`, `cNumLote`, `cCodAgreg`).

**Na resposta real**: `rastreabilidade = {}` nos 3 itens do pedido e nos 3 da NF, **inclusive no item do produto com lote cuja saída o lote registrou**. `lote_validade` e `lotes` **não vieram** no pedido. Hipótese: esses blocos são de **entrada** (informar lote ao incluir pedido/NF) e o Omie baixa o lote internamente sem devolver a alocação na leitura. Não verificado; a doc não diz.

### Entrada: recebimento (`produtos/recebimentonfe`), ajuste (`estoque/ajuste`), NF de entrada (`produtos/notaentrada`)

- `lote_validade[]` = `nIdLote`, `nQtdLote`, `cNumLote` (60), `cCodAgreg` (20), `dDataFab`, `dDataVal`. Na doc, aparece **só** em `itensRecebimentoEditar` (request de `AlterarRecebimento`; a soma de `nQtdLote` tem que bater com `nQtdeRecebida`), em `IncluirAjusteEstoque` (obrigatório para produto com lote fora de `ENT`) e em `ImportarNFe`.
- `ConsultarRecebimento`: **nenhum** campo de lote (`itensAjustes` = CFOP, local, unidade, `nQtdeRecebida`, flags; confirmado na resposta real).
- `notaentrada` (`ConsultarNotaEntrada` / `ListarNotaEnt`): pela doc devolve `produtos[].rastreabilidade` e `produtos[].lote_validade`. **Na Oben não há nenhum registro** (`ListarNotaEnt` página 1 vazia): toda entrada passa por `recebimentonfe`, então esse caminho não serve de fonte de lote.
- Posição e movimento de estoque (`estoque/consulta`, `movestoque`, `resumo`): **zero** menção a lote na doc.

## 3. Quais métodos devolvem o quê, por empresa

| Método | Lote na leitura? | Oben | Colacor |
|---|---|---|---|
| `ListarLotes` / `ConsultarLote` | **sim**: saldo, datas, entrada/saída por lote×local | 60 produtos / 43 lotes | 0 registros |
| `ConsultarProduto` | flag `produto_lote` + `dias_validade_lote` | `"S"` / 720 (amostra) | `"N"` / 0 (amostra) |
| `ConsultarPedido` | doc sim; **real `{}`** | vazio no item com lote | não amostrado (sem lote) |
| `ConsultarNF` | doc sim; **real `{}`** | vazio no item com lote | não amostrado (sem lote) |
| `ConsultarRecebimento` / `ListarRecebimentos` | **não** (só escrita via `AlterarRecebimento`) | sem campo | sem campo (68 recebimentos, 233 itens; e a Colacor não recebe pelo app) |
| `ListarNotaEnt` / `ConsultarNotaEntrada` | doc sim | **0 notas** | não amostrado (sem lote no cadastro) |
| `ListarPosEstoque` / `ListarMovimentoEstoque` | não | — | — |

A Colacor SC ficou fora por desenho (sem estoque físico).

## 4. Quais produtos têm controle de lote, com a cobertura medida

| Recorte | Oben | Colacor |
|---|---|---|
| Produtos no cadastro (`omie_products`) | 3.720 (985 ativos) | 4.395 (2.288 ativos) |
| Produtos no `ListarLotes` | **60** (1,6% do cadastro) | **0** |
| … desses, com ≥ 1 lote | 43 (todos ativos) | 0 |
| … sem lote | 17 (6 ativos, **todos com estoque 0**) | 0 |
| Ativos no `ListarLotes` ÷ ativos | **49 / 985 = 5,0%** | 0 / 2.288 |
| Lotes por produto | máx. 1 (nunca houve 2º lote) | — |
| Σ saldo do lote = estoque do produto | **43 / 43** | — |
| Lotes com alguma saída | 8 / 43 | — |
| PVs faturados desde 18/04/2026 com produto de lote | 8 | — |
| Lotes com nº real (≠ `"1"`) | **0 / 43** | — |

A linha de produtos com lote é a de químicos de acabamento: promotor de aderência, concentrados WP, primers, vernizes PU/NC/acrílico, fundos e isolantes.

**Denominador provado** (enumeração completa do `ListarProdutos`, §1): na Oben, o conjunto `produto_lote = 'S'` tem 60 produtos e é **idêntico** ao conjunto do `ListarLotes` (60 = 60, nenhum de um lado só). Ou seja, o `ListarLotes` enumera o **flag**, inclusive quem nunca teve lote. Dos 60, 49 estão ativos no Omie. Nenhum produto com `produto_lote = 'N'` tem `dias_validade_lote > 0`, nas duas empresas. Na Colacor, **0 de 4.387**. O cadastro do Omie difere do nosso banco em poucos itens (Oben 3.719 contra 3.720; Colacor 4.387 contra 4.395), o que não afeta o conjunto com lote.

### O que o app já captura (banco)

| Fonte | Linhas | Observação |
|---|---|---|
| `nfe_lotes_escaneados` (`numero_lote`, `data_fabricacao`, `data_validade`, `metodo_leitura`) | **0** | OCR/scan existe na tela, nunca usado em prod |
| `nfe_recebimento_itens` | 501 | **0** itens de produto com lote |
| `nfe_recebimentos` | 101 `OB` + 10 `CC` | Colacor (com estoque) **não** recebe pelo app |
| `picking_task_items.lote_fefo/lote_separado/validade_fefo`, `picking_events.lote_*` | 0 / 0 | tabelas sem linhas |
| `omie_products.metadata` | 8.115 | **não guarda** `produto_lote` nem `dias_validade_lote` |
| `sales_orders.omie_payload/response` | 32.890 | 0 com `rastreabilidade`/`lote` |

O gate de escrita do recebimento (`validarGatesEscrita`, em `omie-nfe-recebimento` e `src/lib/recebimento/efetivacao-helpers.ts`) **bloqueia** a efetivação de NF com lote escaneado ("fluxo de lote não automatizado"). Hoje isso nunca disparou, porque a tabela está vazia.

## 5. Lacunas

1. **Identidade real do lote não existe no Omie**: `cNumLote` é `"1"` em tudo e a fabricação é a data de implantação. FEFO em cima disso ordena por **prazo de prateleira desde abril**, não por validade física.
2. **Alocação de saída por lote não é legível** (pedido e NF devolvem `{}`). Só o agregado `nQuantSaida` do lote mostra que houve baixa. Não dá para saber *qual pedido* consumiu *qual lote*.
3. **A entrada por lote não é legível pelo recebimento**: só se vê o efeito no `ListarLotes`.
4. **O flag `produto_lote` não está no nosso banco**: a cobertura foi medida agora por enumeração (84 chamadas), mas medi-la de novo exige chamar o Omie.
5. **Colacor**: zero controle de lote no Omie e zero recebimento no app. Lote na Colacor exige decisão de negócio (ligar `produto_lote` no Omie) ou lote só no app.
6. **Não amostrado**: a Colacor em pedido e NF. Sem nenhum produto com lote no cadastro, não há o que medir.
7. **6 lotes "vencidos" com saldo** e 1 lote com prazo 0: são artefatos da validade calculada, mas K5 precisa enxergá-los.

## 6. Recomendação

### F2 (saldo por lote)

- **Fonte de saldo: `ListarLotes`, por lote×local.** Hoje é 1 página por empresa (60 produtos), barata para um sync diário, e já fecha com o estoque do produto (43/43). Paginar até a página vazia, como manda a regra do Omie.
- **Fonte de identidade: o recebimento do app**, não o Omie. O lote real (nº, fabricação e validade impressos) só nasce no scan/OCR do recebimento (`nfe_lotes_escaneados`). Para o Omie passar a ter lote verdadeiro, o caminho é escrever `lote_validade` no `AlterarRecebimento`, que é **escrita no Omie, fora do escopo e dependente de aprovação explícita do founder** (e o gate atual bloqueia de propósito).
- **Escopo inicial: Oben, ~49 SKUs ativos de químicos com prazo.** Colacor fica fora até a decisão do item 5 das lacunas.
- **Alocação de saída (FEFO) decidida no app** (`picking` grava `lote_separado`), porque o Omie não devolve a alocação. O saldo do app por lote precisa ser **reconciliado** contra `nSaldoLote`, e não derivado dele.
- **Antes de FEFO (F3)**, o dado de implantação tem que ser substituído por lote real. Senão o FEFO vira "o produto com menor prazo de prateleira desde abril".

### K5 (integridade), com invariantes já medíveis sem escrever nada

| Invariante | Hoje |
|---|---|
| Σ `nSaldoLote` por produto = `omie_products.estoque` | 43/43 ✅ |
| `nSaldoLote = nQuantEntrada − nQuantSaida` | 43/43 ✅ |
| `nQuantDisponivel = nSaldoLote − nQuantReservada` | 43/43 ✅ |
| produto com flag e sem lote ⇒ estoque 0 | 17/17 ✅ |
| `cNumLote` placeholder (`"1"`/vazio) | **43/43 ❌** |
| validade ≤ hoje com saldo > 0 | **6 ❌** |
| validade = fabricação (prazo 0) | **1 ❌** |
| produto com estoque > 0 e `produto_lote='S'` sem lote | 0 ✅ (medido por enumeração; contínuo só com o flag no banco) |

**Pré-requisito barato para K5**: passar a gravar `produto_lote` e `dias_validade_lote` no `omie_products.metadata`. Os campos já vêm no `ListarProdutos` que o sync de metadados percorre, então não há chamada nova ao Omie, só mudança de edge. Isso torna contínua a medição que esta rodada fez uma vez (o conjunto com flag e a última linha da tabela).

**Ausente ≠ zero**: K5 e F2 devem tratar `rastreabilidade: {}` e `cCodAgregacao: ""` como **não informado**, nunca como "lote zero" ou "sem lote".
