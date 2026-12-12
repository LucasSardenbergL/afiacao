# Conciliação bancária: diagnóstico e recomendação

> Etapa **somente leitura**, feita em 2026-12-12. Nada foi criado, alterado, baixado ou conciliado no Omie, e nenhuma tabela de produção foi alterada.
> Cada afirmação leva uma marca: **[V]** = VERIFICADO (a evidência vem entre parênteses) ou **[S]** = SUPOSIÇÃO.
> Os scripts descartáveis estão em [`docs/conciliacao-diagnostico-scripts/`](conciliacao-diagnostico-scripts/). Eles leem as credenciais de `~/.config/afiacao/omie-*.env`, só aceitam métodos `Listar|Consultar|Pesquisar|Obter` e guardam um cache local. O cache e os dados ficaram fora do repo, no scratchpad da sessão.

## 1. Resumo executivo

1. **A hipótese parte de uma premissa falsa.** Nas contas Itaú, o motor nativo do Omie não está conciliando nem os casos fáceis. Nos últimos 90 dias, **0 de 1.561 lançamentos** das três contas Itaú (Colacor, Colacor SC, Oben) foram conciliados, o que soma **R$ 1,56 mi pendente** [V]. A integração Omie↔Itaú está suspensa desde 30/06/2026, então o extrato do banco não entra no Omie.
2. Onde o extrato entra de forma nativa (Omie.CASH da Colacor SC), **450 de 451** lançamentos estão conciliados, no mesmo dia [V]. O problema está na **entrada do extrato**, não no julgamento.
3. Simulei o motor nativo contra o único extrato bancário real que temos: o OFX Itaú da Oben de out/2026, com 214 linhas e R$ 738 mil. Ele resolveria **35% do valor**; outros 3% ficariam como sugestão; **62% (147 linhas) não têm nenhum lançamento candidato no Omie** [V].
4. Esse resíduo tem pouco a ver com julgamento. A maior parte são **operações que o Omie não registra**:
   - **desconto de duplicatas no Itaú**: 76 linhas e R$ 251 mil, e ainda gera 151 recebimentos "fantasmas" no Omie;
   - **PIX entre o banco e o sócio ou empresas do grupo**: até 22 linhas e R$ 127 mil;
   - **capital de giro**, **tarifas** e **DARF**.
   Todas seguem padrões estáveis, que **regras determinísticas** resolvem.
5. **Recomendação:**
   - (a) **Religar o extrato no Omie** (Open Finance, ou OFX semanal) e **modelar o desconto de duplicatas**. É processo, não código.
   - (b) Depois, construir a **F2 já especificada** (fila de leitura no Afiação com regras e apelidos).
   - (c) **Não construir o agente de IA agora.** O resíduo de julgamento medido fica abaixo de 10 linhas por mês na conta principal.
6. Não precisa de agente nesta fase. **O problema está antes: no processo** (extrato que não entra, desconto de duplicatas fora do livro, transferências do sócio sem lançamento).

## 2. O que foi verificado

### 2.1 Repositório

**Integração Omie, financeiro**
- O cliente é `callOmie` em `supabase/functions/omie-financeiro/index.ts:553-595` [V].
- As credenciais vêm dos Supabase Secrets `OMIE_{OBEN,COLACOR,COLACOR_SC}_APP_KEY/SECRET`, escolhidas por um `switch` (`index.ts:496-514`) [V].
- O retry fica em `omie-chamada.ts`, e o lease por empresa usa as RPCs `fin_sync_lease_acquire/release` [V].
- Métodos lidos: `ListarCategorias`, `ListarContasCorrentes`, `ListarExtrato` (**só saldo**, com `cExibirApenasSaldo:"S"`), `ListarContasPagar`, `ListarContasReceber` e `mf/ListarMovimentos`. Este último é a única fonte da baixa real (`index.ts:607-1732`) [V].
- **Nenhuma escrita financeira no Omie.** Ninguém usa `LancarRecebimento`, `IncluirLancCC` nem `Conciliar*` [V, grep do subagente].
- O webhook `omie-webhook` não trata nenhum tópico `Financas.*` (`omie-webhook/index.ts:143-164`) [V].

**Tabelas** (escritor único: edge `omie-financeiro`) [V, `src/integrations/supabase/types.ts`]
- `fin_contas_receber` e `fin_contas_pagar` não trazem a data de baixa (`docs/agent/financeiro.md:39`).
- `fin_movimentacoes` tem chave `-nCodBaixa`. **Sua coluna `conciliado` é regravada como `false` a cada upsert** (`index.ts:1378`).
- Completam o espelho `fin_contas_correntes`, `fin_saldo_omie_leitura` (inclui `saldo_conciliado`) e `fin_saldo_conta_diario`.

**Conciliação que já existe**
- **Legada, inerte:** `fin_conciliacao` com **0 linhas** em produção [V, `psql-ro`], e a tela `/financeiro/conciliacao` congelada no manifesto até 2027-01-10 [V, subagente: `src/lib/modulos/manifesto.ts`].
- **F1, extrato Itaú independente via OFX, em produção:**
  - tabelas `banco_conta`, `banco_conta_omie`, `banco_extrato_arquivo` e `banco_extrato_linha`;
  - edge `banco-extrato-importar`;
  - RPC `banco_extrato_omie_dia` [V, migrations `20261121123119_banco_extrato_f1.sql` e `20261121232454_banco_extrato_omie_dia.sql`].
- **Uso real da F1:** **um único mês importado** (Oben, 01–30/10/2026, 2 arquivos, 214 linhas, último envio em 21/11). Colacor e Colacor SC têm **0 arquivos** [V, `psql-ro` em `banco_conta`/`banco_extrato_*`].
- **Spec já existente:** `docs/superpowers/specs/2026-11-20-integracao-bancaria-itau-design.md`, com F2 (fila humana em leitura), F3 (escrita aprovada) e as invariantes de money-path validadas pelo Codex. A recomendação abaixo **é compatível** com esse spec e reaproveita a maior parte dele [V].

**Módulo financeiro**
- A1 caixa: `fin-cashflow-engine`. A2/A3 valor: `fin-valor-engine` e `fin-valor-cockpit`. A4: `fin-next-best-action`. `fin-funding` [V, subagente].
- O DRE em regime de caixa é calculado por baixa (`calcularDRE`, `index.ts:2253`; `caixa-por-baixa.ts`) [V].
- **Todos consomem o livro do Omie.** Enquanto ele estiver descolado do banco, cockpit e DRE caixa herdam o erro [V, spec §1 e `financeiro.md`].

**O que dá para reaproveitar**
- O parser OFX e o núcleo de extrato (`src/lib/financeiro/extrato/` + `_shared/`).
- O schema `banco_*`, incluindo `banco_conta_omie`, que já trata o caso 1 conta bancária → N contas correntes do Omie, como a "Pix Itaú".
- `fin_movimentacoes` (`omie_ncodbaixa`), o cliente com política de fault/retry e as invariantes do spec §4b.

**O que conflitaria**
- Gravar estado de conciliação em `fin_movimentacoes`: o sync apaga.
- Um 2º escritor nas tabelas `fin_*`.
- Uma nova edge chamando `ListarMovimentos`/`ListarExtrato` na mesma App Key sem passar pelo `fin_sync_lease`. Isso gera rate-limit e, a partir do 10º erro, bloqueio 425 de 30 min que derruba o sync.
- Usar ids locais (`mov_id`) como âncora. O correto é ancorar em `(company, omie_ncodbaixa)` e `(company, omie_codigo_lancamento)`.

### 2.2 API do Omie (documentação oficial, conferida com leitura real onde marcado)

| Item | Existe? | Método | Campos relevantes |
|---|---|---|---|
| Extrato da conta corrente | Sim [V] | `financas/extrato` · `ListarExtrato` | `cSituacao` ("Conciliado" / "Não conciliado" / "Previsto"), **`dDataConciliacao`**, `nSaldoConciliado`, `cOrigem`, `cTipoDocumento`, `cNossoNumero`, `cObservacoes`, **`cDocCliente`/`cRazCliente`** [V: chamada real, `colacor` nCodCC 394054131] |
| …ele traz o pagador do banco? | **Não** [V] | — | O cliente que aparece é o **do cadastro Omie vinculado ao título**, não o pagador do PIX. O `ListarExtrato` é o **razão da conta dentro do Omie**, não a linha do banco. Não há método para ler a linha crua importada (OFX/Open Finance) [V: documentação; S: conferido só por ausência na lista de métodos] |
| Contas a receber | Sim [V] | `ListarContasReceber`, `ConsultarContaReceber`, **`ListarRecebimentosRealizados`** (campo `conciliada`, janela ≤31 dias, cursor) | — |
| Baixa de CR | Sim [V doc; não executado] | `LancarRecebimento {codigo_lancamento, codigo_baixa_integracao (idempotência), codigo_conta_corrente, valor, juros, multa, desconto, data, observacao, conciliar_documento}` | baixa parcial = `valor` < saldo → `liquidado:"N"`. Também existe `CancelarRecebimento` |
| Contas a pagar / baixa | Sim [V doc] | `ListarContasPagar`, `LancarPagamento` (mesma assinatura), `CancelarPagamento` | `conciliar_documento` no `LancarPagamento` isolado: efeito [S] |
| Lançamento de conta corrente | Sim [V doc] | `financas/contacorrentelancamentos` · `IncluirLancCC`, `AlterarLancCC`, `ListarLancCC`, `ConsultaLancCC`, `ExcluirLancCC` | `cabecalho{nCodCC,dDtLanc,nValorLanc}`, `detalhes{cCodCateg,cTipo,nCodCliente,cObs}`, `transferencia{nCodCCDestino}`. A leitura devolve `dDtConc/cUsConc` e **`cIdentLanc`** ("identificação do lançamento do extrato importado") |
| **Marcar como conciliado** | **Sim, pela API** [V doc; não executado] | `ConciliarLancCC`/`DesconciliarLancCC {nCodLanc}`; `ConciliarRecebimento`/`DesconciliarRecebimento {codigo_baixa}`; flag `conciliar_documento:"S"` na baixa | Não existe `ConciliarPagamento`. A semântica, isto é, se só carimba a data ou se casa com a linha importada, **não está documentada** [S] |
| Leitura consolidada | Sim [V: chamada real nas 3 empresas] | `financas/mf` · `ListarMovimentos` | título + `nCodBaixa` + `nCodMovCC` + `dDtConcilia/cUsConcilia` (com o filtro `cTpLancamento` BX*/CC*), `nJuros/nDesconto/nMulta` |
| Webhooks financeiros | O mecanismo existe [V doc] | configurado em developer.omie.com.br → Aplicativos | **os nomes dos tópicos financeiros não foram confirmados** (a página exige login) [S] |
| Limites | [V doc, ajuda.omie.com.br/articles/8112984] | — | 960 req/min por IP; 240/min e 4 simultâneas por IP+App+Método; a mesma consulta repetida em menos de 60 s é "redundante"; o 10º erro bloqueia **30 min (HTTP 425)** |

**Como o extrato chega hoje em cada conta**

| Conta | Entrada do extrato | Evidência |
|---|---|---|
| Itaú (3 empresas) e "PIX - Itaú" | **Nenhuma.** A integração nativa está suspensa desde 30/06/2026; não há Open Finance nem OFX importado no Omie | [V] 0 conciliações em 90 dias; spec §1 registra o último `EXTR/EXTP` em 19/11/2025 (Colacor/Oben) e 23/10/2025 (SC) |
| Itaú, **retorno de cobrança** (boletos) | **Ainda automático**: o Omie baixa cada boleto com a observação "Recebimento realizado automaticamente a partir da integração com o Itaú" | [V] 151 lançamentos com esse texto em out/2026 na Oben |
| Omie.CASH (Colacor SC, Oben) | Nativa, conciliada no mesmo dia | [V] 450/451 conciliados, lag mediano 0 dia |
| Contas de adquirente (Visa/Master/Elo…), Caixinha, Cheque, Depósito | Sem extrato. São contas de passagem, quase nada conciliado | [V] tabela 3.1 |
| Banco do Brasil (Oben) | 1 lançamento em 90 dias; saldo conciliado de −R$ 112 mil contra saldo atual de +R$ 38,7 mil | [V]; a fonte do extrato é [S] |

## 3. O que não foi possível verificar, e por quê

- **A linha bancária das contas Colacor e Colacor SC.** Nenhum OFX foi importado e a API do Omie não expõe a linha crua. O diagnóstico por causa vale **só para a conta Itaú da Oben em out/2026**; generalizar para as outras é [S].
- **O efeito real de `ConciliarLancCC`/`ConciliarRecebimento`.** Proibido executar nesta etapa, e não existe app Omie de teste.
- **A lista de tópicos de webhook financeiro**, que fica atrás de login.
- **O tempo entre lançamento e conciliação nas contas Itaú.** Não há conciliação nos 90 dias. Só deu para medir onde ela existe (Omie.CASH e Caixinha: lag 0 dia).
- **Cadastros duplicados de clientes no Omie.** Nas 2.376 movimentações de 90 dias **nenhum CPF/CNPJ aparece em mais de um cadastro** [V]. Uma varredura completa de `ListarClientes` (cerca de 10 mil registros por empresa) não foi feita, para economizar cota.
- **Quem é a pessoa física das transferências** (seção 4.3). O nome e o CPF mascarado no OFX coincidem com o padrão do sócio [V na descrição]; a identidade em si é [S].

## 4. Diagnóstico com dados reais

### 4.1 Volume e situação, 90 dias (13/09 a 12/12/2026), por conta ativa com movimento

Fonte: `ListarExtrato` em 3 janelas mensais por conta. Excluí as linhas de saldo diário e as "Previsto" [V].

| Empresa | Conta | Lanç. | Concil. | Pend. | % concil. | R$ movimentado | R$ pendente | Saldo conciliado | Saldo Omie |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|
| Colacor | **Itaú** | 356 | 0 | 356 | 0% | 217.230 | 217.230 | 20.628 | **−341.971** |
| Colacor | PIX - Itaú | 12 | 11 | 1 | 92% | 2.670 | 599 | 5.629 | 7.268 |
| Colacor | Caixinha | 39 | 7 | 32 | 18% | 6.937 | 5.697 | — | — |
| Colacor | Cheque, Depósito, 6 contas de cartão | 38 | 0 | 38 | 0% | 8.499 | 8.499 | — | — |
| Colacor SC | **Omie.CASH** | 451 | 450 | 1 | **100%** | 454.263 | 8.094 | 10.168 | 2.075 |
| Colacor SC | **Itaú** | 120 | 0 | 120 | 0% | 62.443 | 62.443 | 28.358 | **−244.577** |
| Colacor SC | Caixinha, Cheque, cartões | 29 | 0 | 29 | 0% | 3.908 | 3.908 | — | — |
| Oben | **Itaú** | 1.085 | 0 | 1.085 | 0% | 1.278.572 | 1.278.572 | 452.070 | 627.635 |
| Oben | Cheque | 121 | 0 | 121 | 0% | 153.309 | 153.309 | — | — |
| Oben | Caixinha | 80 | 0 | 80 | 0% | 23.794 | 23.794 | — | — |
| Oben | BB, Omie.CASH, 6 contas de cartão | 50 | 4 | 46 | 8% | 34.244 | 33.793 | — | — |
| **Total** | | **2.376** | **472** | **1.904** | 20% | 2,24 mi | **1,79 mi** | | |

Leituras [V]:

- Saldo **negativo** do Itaú no Omie (Colacor −R$ 342 mil; SC −R$ 245 mil) e saldo conciliado parado são sinais de que **o livro descolou do banco**.
- Excluindo o Omie.CASH, a taxa de conciliação é **~1%**.

### 4.2 Simulação do motor nativo: OFX Itaú Oben, out/2026 (214 linhas, R$ 737.909)

Script `casar.py`. Ele reproduz as 4 regras de sugestão descritas pela Omie (ajuda.omie.com.br/articles/2495094), comparando com os lançamentos da conta Itaú da Oben no Omie entre 28/09 e 04/11.

| Resultado | Linhas | R$ | % do valor |
|---|---:|---:|---:|
| 1. Valor e data exatos | 32 | 201.022 | 27,2% |
| 2. Valor exato, data ±3 dias | 8 | 16.563 | 2,2% |
| 3. Grupo cuja soma bate (até 3 dias antes) | 10 | 38.720 | 5,2% |
| **Subtotal: o motor nativo resolveria** | **50** | **256.306** | **34,7%** |
| 4. Aproximado (±10%, ±3 dias): só sugestão, humano confirma | 17 | 24.834 | 3,4% |
| 5. **Sem nenhum candidato no Omie** | **147** | **456.769** | **61,9%** |

Do lado do Omie, no mesmo mês: dos **359 lançamentos** na conta Itaú, **243 (R$ 236 mil) não têm par no banco**. Desses, 198 são "Conta Recebida · Boleto", e 151 trazem a observação da baixa automática da cobrança Itaú [V].

### 4.3 Resíduo por causa (linhas 4 e 5 da tabela anterior: 164 linhas, R$ 481.603)

Exemplos mascarados: nomes reduzidos a 2 letras, dígitos trocados por `#`.

| Causa | Qtd | R$ | % do resíduo | Exemplos reais | Regra determinística resolve? |
|---|---:|---:|---:|---|---|
| **Desconto de duplicatas no Itaú** (crédito da operação, baixa, título pago, juros de mora) | 76 | 251.122 | 52,1% | `05/10 C 28.875,79 "DESCONTO DU*"` · `13/10 C 79.452,60 "DESCONTO DU*"` · `01/10 C 3,70 "TIT DESC PG MA* ######"` | **Sim, mas antes é preciso decidir o processo.** O Omie hoje registra o pagamento do cliente como entrada no Itaú, quando o dinheiro já tinha entrado antes, líquido, como "DESCONTO DUPLIC". Esses são os 151 recebimentos sem par. Regra: `descrição ~ ^(DESCONTO DUPLIC\|DESC DP BAIXA\|BX TIT DESC\|TIT DESC PG\|JR MORA DESC)` → conta "Itaú – Desconto de Duplicatas" (passivo/antecipação) + taxa na categoria de despesa financeira; o título do cliente liquida contra essa conta, nunca contra o Itaú [V padrão; S modelagem: decidir com a contabilidade] |
| **PIX enviado** sem lançamento (16 deles para uma pessoa física que coincide com o sócio) | 19 | 103.532 | 21,5% | `06/10 D 2.299,99 "PIX ENVIADO LU* CO* SA* LI* ###.###.###-##"` · `06/10 D 1.500,00 (idem)` · mais 3 com título de mesmo valor já PAGO | **Sim.** Regra: CPF/CNPJ do favorecido (vem no texto do OFX) ∈ tabela de apelidos `{sócio, empresas do grupo}` → lançamento de CC "retirada/aporte do sócio" ou **transferência entre contas próprias** (`IncluirLancCC` com `transferencia.nCodCCDestino`). Quando o favorecido é terceiro: casar com CP em aberto pelo CNPJ e o valor; sem CP → fila [V padrão; S natureza contábil] |
| **Boletos recebidos (crédito agregado diário)** que não fecharam por soma | 11 | 58.756 | 12,2% | `05/10 C 12.646,14 "BOLETOS RE*"` · `02/10 C 1.173,66 "BOLETOS RE* ##/##S"` · `06/10 C 1.693,39` | **Sim, depois de corrigir o desconto.** A soma falha porque parte dos boletos baixados no Omie era de títulos descontados, que não passam por esse crédito. Regra: soma dos boletos com o mesmo `cNossoNumero`/data de crédito, excluindo os descontados [S, causa provável] |
| **Capital de giro** (parcela, parcial, juros de mora) | 10 | 28.359 | 5,9% | `01/10 D 4.117,19 "PARCIAL GIRO ##/##"` · `01/10 D 17,77 "JU* MORA GIRO ##/##"` | **Sim.** Regra: descrição `GIRO` → CP do contrato de empréstimo (parcela) + juros na categoria de despesa financeira |
| **PIX recebido sem título** (pagador = sócio ou empresa do grupo) | 3 | 23.305 | 4,8% | `02/10 C 11.023,06 "PIX RECEBIDO LU* … ###.###.###-##"` · `13/10 C 11.985,05 "PIX RECEBIDO OB* CO* … ##.###.###/####-##"` | **Sim**, pela mesma tabela de apelidos (aporte do sócio / transferência intragrupo) |
| **DARF e estorno** (pares D/C de mesmo valor) | 10 | 7.882 | 1,6% | `D "DA REC FED DAR*"` + `C "EST REC FED DA*"` mesmo valor | **Sim.** Regra: par débito/estorno com o mesmo valor em até 5 dias → anula; DARF sem estorno → CP do tributo |
| **Tarifa bancária** | 23 | 992 | 0,2% | `01/10 D 48,40 "TA* CO*"` · `02/10 D 9,63 "TAR PIX QR LI* BO*"` | **Sim.** Regra: prefixo `TAR` → `IncluirLancCC` categoria "Tarifas bancárias" |
| **Outro** (IOF, juros de conta, 3 boletos de fornecedor sem par, rendimentos) | 12 | 7.654 | 1,6% | `02/10 D 376,41 "IO*"` · `05/10 D 1.480,89 "JU* ####.#####-#"` | **Sim** (IOF e juros têm prefixo fixo) |
| **Aproximado (±10%)**: diferença de valor por juros, desconto ou taxa | 17* | 24.834 | 5,2% | (sobreposto às linhas acima) | **Parcialmente.** Precisa de composição demonstrável (título + juros/multa do retorno) |
| Pagador diferente do sacado (PIX de terceiro pagando título de cliente) | **0 observado** | — | — | — | — |
| Um pagamento para vários títulos | resolvido na regra 3 da tabela 4.2 (10 linhas) | — | — | — | motor nativo |
| Repasse de adquirente de cartão | **0 no Itaú** em out/2026 | — | — | As contas de cartão do Omie não têm extrato (tabela 4.1) | [S] sai em outra conta ou não é lançado |
| Título em duplicidade | não medido | — | — | — | — |

\* As linhas da categoria "aproximado" aparecem distribuídas nas causas acima.

**Conclusão do diagnóstico [V para a Oben de out/2026, S para o resto]:** cerca de **95% do resíduo segue um padrão estável de descrição bancária e contraparte**. O que exige julgamento real (PIX de terceiro sem título, diferença de valor sem composição) fica em **dezenas de reais a poucos milhares, menos de 10 linhas no mês**.

### 4.4 Problemas de origem que tornariam a automação frágil

1. **Extrato não entra no Omie** (Itaú, 3 empresas) [V]. Esta é a causa nº 1. Nenhuma camada de IA conserta isso.
2. **Desconto de duplicatas fora do livro** [V padrão; S modelagem]. O mesmo dinheiro aparece duas vezes (crédito da operação no banco + baixa do boleto no Omie), e a outra perna nunca aparece. Isso contamina DRE caixa, fluxo de caixa e aging.
3. **Movimentação do sócio e intragrupo sem lançamento** [V]: 22 linhas e R$ 127 mil em um mês.
4. **Conta "PIX - Itaú" separada da conta Itaú** no Omie (Colacor e SC), quando no banco é a mesma conta [V em `ListarContasCorrentes`; o spec §1 confirma]. Toda regra precisa mapear 1 conta bancária para N contas correntes (o `banco_conta_omie` já faz isso).
5. **Espelho do Supabase sem CPF/CNPJ**: `fin_contas_receber.cnpj_cpf` está vazio em 100% dos títulos de 12 meses, e `fin_contas_pagar` está sem documento e sem categoria em 100% dos últimos 120 dias [V `psql-ro`]. O dado existe no Omie (`cDocCliente` no extrato, `cCPFCNPJCliente` no `mf`), mas não chega às tabelas. Isso impede casar pela contraparte usando o espelho.
6. **CP atrasados** nos últimos 90 dias: Colacor 77 (R$ 134 mil), Oben 76 (R$ 268 mil), SC 21 [V `psql-ro`]. Parte deve ter sido paga no Bankline e não baixada (spec §1) [S]. Em out/2026, os boletos de fornecedor da Oben casaram 30 de 33 [V], então o atraso na baixa se concentra em PIX.
7. Cadastros: **0 CPF/CNPJ com mais de um cadastro** nas movimentações de 90 dias. Colacor SC tem **107 de 600** lançamentos sem documento do cliente [V].

## 5. Arquiteturas e recomendação

| | A. Religar a fonte + processo | B. Fila de leitura com regras (F2 do spec) | C. B + escrita no Omie + agente de IA |
|---|---|---|---|
| O que é | Ligar o extrato Itaú no Omie (Open Finance D-1, ou OFX semanal); modelar o desconto de duplicatas; cadastrar regras/categorias para tarifa, giro e sócio | O OFX entra no Afiação (F1, já existe); motor de regras + apelidos classifica cada linha como `ja_registrado` / `baixa_proposta` / `lancamento_proposto` / `sem_evidencia`; o humano executa no Omie | Igual a B, mais `LancarRecebimento`/`IncluirLancCC`/`Conciliar*` aprovados pela fila (F3); LLM propõe casamento com justificativa para o `sem_evidencia`; autonomia por categoria |
| Esforço | Dias, e é processo (founder + administrativo + contabilidade) | 2–3 semanas | +4–6 semanas, money-path completo (§4b do spec) |
| Risco | Baixo: o Omie concilia sozinho; nada escreve pelo app | Baixo: só leitura | Alto: escrita financeira, rate-limit/425, resultado desconhecido, recálculo de snapshots |
| Resolve do resíduo medido | Os 35% do motor nativo voltam a funcionar, e com o desconto modelado o resíduo de boletos some. Estimo 60–70% do valor resolvido sem código [S] | +~95% do resíduo vira proposta determinística [S, extrapolado da Oben de out] | +os <5% de julgamento |
| Custo de operação | ~0 | Upload do OFX (até a F4 com API Itaú) + revisão da fila | Tokens + revisão + vigilância de escrita |

### Recomendação: **A agora, B em seguida. C não, por enquanto.**

**O agente não se justifica** com o resíduo medido: menos de 10 linhas por mês de julgamento na conta principal. Um agente ali custa mais em vigilância do que economiza. O ganho grande vem de **religar o extrato** e **modelar o desconto de duplicatas**. Reabrir a decisão sobre C só quando a fila de B tiver medido mais de ~50 linhas por mês de `sem_evidencia` (critério de fase N+1 do CLAUDE.md).

Detalhe de B, que é a peça que vira código:

- **Onde roda**
  - Edge `banco-extrato-importar` (já existe), no upload do OFX.
  - Nova RPC SQL pura `banco_conciliacao_classificar(company, banco_conta_id, periodo)`, disparada ao fim do import e por `pg_cron` diário depois do `fin-sync-mov-2x`. Ela lê só tabelas locais (`banco_extrato_linha`, `fin_movimentacoes`, títulos) e **não chama o Omie**, então não disputa cota.
  - **Não precisa de VPS nem de Claude headless.**
- **Esquema** (tabelas novas, RLS por `fin_user_can_access`, escritor único por tabela):
  - `banco_conciliacao`: UNIQUE `(banco_extrato_linha_id)`. Colunas: `estado`, `regra_id`, `regra_versao`, `alvo_tipo` (baixa | titulo | lanc_cc_proposto), `alvo_omie_ncodbaixa`, `alvo_omie_codigo_lancamento`, `diferenca_centavos`, `composicao jsonb` (só leitura, escritor único), `decidido_por`, `decidido_em`, `decisao`.
  - `banco_contraparte_apelido`: `(company, doc_digitos | padrao_descricao)` → `tipo` (cliente | fornecedor | socio | intragrupo | banco), `omie_codigo_cliente`, `categoria`, `omie_ncodcc_destino`, `criado_por`. A chave é o CPF/CNPJ que o OFX já traz.
  - `banco_regra`: versionada, com `padrao`, `sentido`, `acao` e `ativa`.
  - `banco_conciliacao_evento`: log append-only (quem, quando, de qual estado para qual).
- **Ferramentas, se C vier um dia**
  - Leitura: `ListarMovimentos`, `ListarContasReceber/Pagar`, `ListarLancCC`, `ConsultaLancCC`.
  - Escrita, sempre pela fila aprovada e nunca por decisão do LLM: `LancarRecebimento`, `LancarPagamento`, `IncluirLancCC`, `ConciliarLancCC`, `ConciliarRecebimento`.
- **Como medir acerto**
  - Gabarito 1: os 450 lançamentos conciliados do Omie.CASH da Colacor SC (`ConsultaLancCC.cIdentLanc` liga ao extrato importado) [S, não lido].
  - Gabarito 2: o histórico Itaú até nov/2025, quando havia extrato e conciliação manual. Peço OFX de 2–3 meses de 2025 e comparo com `dDtConcilia`.
  - Métrica: precisão por regra (proposta = o que o humano conciliou). A regra só ganha "auto" acima de 99% de precisão com n ≥ 50.
- **Primeiro incremento, em poucos dias**
  1. Founder: ativar o **Open Finance Itaú no Omie** nas 3 empresas (Finanças → Open Finance; exige CPF no perfil e aprovador no banco), ou importar no Omie o OFX de nov–dez. O motor nativo volta a rodar no mesmo dia.
  2. Com a contabilidade: decidir como lançar o **desconto de duplicatas** (conta de passivo ou de antecipação) e cadastrar no Omie as categorias de tarifa, IOF, giro e retirada do sócio.
  3. No Afiação, depois do OK: uma tela só leitura "OFX × Omie" na F1, rodando as regras deste relatório (a lógica de `casar.py` vira uma RPC testada), para a Oben de out–nov. Isso mede o resíduo real com o extrato religado, antes de qualquer fila.

## 6. Perguntas que só você pode responder

1. Dá para ativar o **Open Finance do Itaú no Omie** (quem é o aprovador no banco)? Ou prefere manter o OFX entrando só no Afiação (o que obriga a fila B, porque o Omie não lê o OFX do app)?
2. Como a contabilidade quer ver o **desconto de duplicatas**: empréstimo (passivo) ou antecipação de recebíveis? Os títulos descontados devem baixar contra qual conta?
3. ~~Os PIX para e de "LU* CO* SA* LI*" são retirada ou aporte?~~ **Respondida em 2026-12-12** (ver §7, regra R1). Continua em aberto: os PIX de "OB* CO*" vêm de qual CNPJ do grupo?
4. Quem baixa à mão hoje, e quantas horas por semana gasta? É o denominador para medir o ganho.
5. As **contas de cartão** (Visa, Master, Elo…) e a **Caixinha/Cheque** precisam ser conciliadas, ou são contas de passagem que podem ser zeradas por regra?
6. Você consegue exportar **OFX de Colacor e Colacor SC** (out–nov) para o Afiação? Sem eles, o diagnóstico por causa dessas duas é extrapolação.
7. Topa abrir um **app Omie de teste** (ou autorizar uma prova controlada em um título) para confirmar a semântica de `ConciliarLancCC` antes de qualquer F3?

## 7. Decisões do founder e regras derivadas

### R1 — PIX entre o banco e o CPF do sócio (decidido em 2026-12-12)

**Decisão [V, founder no chat]:** os PIX **enviados** ao CPF do sócio são **retiradas do sócio**.

**PIX recebidos do mesmo CPF:** ficam em aberto. A recomendação é lançar enviados e recebidos numa única **conta corrente do sócio** e deixar o saldo líquido do período para a contabilidade classificar no fechamento (pró-labore, distribuição de lucros, aporte ou mútuo). A classificação muda a tributação, então quem decide é a contabilidade [S, depende da contabilidade].

**Regra (para o motor da F2):**

| Campo | Valor |
|---|---|
| Gatilho | linha do extrato com `sentido` D, descrição contendo `PIX ENVIADO`, e CPF do favorecido (extraído do texto do OFX) = CPF do sócio cadastrado em `banco_contraparte_apelido` com `tipo = socio` |
| Ação proposta | `lancamento_proposto`: `IncluirLancCC` na conta corrente do Omie mapeada pelo `banco_conta_omie`, categoria **"Retirada do sócio"** (a criar no Omie, nas 3 empresas), `nCodCliente` = cadastro do sócio, `cObs` = id bancário da linha |
| Gatilho espelho | `sentido` C, `PIX RECEBIDO`/`PIX QR`, mesmo CPF → `lancamento_proposto` com categoria "Conta corrente do sócio – entrada" até a contabilidade responder |
| Nunca | casar com título de cliente ou fornecedor, nem baixar CP/CR; o CPF do sócio sai da busca de títulos |
| Chave | o CPF fica só na tabela de apelidos (RLS, escritor único). Nada de CPF em código, log ou relatório |
| Escopo medido | Oben out/2026: **16 PIX enviados (R$ 97.287,74)** e **5 PIX recebidos (R$ 32.757,49)** com esse CPF [V, contagem direta no OFX `banco_extrato_linha`]. Alguns entraram no motor nativo por coincidência de valor com títulos já pagos, o que mostra o risco: a regra R1 roda **antes** da busca de títulos |
| Pré-requisito | categoria "Retirada do sócio" criada no Omie (founder ou contabilidade) |
