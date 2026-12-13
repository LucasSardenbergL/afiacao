# Plano — Auditoria Fiscal e de Margem (benchmark Omie IA Fiscal)

> Spec: [2026-12-12-auditoria-fiscal-margem-design.md](../specs/2026-12-12-auditoria-fiscal-margem-design.md) (§9 = o que a revisão do Codex mudou).
> Regra do programa: **fase N+1 só com SINAL da fase N** (CLAUDE.md). Cada PR é pequeno e auto-mergeável.
> Rótulos de deploy: 🟣 migration (`lovable-db-operator`) · 💬 edge (ledger `pendencias:deploy`) · 🖱️ Publish.
> 🟥 = money-path → `prove-sql-money-path` + Codex adversarial.
> Escopo comprometido: **só Oben, só NF-e de venda normal de mercadoria**, sem escrita no Omie, sem API paga, sem LLM.
> Sequência (Codex): cobertura independente → amostra XML × API → referência mínima do contador + auditoria do CMC →
> fotografia prospectiva → um detector validado → conciliação de margem → decisão build × buy.

> **Estado (2026-12-12): ⏸️ PROGRAMA PARADO NO RELATÓRIO.** A Fase 0 terminou (#4615 · #4617 · #4619 · #4620) e o
> sinal **não** foi atingido — ver o veredito ao fim da Fase 0 e o relatório
> [`docs/historico/fiscal-fase0-medicao.md`](../../historico/fiscal-fase0-medicao.md). Fases 1–4 ficam ⏸️ até as 3 condições de reabertura.

## ⚠️ Paralelo, fora do software (urgente, prazo 31/12/2026)

- 🧭 **Perguntar ao contador sobre o crédito presumido de CBS sobre estoque** (LC 214/2025 art. 381; Decreto 12.955/2026
  arts. 605–610, segundo o Codex; **não verificado**). Se proceder, a Oben precisa do inventário valorizado no fechamento do ano.
  Ação do founder; o Afiação pode ajudar com estoque + CMC num relatório pontual, se pedirem.

## Fase 0 — Descobrir se há dinheiro na mesa

- ✅ [#4615](https://github.com/LucasSardenbergL/afiacao/pull/4615) **PR0.1 — Cobertura com denominador independente.** Reconciliar `venda_items_history` (Oben, por mês) com fonte **que não é
  a mesma API** (relatório do ERP ou escrituração/SPED), por chave, quantidade e valor. Resultado em `docs/historico/`. Se < 95%,
  o próximo passo é consertar o sync. Script read-only.
- ✅ [#4617](https://github.com/LucasSardenbergL/afiacao/pull/4617) **PR0.2 — Amostra do XML autorizado (`ObterNfe`) × `ListarNF`.** ~100 notas estratificadas (UF, CFOP, família). Medir o que só
  o XML tem: CST/CSOSN, `vICMSST`/`vST`/`vICMSSTRet`, UF do destinatário e de entrega, `indFinal`, `indIEDest`, `vNF`. Decide se a
  ingestão fiscal passa a guardar o XML. Script read-only.
- ✅ [#4619](https://github.com/LucasSardenbergL/afiacao/pull/4619) **PR0.3 — Relatório exploratório (SQL read-only versionado em `db/`).** Pareto de SKUs e de cenários, ST real (com a amostra
  do PR0.2), DIFAL, IBS/CBS (destacado ≠ custo), CMC zero, variantes de chave do `raw_data`. Entregue ao revisor fiscal.
- ✅ [#4620](https://github.com/LucasSardenbergL/afiacao/pull/4620) **PR0.4 — Referência mínima do contador + auditoria do CMC.** (a) 20–30 operações do Pareto com tratamento esperado escrito
  pelo contador; (b) documento do que o CMC do Omie já embute de tributo (ajustes tributários, IPI, ST). Sem isso a fase 2 mede
  erro da alíquota única de 15%, não perda fiscal. Doc + fixture; sem código de produto.

**SINAL para seguir:** cobertura ≥ 95% (independente) **e** amostra estratificada revisada pelo fiscal (mínimo de observações
fixado antes de olhar) com ≥ 1 problema recorrente e acionável. Sem isso, o programa para no relatório (decisão válida).

**Resultado (2026-12-12): ❌ sinal NÃO atingido → programa parado no relatório.**
- (A) cobertura: 97,8% por chave e 96,7% por valor no total, mas **maio/2026 em 75,7%** (defeito do sync; os outros 14 meses ≥ 96,2%).
  **Re-medido em 2026-12-13, depois do backfill (#4624):** maio em 99,6% por chave e 95,1% por valor; total 99,3% / 98,0% ⇒ (A) ✅. O sinal segue parado por (B).
- (B) recorrente pelo critério pré-registrado: **0 de 39** cenários com tratamento divergente; acionável: 🧭 sem revisor fiscal.
- Hipóteses exploratórias (não contam como sinal — nasceram depois de olhar os dados): **H1** ICMS 31% na venda interna de
  solventes (exposição contrafactual de R$ 41,8 mil se o certo fosse 18%); **H2** zero ST na saída com CEST do segmento 24 na compra.
- Achado que vale independente do veredito: o espelho conta NFs que não são venda (33 números inutilizados, 44 sumidas do
  `ListarNF`); e a margem com o CMC do Omie **pode** contar o ICMS duas vezes (hipótese, não confirmada).

**Para reabrir (cada item é de outra sessão/pessoa):**
1. 🔧 Sessão do sync refaz maio/2026 e re-roda a cobertura do PR0.1.
2. 🧭 Founder envia ao contador o template do PR0.4-a (`db/2026-12-12-fiscal-fase0-referencia-contador-oben.sql`), **às cegas**
   (sem as colunas `picms_aplicado`, `cst_aplicado`, `st_aplicada`), junto com H1 e H2.
3. Se o gabarito divergir do aplicado em H1 ou H2: **pré-registrar** amostra nova só daquele cenário (N e reposição fixados antes)
   e medir. Só esse resultado vale como sinal (B) e destrava a Fase 1.

## Fase 1 — Ingestão fiscal + 1 detector validado

- ⏸️ **PR1.1 — Contexto fiscal da nota.** UF do destinatário/entrega, `indFinal`, `indIEDest` vindos da nota (XML se o PR0.2 mandar),
  com backfill idempotente. Cadastro atual só como inferência marcada. 🟣 💬.
- ⏸️ **PR1.2 — Fotografia imutável da negociação** (começa já, para acumular histórico prospectivo): quantidade, unidade, preço,
  CMC, desconto, frete, régua/alíquota usada, contexto fiscal, versão e reaceites. Append-only, coluna dedicada. 🟥 🟣.
- ⏸️ **PR1.3a — Extrator: identidade do documento + proveniência** (`fiscal_nfe_item_tributos`, chave, versão do extrator, chaves não
  reconhecidas contadas). 🟥 🟣.
- ⏸️ **PR1.3b — Extrator ICMS/ST/FCP/DIFAL.** Ausente → `unknown`, nunca 0. Casos reais positivos/negativos + reconciliação com a amostra XML. 🟥 🟣.
- ⏸️ **PR1.3c — Extrator IPI/PIS/COFINS.** 🟥 🟣.
- ⏸️ **PR1.3d — Extrator IBS/CBS** (destacado, devido, dispensado, compensado; variantes de capitalização). 🟥 🟣.
- ⏸️ **PR1.4 — Primeiro detector, só SQL validado:** grupos comparáveis (SKU × finalidade × regime do destinatário × origem × vigência),
  CFOP divergente como detector separado. Validado contra a referência do PR0.4.
- ⏸️ **PR1.5 — Persistência e decisão** (`fiscal_achados`: evidência, impacto R$ com cobertura monetária, responsável, decisão). 🟥 🟣.
- ⏸️ **PR1.6 — Tela `/financeiro/fiscal`** (fila de achados + qualidade cadastral do Pareto), com sensor de uso no ledger. 🖱️.

**SINAL para a fase 2:** ≥ 70% dos achados **de uma amostra estratificada pré-definida** (mínimo de N observações e cobertura dos
prioritários) marcados "útil" pelo fiscal, medido no ledger. Falso positivo alto → corrigir o detector antes de seguir.

## Fase 2 — Margem prevista × realizada (o diferencial)

- ⏸️ **PR2.1 — Conciliação pedido × NF** por item (`nIdItemPedido`, `cDetalhesPedido=S`): conservação de quantidade, sem dupla
  alocação, saldo faturável, parcial/1→N/cancelamento/rateio/unidade. 🟥.
- ⏸️ **PR2.2 — Decomposição da diferença de margem** que fecha em centavos (`Δmargem = Δreceita − Δcusto − Δfrete − Δtributos − Δdemais`,
  residual registrado), fórmula homologada pelo financeiro. CMC zero excluído. Codex adversarial `max`. 🟥.
- ⏸️ **PR2.3 — Ranking de perda de margem** na `/financeiro/fiscal`, confirmado × estimado rotulados, consolidado nunca "completo" com lacuna. 🖱️.

**SINAL para a fase 3:** componente fiscal recorrente separado das outras causas, com R$ confirmado pelo financeiro contra contrafactual.
Se a maior causa for CMC ou desconto, o programa muda de rumo (também é resultado).

## Fase 3 — Referência fiscal independente (decisão build × buy)

- ⏸️ **PR3.1 — Contrato `FiscalProvider` + `FiscalResult`** (estados explícitos).
- ⏸️ **PR3.2 — Bateria de 50–100 operações** com resposta do contador, **com casos cegos reservados** (exceções e mudanças de vigência).
  Métricas: erro crítico silencioso **e** cobertura (recusar tudo não passa).
- ⏸️ **PR3.3 — `RegrasHomologadasProvider`:** matriz pequena do Pareto, bitemporal, no molde de `ipi_aliquota_ncm`. 🟥 🟣.
- ⏸️ **PR3.4 — Adaptador experimental de API comercial** e/ou trial do Omie IA Fiscal rodando a mesma bateria. 💬.
- ⏸️ **PR3.5 — Doc de decisão build × buy** (cobertura × custo anual × benefício medido nas fases 1–2).

## Fase 4 — Simulação na cotação

- ⏸️ **PR4.1 — Simulação silenciosa** de pedidos novos, comparada com a NF posterior.
- ⏸️ **PR4.2 — Homologação da simulação** (gate intermediário): cobertura mínima, limite de erro monetário, mecanismo de desligamento.
- ⏸️ **PR4.3 — Painel piloto para 2–3 vendedores da Oben** (total estimado, margem, pendências; `unknown` = "sem estimativa"). Sensor. 🖱️.
- ⏸️ **PR4.4 — `get_regua_preco` por contexto fiscal** atrás de flag, fallback `null` (nunca a alíquota única). 🟥 🟣.

## Fora do programa comprometido (volta só com evidência própria)

Sync de NF de Colacor/Colacor SC · `HistoricoProvider` · calculadora inversa · simulador completo da reforma IBS/CBS · LLM para NCM ·
escrita no Omie · custo líquido de compra (créditos) · validação de NCM pelo histórico do Classif e `id_cest`/`origem_mercadoria`
no cadastro (reabrir junto com qualidade cadastral, se o Pareto pedir) · monitoramento legislativo · NFC-e e operações especiais.

## Decisões pendentes do founder

1. **Contador e o crédito presumido de CBS** (prazo 31/12) — independente do programa.
2. Aprovar a **fase 0** (4 PRs de medição, sem código de produto), ou parar aqui.
3. Quem é o **revisor fiscal** (contador externo? alguém interno?). Sem revisor não existe sinal para a fase 1.
4. Vale um **trial do Omie IA Fiscal** na Oben como baseline da fase 3? (R$ 399,90 a R$ 1.299,90/mês, conforme o nº de SKUs.)
