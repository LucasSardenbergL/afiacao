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
| 8 | Rateio GERENCIAL da folha: folha 2.03.* do grupo × % da receita bruta do mês das 3 empresas, SEM a receita intercompany (decisão do founder 2026-11-29); linha "Folha rateada (gerencial)" na DRE de competência (Σ = 0 entre as empresas; DRE por CNPJ intacta); PE da oben lê a MESMA fonte; `fin_custo_rateio` versionada por vigência | #4343 | `db/2026-11-29-fin-rateio-folha.sql` (recibo db:aplicar **#1617**) · sem edge · Publish | validação psql-ro (2 linhas: R$ 21,7k fechada em 2023-01 + `_grupo` vigente; DEFINER com `search_path` endurecido; policy de escrita fora; anon sem EXECUTE) · RPC × recálculo independente idênticos, Σ ajuste 0,00 em 23 meses · Publish `NO_AR=6a5fd2b1e` (`lovable-publish.sh --ate-o-ar`, exit 0) |

### Item 7 — movimentos órfãos do Omie e a nova conferência (2026-11-29 → 12-02)

**Causa da divergência N1** (Itaú/oben set/26: R$ 31.677,31): o sync de `fin_movimentacoes` só fazia upsert. Uma baixa estornada ou refeita no Omie sai do `ListarMovimentos`, mas a linha antiga ficava no espelho para sempre.

**Correção:**
- **#4348 · edge `omie-financeiro` v1.22 · db #1620:** ao completar uma varredura, a linha não vista ganha a 1ª falta. Se faltar de novo no ciclo seguinte, é arquivada em `fin_movimentacoes_ausentes` e removida. O teto é max(20, 2%) por ciclo.
- **#4367 · db #1634/#1641:** a oben abortava a RPC em todo ciclo. Havia 4 duplicatas de chave legada (R$ 3.830,60) que violavam a `fin_movimentacoes_chave_baixa` NOT VALID. Foram arquivadas e a constraint foi validada.
- **Escoamento sem o teto** (`db/2026-12-02-fin-movimentos-ausentes-escoar.sql`, #1675; decisão do founder em 2026-12-01): saiu tudo o que faltou em 2 ciclos completos, num total de **2.817 linhas**. Antes, ~90% das marcadas tinham linha **viva** com o mesmo `omie_codigo_lancamento`, ou seja, o Omie tinha refeito o movimento.
- **Arquivo em 2026-12-02:**

| Empresa | Linhas | Valor |
|---|---|---|
| oben | 2.215 | R$ 323.252,71 |
| colacor | 804 | R$ 26.844,98 |
| colacor_sc | 422 | R$ 7.638,16 |

**Conferência ago–out depois da correção.** A releitura do Omie (`db/2026-12-02-conferencia-saldo-releitura-ago-out26.sql`, #1676) foi necessária: a leitura de 29/11 era um retrato, e desde então entraram baixas com data retroativa. Divergências do N1: **11 → 5**.
- **Fecharam no centavo:** Itaú/oben set e out, Cheque/oben, Itaú/colacor out e as caixinhas.
- **Restam:**
  - Itaú/oben ago: +R$ 2.394,00, sem causa ainda;
  - colacor_sc Omie.CASH ago/out: −R$ 3,98 / −R$ 1,99;
  - Credito Master ago: oben +R$ 2.039,50 e colacor +R$ 175,00. São **lançamentos retroativos no Omie em agosto, feitos depois de 29/11**. Os títulos já os trazem, mas o espelho de movimentos não, porque a janela incremental começa em `hoje − 3 meses` (02/09). Mês com mais de 3 meses que muda no Omie não volta ao espelho sem um backfill.

**DRE** (recálculo ago–dez, #1677–#1679): a remoção das órfãs **não mexe na DRE caixa**. Desde a v1.25 ela é calculada por baixa a partir dos títulos e não lê `fin_movimentacoes`. As órfãs distorciam a conferência, o extrato, o DFC realizado e a NCG. Os únicos deltas foram os recebimentos retroativos: caixa oben ago +R$ 2.039,50 e set +R$ 377,00; colacor ago +R$ 175,00. A competência não mudou.

**Revisão Codex independente pendente** (Caminho B: PG17 falsificável nos 2 idiomas + ensaio na PROD).

#### Item 7 — âncora de valor: ausência só por releitura do título (#4417, 2026-12-03)

A revisão Codex de 02/12 achou um P0: a varredura paginada tratava como ausente uma baixa viva no Omie (data alterada, página saltada, `filtro_data_ate` manual, virada de meia-noite…). A remoção foi suspensa no #4410 (`v_teto := 0`) e **continua suspensa**. Religá-la exige um OK separado do founder.

- **Desenho (edge v1.32):** a varredura só **elege candidatas**. Uma candidata só é ausente se **duas releituras do seu título** (`ListarMovimentos` por `nCodTitulo`, régua estrita de `lerTitulo`, mesmo conjunto de chaves) confirmarem que ela saiu. A RPC v2 `fin_movimentacoes_marcar_ausencia(text,timestamptz,date,date,text[])` marca só as chaves recebidas em `p_confirmadas`.
- **Fail-closed:** não confirmam a chave de hash legado (sem `nCodBaixa`), a dúvida em qualquer leitura, as leituras divergentes, o veto do passe (chave viva em outro título relido) e a falta de budget. Uma leitura coerente que mostre viva uma candidata marcada **limpa** a marca.
- **Testes e revisões:** 11 rodadas de Codex e revisões Fable. Testes Deno com 44 sabotagens vermelhas. PG17 rodado nos 2 idiomas.
- **v1.33 (#4433):** só a re-foto aceita a parcela irmã (`nCodTitRepet`). A confirmação de ausência continua estrita: linha de outro título é prova de vida.
- **Deploy:** RPC v2 aplicada antes. Entre a RPC e a edge, a v1.31 caiu em `erro_rpc` sem marcar. Edge v1.32 no ar às 10:34Z e v1.33 às 13:25Z, ambas com 30/30 hashes. A v1.33 foi atestada pela sonda (recibo #1709, **DEPLOY CONFIRMADO**, fonte `e44ef5a2…`). Sensor Lovable sem edição. Sem Publish.

**Medição (`fin_sync_log.results.<empresa>.ausencia`, 2 ciclos fechados após 10:35Z):**

| ciclo | edge | candidatas | só hash | títulos relidos | não conferidas | duvidosos | confirmadas | marcas limpas |
|---|---|---|---|---|---|---|---|---|
| colacor 13:20 | v1.32 | 12 | 12 | 2/2 | 0 | 0 | **0** | 0 |
| colacor_sc 14:40 | v1.33 | 12 | 7 | 1/6 | 5 | 0 | **0** | 0 |

Leitura dos números:
- **Zero confirmadas e zero marcas novas** desde 10:35Z. O estoque segue nas 140 marcas da v1: colacor 33, colacor_sc 24, oben 83.
- Quase todas as candidatas são **chave de hash legado**, que por desenho nunca confirma.
- As 5 `nao_conferidas` da colacor_sc são títulos sem as duas releituras (tempo, recusa ou erro). Ficaram sem marca: é o fail-closed funcionando.
- `marcas_limpas = 0`: nenhuma das marcas antigas tem candidata relida viva nestes ciclos.
- A oben ainda não fechou ciclo após o deploy.

**Implicação:**
- O recall da v2 em prod hoje é **~0**: candidatas reais quase sempre são hash legado. A v2 não marca nada errado, mas também quase não marca.
- As 140 marcas da v1 não tiram baixa da DRE-caixa hoje: nenhuma é linha `CONTA_CORRENTE_*` (conferido em 02/12).
- Na prática, religar a remoção agora atuaria sobre o estoque da v1, não sobre confirmações da v2. Isso pesa contra religar sem antes revisar as 140.

#### Item 7 — foto sem `nCodBaixa` fora da eleição e limpeza das 140 marcas (v1.34, 2026-12-03)

**Raiz.** O hash legado da chave leva `cStatus` e os valores. A linha sem `nCodBaixa` do título em aberto (`CONTA_A_RECEBER`/`CONTA_A_PAGAR`) ganha chave nova a cada virada de status (A VENCER → VENCE HOJE → ATRASADO). A da previsão (`PREVISAO_PEDIDO_VENDA`/`PREVISAO_ORDEM_SERVICO`) ganha chave nova a cada edição do pedido. A foto antiga fica no espelho, deixa de ser vista e vira candidata. A v1 da RPC a marcava. Desde a v1.32 ela nunca confirma (só `-nCodBaixa` confirma), mas continuava na fila: custava releitura do título quando marcada e inflava `so_hash`.

**Desenho escolhido: (i), tirar a foto da eleição.** Fica fora só a linha com `omie_ncodbaixa` nulo, chave decimal ≥ 0 e grupo **exato** entre os quatro (`elegivelParaAusencia`, `ausencia-movimentos.ts`). Baixa bancária legada sem `nCodBaixa`, grupo nulo ou desconhecido e chave negativa seguem elegíveis. A contagem sai em `confirmacao.fotos_fora_da_eleicao`. As alternativas ficaram de fora: (ii) chave estável sem `cStatus` exigiria migrar identidades gravadas; (iii) aposentar a foto antiga ao gravar a nova mexeria no upsert. Nenhuma das duas cobre dano que a (i) deixe aberto (Codex).

**Estoque das 140 marcas: limpar, sem apagar** (`db/2026-12-03-fin-movimentos-marcas-foto-limpar.sql`):
- A marca não pesa em número nessas linhas. O único leitor que a respeita é a DRE-caixa (`caixa-por-baixa.ts`), e ele só lê baixas `CONTA_CORRENTE_*` com `nCodBaixa`. As views da ótica do título (`v_titulo_baixas` e família) ignoram a marca. No título 9788 da oben a linha viva (R$ 459,80) já vence a marcada (R$ 297,70).
- Sem a limpeza, as 140 ficariam marcadas para sempre: a v2 não marca nem confirma hash, e a v1.34 nem as elege. Depois dela, `ausente_omie_desde` volta a significar "duas releituras confirmaram".
- Precisão: o UPDATE pega a lista explícita das 140 chaves da revisão **e** o predicado da classe. O PRE aborta se houver marca de foto fora da lista ou se uma chave da lista deixou de ser foto. O POST exige zero marca de foto. Nenhuma linha sai do espelho e nem `valor` nem `updated_at` mudam.
- Prova: PG17 nos 2 idiomas, com 6 sabotagens vermelhas (`db/test-fin-movimentos-marcas-foto-limpar.sh`). A lista e o filtro de classe do UPDATE são a 2ª camada de um PRE: sozinhos ficam verdes por desenho e só têm dente sabotados junto com o PRE. Ensaio na prod com `POSCONDICAO_OK`.

**Revisão Codex (1 rodada, sem P0):**
- **P1 aceito como resíduo (b).** Se o Omie **mover** um `nCodBaixa` de um título para outro, o veto do passe só o via quando o título de destino era relido. Antes isso também acontecia por acaso, quando o destino tinha uma foto marcada: um conjunto fixo de ~72 títulos que a v2 nunca aumenta. Limpar as marcas tira a mesma cobertura. É a classe do resíduo (b) do #4417, sem mecanismo novo.
- **P2 corrigidos.** A fixture passou a ter valor positivo na classe c, com a sabotagem `zera_valor` vermelha. Uma foto em mês fechado e aprovado faria o trigger `fin_period_lock` abortar a limpeza inteira, o que é falha segura; em 03/12 havia 0 meses fechados.
- **Achado preexistente, fora do escopo.** Em `v_titulo_baixas` a foto antiga de maior valor vence o `DISTINCT ON`. Se um título recebido for corrigido para menos, a foto antiga ganha. → **corrigido em 04/12 (#4466)**, ver "Foto vigente em `v_titulo_baixas`" no fim.

**No ar (2026-12-04).** O #4441 foi mergeado (`114027169`). A limpeza rodou pelo `db:aplicar` (recibo #1714, `POSCONDICAO_OK`), e o psql-ro mostrou 0 marcas. O deploy da edge foi feito pelo MCP do Lovable, com os 30 hashes conferidos. A sonda #1716 deu DEPLOY CONFIRMADO para `v1.34-foto-fora-da-eleicao`. O sensor pós-deploy não achou nenhum commit do Lovable (SEM_EDICAO).

**Medido: os 2 primeiros ciclos da v1.34** (`fin_sync_log`, `results.<empresa>.ausencia`):

| ciclo (UTC) | universo | vistas | fotos fora da eleição | candidatas | só hash | confirmadas |
|---|---|---|---|---|---|---|
| colacor_sc 04/12 08:40 | 873 | 857 | 16 | 0 | 0 | 0 |
| oben 04/12 10:00 | 3.321 | 3.230 | 90 | 1 | 0 | 1 |

Antes da v1.34 eram 12 a 53 candidatas por ciclo, quase todas só hash (colacor_sc 14:40 em 03/12: 12 candidatas, 7 só hash). Agora a fila tem só baixas. A única candidata da oben é a baixa `-12217918287` (`CONTA_CORRENTE_REC`, R$ 482,50, movimento de 01/12). A releitura dupla do título a confirmou, e ela ganhou a 1ª falta. É o caso que o mecanismo existe para pegar: a baixa sumiu do Omie. Marcas depois do ciclo: 1 no total, 0 de foto. A remoção segue desligada (`teto_remocao` 0); religá-la é decisão do founder.

Para acompanhar:

```sql
select l.started_at, e.key, e.value->'ausencia'->'confirmacao'
from fin_sync_log l, jsonb_each(l.results) e
where l.action = 'sync_movimentacoes' and e.value ? 'ausencia'
order by 1 desc;
```

### Item 8 — rateio gerencial da folha (2026-11-29)

- **Onde mora:** `fin_rateio_folha_mes(ano, mes)` / `fin_rateio_folha_ano(ano)` (contrato `rateio-folha-v1`, `db/2026-11-29-fin-rateio-folha.sql`; prova `db/test-fin-rateio-folha.sh`: 55 asserts + 25 falsificações com controle verde na mesma invocação, C e pt_BR). Leitores: `LinhaFolhaRateada` (DRETab, competência, por empresa, master) e `usePontoEquilibrio` (Σ ajuste do TTM em modo "ajuste líquido", sem o gate de duplicidade — o ajuste já desconta a folha própria). O diálogo de valor fixo saiu (era o 2º escritor).
- **Regra:** ajuste = pct × folha do grupo − folha própria; resíduo de centavo na maior base (Σ = 0 exato). Intercompany por TÍTULO (`fin_ic_contrapartes`, código Omie), não pelo casamento parcial de `fin_ic_matches`. Degrada para NULL com motivo: sem critério · falta snapshot · snapshot sem composição ou DEFASADO (título IC alterado depois da DRE, ou chave fora da composição) · mapa IC > 7 dias · chave ambígua · IC > receita · receita/base negativa · sem folha/receita. Confiança BAIXA quando o extrato sem contraparte (EXTR não traz cliente) passa de 2% da base de alguma empresa.
- **Versionamento:** a linha de R$ 21,7k (oben ← colacor_sc, "75% do PAR oben+colacor" — deixava a SC fora do denominador) ficou com vigência `[-infinity, 2023-01-01)`, preservada; `_grupo/folha` = `pct_receita_bruta_sem_ic` desde 2023-01. Trigger recusa vigência sobreposta. **Achado da prova:** o trigger BEFORE INSERT roda antes do `ON CONFLICT` — re-aplicar quebrava; o INSERT virou `WHERE NOT EXISTS`.
- **Revisão adversarial (Caminho B, Codex fechado até 02/12):** 0 P0. Corrigidos e provados: snapshot defasado × títulos ao vivo; confiança por empresa (set/26: extrato = 35% da base da SC e só 1,6% do grupo); base negativa; cliente mapeado para 2 alvos contado 2×; `search_path` com `pg_temp`. **REVISÃO INDEPENDENTE PENDENTE:** `/codex` retroativo após 02/12.
- **EXTR em `cmv` (achado do item 1):** medido, já neutralizado pelo CMV bruto da v1.17 (`cmvBrutoDeCompras` soma `composicao_cmv.devolucoes_compra`, onde o EXTR entra): 0 de 117 meses de competência inconsistentes; controle sem o bruto = 15. Pinado em teste.
- **Medido (RPC em prod, 2026-11-29; recálculo independente por psql-ro idêntico):**

| 2026 | folha grupo | base grupo | oben (ajuste) | colacor_sc | conf. |
|---|---|---|---|---|---|
| jan | 31.411,52 | 418.425,52 | +18.416,31 | −23.134 | alta |
| fev | 27.198,69 | 331.686,60 | +19.105,88 | −23.826 | alta |
| mar | 29.207,16 | 421.648,30 | +23.244,91 | −27.381 | alta |
| abr | 32.365,11 | 452.938,74 | +22.960,44 | −27.833 | alta |
| mai | 29.321,04 | 369.792,10 | +20.516,33 | −27.124 | alta |
| jun | 47.513,95 | 417.481,30 | +37.468,52 | −42.199 | alta |
| jul | 32.843,67 | 405.677,79 | +24.969,63 | −31.396 | alta |
| ago | 36.276,19 | 432.565,09 | +30.632,37 | −35.194 | alta |
| set | 31.366,37 | 433.771,92 | +25.944,37 | −29.349 | baixa |
| out | 29.660,00 | 537.327,78 | +21.255,37 | −25.194 | baixa |
| nov | 29.678,40 | 517.363,12 | +20.392,26 | −23.231 | baixa |
| dez | — | — | — | — | `sem_snapshot` |

  A colacor recebe +2,8k a +6,6k/mês. Intercompany em 2026: R$ 342 (oben, mar) e R$ 2.015 (jun, colacor + oben). A confiança cai a partir de set/26 porque a receita da SC passou a vir de extrato (out R$ 72k, nov R$ 91k em 1.01.*), sem cliente e sem saída-espelho no grupo.
- **PE da oben antes → depois:** a folha rateada no TTM (dez/25–nov/26) vai de R$ 260,4k (21,7k × 12) para **R$ 295,3k** (média R$ 24,6k/mês). O PE segue suspenso nos dois casos por `resultado_provisorio` — e, sem esse gate, por `mc_instavel` —, então o número do card não muda hoje.
- **Não tratados:** mês aberto/provisório sai apurado; a 2.03.* da colacor inclui comissão (2.03.95) e prêmio (2.03.14), hoje sem uso; chave de despesa por descrição (100% vazia hoje — se o sync preencher, `LIKE '2.03%'` zera sem degradar, no SQL e no PE). Seguem sem decisão: colacor_sc 1.04.04 mútuo × empréstimo · oben R$ 612k de amortização sem captação · principal × juros.

### Item 6 — CMV gerencial = Σ qtd faturada × CMC do mês (2026-11-28)

- **Onde mora:** `fin_cmv_gerencial_mes(company, ano, mes)` (`db/2026-11-28-fin-cmv-gerencial.sql`, prova `db/test-fin-cmv-gerencial.sh`: 30 asserts + 11 falsificações com controle verde na mesma invocação, C e pt_BR) → edge `omie-financeiro` v1.19 grava `detalhamento.cmv_gerencial` (contrato `cmv-gerencial-v1`) com `margem_itens` = 1 − CMV ÷ venda dos MESMOS itens (nunca sobre a receita da DRE, que tem serviço e, no caixa, outra data). A coluna `cmv` (por compras) **não muda** e segue sendo a linha da DRE; a gerencial aparece no `DRETab` por empresa (consolidado não — somaria meses parciais).
- **Regras:** itens de `sales_orders` `faturado` não excluídos por `order_date_kpi` (data do PEDIDO ≈ data da nota: cobre 89–103% da receita da oben em 2026; na colacor 58–84%, o resto é serviço sem item) × CMC do `cmc_snapshot` do **dia 15** (oben = `vendas`, colacor = `colacor_vendas`; colacor_sc não se aplica). Baldes: `sem_quantidade` · `fora_giro` (`_fin_estoque_classe` — imobilizado tipo 08 / uso e consumo) · `fora_teto` (linha > R$ 200 mil) · `sem_cmc` · `incluido`. `valor` só com cobertura ≥ 95% da venda (arredondada a 4 casas antes do gate); abaixo, NULL e o parcial em `incluido.cmv`; itens todos a preço 0 ⇒ `sem_venda_valorada`.
- **Falha da RPC não derruba a DRE** (revisão adversarial): o laço de `calcular_dre` não isola empresa/mês, e o gerencial é REFERÊNCIA — erro ou resposta fora do contrato viram `valor` NULL com motivo `falha_leitura` (+ motivo de confiança), nunca número. O CMV por compras segue gravado.
- **Deploy medido (2026-11-28):** o pacote de deploy recusou a v1.19 — `db.rpc(FONTE_CMV_GERENCIAL, …)` por constante deixa o pré-flight de RPCs "INCOMPLETO" (exit 3); #4325 passou o nome literal (v1.20, mesmo comportamento). Backfill grade: oben 15/09 = 1.136 e 15/10 = 1.147 linhas, colacor 15/01 = 3.987, todas com `saldo` (HTTP 200 `ok:true`). **`nSaldo` é histórico:** 224 de 1.136 produtos mudam de saldo entre 15/09 e 15/10 (ex.: 31 → 912, hoje 862) e 183 diferem de `inventory_position` de hoje nas duas datas. O re-backfill de 15/09 mudou o CMV gerencial da oben em set/26 de R$ 184.013,87 (pré-voo) para R$ 186.087,39 — o Omie devolveu outro CMC para a mesma data; o snapshot é retrato do dia em que foi baixado, não imutável.
- **Competência 2026 depois do recálculo:** oben jan–out com valor (cobertura 98–100%, margem dos itens 48–53%; out/26 = R$ 179.012,72); colacor com valor em 8 de 10 meses — abr (93,1%) e mai (92,5%) ficam "—" por `cobertura_insuficiente`; nov sem snapshot nas duas. Anos anteriores a 2026 não foram recalculados (o `cmc_snapshot` começa em 2026-01-15): a tela mostra "recalcule", e recalcular só trocaria por "sem snapshot".
- **Item 7 — semântica medida, não suposta:** `nSaldoAnterior` com `dPeriodoInicial = dPeriodoFinal = D` é o saldo realizado ao fim de D−1. Prova: a variação Omie × espelho fecha no centavo em 175 de 186 conta-mês (ago–out/26, as 3 empresas; colacor ago 35/35). A data de crédito × pagamento NÃO explica as divergências: trocar a ordem do `COALESCE` dá o mesmo resultado, porque nas óticas `CONTA_CORRENTE_*` as duas datas coincidem.
- **Item 7 — as 11 divergências do N1** (o selo funcionando; investigar é o próximo passo): o maior valor é o Itaú da oben (set +R$ 31.677,31; ago +2.394,00; out +3.954,61 — o Omie sobe mais que o espelho). Depois vêm o Cheque da oben (set −1.350,10, out −1.265,00), o Itaú da colacor (out −451,80) e caixinhas e cartão de R$ 2 a R$ 100. No Itaú/oben de setembro há 2 BAXP sem data (R$ 23.100,28) fora do espelho, como na regra v1. Incluí-los PIORA a diferença, então não são a causa. Leitura × espelho em momentos diferentes também aparece como divergência: a tela mostra a data da leitura.
- **Item 7 — N2 nasce `sem_extrato`, nunca R$ 0:** só compara com extrato aceito E conferido que termine no último dia do mês, ou com o saldo de referência manual do dia. Os 2 OFX de out/oben estão aceitos mas não conferidos, e `banco_conta_ancora` está vazia.
- **Item 7 — baixas retroativas fora da janela (2026-12-02, edge `omie-financeiro` v1.31):** 2 das 5 divergências restantes do N1 (ago/26: oben Credito Master 8757564590 +R$ 2.039,50; colacor 4303071327 +R$ 175,00) eram 3 baixas BAXR **incluídas** no Omie em 29/11–02/12 com pagamento em agosto (nCodBaixa 12217966548, 12217967095, 5196594438). O incremental filtra `data_movimento >= hoje − 3 meses` no cliente → descartadas para sempre. Correção: passada por **data de inclusão** (`ListarMovimentos` com `dDtIncDe`/`dDtIncAte`, filtro provado no Omie) no fim do ciclo incremental, antes da re-foto; grava pelo mesmo caminho, sem corte por data, **nunca marca ausência**; marcador `sync_state.fin_mov_inclusao_ok` (`last_cursor` = último dia lido por inteiro), janela [coberto − 1, hoje] em fatias de 7 dias, 1ª passada = hoje − 7. Medido: 7 dias da oben = 393 linhas em 5 páginas. Aritmética do fechamento: colacor 327,22 + 175,00 = 502,22 = Δ Omie; oben 5.910,52 + 2.039,50 = 7.950,02 = Δ Omie. Varredura histórica da mesma classe (baixas antigas já perdidas) = recuar o marcador por escrita no envelope — não feita. **Codex (2 rodadas, 0 P0):** P1 corrigidos — hash legado de 63 bits lido como TEXTO no re-chaveamento (o número JSON arredondava acima de 2^53: 83.860 linhas expostas; o legado não era re-chaveado e o `-id` entrava ao lado); marcador não avança com movimento sem data, repetição entre páginas ou vazia incoerente; semente gravada antes da 1ª leitura. **Achado à parte (não corrigido aqui):** 9 pares legado + `-id` já coexistem (colacor 2, colacor_sc 2, oben 5; R$ 5.034,46 de legado, mar–jun/26, heurística título+natureza+data+valor+conta) — dobra de caixa pré-existente; o re-chaveamento agora registra o par (23505) e mantém o legado, a reconciliação é decisão à parte. **Reconciliado em 2026-12-02** (`db/2026-12-02-fin-movimentos-pares-legado-id.sql`, recibo #1695): prova no Omie (`ListarMovimentos {nCodTitulo}`) — cada título tem UMA baixa, a da gêmea `-id`; o hash legado não é reproduzido por nenhum movimento atual ⇒ foto velha da mesma baixa. Lista fechada de 9 com guarda contra os valores medidos, FOR UPDATE antes da guarda, arquivo em `fin_movimentacoes_ausentes` (`_motivo_arquivo`) e pós por par; prova PG17 `db/test-fin-movimentos-pares-legado-id.sh` (9 cenários, 7 sabotagens, C e pt_BR); Codex 0 P0 (2 P1 e 3 P2 corrigidos). Removidos 9 = R$ 5.034,46. **DRE sem efeito** (recálculos #1696–#1698, 19 snapshots mar–jun/26 idênticos antes→depois): a DRE de caixa só lê `omie_ncodbaixa > 0` e o legado tinha NULL — a dobra vivia nas leituras que listam o espelho inteiro (fluxo realizado, conciliação, extrato). **Desfecho em prod (2026-12-03):** a passada por inclusão gravou as 3 baixas (oben 12217966548 e 12217967095 às 10:01 UTC; colacor 5196594438 às 13:21 UTC); marcador `fin_mov_inclusao_ok` em oben/colacor = 2026-12-03, colacor_sc = 2026-12-02. N1 de ago/26 (réplica read-only de `fin_conferencia_saldo_mes`): colacor 4303071327 Δ Omie 502,22 = Δ espelho 502,22 (dif 0,00); oben 8757564590 Δ Omie 7.950,02 = Δ espelho 7.950,02 (dif 0,00).
- **Item 7 — varredura histórica de baixas retroativas: NÃO recuar o marcador (amostra de 2026-12-03, psql-ro + Omie read-only):** o "buraco" de 197 títulos de 2026 liquidados sem BAXR/BAXP/APBR/APEP (R$ 127 mil; 1.063 em 2023–26) era **artefato da heurística**: `fin_movimentacoes.natureza` = `cOrigem` do Omie, e a baixa de título com origem MANR/VENR/APIR/COMP/CTEP/DEVP/RPTP herda essa origem, não BAX*. **195/197 já têm a baixa no espelho** (`omie_ncodbaixa` > 0, valor 0): são **liquidações por desconto integral** (título com `nValPago` = `nDesconto` = valor, `nValLiquido` 0; baixa com `nValPago` 0) — R$ 121.381,44, sem caixa, e a N1/DRE de caixa não são afetadas. Amostra estratificada de 19 no `ListarMovimentos {nCodTitulo}`: **0 baixas perdidas**, 17 de desconto integral (o `nCodBaixa` do Omie é o mesmo já gravado), 2 **títulos excluídos no Omie** que seguem RECEBIDO/PAGO em `fin_contas_*` (oben CR 12215908640 R$ 85,00; CP 12183450951 R$ 5.958,04 — higiene do sync de títulos, registrada e não corrigida). Remedido pelo critério certo (há movimento com `omie_ncodbaixa` > 0?), os títulos sem baixa caem para 2023 **0**, 2024 **0**, 2025 **1** (R$ 95) e 2026 **7** (2 fantasmas + 5 com BAX* só na chave legada). Critério da decisão (> ~20% perdidas → recuar `fin_mov_inclusao_ok`): 0% ⇒ passo 2 descartado; a passada por inclusão segue protegendo daqui para frente. Lição: "sem baixa" mede-se por `omie_ncodbaixa`, nunca por `natureza`.
- **Medido (pré-voo psql-ro do corpo):** oben 2026-09 R$ 184.013,87 (754 itens, 100%) vs CMV por compras R$ 219.555; oben 2026-02 R$ 117.499,77 (99,2%) vs R$ 242.063; colacor 2026-02 R$ 19.693,58 (99,6%); colacor 2026-05 cobertura 92,5% ⇒ NULL. Por compras oscila com o calendário de compra; o gerencial acompanha a venda (~50% na oben).
- **Snapshot oben 2026-10 ausente:** o cron `cmc-snapshot-backfill-mensal` (2 posts no mesmo job) gravou a colacor em 2026-11-02 04:01 e nada da oben; `net._http_response` já tinha expirado, causa não medida. Reposto por `db/2026-11-28-cmc-snapshot-backfill-out26-saldo.sql` (junto com colacor 2026-01, nunca gravado). Antes de 2026-01/02 não há snapshot: esses meses ficam `sem_snapshot_cmc` (backfill histórico em grade é passo à parte, ~1 min/mês/conta).
- **nSaldo:** a `cmc-snapshot-backfill` v1.1 grava o `nSaldo` da mesma `dDataPosicao` em `cmc_snapshot.saldo` (NULL nas linhas antigas). ⚠️ Só para produto com CMC > 0 (é a linha que a edge grava): não some estoque histórico por essa coluna sem tratar o catálogo sem CMC. Uso só depois da prova de que é histórico.
- **Registrado, fora do escopo:** `inventory_position` tem as 886 linhas `oben` repetidas como `vendas` (psql-ro 2026-11-28; mesma conta Omie em duas grafias) — quem somar estoque precisa escolher uma.

### Item 1 — decisão e medição (2026-11-28)

- **Fora por decisão:** oben 1.02.02 R$ 337.689,76 e colacor 1.01.99 "Receitas Diretas" R$ 139.519,33, ambos lançamentos únicos de 31/03/2025 no Itaú (cara de ajuste, não de receita) — o primeiro cai no teto, o segundo segue sem mapa. colacor 2.06.93 (R$ 3, sem nome) também.
- **Cauda que não é tarifa:** colacor 2.05.04 21 lanç. ≥ R$ 1k = R$ 150.577 (máx R$ 50k) · colacor_sc 2.05.04+2.05.99 R$ 179k (PIX de até R$ 18k em out–nov/26) · oben 2.05.04 R$ 34.515 ⇒ teto.
- **Códigos já mapeados entram com a v1.18, antes do script** (revisão adversarial, ≥2024): receita_bruta 241 lanç. R$ 204.897 (sc 1.01.02 Prestação de Serviços R$ 159k em 2026) · despesas_financeiras R$ 258.869 · cmv R$ 40.270 · deduções R$ 37.550. 29 EXTR de receita (R$ 15,4k) tinham título CR de mesmo valor a 6–60 dias ⇒ janela de dobra de 60 dias nas linhas de título.
- **Pendências registradas:** oben cheques devolvidos R$ 73,5k × reapresentados R$ 29,5k (~R$ 44k que não voltou segue baixado na DRE de caixa) · colacor sem extrato desde 2025-11-19 e oben desde 2026-09-28, com baixas até 2026-11-27 (mudança de prática no Omie, não falha do sync) · EXTR em `cmv` (colacor 1.03.01, R$ 28,9k em 2024) vai para `composicao_receitas` e o PE (`universoOperacional`) só fecha `composicao_despesas` contra `cmv` ⇒ PE do mês degrada para "inconsistente" (mesma classe do CR 1.03.01 desde a v1.17; tratar no item 8, que mexe no PE).

Registradas, **sem decisão** (founder): colacor_sc 1.04.04 mútuo × empréstimo · oben R$ 612k de amortização sem captação · principal × juros.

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

## Releitura das 19 baixas com id que a v1 da ausência removeu (04/12, #4447)

Action `reler_titulos` (omie-financeiro v1.35, só leitura, régua de produção `confirmarAusencias`; `ausente_confirmada`
só em pedido de UM título) relida título a título (`db/2026-12-04-reler-titulo-*.sql`) + cruzamento offline (baixas
vigentes do título no Omie × `fin_movimentacoes`). Excluídas as 2 BAXP do Itaú (Item 7).

| empresa | (a) apagada de fato | (b) viva (caixa faltando) | (c) inconclusiva |
|---|---|---|---|
| colacor | 4 · R$ 624,60 | 0 | 0 |
| oben | 12 · R$ 7.845,10 | 0 | 3 · R$ 1.773,31 |

- (a): em todos, a baixa arquivada foi estornada e refeita com outro `nCodBaixa` (ou o título foi cancelado), e TODA baixa
  vigente do título está no espelho sem marca — a DRE não perdeu caixa.
- (c): `-12200876371` (CP PAGO 1.523,99, vigente R$ 1.520 no espelho; âncora não fecha); `-12212081367` (título CANCELADO,
  leitura estrita `filtro_ignorado`); `-12215908662` (R$ 83,40 — o Omie não responde ao título em 2 tentativas, e o espelho
  tem o CR RECEBIDO R$ 85 sem nenhuma baixa: conferir no Omie à mão).
- Extra (título 12192160072, doc 10185): a marca atual `-12217918287` (01/12) está ausente confirmada e `-12221619415`
  (03/12) vigente — estorno+refeita.
- Residuais da action (Codex, 7ª rodada): `callOmie` descarta movimentos de resposta 200 com fault; `nCodTitulo`
  fracionário sem aspas some no `res.json()`. Follow-up: `callOmie` preservar os movimentos (vale também para a
  confirmação de produção).

## Foto vigente em `v_titulo_baixas` (04/12, #4466)

**Defeito.** A ótica do título guarda várias fotos do mesmo `omie_codigo_lancamento`, porque o hash legado leva cStatus e valores. O `DISTINCT ON` as colapsava por `valor DESC, data_movimento DESC`, então a foto antiga MAIOR vencia quando o Omie corrigia o título para menos. O mesmo corpo vivia em 3 cópias com guarda `md5(pg_get_viewdef)`: `fin_titulo_baixas_cr_mapa`, `fin_titulo_baixas_cp_mapa` e `fin_capital_giro_prazos_empresa`. Elas alimentam o fin-cashflow-engine, o fin-valor-cockpit e os mapas de baixa da DRE de caixa (`titulos-dre.ts`).

**Correção** (migration `20261204155654`, aplicada pelo `db:aplicar`, recibo **#1757**, `POSCONDICAO_OK`):
- A régua da casa passa a valer: `updated_at DESC NULLS LAST, created_at DESC NULLS LAST, id DESC`, a mesma de `v_titulo_encargos_cr/cp`.
- A view e as 3 cópias trocaram na mesma transação, com os md5 novos.
- `updated_at` é o instante em que o sync viu a linha, e a marca de ausência não o toca. Nos 141 grupos com mais de uma foto não há empate nem 2 `nCodBaixa`.
- **Ausente ≠ zero:** o filtro `valor > 0` continua antes da eleição.

**Antes → depois** (psql-ro, os 8 títulos que mudaram; oben: 0):

| empresa | tipo | título | antes | depois |
|---|---|---|---|---|
| colacor | CR | 5177478641 | R$ 957,00 · 29/07 | **R$ 478,50** · 24/08 (= `valor_documento`) |
| colacor | CR | 5126125919 | R$ 240 · 03/07/26 | R$ 240 · **12/11/25** (pago na emissão) |
| colacor | CP | 5150681487 | R$ 2.508,36 | **R$ 2.432,15** |
| colacor | CP | 5185226139 | R$ 200,66 · 08/08 | **R$ 199,90** · 05/08 |
| colacor | CP | 5141748076 / 5147962910 | 13/08 · 19/08 | 07/08 · 13/08 |
| colacor_sc | CR | 4092211234 / 4094722761 | 24/07 · 28/07 | 13/07 · 13/07 |

- Valor: 3 títulos, R$ 555,47 a menos. Data: 7 títulos. Nos 8, a data nova é igual a `data_pagamento_omie`, com `liquidado=t`.
- O PMR/PMP de `v_capital_giro_prazos` não mudou nas 3 empresas (colacor 26/32, colacor_sc 5/5, oben 32/12).
- A régua aplicada por fora da view passou de 8 divergências para 0.

**O ensaio pegou o que a prova local não pega.** O 1º `--ensaio` levou 5 min com a view presa em AccessExclusive. Os marcos de tempo apontaram a P6 de completude: 4 min 45 s. Dentro do PL/pgSQL, o `IF EXISTS (…)` é planejado para a 1ª linha e virou nested loop, que reavalia a view por linha. Fora dele, com `count(*)`, a mesma query leva 1,6 s. A P6 foi reescrita por `count(*) INTO` com a view `MATERIALIZED`, e o corpo caiu para 8,8 s (o apply real levou 10 s). _Lição:_ postcondição pesada dentro de uma transação que segura lock exclusivo se mede no ensaio de PROD com marcos de tempo, não pelo tempo da query solta.

**Codex** (1 rodada, sem P0):
- Aceitos: P6 nas duas direções, perna CP com peso no PMP, empates, `NULLS LAST` e `id` provados.
- Refutados com dado: "data substituta" (nos 8, a data é a de pagamento) e "vigente zero ressuscita baixa antiga" (os 3 casos são ATRASADO e ficam fora da view pelo status).
- **Resíduos:**
  - (a) A DRE de caixa de meses já calculados não se recalcula sozinha: o cron cobre o mês anterior e o corrente. Dois títulos da colacor mudaram de mês (5126125919: jul/26 → nov/25; 5177478641: jul → ago/26), e reconciliar esses snapshots é decisão à parte.
  - (b) O filtro `valor > 0` antes da eleição: se um título QUITADO tiver a vigente com valor 0, vence a foto positiva mais recente, não um `NULL`. Hoje são 0 casos.
  - (c) `updated_at` só fica fresco se o sync relê a foto: uma correção fora da janela do incremental e da refoto dirigida segue velha.

Prova: `db/test-v-titulo-baixas-foto-vigente.sh` (núcleo de CI), 41 asserções, 16 sabotagens, `LC_ALL=C` e `pt_BR.UTF-8`.

