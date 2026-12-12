# Auditoria Fiscal e de Margem — benchmark Omie IA Fiscal → programa em fases

> **Status:** spec · aguardando decisão do founder (só docs, nada implementado).
> **Fonte:** https://store.omie.com.br/apps/omie-ia-fiscal (lida em 2026-12-12, renderizada no navegador).
> **Brainstorming:** Fable 5.2 (mapa do app com `arquivo:linha`) + Codex `gpt-6.3-astra` reasoning `max`
> (parecer de produto/arquitetura, 334s) + medição read-only na produção (`psql-ro`).
> **Linhagem:** completa a fase 2 deferida de
> [2026-05-24-financeiro-regime-tributario-design.md](2026-05-24-financeiro-regime-tributario-design.md)
> ("efeito do crédito tributário no preço líquido, simulação de NCM/CFOP/CST por item").

## 1. Resposta curta

**Replicar o Omie IA Fiscal inteiro é má ideia; fazer algo mais útil do que ele, não.**

O Omie IA Fiscal é um **motor de conteúdo tributário**: sugere ICMS/ST/DIFAL/FCP/IPI/PIS/COFINS/CST/CFOP,
textos legais e IBS/CBS por produto, monitorando 30+ publicações legais. A parte cara dele é o
**conteúdo** (27 UFs, convênios, protocolos, vigências), não a fórmula. Custa R$ 2,4 mil a R$ 15,6 mil por ano.
Montar uma "empresa de conteúdo tributário" dentro do grupo custa mais do que isso só em manutenção, e
traz responsabilidade legal.

O Afiação tem uma vantagem que o Omie IA Fiscal não tem: conhece **CMC, régua de preço, cotação,
cliente, fornecedor e o resultado da venda**. O produto que vale construir responde 4 perguntas que um
app genérico de sugestão não responde:

1. **Depois de faturar:** a nota saiu como o pedido previa? Onde a margem real divergiu da prevista, e quanto disso é fiscal?
2. **Antes de vender:** quanto o cliente vai pagar de fato (total da NF com ST/IPI quando cabível; DIFAL **não** soma ao total automaticamente: depende de quem é o responsável) e quanto vamos ganhar?
3. **Antes de comprar:** qual o custo líquido considerando os créditos aproveitáveis?
4. **Antes de mudar uma regra** (incluindo a reforma IBS/CBS): quais SKUs, clientes e margens mudam?

Arquitetura: **A (auditor em modo sombra) → C (API fiscal comprada + nossa camada) → B (motor próprio com escrita no Omie, talvez nunca)**.
O Omie continua emissor; o contador continua a autoridade fiscal; o Afiação vira a camada de **decisão comercial**.

## 2. Práticas do benchmark (o que o Omie IA Fiscal faz)

| # | Prática |
|---|---|
| P1 | Sugere ICMS, ICMS-ST, ICMS interestadual, FCP, IPI, PIS, COFINS, CST, alíquotas e reduções de base por produto |
| P2 | Sugere CFOP |
| P3 | Sugere textos legais para as informações adicionais da NF-e |
| P4 | Já calcula e exibe IBS/CBS (reforma tributária) |
| P5 | Monitora produtos com código, descrição e NCM, exceto tipo SPED 07/08/09 |
| P6 | Acompanha 30+ publicações legais e atualiza as regras sozinho |
| P7 | Usa dados de empresa, produto (NCM/tipo/origem), cliente, pedido e UFs de destino |
| P8 | Só NF-e de venda: não cobre triangular, armazenagem, transferência, brinde, devolução, importação, NFC-e nem regimes especiais |
| P9 | Integração nativa no ERP (a sugestão vira parametrização) |
| P10 | É sugestão: não define a regra de cálculo, o humano pode alterar |

## 3. Tabela de gaps (evidência medida em 2026-12-12)

Legenda: 🔴 gap · 🟡 tem-parcial · 🟢 tem. Toda a capacidade fiscal existente é **staff**; nada fiscal chega ao cliente.

| # | Prática | Estado | Persona | Evidência (`arquivo:linha`) | Nota |
|---|---|---|---|---|---|
| 1 | Sugestão de tributação produto×UF×cliente (P1) | 🔴 gap | — | `csosn`, `mva`, `aliquota_icms`, `consumidor_final` = 0 arquivos | O único vestígio é copiar o CFOP já existente na edição de PV (`supabase/functions/omie-vendas-sync/edicao-omie.ts:536`) |
| 2 | Classificação fiscal assistida (NCM por descrição) | 🔴 gap | — | nenhum prompt de edge cita `ncm` | `_shared/anthropic.ts:11` (`MODELO_PADRAO`) está pronto para reuso |
| 3 | IBS/CBS (P4) | 🔴 gap no app | — | `\bibs\b\|\bcbs\b` = 0 arquivos em `src/` e `supabase/functions/` | **Mas o dado já chega:** `venda_items_history.raw_data->'prod'` tem `vIBS`, `vCbs`, `pAliqCbs`, `vBCIbsCbs` (7.339 de 8.867 itens com valor > 0) |
| 4 | Monitoramento de legislação (P6) | 🔴 gap | — | `ibpt`, `mva` = 0 arquivos | Não construir; comprar se a fase 3 provar a necessidade |
| 5 | Cadastro fiscal do produto (P5/P7) | 🟡 parcial | staff | `omie-sync-metadados/index.ts:254` (tipo SPED), `:266` (NCM) | **Sem CEST e sem origem** no cadastro. CFOP do catálogo: 0 de 8.107 (`edicao-omie.ts:538`). A origem existe por item da NF (`raw_data->'prod'->>'cOrigem'`) |
| 6 | Dados fiscais do cliente (P7) | 🟡 parcial | staff | `omie-cliente/index.ts:95,1040` (IE lida ao vivo); `omie-cliente-trocar-vendedor/decisao.ts:352` | IE, contribuinte e Simples **não são persistidos**. `venda_items_history.cliente_uf` está **NULL em 100%** das linhas |
| 7 | Leitura de NF-e emitidas com imposto por item | 🟡 parcial | staff | `omie-sync-vendas-items/index.ts:2` (ListarNF → `venda_items_history`) | O `raw_data` já traz `vICMS`, `pICMS`, `vBCST`, `pMVAST`, `pRedBC`, `vICMDest` (DIFAL), `vPIS`, `vCOFINS`, `cOrigem`, `nCMCUnitario`. **Não traz** `vICMSST`/`vST`, CST/CSOSN, `indFinal`, `indIEDest` nem UF do destinatário: o `ListarNF` sozinho não basta para auditar ST nem destino (precisa do XML via `ObterNfe`). Nada extrai o que existe para coluna ou tela |
| 8 | Leitura de NF-e recebidas (crédito na compra) | 🟡 parcial | staff | `nfe_recebimentos.xml_completo` (`omie-nfe-webhook/index.ts:126,219`) | XML completo guardado; impostos por item não extraídos |
| 9 | Auditoria esperado × emitido | 🟡 parcial (só IPI de compra) | staff | `src/lib/reposicao/sayerlack-scraping-pedido.ts:101,296` | IPI do portal Sayerlack conferido contra `ipi_aliquota_ncm`. É o molde do auditor |
| 10 | Tabela de alíquota com proveniência | 🟡 parcial (só IPI) | staff | `ipi_aliquota_ncm` (ncm, aliquota_pct, fonte, evidencia, medido_em) | Molde para ICMS interestadual, MVA, IBS/CBS |
| 11 | Imposto no preço/margem | 🟡 parcial | staff | `private.regua_piso_calc(p_cmc, p_aliquota, …)`; `get_regua_preco` com alíquota única de config (default 0,15) | Uma alíquota por empresa, não por produto×UF×cliente. CMC sem crédito de imposto |
| 12 | Textos legais (P3) | 🟡 parcial | staff | `src/lib/pedidosProgramados/helpers.ts:12,101` | Texto livre por conta, só em pedido programado |
| 13 | Regime tributário das empresas | 🟢 tem | staff | `supabase/functions/fin-regime-tributario/index.ts:2`; `fin_regime_inputs` | Oben e Colacor no Presumido, Colacor SC no Simples |
| 14 | LLM em edge com gate | 🟢 tem | staff | `_shared/anthropic.ts:11`, `_shared/auth.ts:45` (`authorizeCronOrStaff`) | 10 consumidores |

### 3.1 Medição da Fase 0 já feita (read-only, `venda_items_history`, 2026-12-12)

| Empresa | Período | Itens | NFs | Valor | Itens com ST (`vBCST>0`) | Itens com DIFAL (`vICMDest>0`) | Itens com IBS/CBS | CFOPs distintos | `cliente_uf` preenchido |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|
| OBEN | 2025-10-21 → 2026-12-11 | 8.867 | 4.085 | R$ 4,80 mi | 0 | 15 | 7.339 | 5 | 0 |

Leituras:
- **Só a Oben** tem NF de saída sincronizada. Colacor e Colacor SC estão fora.
- **R$ 4,8 mi em ~14 meses parece baixo para a Oben**: confirmar a cobertura contra o total do Omie antes de usar como denominador. Pode ser a mesma família de truncamento de sync que outras sessões estão tratando.
- **"ST = 0" NÃO está demonstrado.** `vBCST` e `pMVAST` são zero em 100% dos itens, mas o payload não tem `vICMSST`/`vST` nem CST, e a ST pode ter sido retida antes (CST 60, `vICMSSTRet`), o que é comum em revenda de tinta. Só a amostra do XML autorizado responde.
- **`cliente_uf` vazio em 100%** bloqueia qualquer análise por destino. A correção vem da **nota** (UF do destinatário, UF de entrega, `indFinal`, `indIEDest` no XML), **nunca** do cadastro atual do cliente: o cadastro de hoje contamina o passado.
- **105 itens com `nCMCUnitario = 0`**: CMC zero é sentinela de "sem movimento de estoque", não custo zero. Excluir da margem até haver evidência.
- **Chaves de IBS variam** (`vIBS` em 7.326 itens, `pAliqIBSUf` em 7.341, `vBCIbsCbs` em 7.340) e a documentação da Omie usa outra capitalização (`vIbs`, `pAliqIBSUF`). O extrator precisa tratar variantes e contar o que não reconheceu.
- **IBS/CBS de 2026 destacado não é custo.** Em 2026 o destaque é de teste, com dispensa condicionada, e não entra no total da nota. Separar destacado, devido, dispensado e compensado.

## 4. O que NÃO construir

- **Motor de conteúdo tributário nacional** (27 UFs, convênios, MVA por protocolo, monitoramento legislativo). Se a fase 3 provar a necessidade, comprar (API comercial ou o próprio Omie IA Fiscal).
- **Tributação como propriedade fixa do produto** (`produto.icms = 18`). O modelo certo é `tratamento = resolver(contexto_da_operação, data, versão_da_regra)`: o mesmo SKU para dois clientes na mesma UF pode ter tratamentos diferentes.
- **Escrita fiscal no Omie** antes de existir volume repetitivo provado e fluxo de aprovação nominal.
- **LLM decidindo alíquota, ST, benefício ou NCM final.** O LLM só sugere candidatos de NCM e aponta descrição insuficiente, sempre com revisão humana. Uma 2ª chamada de LLM não valida a 1ª.
- **Herança de regra entre CNPJs.** O que vale para a Oben não vale automaticamente para a Colacor.
- **Contar multa hipotética evitada ou valor nominal de divergência como economia.** A métrica é margem preservada **confirmada pelo financeiro**.

## 5. Invariantes (money-path)

1. **Ausente ≠ zero.** Cada componente tributário tem estado explícito: `unknown`, `not_applicable`, `exempt`, `zero_rate`, `calculated`, `pending_review` ou `error`. Proibido `COALESCE(aliquota, 0)`. Margem com tributo desconhecido vira `null` com baixa confiança, nunca um número.
2. **Fail-closed.** Faltou insumo, houve conflito de regras ou o fornecedor caiu: o cenário não aparece como validado, nenhum preço é recomendado como "fiscalmente seguro", nada é escrito no ERP. O auditor **nunca** bloqueia o faturamento no Omie.
3. **Reproduzível.** Cada simulação guarda insumos, empresa, regime, data da operação, versão da regra, fonte, versão do algoritmo, resultado e decisão humana. A vigência da regra e a data em que o sistema soube dela são colunas separadas (bitemporal).
4. **Fotografia imutável da negociação.** Comparar a NF com o pedido **atual** esconde justamente a divergência procurada. A cotação aceita e os componentes da margem são congelados no aceite.
5. **Não somar o XML cegamente.** Separar imposto próprio, ST retida, acréscimo ao documento (IPI/ST por fora), custo suportado pela empresa e crédito recuperável. Somar todos os campos tributários fabrica margem.
6. **Reconciliação honesta.** Faturamento parcial, 1 pedido → N notas, cancelamento, rateio de frete/desconto, unidade, arredondamento: diferença explicável por isso **não** vira alerta fiscal.
7. **Crédito não é descontado duas vezes.** Antes de qualquer custo líquido, documentar o que já está embutido no CMC (o `nCMCUnitario` do Omie, `_shared/cost-compute.ts`).
8. Tabela nova com RLS; gate de staff na fronteira; sinal money-path em coluna dedicada com 1 escritor (nunca jsonb multi-writer).
9. **`unknown` não some na agregação.** `SUM` ignora `NULL`: todo total carrega a **cobertura monetária** dos componentes obrigatórios, e um consolidado com lacuna nunca aparece como completo.
10. **A decomposição fecha em centavos.** `Δmargem = Δreceita − Δcusto − Δfrete − Δtributos − Δdemais`, com sinal explícito e residual registrado. Se não fecha, não publica.
11. **Conservação de quantidade.** Item do pedido × item da NF (`nIdItemPedido` com `cDetalhesPedido=S`) sem dupla alocação, com saldo faturável controlado.
12. **Contexto fiscal vem da nota**, não do cadastro atual. Inferência pelo cadastro é marcada como inferência e fica fora da homologação.
13. **Benefício só contra contrafactual documentado**, sem dupla contagem.

## 6. Arquitetura

```
Omie (emissor, inalterado)
   │  syncs existentes: omie-sync-vendas-items (NF saída), omie-nfe-webhook (NF entrada), omie-sync-metadados (produto)
   ▼
Normalização fiscal (Postgres, SQL puro)
   fiscal_nfe_item_tributos  ← extraído de venda_items_history.raw_data / nfe_recebimentos.xml_completo
   │
   ├─► Qualidade cadastral (NCM/CEST/origem/tipo; divergência entre CNPJs; NCM do fornecedor × nosso)
   ├─► Anomalia histórica (mesmo SKU+cenário com tratamento diferente do habitual)
   ├─► Pedido × NF (fotografia da negociação × nota emitida)
   └─► Margem prevista × realizada (decomposta: custo, desconto, frete, fiscal)
   ▼
Fila de achados (impacto R$ × recorrência × gravidade) → revisão humana (fiscal/financeiro) → decisão registrada
```

Na fase 3 entra o contrato `FiscalProvider.resolve(contexto, data) → FiscalResult` (status
`resolved | partial | unknown | blocked`, fonte, versão, vigência, componentes, referências legais,
`missingInputs`, `requiresHumanReview`), com 3 implementações: `RegrasHomologadasProvider` (matriz pequena do contador),
`ApiComercialProvider` (adaptador isolado em edge) e `HistoricoProvider` (só detecta anomalia, **nunca** aprova).

Divisão: **Postgres** normaliza, calcula com `numeric`, reconcilia em lote e versiona. **Edge Deno** fala com fornecedor
externo e LLM (gate `authorizeCronOrStaff`, `ANTHROPIC_API_KEY` + `MODELO_PADRAO`). **React** mostra a fila, a explicação e a aprovação.

## 7. Onde mais o comportamento aparece (definição de pronto)

- Telas: nova `/financeiro/fiscal` (fila de achados + qualidade cadastral); `/financeiro/tributario` ganha o bloco IBS/CBS; na fase 4, a cotação/novo pedido do vendedor (`sales/*`).
- Régua de preço: `get_regua_preco` deixa de usar alíquota única só na fase 4, atrás de flag e com fallback `null` (nunca 15% fabricado).
- Reposição: custo líquido (fora do programa comprometido; volta com evidência) toca `cost-compute`/CMC, então é money-path com prova SQL.
- Cliente final: **nada** muda para o comprador até a fase 4 (e mesmo lá só o total estimado, se o founder decidir expor).

## 8. Critério de sucesso

Primeiro relatório para a direção (fim da fase 1): "Nos últimos 90 dias analisamos X% do faturamento da Oben
(cobertura conferida contra fonte independente); há R$ Y de **exposição** em divergências investigadas; 10 combinações
produto×destino concentram W%". A fase 1 entrega exposição, **não** economia. "Margem preservada" só entra quando houver
intervenção comprovada contra um contrafactual documentado (fase 2 em diante), confirmada pelo financeiro. Secundárias:
% do faturamento com cenário fiscal conhecido, taxa de falso positivo em amostra estratificada, tempo de resolução,
reincidência após saneamento.

## 9. Revisão adversarial do Codex (2026-12-12, `xhigh`, 248s): o que mudou

Veredito do Codex: **aprovar só a fase 0 revisada.** Incorporado nesta spec e no plano:

- DIFAL não soma ao total da NF por padrão (§1 corrigido).
- "ST = 0" não demonstrado, e o `ListarNF` não traz CST, `vICMSST`, UF nem indicadores do destinatário. A medição em produção confirmou (§3.1). A fase 0 ganha a **amostra de XML via `ObterNfe`** antes de qualquer backfill.
- CMC zero é sentinela; o que o CMC já embute de tributo é auditado **antes** da fase 2, não na fase 5.
- Dependência circular entre as fases 2 e 3: sem uma referência mínima do contador, a diferença contra a alíquota única de 15% mede o erro da estimativa, não perda fiscal. A referência mínima sobe para a fase 0.
- O denominador do PR0.1 não pode vir da mesma API que talvez esteja truncando: reconciliar com relatório independente (ERP/escrituração), por chave, quantidade e valor.
- A fotografia da negociação começa logo após a fase 0 (quanto antes, mais histórico prospectivo).
- PRs grandes fatiados (extrator por família de tributo; detector SQL → persistência → tela). Sinais com amostra estratificada e mínimo de observações. Bateria da fase 3 com casos cegos e medição de cobertura (recusar tudo não pode passar).
- Cortados do programa comprometido: sync de Colacor/Colacor SC, `HistoricoProvider`, calculadora inversa, simulador completo da reforma, LLM e escrita no ERP. Cada um volta só com evidência própria.
- Presumido confirmado: PIS/COFINS cumulativo sem crédito ordinário; crédito de IPI não é presumível para revendedor.

### ⚠️ Urgência fora do software: crédito presumido de CBS sobre estoque

O Codex aponta que a LC 214/2025 (art. 381) e o regulamento (Decreto 12.955/2026, arts. 605–610) preveem **crédito
presumido de CBS sobre o estoque existente**, inclusive para quem está no regime cumulativo, com inventário referido a
**31/12/2026**, ou seja, daqui a 19 dias. **Não verificado por esta sessão** (o Codex citou a fonte; ninguém leu o texto
legal). É uma pergunta para o contador **esta semana**, independente deste programa. Se proceder, o inventário valorizado
da Oben no fechamento do ano é o insumo, e o Afiação já tem estoque e CMC para ajudar a montá-lo.

O plano de implementação está em
[docs/superpowers/plans/2026-12-12-auditoria-fiscal-margem.md](../plans/2026-12-12-auditoria-fiscal-margem.md).
