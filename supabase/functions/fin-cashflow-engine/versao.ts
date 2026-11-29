// Marcador de versão da edge `fin-cashflow-engine`.
// Classificador da sonda (money-path, compartilhado): `_shared/sonda-versao.ts`.
//
// Efeito desta edge, com a ressalva que importa: a escrita é CONDICIONAL a
// `save_snapshot: true` — que é justamente o caminho do cron diário. Nele ela grava
// `fin_projecao_snapshots` e abre/atualiza/dispensa linhas em `fin_alertas`, tudo via
// `escritaCritica`. Com `save_snapshot` ausente ou false não escreve nada.
//
// Por que a sonda mesmo assim: o snapshot é a projeção de caixa de 13 semanas que a gestão lê
// para decidir pagamento e captação — um bundle velho aqui não devolve erro, devolve NÚMERO
// errado, e o número entra no snapshot com carimbo de hoje. E mesmo o caminho read-only paga a
// projeção inteira antes de responder, então "chamar para ver a versão" nunca foi barato.
//
// O gate desta edge é um `authorizeCronOrStaff` INLINE (não o de `_shared/auth.ts`), e ele JÁ
// aceita `x-cron-secret`: a sonda entra logo APÓS ele, sem gate próprio.

export { classificarSonda, erroSondaAmbigua } from "../_shared/sonda-versao.ts";
import { criarRespostaSonda } from "../_shared/sonda-versao.ts";

/** Resposta da sonda desta edge, com a identidade embutida (ver `criarRespostaSonda`). */
export const respostaSonda = criarRespostaSonda("fin-cashflow-engine");

/** Atualize a cada mudança relevante de comportamento — é o que distingue bundle novo de velho. */
//
// v1.0 → v1.1: o #1889 mudou `_shared/paginate.ts`, que esta edge importa — EOF passou a ser página
// VAZIA (não CURTA) e o offset avança pelas linhas REAIS devolvidas. O bump não é cosmético: ele é a
// ÚNICA prova possível deste deploy. O #1889 é deliberadamente no-op nos dados de hoje (o `max-rows`
// de prod é 1000, igual ao `PAGE` do helper — o comportamento antigo funciona por coincidência
// numérica), então NENHUMA canária de comportamento consegue discriminar bundle novo de velho aqui:
// os dois produzem bytes idênticos. Sem mexer no marcador, a sonda responderia "v1.0-sensor-inicial"
// tendo o deploy acontecido ou não — o "mente verde" da ⚠️ #2 de docs/agent/deploy.md.
// v1.4 → v1.5: PME e NCG com estoque de GIRO do Omie (fin_estoque_giro_valor) em vez de 0 fabricado
// por fin_estoque_valor vazia; CMV exige os 12 meses fechados; PME/estoque viram null + motivo.
// v1.5 → v1.6: baixa CR derivada lida em UMA chamada (RPC fin_titulo_baixas_cr_mapa) em vez de
// paginar v_titulo_baixas — cada página reavaliava a view inteira e a colacor dava 57014 (500).
// v1.6 → v1.7: CR/CP lidos por keyset em 8 faixas de uuid concorrentes (teto 8 em voo, CR+CP
// juntas) em vez de OFFSET em série — colacor levava 19–22 s em 31 idas e voltas. Mesmas linhas,
// mesma ordem; o bump é a prova do deploy (a saída é idêntica, nenhuma canária discrimina).
// v1.7 → v1.8: PMR/PMP lidos pela RPC fin_capital_giro_prazos_empresa (O(empresa)) em vez da view
// v_capital_giro_prazos, que varria fin_movimentacoes inteira 2× por chamada; deriva da cópia → 500.
// v1.8 → v1.9: CR/CP encerram cada faixa quando o servidor prova o fim (count exato = linhas da
// página, mesmo statement) em vez de buscar a página vazia; teto 8 → 12; header Server-Timing.
// v1.9 → v2.0: saldo inicial por `saldo-contas.ts` — conta ativa sem saldo do extrato (saldo_data
// NULL; o DEFAULT 0 a fazia "R$ 0") LANÇA em vez de somar zero; conta cujo saldo não é de hoje
// (das 04h SP em diante — o sync de base roda às 03h) entra datada, até 7 dias, com motivo em
// confianca_dados (motivos + saldo_inicial) e em premissas.saldo_cc_parcial (plano v3, item 2).
// v2.0 → v2.1: os fin_alertas que partem do saldo (caixa_negativo, ncg_deficit, cobertura_baixa)
// levam o saldo datado — frase curta na mensagem + motivo em contexto.saldo_cc_parcial — como o
// snapshot já levava; com o saldo fresco, o próximo run reescreve sem a marca (plano v3, item 2).
// v2.1 → v2.2: o snapshot diário grava estoque_valor/estoque_fonte/estoque_cobertura_ok/cmv_ttm em
// colunas dedicadas (migration 20261031210000) — nasce a série de estoque de giro que o PME por
// estoque MÉDIO dos 90 d lê (Oben PME/PMR, Frente A, item 3). Exige a migration aplicada ANTES.
// v2.2 → v2.3: aceita `cenarios: [...]` — UMA carga de dados para os cenários da execução (D10 do
// plano v7; o mapa de baixas relido 3× derrubou o realista da colacor em 2026-11-05). Cálculo e
// gravação por cenário idênticos aos de `cenario` (paridade em multi-cenario_test.ts). A migration
// do cron que passa a mandar `cenarios` EXIGE esta versão atestada no ledger ANTES de aplicar.
// v2.3 → v2.4: expõe o CP aberto vencido antes da segunda corrente, que fica FORA de todas as semanas
// (cp_vencido_fora_projecao na resposta + 7 colunas cp_vencido_fora_* no snapshot, migration
// 20261114120000). Só medida: semanas, saídas e saldos IDÊNTICOS (decisão do founder, 14/11/2026;
// prova em cp-vencido-fora_test.ts). O INSERT nomeia as colunas: a migration vai ANTES do deploy.
// v2.4 → v2.5: grava a COMPOSIÇÃO da NCG no snapshot — 6 colunas ncg_* (cr_aberto, estoque, adiantamentos,
// cp_fornecedor, folha_30d, tributos_a_pagar; migration db/2026-11-22-fin-projecao-snapshots-ncg-composicao.sql).
// Só medida: `ncg`, semanas e saldos IDÊNTICOS. `ncg_cr_aberto` NULL = não medido; com ele presente,
// `ncg_estoque` NULL = NCG parcial e `ncg_adiantamentos` NULL = não segregado. O INSERT nomeia as colunas:
// a migration vai ANTES do deploy.
// v2.5 → v2.6: fonte vazia de folha/tributos → composição da NCG NÃO medida (6 colunas ncg_* NULL). A v2.5
// gravou folha 0 e tributos 0 afirmados nas 3 empresas em 25/11: tributos lidos de `3.99` (inexistente
// no plano Omie) e folha só por config vazia/recorrente inexistente. Só medida: `ncg`, PCO, semanas,
// saldos e `saldo_tesouraria` IDÊNTICOS à v2.5. Sem migration (o CHECK já aceita as 6 NULL).
// v2.6 → v2.7: folha_30d e tributos_a_pagar pelo mapa curado por empresa + código `fin_categoria_fluxo_mapping`
// (./ncg-folha-tributos.ts). Tributos = op_impostos + op_impostos_lucro abertos; folha = op_pessoal aberto com
// vencimento em [hoje−30, hoje+30] + recorrente VIGENTE; folha centralizada na colacor_sc (nas outras, zero
// medido). Os títulos saem de cp_fornecedor: o TOTAL `ncg` não muda (sem recorrente de folha em prod), mas
// `saldo_tesouraria` (saldo − folha_30d) passa a descontar a folha medida. Lê fin_categoria_fluxo_mapping
// (service_role); deixa de ler fin_config_cashflow.folha_categorias_codigos. Sem migration.
// v2.7 → v2.8: linhas cr_omie/cp_omie ganham `fluxo_linha` do mapa do DFC (./linha-fluxo.ts) — só rótulo; valores idênticos.
// v2.11 → v2.12: títulos 'PAGTO PARCIAL' (saldo da linha CHEIO — o Omie não manda o pago parcial) entram como
// 'PARCIAL' pelo aberto da foto de resumo do Omie em fin_movimentacoes; sem foto atestada ficam fora e são
// contados em `pagto_parcial` + motivo de confiança (./pagto-parcial.ts). Sem migration.
export const VERSAO = "v2.12-pagto-parcial-pelo-aberto-do-omie";

/** Efeito caro citado no 400 de `probe` ambíguo. */
export const EFEITO =
  "esta edge roda a projeção de caixa de 13 semanas e, no caminho do cron (save_snapshot:true), " +
  "grava fin_projecao_snapshots e abre/atualiza fin_alertas — a projeção que a gestão lê para " +
  "decidir pagamento e captação passa a ter o número deste run, carimbado de hoje";
