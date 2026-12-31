// Gate de CONTRATO das sondas de versão: uma linha por edge instrumentada.
//
// Por que um arquivo só, em vez de um teste por edge: o classificador já é compartilhado e testado
// em `sonda-versao_test.ts`; o que sobra por edge é o MARCADOR. Concentrar aqui torna visível o
// conjunto — quem adicionar a sonda numa edge nova e esquecer de registrar percebe no diff, e quem
// quebrar o formato de um marcador quebra um teste com nome que diz qual edge é.
//
// Estes imports atravessam diretórios de function DE PROPÓSITO e só valem em teste: os `versao.ts`
// não têm import remoto (o classificador vem de `_shared/`; a `generate-tactical-plan` também puxa
// o `plano-helpers.ts` dela, que não importa nada), então `--no-remote` passa. Nenhum código de
// produção importa através dessa fronteira.

import { removerComentarios } from "./limpeza-fonte.ts";

/** Raiz das edge functions, relativa à raiz do repo (o cwd em que `deno test` roda). */
const RAIZ_FUNCTIONS = "supabase/functions";
import * as disparar from "../disparar-pedidos-aprovados/versao.ts";
import * as descontoBackfill from "../omie-desconto-backfill/versao.ts";
import * as portalSayerlack from "../enviar-pedido-portal-sayerlack/versao.ts";
import * as conciliar from "../conciliar-pedido-portal/versao.ts";
import * as gerarDiario from "../gerar-pedidos-diario/versao.ts";
import * as programado from "../pedido-programado-enviar/versao.ts";
import * as tactical from "../generate-tactical-plan/versao.ts";
import * as argumento from "../generate-bundle-argument/versao.ts";
import * as nfeRecebimento from "../omie-nfe-recebimento/versao.ts";
import * as processNfe from "../process-nfe/versao.ts";
import * as capturaPrecos from "../sayerlack-captura-precos/versao.ts";
import * as importarPedidoPortal from "../sayerlack-importar-pedido-portal/versao.ts";
import * as varrerPedidosPortal from "../sayerlack-varrer-pedidos-portal/versao.ts";
import * as encerrarCanceladoPortal from "../sayerlack-encerrar-cancelado-portal/versao.ts";
import * as desligarFuncionario from "../desligar-funcionario/versao.ts";
import * as trocarVendedorOmie from "../omie-cliente-trocar-vendedor/versao.ts";
import * as pvExclusaoOmie from "../omie-pv-exclusao-reconciliar/versao.ts";
import * as deparaAuto from "../reposicao-depara-sayerlack-auto/versao.ts";
import * as sinaisBatch from "../sinais-batch/versao.ts";
import * as omieCliente from "../omie-cliente/versao.ts";
import * as recommendMod from "../recommend/versao.ts";
import * as cashflow from "../fin-cashflow-engine/versao.ts";
import * as bancoExtratoImportar from "../banco-extrato-importar/versao.ts";
import * as syncEstoque from "../omie-sync-estoque/versao.ts";
import * as syncNfes from "../omie-sync-nfes-recebidas/versao.ts";
import * as nfeWebhook from "../omie-nfe-webhook/versao.ts";
import * as analyticsSync from "../omie-analytics-sync/versao.ts";
import * as valorCockpit from "../fin-valor-cockpit/versao.ts";
import * as valorEngine from "../fin-valor-engine/versao.ts";
import * as nextBestAction from "../fin-next-best-action/versao.ts";
import * as regimeTributario from "../fin-regime-tributario/versao.ts";
import * as suggestMapping from "../fin-suggest-mapping/versao.ts";
import * as elevenlabsScribeToken from "../elevenlabs-scribe-token/versao.ts";
import * as structureCustomerProcess from "../structure-customer-process/versao.ts";
import * as omieSondaRecebimento from "../omie-sonda-recebimento/versao.ts";
import * as finFunding from "../fin-funding/versao.ts";
import * as algoAudit from "../algorithm-a-audit/versao.ts";
import * as positivacao from "../carteira-positivacao-snapshot/versao.ts";
import * as omieFinanceiro from "../omie-financeiro/versao.ts";
import * as analyzeOrder from "../analyze-unified-order/versao.ts";
import * as calcScores from "../calculate-scores/versao.ts";
import * as aiOps from "../ai-ops-agent/versao.ts";
import * as statusProdutos from "../omie-sync-status-produtos/versao.ts";
import * as scoringBatch from "../scoring-recalc-batch/versao.ts";
import * as syncReprocess from "../sync-reprocess/versao.ts";
import * as tacticalBatch from "../tactical-plans-batch/versao.ts";
import * as visitBatch from "../visit-score-recalc-batch/versao.ts";
import * as monthlyReport from "../monthly-report/versao.ts";
import * as carteiraRebuild from "../carteira-rebuild/versao.ts";
import * as vendasSync from "../omie-vendas-sync/versao.ts";
import * as nfeReconcile from "../omie-nfe-reconcile/versao.ts";
import * as pickingFilaOmie from "../picking-fila-omie/versao.ts";
import * as syncCtes from "../omie-sync-ctes-recebidos/versao.ts";
import * as syncPedidosCompra from "../omie-sync-pedidos-compra/versao.ts";
import * as syncSkuItems from "../omie-sync-sku-items/versao.ts";
import * as syncVendasItems from "../omie-sync-vendas-items/versao.ts";
import * as outboxDrain from "../analytics-outbox-drain/versao.ts";
import * as omieSync from "../omie-sync/versao.ts";
import * as malhaSync from "../omie-malha-sync/versao.ts";
import * as nfeRecebimentoSync from "../omie-nfe-recebimento-sync/versao.ts";
import * as syncMetadados from "../omie-sync-metadados/versao.ts";
import * as syncLotes from "../omie-sync-lotes/versao.ts";
import * as omieWebhook from "../omie-webhook/versao.ts";
import * as recurringOrders from "../process-recurring-orders/versao.ts";
import * as programadoExtrair from "../pedido-programado-extrair/versao.ts";
import * as promocaoVision from "../promocao-extrair-via-vision/versao.ts";
import * as tintOmieSync from "../tint-omie-sync/versao.ts";
import * as sayerlackRotacionarSenha from "../sayerlack-rotacionar-senha/versao.ts";
import * as scoringRecalc from "../scoring-recalc-client/versao.ts";
import * as visitScoreRecalc from "../visit-score-recalc-client/versao.ts";
import * as biometricAuth from "../biometric-auth/versao.ts";
import * as gmailWebhook from "../gmail-webhook-receiver/versao.ts";
import * as tintSyncAgent from "../tint-sync-agent/versao.ts";
import * as finIcReconcile from "../fin-ic-reconcile/versao.ts";
import * as radarIngest from "../radar-ingest/versao.ts";
import * as finPeriodOverride from "../fin-period-override/versao.ts";
import * as posthogErrorWebhook from "../posthog-error-webhook/versao.ts";
import * as claudeSpin from "../claude-spin-analyze/versao.ts";
import * as melhoriaTriagem from "../melhoria-triagem/versao.ts";
import * as cmcBackfill from "../cmc-snapshot-backfill/versao.ts";
import * as whatsappSend from "../whatsapp-send/versao.ts";
import * as whatsappTemplate from "../whatsapp-send-template/versao.ts";
import * as whatsappStatusPedido from "../whatsapp-status-pedido/versao.ts";
import * as whatsappDisparoRota from "../whatsapp-disparo-rota/versao.ts";
import * as enviarPush from "../enviar-push/versao.ts";
import * as creditoFilaRecomendar from "../credito-fila-recomendar/versao.ts";
import * as creditoIaAvaliar from "../credito-ia-avaliar/versao.ts";
import * as nvoipCalls from "../nvoip-calls/versao.ts";
import * as nvoipSipCreds from "../nvoip-sip-creds/versao.ts";
import * as telefoniaTurnCreds from "../telefonia-turn-creds/versao.ts";
import * as dispatchNotif from "../dispatch-notifications/versao.ts";
import * as emailCrsAjusteLote from "../email-crs-ajuste-lote/versao.ts";
import * as sondaRelay from "../sonda-relay/versao.ts";
import * as identifyTool from "../identify-tool/versao.ts";
import * as analyzeServices from "../analyze-services/versao.ts";
import * as copilotAnalyze from "../copilot-analyze/versao.ts";
import * as elevenlabsTranscribe from "../elevenlabs-transcribe/versao.ts";
import * as cronDiario from "../omie-cron-diario/versao.ts";
import * as whatsappInbound from "../whatsapp-inbound/versao.ts";
import * as kbIngestDocument from "../kb-ingest-document/versao.ts";
import * as extrairSinaisLigacao from "../extrair-sinais-ligacao/versao.ts";
import { SONDA_CRON_ALVOS } from "./sonda-cron-alvos.ts";

/**
 * `respostaSonda` (a maioria) ou `respostaSondaTactical` (a `generate-tactical-plan`, que embrulha o
 * contrato num composer). O gate abaixo exige que UMA das duas exista — edge instrumentada sem
 * nenhuma delas não tem como ser verificada em produção.
 */
type CorpoSonda = { ok: true; probe: true; versao: string; edge: string };
type ModSonda = {
  VERSAO: string;
  EFEITO: string;
  respostaSonda?: (versao: string) => CorpoSonda;
  respostaSondaTactical?: () => CorpoSonda;
};

const EDGES: Array<{ nome: string; mod: ModSonda }> = [
  { nome: "disparar-pedidos-aprovados", mod: disparar },
  { nome: "omie-desconto-backfill", mod: descontoBackfill },
  { nome: "enviar-pedido-portal-sayerlack", mod: portalSayerlack },
  { nome: "conciliar-pedido-portal", mod: conciliar },
  { nome: "gerar-pedidos-diario", mod: gerarDiario },
  { nome: "pedido-programado-enviar", mod: programado },
  { nome: "generate-tactical-plan", mod: tactical },
  { nome: "generate-bundle-argument", mod: argumento },
  // Segunda leva (#1753): efeito irreversível FORA do nosso banco, nenhuma delas tinha sensor.
  { nome: "omie-nfe-recebimento", mod: nfeRecebimento },
  { nome: "process-nfe", mod: processNfe },
  { nome: "sayerlack-captura-precos", mod: capturaPrecos },
  { nome: "reposicao-depara-sayerlack-auto", mod: deparaAuto },
  { nome: "sinais-batch", mod: sinaisBatch },
  // Terceira leva (#1767): escrita money-path no NOSSO banco, nenhuma delas tinha sensor. A leitura
  // pura (fin-funding, fin-valor-engine, …) ficou de fora de propósito: chamá-la já é grátis, então
  // a sonda não resolve problema que ela tenha.
  { nome: "omie-cliente", mod: omieCliente },
  { nome: "fin-cashflow-engine", mod: cashflow },
  { nome: "omie-sync-estoque", mod: syncEstoque },
  { nome: "omie-sync-nfes-recebidas", mod: syncNfes },
  { nome: "omie-nfe-webhook", mod: nfeWebhook },
  // Quarta leva (#canaria-recommend): mesma regra da terceira — escrita money-path no NOSSO
  // banco. `recommend` grava `recommendation_log`, que é o SENSOR DE DESFECHO do motor
  // (#1851): sondar sem guarda inventaria uma recomendação que ninguém fez e enviesaria a
  // própria medição de acerto. Não é leitura pura — por isso não cai na exceção declarada
  // acima (fin-funding, fin-valor-engine).
  { nome: "recommend", mod: recommendMod },
  // Quinta leva (#1889 paginação): a `omie-analytics-sync` escreve product_costs, order_items,
  // sales_orders e inventory_position — mesma regra da terceira leva. Ela JÁ tinha uma canária
  // (`doc_ambiguo_probe`), mas NÃO-VERSIONADA: responde `probe_no_ar:true` igual num bundle de hoje
  // e num de três fatias atrás, então não discrimina deploy integralmente velho (a ⚠️ #2 de
  // docs/agent/deploy.md, que classifica versioná-las como dívida aberta). O marcador fecha isso.
  { nome: "omie-analytics-sync", mod: analyticsSync },
  // Sexta leva (#1889 paginação, parte 2): as cinco edges de MAIOR leitura entre as 17 que
  // ainda serviam o `paginate.ts` velho. Duas delas — `fin-valor-cockpit` e `fin-funding` —
  // são leitura PURA, que a terceira leva excluiu de propósito ("chamá-la já é grátis, então a
  // sonda não resolve problema que ela tenha"). A exceção segue válida para o problema que ela
  // endereçava (efeito colateral caro) e NÃO cobre este: o #1889 é no-op por DESENHO enquanto o
  // `max-rows` de prod for 1000, então a resposta do fluxo real é byte-idêntica nos dois
  // bundles e chamar a edge — de graça ou não — não diz qual está no ar
  // (docs/historico/deploy-no-op-por-desenho.md). Barato de chamar e possível de verificar são
  // propriedades diferentes; só o marcador dá a segunda.
  { nome: "fin-valor-cockpit", mod: valorCockpit },
  // As 4 do financeiro de leitura (2026-10-14): sem sonda, nenhum deploy delas tinha prova.
  { nome: "fin-valor-engine", mod: valorEngine },
  { nome: "fin-next-best-action", mod: nextBestAction },
  { nome: "fin-regime-tributario", mod: regimeTributario },
  { nome: "fin-suggest-mapping", mod: suggestMapping },
  // As 3 edges ATIVAS que restavam sem sonda (2026-10-14). As dos módulos congelados ficam fora
  // até a reavaliação dos 90 dias (plano 2026-09-05 §0.3).
  { nome: "elevenlabs-scribe-token", mod: elevenlabsScribeToken },
  { nome: "structure-customer-process", mod: structureCustomerProcess },
  { nome: "omie-sonda-recebimento", mod: omieSondaRecebimento },
  { nome: "fin-funding", mod: finFunding },
  { nome: "algorithm-a-audit", mod: algoAudit },
  { nome: "carteira-positivacao-snapshot", mod: positivacao },
  { nome: "omie-financeiro", mod: omieFinanceiro },
  // Sétima leva (#1622 prompt invertido): a PRIMEIRA que entra sem escrever no nosso banco E sem
  // ser leitura barata. O critério dela é o SEGUNDO motivo do #1520 — "não existe caminho de
  // prova": é chamada pelo BROWSER, então não deixa rastro em `net._http_response` nem linha em
  // `cron.job_run_details`, o par que torna uma edge auditável de fora. Ela TEM canária desde o
  // d8cf07152, e a canária é versionada — mas o `contrato` dela nomeia a fatia do MERGE DE PREÇO,
  // não a do prompt, e ela vive depois do gate de staff. Ver `analyze-unified-order/versao.ts`.
  { nome: "analyze-unified-order", mod: analyzeOrder },
  // Oitava leva (#1889/#1901 paginação, parte 3): as 7 dependentes do `paginate.ts` que não
  // tinham sensor NENHUM — nem sonda, nem canária. Enquanto a sexta leva tratava edges cujo
  // deploy era mal verificável, estas eram INVERIFICÁVEIS: sem marcador e sem fixture possível
  // (o #1889 é no-op por DESENHO), a única resposta para "qual bundle está no ar?" era nenhuma.
  // Quatro escrevem direto no nosso banco; três são batches que escrevem por FAN-OUT, chamando
  // outra edge — o custo sai desta edge e cai na de baixo, o que torna o rastro mais difícil de
  // ler depois, não mais fácil. As duas listas abaixo separam os dois casos.
  { nome: "calculate-scores", mod: calcScores },
  { nome: "ai-ops-agent", mod: aiOps },
  { nome: "omie-sync-status-produtos", mod: statusProdutos },
  { nome: "sync-reprocess", mod: syncReprocess },
  { nome: "scoring-recalc-batch", mod: scoringBatch },
  { nome: "visit-score-recalc-batch", mod: visitBatch },
  { nome: "tactical-plans-batch", mod: tacticalBatch },
  // Nona leva (#1889 paginação, parte 4): a edge que o `git grep -l` do helper NÃO enxergava.
  // Separada da oitava de propósito — aquelas eram edges SEM sensor; esta estava fora da própria
  // ENUMERAÇÃO. `monthly-report` chega ao `paginate.ts` por um salto (`_shared/relatorio-mensal.ts`),
  // então nunca aparecia na lista de "quem serve o helper" — a relação é de grafo, o grep é local
  // (docs/historico/enumerar-consumidores-de-helper.md). Entra pelo critério mais duro da lista:
  // o bundle VELHO ignorando `probe` não erra um número, ele ENVIA e-mail para a base inteira,
  // porque os defaults do corpo armam o envio por omissão. Ver `monthly-report/versao.ts`.
  { nome: "monthly-report", mod: monthlyReport },
  // Décima leva (#1999): a edge MAIS desprotegida do repo, achada na auditoria das CANÁRIAS. Ela
  // tinha canária versionada (`trava-saida-v1`) e nenhuma sonda — e a canária acumulava os dois
  // papéis: provar COMPORTAMENTO (a fixture da trava de saída) e provar DEPLOY. Falhava no segundo,
  // porque o contrato ficou parado de 2026-07-20 a 2026-08-08 enquanto duas fatias reais entravam.
  // A pior delas é a de paginação (f6561b0b2): no-op por DESENHO enquanto o `max-rows` de prod for
  // 1000, logo NENHUMA fixture a discrimina — só marcador. Nenhum gate a alcançava: sem `versao.ts`
  // ficava fora do `sonda:bump` e do `sonda:fingerprint`, e não importa `paginate.ts`, então o gate
  // de "prova de deploy" a pulava (ele se declara piso — não é furo dele).
  { nome: "carteira-rebuild", mod: carteiraRebuild },
  // Oitava leva (2026-08-25): a ÚLTIMA das 6 canárias sem sonda. Era a única entrada de
  // `VERIFICAVEL_POR_CANARIA` — a dispensa que o gate de prova de deploy concede a quem tem
  // canária — e a dispensa saiu junto com esta linha, porque agora ela É uma edge instrumentada.
  // Mesma divisão de papéis do #2009: o `contrato` (`identidade-a2-client-to-user-v6`) nomeia a
  // fatia que a fixture verifica e pode ficar parado de forma legítima; o `VERSAO` prova qual
  // BUNDLE respondeu. Aqui os dois viajam juntos na resposta da canária.
  { nome: "omie-vendas-sync", mod: vendasSync },
  // Nona leva (2026-08-26): a edge cuja resposta do FLUXO REAL já trazia um campo `versao` — e por
  // isso parecia verificável sem ser. `v3.3-paginacao-janelas` é hardcoded, marcador de FATIA, e
  // não se moveu no #2025 (coleira de relógio no `omieCall`): idêntico byte a byte nos dois
  // bundles, com N2 indisponível e nenhum campo novo no diff para discriminar. Sondar o bundle
  // pré-sensor aqui é CARO (não roteia por `action` — o corpo desconhecido cai no default do cron
  // e a varredura roda), o que a põe ao lado da `carteira-rebuild`, não da `omie-analytics-sync`.
  // Ver `omie-nfe-reconcile/versao.ts` e `docs/historico/canaria-papel-duplo.md`.
  { nome: "omie-nfe-reconcile", mod: nfeReconcile },
  // Décima leva (2026-08-27): os 4 steps do `omie-cron-diario` que sobravam sem sensor. O critério
  // aqui não é o efeito (os cinco escrevem money-path) — é que o deploy deles era literalmente
  // INVERIFICÁVEL: sem `versao.ts`, sem `{"probe":true}`, e com um corpo de resposta byte-idêntico
  // antes e depois de uma fatia. Medido no #2031 (coleira de RELÓGIO no `omieCall` dos 5 steps):
  // só o 5º — `omie-sync-nfes-recebidas`, que já tinha sensor — se provou em prod; os outros
  // quatro ficaram como INFERÊNCIA, e o sintoma que a coleira corrige (request pendurado) é
  // indistinguível de "o Omie estava lento" quando não se sabe qual bundle está no ar.
  //
  // Elas trazem a metade que dispensa invocação, copiada do `jsonRes` da `omie-sync-nfes-recebidas`:
  // `versao` em TODA resposta, não só na da sonda. O `omie-cron-diario` faz `JSON.parse` do corpo
  // de cada step e o devolve inteiro em `resultados.<key>.body`, então o tick de 2h do jobid 52 já
  // grava o marcador em `net._http_response` — N3 PASSIVO, sem invocar nada, sem cron secret e sem
  // pagar efeito. Importa porque sondar um bundle PRÉ-sensor nestas quatro DISPARA o fluxo real:
  // nenhuma roteia por `action`, então o corpo desconhecido cai nos defaults e a varredura roda.
  { nome: "omie-sync-pedidos-compra", mod: syncPedidosCompra },
  { nome: "omie-sync-ctes-recebidos", mod: syncCtes },
  { nome: "omie-sync-sku-items", mod: syncSkuItems },
  { nome: "omie-sync-vendas-items", mod: syncVendasItems },
  // Décima primeira leva (2026-08-28): a edge que nasceu DEPOIS do padrão e ficou fora dele. A
  // `analytics-outbox-drain` (#2035) não tinha `versao.ts` nem entrada no mapa de fingerprints, e o
  // efeito disso não é reprovar em lugar nenhum — é DESAPARECER: `sonda:sql` recusa por falta de
  // sensor, e `pendencias:deploy` tira o denominador do mapa commitado, então ela não entrava nem
  // como pendência. O critério que a traz é o da `carteira-rebuild` invertido: aqui sondar o bundle
  // pré-sensor é BARATO (o cron `*/5` chama o mesmo caminho com os mesmos defaults, então sondar
  // adianta um tick), e mesmo assim o deploy era inverificável — em 2026-08-28 ele só se provou por
  // N1 + uma string literal de erro que estava no corpo por ACASO. Barato de chamar e possível de
  // verificar seguem sendo propriedades diferentes (sexta leva); só o marcador dá a segunda.
  { nome: "analytics-outbox-drain", mod: outboxDrain },
  // Décima segunda leva (2026-09-05): a continuação da 11ª sobre a CLASSE CEGA do Passo 3 do
  // `/fecho` (#2170) — edge FORA do mapa de fingerprints E importando `_shared/`. A 11ª levou as 5
  // de efeito fora do nosso banco; esta leva as que escrevem no money-path do NOSSO banco, pelo
  // lado do sync Omie. A via (c) fechou a ENUMERAÇÃO; o `versao.ts` é o que dá SUPRESSÃO por
  // evidência positiva servida.
  { nome: "omie-sync", mod: omieSync },
  { nome: "omie-malha-sync", mod: malhaSync },
  { nome: "omie-nfe-recebimento-sync", mod: nfeRecebimentoSync },
  { nome: "omie-sync-metadados", mod: syncMetadados },
  { nome: "omie-webhook", mod: omieWebhook },
  // 12ª leva, 2ª metade: o lado PEDIDO/COMPRA da mesma classe cega.
  { nome: "process-recurring-orders", mod: recurringOrders },
  { nome: "pedido-programado-extrair", mod: programadoExtrair },
  // Lote C (M-33): ganhou sonda ao trocar de cliente Anthropic — a canária antiga era `=== true` cru.
  { nome: "promocao-extrair-via-vision", mod: promocaoVision },
  // M-26, 1ª leva do Lote C: escrita no nosso banco, sem prova de deploy até aqui.
  { nome: "tint-omie-sync", mod: tintOmieSync },
  { nome: "sayerlack-rotacionar-senha", mod: sayerlackRotacionarSenha },
  { nome: "scoring-recalc-client", mod: scoringRecalc },
  { nome: "visit-score-recalc-client", mod: visitScoreRecalc },
  // M-26, 2ª leva: gate próprio que não aceita cron (pré-login público; segredo de webhook).
  { nome: "biometric-auth", mod: biometricAuth },
  { nome: "gmail-webhook-receiver", mod: gmailWebhook },
  // M-26, 3ª leva: edges ativas com escrita (a tint-sync-agent responde na rota raiz).
  { nome: "tint-sync-agent", mod: tintSyncAgent },
  { nome: "fin-ic-reconcile", mod: finIcReconcile },
  { nome: "radar-ingest", mod: radarIngest },
  { nome: "fin-period-override", mod: finPeriodOverride },
  { nome: "posthog-error-webhook", mod: posthogErrorWebhook },
  { nome: "claude-spin-analyze", mod: claudeSpin },
  { nome: "melhoria-triagem", mod: melhoriaTriagem },
  { nome: "cmc-snapshot-backfill", mod: cmcBackfill },
  // 11ª leva (#2170) — as 5 de efeito FORA do nosso banco. Elas ganharam `versao.ts` e entraram no
  // mapa de fingerprints, mas ficaram fora DESTE arquivo: instrumentadas e sem gate de FORMA
  // nenhum, invisíveis porque o universo daqui é opt-in. É o caso que o gate de completude logo
  // abaixo passou a reprovar; entram agora com a forma que já tinham.
  { nome: "whatsapp-send", mod: whatsappSend },
  { nome: "whatsapp-send-template", mod: whatsappTemplate },
  // 2026-12-11 — PR-5 Canal WhatsApp: nasce instrumentada; por cron, dispara template TARIFADO via whatsapp-send-template.
  { nome: "whatsapp-status-pedido", mod: whatsappStatusPedido },
  { nome: "whatsapp-disparo-rota", mod: whatsappDisparoRota },
  { nome: "enviar-push", mod: enviarPush },
  { nome: "credito-fila-recomendar", mod: creditoFilaRecomendar },
  { nome: "credito-ia-avaliar", mod: creditoIaAvaliar },
  { nome: "nvoip-calls", mod: nvoipCalls },
  { nome: "nvoip-sip-creds", mod: nvoipSipCreds },
  // 2026-12-14 — Fase 7 da telefonia (F3): credencial TURN da Cloudflare; nasce instrumentada e DORMENTE (503 sem secret).
  { nome: "telefonia-turn-creds", mod: telefoniaTurnCreds },
  { nome: "dispatch-notifications", mod: dispatchNotif },
  { nome: "sonda-relay", mod: sondaRelay },
  // 12ª leva — as 4 que queimam COTA DE IA. Ficaram de fora das 11 anteriores justamente as
  // que gastam o orçamento da ORGANIZAÇÃO na Anthropic/ElevenLabs: quando se perguntou "o gate
  // de cota (`consumirCota`) está NO AR?", não havia resposta possível — sem sonda, a única
  // prova de versão seria queimar cota autenticado em prod, e `ia_uso_evento` (a tabela que
  // registraria o uso) tem purga de 7 dias, então o zero dela é ausência de dado, não veredito.
  { nome: "identify-tool", mod: identifyTool },
  { nome: "analyze-services", mod: analyzeServices },
  { nome: "copilot-analyze", mod: copilotAnalyze },
  { nome: "elevenlabs-transcribe", mod: elevenlabsTranscribe },
  // 2026-09-24: o ORQUESTRADOR do jobid 52. Os 5 steps dele ganharam sensor na décima leva; ele
  // não, e ficou inverificável justo quando uma fatia mudou a LISTA de steps (o `sku_items` saiu —
  // REDUNDANT com o step NFe). Sondar o bundle pré-sensor dispara o ciclo inteiro (versao.ts).
  { nome: "omie-cron-diario", mod: cronDiario },
  // 13ª leva (2026-09-26) — o webhook de ENTRADA do WhatsApp, a única do canal que ficara fora do
  // mapa. Quem chama é a 360dialog: sem cron e sem browser, não há rastro em `net._http_response`,
  // e o log próprio (`whatsapp_webhook_events`) é gravado por toda versão. Medido na entrada: a
  // versão servida era INDETERMINADA entre três bundles históricos.
  { nome: "whatsapp-inbound", mod: whatsappInbound },
  // 2026-10-10 — nasce instrumentada: a fila do picking v2 (spec 2026-10-10-picking-v2-design.md).
  // v0.1 só diagnóstico read-only no Omie; o efeito caro é a cota da app_key (REDUNDANT).
  { nome: "picking-fila-omie", mod: pickingFilaOmie },
  // 2026-10-14 — nasce instrumentada: importar pedido digitado direto no portal Sayerlack pelo número. Lê o
  // portal do fornecedor (Browserless), grava o pedido no app e cria PO REAL no Omie (via disparar).
  { nome: "sayerlack-importar-pedido-portal", mod: importarPedidoPortal },
  { nome: "sayerlack-varrer-pedidos-portal", mod: varrerPedidosPortal },
  // 2026-11-08 — nasce instrumentada (5.3): consulta o Omie e encerra no app pedido aceito no portal e cancelado no
  // fornecedor. Não escreve no Omie nem no portal; o efeito caro é encerrar (cancelado_humano) um pedido.
  { nome: "sayerlack-encerrar-cancelado-portal", mod: encerrarCanceladoPortal },
  { nome: "desligar-funcionario", mod: desligarFuncionario },
  // 2026-11-20 — nasce instrumentada: ALTERA no Omie o vendedor do cadastro de clientes (AlterarCliente, em lote).
  { nome: "omie-cliente-trocar-vendedor", mod: trocarVendedorOmie },
  // 2026-11-21 — nasce instrumentada: lê o Omie (ListarPedidos/ConsultarPedido) e DÁ BAIXA no app de PV excluído lá
  // (deleted_at nas linhas + reserva de estoque liberada). Não escreve no Omie.
  { nome: "omie-pv-exclusao-reconciliar", mod: pvExclusaoOmie },
  // 2026-11-17 — lote 5 do rescan do scanner Lovable Security: as duas ganharam o gate de dono
  // (`_shared/dono-pela-rls.ts`) e, com ele, a sonda — sem marcador o deploy do conserto não seria
  // julgável. Ambas escrevem com service-role num registro cujo id vem do body.
  { nome: "kb-ingest-document", mod: kbIngestDocument },
  { nome: "extrair-sinais-ligacao", mod: extrairSinaisLigacao },
  // Fase 2a do lote mínimo (2026-11-20): e-mail ao FORNECEDOR (crs@sayerlack) pelo Gmail do founder — irreversível
  // fora do nosso banco. Gate `authorizeCronOrStaff`, como as da 11ª leva.
  { nome: "email-crs-ajuste-lote", mod: emailCrsAjusteLote },
  // F1 extrato bancário: escreve banco_extrato_* via RPC (service_role). Gate `authorizeCronOrStaff`.
  { nome: "banco-extrato-importar", mod: bancoExtratoImportar },
  // 2026-12-14 — K5 opção A: ListarLotes (só leitura no Omie) → troca atômica do snapshot omie_lote_saldo por RPC
  // (service_role). Gate `authorizeCron`; nasce instrumentada.
  { nome: "omie-sync-lotes", mod: syncLotes },
];

/** As cinco da terceira leva — os gates estruturais abaixo varrem todas. */
const ESCRITA_NOSSO_BANCO = [
  "recommend",
  "omie-cliente",
  "fin-cashflow-engine",
  "omie-sync-estoque",
  "omie-sync-nfes-recebidas",
  "omie-nfe-webhook",
  "omie-analytics-sync",
  // Backfill do desconto: escreve `order_items.desconto_valor` via `desconto_backfill_aplicar`.
  "omie-desconto-backfill",
  // Oitava leva: escrita DIRETA. `calculate-scores` aplica `apply_score_updates`; `ai-ops-agent`
  // apaga e regrava `ai_decisions`; `omie-sync-status-produtos` reescreve `sku_status_omie` e o
  // flag `ativo` de `omie_products`; `sync-reprocess` deleta/reinsere `order_items` e faz upsert
  // em `product_costs`.
  "calculate-scores",
  "ai-ops-agent",
  "omie-sync-status-produtos",
  "sync-reprocess",
  // Décima leva: toma o lease e reescreve ~6909 assignments de cliente↔vendedor — o mapa que
  // decide carteira e comissão.
  "carteira-rebuild",
  // Nona leva (2026-08-26): marca `nfe_recebimentos` como `efetivado` e grava o ledger
  // `nfe_efetivacao_tentativas` — baixa de conferência que tira a NF do painel de pendências.
  "omie-nfe-reconcile",
  // Décima leva (2026-08-27), os 4 steps restantes do cron diário. `omie-sync-pedidos-compra`
  // reescreve o espelho de on-order em `purchase_orders_tracking`, avança o heartbeat de
  // `sync_state` e publica o run; `omie-sync-ctes-recebidos` grava o vínculo CT-e↔NF-e que o
  // matcher nunca refaz; `omie-sync-sku-items` escreve o leadtime e abre linha em `fin_sync_log`,
  // que o cálculo de frescor lê sem filtrar `action`; `omie-sync-vendas-items` reescreve
  // `venda_items_history`, a série de demanda que vira ponto de compra.
  "omie-sync-pedidos-compra",
  "omie-sync-ctes-recebidos",
  "omie-sync-sku-items",
  "omie-sync-vendas-items",
  // Décima segunda leva (2026-09-05), o lado sync Omie da classe cega. `omie-sync` roteia por
  // `action` e escreve dos dois lados (OS no ERP + `orders`/`omie_ordens_servico`/`loyalty_points`
  // aqui); `omie-malha-sync` reescreve `pcp_malha_staging`, de onde sai a necessidade de compra;
  // `omie-nfe-recebimento-sync` insere `nfe_recebimentos` e, em escrita SEPARADA,
  // `nfe_recebimento_itens` — a retentativa PULA a NF que ficou só com cabeçalho;
  // `omie-sync-metadados` reescreve `omie_products` e carimba o frescor em `sync_state`;
  // `omie-webhook` grava `omie_webhook_events` e despacha o processamento em background.
  "omie-sync",
  "omie-malha-sync",
  "omie-nfe-recebimento-sync",
  "omie-sync-metadados",
  "omie-webhook",
  // 12ª leva, 2ª metade — pedido/compra. `process-recurring-orders` insere `orders` de verdade e
  // AVANÇA o `next_order_date` (o run legítimo seguinte pula a data consumida);
  // `pedido-programado-extrair` paga token da Anthropic e faz delete+insert em
  // `pedidos_programados_itens`; `cmc-snapshot-backfill` reescreve `cmc_snapshot`, a base de custo
  // que o motor de reposição e o DRE consomem.
  "process-recurring-orders",
  "pedido-programado-extrair",
  // Lote C (M-33): `promocao-extrair-via-vision` sobe o anexo ao storage, paga token da Anthropic e
  // grava a campanha/aumento extraído (promocao_*), que entra no custo da reposição.
  "promocao-extrair-via-vision",
  // M-26, 1ª leva: `tint-omie-sync` faz upsert em omie_products; os dois `*-recalc-client` gravam score e consomem a fila de recálculo.
  "tint-omie-sync",
  "scoring-recalc-client",
  "visit-score-recalc-client",
  // M-26, 2ª leva: `biometric-auth` grava a credencial WebAuthn; `gmail-webhook-receiver` grava o log
  // e abre o alerta de compra (fornecedor_alerta).
  "biometric-auth",
  "gmail-webhook-receiver",
  // M-26, 3ª leva: as 6 edges ATIVAS com escrita que ainda não provavam o deploy.
  "tint-sync-agent",
  "fin-ic-reconcile",
  "radar-ingest",
  "fin-period-override",
  "posthog-error-webhook",
  "melhoria-triagem",
  "cmc-snapshot-backfill",
  // 11ª leva: entram na varredura estrutural pelo mesmo motivo da nona (`monthly-report`) — o preço
  // de um `probe` mal grafado caindo no fluxo real. Aqui ele é irreversível FORA do nosso banco:
  // mensagem de WhatsApp entregue (a de template ainda é TARIFADA), push no aparelho, LIGAÇÃO
  // originada, e-mail pelo Gmail + evento no Calendar. Ficam FORA de GATE_PROPRIO: o gate das cinco
  // é `authorizeCronOrStaff`/`authorizeCron`, que já aceita o `x-cron-secret` do SQL Editor.
  "whatsapp-send",
  "whatsapp-send-template",
  // PR-5 (2026-12-11): aviso de status por cron, mesmo efeito tarifado; gate `authorizeCronOrStaff`.
  "whatsapp-status-pedido",
  // PR-6 (2026-12-11): motor de disparo por rota — proposta de marketing TARIFADA; gate `authorizeCronOrStaff`.
  "whatsapp-disparo-rota",
  "enviar-push",
  "nvoip-calls",
  "dispatch-notifications",
  "email-crs-ajuste-lote",
  // crédito-IA PR 6a: chama a API PAGA da Anthropic e grava a recomendação da fila; gate
  // `authorizeCronOrStaff` no topo (disparo recusa staff) — um `probe` mal grafado pagaria a IA.
  "credito-fila-recomendar",
  // 13ª leva: grava o webhook bruto em `whatsapp_webhook_events`, cria conversas e mensagens e
  // escreve o `opt_in_status` — é ali que o STOP do cliente vira `opt_out` (LGPD) — além do status
  // de entrega dos templates. Entra em GATE_PROPRIO: o gate dela é o `x-whatsapp-secret`.
  "whatsapp-inbound",
  // Lote 5 do scanner (2026-11-17): `kb-ingest-document` paga embedding, insere `kb_chunks` e grava o
  // status do documento; `extrair-sinais-ligacao` paga o LLM e grava `farmer_calls.sinais_ligacao`,
  // o que enfileira recálculo de score. Um `probe` mal grafado cairia nesse fluxo.
  "kb-ingest-document",
  "extrair-sinais-ligacao",
];

/**
 * Oitava leva, o outro caso: batches que NÃO escrevem — eles CHAMAM a edge que escreve.
 *
 * Lista própria, e não uma linha a mais em `ESCRITA_NOSSO_BANCO`, porque a diferença é operacional
 * e muda o veredito de quem sonda: aqui o efeito de um disparo acidental não aparece nesta edge,
 * aparece na de baixo (`scoring-recalc-client`, `visit-score-recalc-client`,
 * `generate-tactical-plan`). Chamar isso de "escrita no nosso banco" faria o próximo leitor
 * procurar o rastro no lugar errado. A FORMA exigida delas é a mesma — por isso entram inteiras em
 * `FORMA_NORMALIZADA` logo abaixo.
 */
const FAN_OUT_QUE_ESCREVE = [
  "scoring-recalc-batch",
  "visit-score-recalc-batch",
  "tactical-plans-batch",
];

/**
 * Os gates estruturais abaixo (fail-closed, IO-free, nunca sem auth) varrem ESTA lista, não só a
 * terceira leva: a FORMA que eles exigem não tem nada a ver com escrever no banco — vale para
 * qualquer edge instrumentada. A sexta leva entra junto porque nasceu já nessa forma; as levas 1
 * e 2 ficam de fora porque têm formas legadas que nunca foram normalizadas, e alargar a
 * varredura para elas é mudança de escopo próprio, não carona desta.
 */
const FORMA_NORMALIZADA = [
  ...ESCRITA_NOSSO_BANCO,
  "fin-valor-cockpit",
  "fin-funding",
  // Financeiro de leitura (2026-10-14): nasceram já nesta forma.
  "fin-valor-engine",
  "fin-next-best-action",
  "fin-regime-tributario",
  "fin-suggest-mapping",
  // As 3 ativas restantes (2026-10-14): nasceram já nesta forma.
  "elevenlabs-scribe-token",
  "structure-customer-process",
  "omie-sonda-recebimento",
  "algorithm-a-audit",
  "carteira-positivacao-snapshot",
  "omie-financeiro",
  // Sétima leva: não escreve no banco, mas manda o catálogo inteiro para o modelo (token pago) —
  // paga o mesmo preço se um `probe` mal grafado cair no fluxo real, que é o que estes gates
  // existem para impedir. Confirma a regra do bloco acima: a FORMA não tem a ver com escrever.
  "analyze-unified-order",
  ...FAN_OUT_QUE_ESCREVE,
  // 2026-09-24: o orquestrador `omie-cron-diario` é fan-out que escreve (4 steps + 2 RPCs de
  // reposição). Não entra em FAN_OUT_QUE_ESCREVE porque aquela lista também NOMEIA a oitava leva.
  "omie-cron-diario",
  // Nona leva: entra na varredura estrutural pelo mesmo motivo da sétima — o preço de um `probe`
  // mal grafado caindo no fluxo real. Aqui ele é o mais alto de todos (e-mail a clientes reais,
  // que não se desfaz). Fica FORA de GATE_PROPRIO de propósito: o gate dela é
  // `authorizeCronOrStaff`, que já aceita o `x-cron-secret` do SQL Editor.
  "monthly-report",
  // Décima leva: entra na varredura estrutural pelo motivo mais direto — o preço de um `probe` mal
  // grafado caindo no fluxo real é o rebuild completo (lease + ~6909 upserts). Fica FORA de
  // GATE_PROPRIO: o gate dela é `authorizeCronOrStaff`, que já aceita o `x-cron-secret`.
  "carteira-rebuild",
  // Décima primeira leva: entra na varredura estrutural mesmo sendo a de MENOR custo por disparo
  // acidental. A FORMA não tem a ver com o preço (o bloco de abertura já dizia isso) — o que se
  // exige é fail-closed, IO-free e nunca sem auth, e uma edge que nasce hoje nasce nessa forma ou
  // não nasce. Fica FORA de GATE_PROPRIO: o gate dela é `authorizeCronOrStaff`, que já aceita o
  // `x-cron-secret` com que o SQL Editor sonda.
  "analytics-outbox-drain",
  // 12ª leva: mesma razão da sétima (`analyze-unified-order`) — não é a escrita que põe uma
  // edge aqui, é o preço de um `probe` mal grafado cair no fluxo real. Nestas quatro o preço é
  // token pago à Anthropic/ElevenLabs, cobrado da cota da ORGANIZAÇÃO, com imagem de até 8 MB
  // ou áudio de até 10 MB anexado.
  "identify-tool",
  "analyze-services",
  "copilot-analyze",
  "elevenlabs-transcribe",
];

/**
 * Onde o client do handler NÃO nasce de um `createClient(` literal.
 *
 * O gate de posição abaixo compara a sonda com a criação do client, e a `omie-sync-status-produtos`
 * a esconde atrás de `makeClient()` — uma fábrica de topo de arquivo que existe para capturar o
 * tipo do client por inferência. Sem este mapa o gate não acha a âncora e cai no ramo
 * "controle positivo vazio", que é vermelho — correto, mas pela razão errada.
 *
 * O default fica no `??` para que uma edge NOVA não precise de linha aqui; declarar o desvio é o
 * caso raro. Renomear a fábrica sem atualizar este mapa deixa o gate VERMELHO por âncora ausente,
 * que é o desfecho certo: melhor um gate que para do que um que mede a coisa errada.
 */
const ANCORA_CLIENT: Record<string, string> = {
  // `structure-customer-process` não cria client do banco: o IO dela é o modelo da Anthropic.
  "structure-customer-process": "new Anthropic(",
  // `fin-next-best-action` não cria client: o IO dela começa na primeira invocação de outra edge
  // (`invoke<…>(…)`, fetch com service_role para fin-cashflow-engine/fin-valor-engine). A sonda
  // tem de responder antes dessas sete invocações pesadas.
  "fin-next-best-action": "invoke<",
  "omie-sync-status-produtos": "makeClient(",
  // `nvoip-calls` está desligada (410) e não faz IO: a âncora é a própria recusa. A sonda tem de vir
  // antes dela, senão não há como provar que o desligamento está no ar.
  "nvoip-calls": "NVOIP_CALLS_DESLIGADA",
  // A `omie-webhook` é o outro desvio, e por causa oposta: o client não nasce no handler NENHUM —
  // é `const supabase = createClient(...)` no TOPO do módulo. `trechoDoHandler` corta a partir do
  // `Deno.serve(`, então `createClient(` não aparece lá e o gate cairia no ramo "controle positivo
  // vazio". A âncora honesta passa a ser a primeira função do handler que USA esse client
  // (`registrarEvento`, o insert em `omie_webhook_events`): a propriedade que o gate protege é a
  // sonda responder antes do IO, e para client de módulo o IO começa no primeiro uso.
  "omie-webhook": "registrarEvento(",
  // O orquestrador não tem client nenhum: o IO começa no primeiro step (`runStep`, que chama uma
  // edge que escreve). É ali que a sonda tem de já ter respondido.
  "omie-cron-diario": "runStep(",
};

/** Destas o gate NÃO aceita `x-cron-secret`, então a sonda precisa de gate PRÓPRIO. */
// `recommend` entra aqui porque seu gate normal é JWT e o `getUser` PRECISA do client — mas a
// sonda responde ANTES do `createClient` (o gate acima exige). Sobrava só o
// `startsWith("Bearer ")`: verificado em PROD, `Authorization: Bearer x` (token inválido)
// devolvia a versão. Semi-público por acidente, não por decisão.
// `fin-valor-cockpit` (authorizeGestorOuMaster), `fin-funding` (authorizeMaster) e
// `omie-financeiro` entram pelo mesmo motivo com causas distintas: as duas primeiras exigem
// `Authorization: Bearer` + role e nunca leram `x-cron-secret`; a terceira LÊ o cron-secret, mas
// dentro de `validateCaller(req, supabase)` — que precisa do client, criado depois do ponto onde
// a sonda tem de responder. Nos três casos o caminho do SQL Editor não chega ao gate normal, e a
// sonda só pode vir antes dele trazendo `authorizeCronOrStaff` própria.
// `analyze-unified-order` é o caso mais agudo da lista: ela não tem `authorizeCronOrStaff`
// NENHUM no fluxo real — o gate é JWT de usuário + `user_roles` (employee/master), precedido de um
// `startsWith("Bearer ")` que responde antes de tudo. Sem gate próprio a sonda ou ficaria
// inalcançável pelo SQL Editor, ou obrigaria a afrouxar o gate de uma edge que lê perfil de
// cliente e paga o modelo. É também o que a separa da canária de preço dela, que vive DEPOIS
// desse gate e por isso só o app logado alcança.
// `ai-ops-agent` entra pela causa mais direta de todas: o gate dela é JWT de usuário staff
// (`Authorization: Bearer` + `user_roles` em employee/master) e é a PRIMEIRA coisa do handler. O
// `net.http_post` do SQL Editor manda `x-cron-secret` e nenhum Bearer, então uma sonda atrás desse
// gate seria inalcançável exatamente para quem precisa dela — o furo medido em prod na `recommend`
// (#1882). A contrapartida é que a sonda não pode responder sem auth nenhuma: daí o gate próprio.
// `omie-webhook` é a gêmea estrutural da `omie-nfe-webhook`: o gate dela é o `x-webhook-secret`
// compartilhado com o Omie, que o `net.http_post` do SQL Editor não emite. Sem gate próprio a
// sonda ficaria inalcançável exatamente para quem precisa dela.
const GATE_PROPRIO = [
  // Financeiro de leitura (2026-10-14): o gate das três é Bearer + role (`authorizeMaster` /
  // `authorizeGestorOuMaster`) e nunca leu `x-cron-secret`. A quarta, `fin-suggest-mapping`, fica
  // FORA: o gate dela já é `authorizeCronOrStaff`.
  "fin-valor-engine",
  "fin-next-best-action",
  "fin-regime-tributario",
  "omie-cliente",
  "omie-nfe-webhook",
  "omie-webhook",
  "recommend",
  "fin-valor-cockpit",
  "fin-funding",
  "omie-financeiro",
  "analyze-unified-order",
  "ai-ops-agent",
  // 12ª leva: as três abrem o handler direto no JWT do usuário (`startsWith("Bearer ")` +
  // `getUser`/`getClaims`) e nunca leram `x-cron-secret`. Sem gate próprio a sonda ficaria
  // inalcançável pelo SQL Editor — o furo medido na `recommend` (#1882). A quarta,
  // `copilot-analyze`, fica FORA de propósito: o gate dela já é `authorizeCronOrStaff`, que
  // aceita o `x-cron-secret`, e repeti-lo seria auth duplicada sem propriedade nova.
  "identify-tool",
  "analyze-services",
  "elevenlabs-transcribe",
  // 13ª leva: a gêmea de canal da `omie-webhook` — o gate dela é o `x-whatsapp-secret`
  // compartilhado com a 360dialog, que o `net.http_post` do SQL Editor não emite.
  "whatsapp-inbound",
  // M-26, 2ª leva: pré-login público (só rate limit) e segredo de webhook no Bearer.
  "biometric-auth",
  "gmail-webhook-receiver",
  // M-26, 3ª leva: rota raiz de edge roteada por path (token do agente/JWT) e segredo do PostHog.
  "tint-sync-agent",
  "posthog-error-webhook",
];

/** As pastas que TÊM `versao.ts` — a verdade da árvore, não a lista declarada aqui. */
function edgesComMarcadorNaArvore(): string[] {
  const nomes: string[] = [];
  for (const d of Deno.readDirSync(RAIZ_FUNCTIONS)) {
    if (!d.isDirectory || d.name === "_shared") continue;
    try {
      Deno.statSync(`${RAIZ_FUNCTIONS}/${d.name}/versao.ts`);
      nomes.push(d.name);
    } catch {
      // sem marcador: não é edge instrumentada, não é assunto deste arquivo
    }
  }
  return nomes.sort();
}

Deno.test("EDGES cobre TODA pasta com versao.ts — universo opt-in perde membro em SILÊNCIO", () => {
  // Este é o gate que faltava, e ele nasce de uma falha MEDIDA, não de zelo.
  //
  // Todo teste deste arquivo varre `EDGES` (ou uma sublista dela). `EDGES` é uma lista OPT-IN:
  // quem instrumenta uma edge e esquece de acrescentar a linha aqui não REPROVA — SOME. É
  // exatamente o modo de falha que fez nascer o `scripts/sonda-edge-nova-gate.ts` ("quando o
  // universo de um gate é lista derivada de artefato opt-in, quem nunca entrou não reprova") e o
  // que `docs/historico/uniao-de-vias-cegas-nao-e-cobertura.md` chama de pendência que some por
  // AUSÊNCIA DE DADO.
  //
  // Aconteceu aqui, uma leva antes desta: as 5 da 11ª (#2170 — `whatsapp-send`,
  // `whatsapp-send-template`, `enviar-push`, `nvoip-calls`, `dispatch-notifications`) ganharam
  // `versao.ts` e entraram no mapa de fingerprints, mas NÃO neste arquivo. O `sonda:fingerprint`
  // dizia 45/45 e este contrato dizia 40/40 — os dois verdes, sobre universos diferentes, e
  // ninguém reprovando pelas 5 que ficaram sem gate de FORMA nenhum.
  //
  // Comparar contra a ÁRVORE (e não contra outra lista escrita à mão) é o ponto: `versao.ts` é o
  // mesmo marcador que `edgesInstrumentadas()` do `scripts/sonda-fingerprint.ts` usa, então os
  // dois gates passam a falar do MESMO conjunto — que era a divergência de origem.
  const declaradas = new Set(EDGES.map((e) => e.nome));
  const naArvore = edgesComMarcadorNaArvore();

  if (naArvore.length === 0) {
    throw new Error(
      "nenhuma pasta com versao.ts encontrada — controle positivo vazio. O gate mediu o diretório " +
        "errado (cwd deve ser a raiz do repo), e uma lista vazia por ERRO passa por lista vazia " +
        "por mérito.",
    );
  }

  const faltando = naArvore.filter((n) => !declaradas.has(n));
  if (faltando.length > 0) {
    throw new Error(
      `edge(s) com versao.ts FORA de EDGES: ${faltando.join(", ")} — instrumentada e sem nenhum ` +
        `gate de FORMA. Acrescente a linha em EDGES (e a lista estrutural que couber), ou remova ` +
        `o versao.ts se a instrumentação não era para existir.`,
    );
  }

  const sobrando = [...declaradas].filter((n) => !naArvore.includes(n)).sort();
  if (sobrando.length > 0) {
    throw new Error(
      `EDGES declara edge sem versao.ts na árvore: ${sobrando.join(", ")} — a edge foi removida ou ` +
        `renomeada e a linha ficou. Lista que aponta para o que não existe apodrece em silêncio.`,
    );
  }
});

Deno.test("toda edge instrumentada declara VERSAO no formato vN.N-slug", () => {
  for (const { nome, mod } of EDGES) {
    if (typeof mod.VERSAO !== "string" || !/^v\d+\.\d+-[a-z0-9-]+$/.test(mod.VERSAO)) {
      throw new Error(`${nome}: VERSAO fora do formato vN.N-slug: ${JSON.stringify(mod.VERSAO)}`);
    }
  }
});

Deno.test("toda edge instrumentada declara EFEITO que NOMEIA o custo real", () => {
  // O EFEITO vai na recusa de `probe` ambíguo. Um texto genérico ("operação sensível") não ajuda
  // quem tomou o 400 a decidir se pode retentar — tem de dizer O QUE acontece se ele executar.
  for (const { nome, mod } of EDGES) {
    if (typeof mod.EFEITO !== "string" || mod.EFEITO.trim().length < 30) {
      throw new Error(`${nome}: EFEITO ausente ou curto demais: ${JSON.stringify(mod.EFEITO)}`);
    }
    if (/^(operação|acao|ação) sensível/i.test(mod.EFEITO.trim())) {
      throw new Error(`${nome}: EFEITO genérico demais: ${JSON.stringify(mod.EFEITO)}`);
    }
  }
});

Deno.test("marcadores são únicos por edge OU explicitamente iguais só no valor inicial", () => {
  // Marcador repetido entre edges não é erro (todas nascem em v1.0), mas DUAS edges presas no
  // mesmo marcador depois de uma delas mudar de comportamento seria — e isso só se pega relendo.
  // O assert aqui é fraco de propósito: garante que o valor inicial é o combinado, para que um
  // bump futuro seja obrigatoriamente deliberado.
  const iniciais = EDGES.filter((e) => e.mod.VERSAO === "v1.0-sensor-inicial").map((e) => e.nome);
  if (iniciais.includes("disparar-pedidos-aprovados")) {
    throw new Error("disparar-pedidos-aprovados já passou de v1.0 (#1739/#1747) — marcador regrediu");
  }
});

Deno.test("disparar-pedidos-aprovados: o EFEITO precisa avisar que dry_run NÃO protege", () => {
  // É a armadilha que originou o #1747: `dry_run` chama IncluirPedCompra incondicionalmente e cria
  // PO real. Se esta frase sumir da recusa, o próximo a ler "dry_run" repete o erro.
  if (!/dry_run/.test(disparar.EFEITO)) {
    throw new Error(`EFEITO não menciona dry_run: ${disparar.EFEITO}`);
  }
});

Deno.test("enviar-pedido-portal-sayerlack: o EFEITO precisa dizer que o FORNECEDOR recebe", () => {
  // O custo aqui não é banco nem ERP: é um terceiro recebendo um pedido que não dá para desfazer.
  if (!/fornecedor/i.test(portalSayerlack.EFEITO)) {
    throw new Error(`EFEITO não menciona o fornecedor: ${portalSayerlack.EFEITO}`);
  }
});

Deno.test("generate-tactical-plan: o marcador NOMEIA a fatia — 'sensor-inicial' aqui seria falso", () => {
  // As outras cinco nasceram com o sensor, então `v1.0-sensor-inicial` descreve a verdade delas.
  // Nesta o sensor é ANTERIOR (o `{"probe":true}` do #1618): o que nasce agora é o MARCADOR, e ele
  // nasce nomeando o contrato do #1520 — a entrega cuja prova de deploy faltou. Normalizar para
  // "sensor-inicial" apagaria justamente a informação pela qual o marcador existe.
  // A anotação `: string` é NECESSÁRIA, não ruído: `VERSAO` é `const`, então o TS a estreita ao tipo
  // literal e recusa a comparação com TS2367 ("no overlap") — o compilador já sabe que hoje difere.
  // O teste guarda a mudança FUTURA, que é runtime. Os outros asserts deste arquivo escapam disso
  // por passarem pelo `EDGES`, cujo tipo declarado já alarga para `string`.
  const versaoTactical: string = tactical.VERSAO;
  if (versaoTactical === "v1.0-sensor-inicial") {
    throw new Error("generate-tactical-plan: a sonda é pré-existente (#1618) — o marcador tem de nomear a fatia");
  }
});

// ─────────────────────────────────────────────────────────────────────────────
// generate-bundle-argument — a irmã da tactical-plan no #1520, e o caso mais agudo: a única das
// duas SEM sensor nenhum (nem sonda, nem canária), e a única cujo dano já é ATIVO. O front
// publicado parou de mandar `margin`/`lieBundle`; o bundle anterior imprime `p.margin.toFixed(2)`
// incondicionalmente → TypeError → HTTP 500, o argumento de venda não gera.
// ─────────────────────────────────────────────────────────────────────────────

// Fonte da edge SEM comentário — o gate proíbe uma FORMA de código, e o comentário que explica por
// que a forma saiu cita a forma. Sem o filtro, o gate fica vermelho contra uma edge correta
// (aconteceu na primeira execução deste arquivo). Mesma solução do gate `afinidade não é dinheiro`.
//
// A limpeza vem do módulo COMPARTILHADO (espelho byte-idêntico de `src/lib/gates/limpeza-fonte.ts`,
// amarrado por `limpeza-fonte.parity.test.ts`). A cópia local que vivia aqui era regex pura: não
// sabia o que era string — um abre-bloco dentro de aspas pareava com o próximo fecha-bloco REAL do
// arquivo e apagava tudo entre os dois ANTES da medição, verde por CEGUEIRA
// (docs/historico/gates-textuais-cegos.md). Ela também só descartava a linha que COMEÇAVA com
// barra-barra, deixando comentário de fim-de-linha ser medido como código.
function codigoDaEdge(nome: string): string {
  return removerComentarios(Deno.readTextFileSync(`supabase/functions/${nome}/index.ts`));
}

Deno.test("generate-bundle-argument: a sonda decide por classificarSonda, não por `=== true` cru", () => {
  // O founder invoca do SQL Editor, onde `jsonb_build_object('probe', true)` vira a STRING "true"
  // com facilidade. Um `=== true` cru mandaria a verificação para o fluxo real — token gasto, e
  // pior: a resposta ficaria indistinguível de "bundle velho", corrompendo a única prova que a
  // sonda existe para dar.
  const codigo = codigoDaEdge("generate-bundle-argument");
  if (!/classificarSonda\(/.test(codigo)) {
    throw new Error("não chama classificarSonda — a sonda não é fail-closed");
  }
  if (/\bbody\.probe\s*===\s*true/.test(codigo)) {
    throw new Error("voltou o `body.probe === true` cru — \"true\" string cai no fluxo real");
  }
});

Deno.test("generate-bundle-argument: a sonda responde ANTES do createClient e do modelo", () => {
  // O valor da sonda é ser o único caminho sem custo. Se ela migrar para depois do `createClient`
  // ou da criação do cliente do modelo (`criarClienteAnthropic`), deixa de ser barata e volta a haver motivo para não rodá-la.
  const codigo = codigoDaEdge("generate-bundle-argument");
  const posSonda = codigo.indexOf("classificarSonda(");
  const posCliente = codigo.indexOf("createClient(");
  const posModelo = codigo.indexOf("criarClienteAnthropic(");
  if (posSonda < 0 || posCliente < 0 || posModelo < 0) {
    throw new Error("âncoras não encontradas — o gate mediu o arquivo errado (controle positivo vazio)");
  }
  if (posSonda > posCliente || posSonda > posModelo) {
    throw new Error("a sonda desceu para depois do createClient/Anthropic — deixou de ser IO-free");
  }
});

Deno.test("CALIBRAÇÃO: os padrões reprovam a forma PRÉ-fix e o filtro não cega o gate", () => {
  // Sem isto os dois testes acima só provariam que o arquivo existe (deploy.md: "canária que não
  // discrimina é teatro verde"). A forma antiga tem de FALHAR, e o filtro de comentário tem de
  // apagar SÓ comentário — se comesse código, a forma proibida voltaria em silêncio.
  const semComentario = removerComentarios;

  const soComentario = "  // `classificarSonda` no lugar de `body.probe === true`: o SQL Editor manda string";
  if (/\bbody\.probe\s*===\s*true/.test(semComentario(soComentario))) {
    throw new Error("o filtro não removeu o comentário — o gate reprovaria edge correta");
  }
  const codigoProibido = "    if (body.probe === true) {";
  if (!/\bbody\.probe\s*===\s*true/.test(semComentario(codigoProibido))) {
    throw new Error("o filtro comeu CÓDIGO — o gate deixaria a forma proibida voltar em silêncio");
  }
  const jsdoc = "/**\n * exemplo com body.probe === true dentro de bloco\n */";
  if (/\bbody\.probe\s*===\s*true/.test(semComentario(jsdoc))) {
    throw new Error("bloco /* */ escapou do filtro — JSDoc citando a forma reprovaria edge correta");
  }
});

Deno.test("NF-e: só a omie-nfe-recebimento EFETIVA no Omie; a process-nfe diz que foi desligada", () => {
  // Até o PR 1.4 eram GÊMEAS (a mesma tríade Alterar → Etapa 40 → Concluir). O 1.4 deixou um caminho
  // só: a `process-nfe` responde 410 e não chama o Omie. O EFEITO de cada uma tem de dizer isso —
  // quem ler a desligada achando que ela ainda efetiva procura o bug no lugar errado.
  if (!/efetiva/i.test(nfeRecebimento.EFEITO) || !/omie/i.test(nfeRecebimento.EFEITO)) {
    throw new Error(`omie-nfe-recebimento: EFEITO não diz que EFETIVA a NF-e no Omie: ${nfeRecebimento.EFEITO}`);
  }
  if (!/acao/.test(nfeRecebimento.EFEITO)) {
    throw new Error(`omie-nfe-recebimento: EFEITO não diz que a escrita exige acao "efetivar": ${nfeRecebimento.EFEITO}`);
  }
  if (!/desligada/i.test(processNfe.EFEITO) || !/omie-nfe-recebimento/.test(processNfe.EFEITO)) {
    throw new Error(`process-nfe: EFEITO não diz que foi desligada e quem efetiva agora: ${processNfe.EFEITO}`);
  }
});

Deno.test("sayerlack-importar-pedido-portal: o EFEITO diz portal do FORNECEDOR e PO REAL no Omie", () => {
  // Ela LÊ o portal, mas o efeito caro é o PO no Omie (via disparar) — a recusa da sonda tem de dizer os dois.
  if (!/fornecedor/i.test(importarPedidoPortal.EFEITO) || !/omie/i.test(importarPedidoPortal.EFEITO)) {
    throw new Error(`EFEITO não menciona fornecedor e Omie: ${importarPedidoPortal.EFEITO}`);
  }
});

Deno.test("sayerlack-varrer-pedidos-portal: o EFEITO diz portal do FORNECEDOR e PO REAL no Omie", () => {
  // Ela só LÊ a lista do portal, mas importa o pedido novo e cria PO no Omie — a recusa da sonda tem de dizer os dois.
  if (!/fornecedor/i.test(varrerPedidosPortal.EFEITO) || !/omie/i.test(varrerPedidosPortal.EFEITO)) {
    throw new Error(`EFEITO não menciona fornecedor e Omie: ${varrerPedidosPortal.EFEITO}`);
  }
});

Deno.test("sayerlack-captura-precos: o EFEITO precisa dizer que é o portal do FORNECEDOR", () => {
  // Ela não envia pedido (teste-invariante próprio garante), mas monta linha no pedido do portal
  // para ler preço — e um aborto deixa rascunho que o operador humano confunde com pedido próprio.
  // Sem "fornecedor" no texto, a recusa parece falar de uma tabela nossa.
  if (!/fornecedor/i.test(capturaPrecos.EFEITO)) {
    throw new Error(`EFEITO não menciona o fornecedor: ${capturaPrecos.EFEITO}`);
  }
});

// ─────────────────────────────────────────────
// Terceira leva (#1767) — as cinco que ESCREVEM money-path no nosso banco. Os três gates abaixo
// varrem o conjunto em vez de citar edge por edge: o que se quer garantir é a FORMA (fail-closed,
// IO-free, nunca sem auth), e ela vale igual para as cinco. Um gate por edge envelheceria pior —
// a sexta entraria sem ninguém notar que ficou de fora.
// ─────────────────────────────────────────────

/** Só o corpo do handler: em várias destas edges há `createClient` em helper de topo de arquivo,
 *  e medir o arquivo inteiro compararia a sonda com uma âncora que nem roda por requisição. */
function trechoDoHandler(nome: string): string {
  const codigo = codigoDaEdge(nome);
  const i = codigo.indexOf("Deno.serve(");
  if (i < 0) throw new Error(`${nome}: 'Deno.serve(' não encontrado — o gate mediu o arquivo errado`);
  return codigo.slice(i);
}

/** Trecho entre o delimitador de sentença mais próximo (`;`, `{` ou `}`) e a posição dada. */
function prefixoDaSentenca(codigo: string, ate: number): string {
  const inicio = Math.max(
    codigo.lastIndexOf(";", ate),
    codigo.lastIndexOf("{", ate),
    codigo.lastIndexOf("}", ate),
  );
  return codigo.slice(inicio + 1, ate);
}

/**
 * O corpo da sonda ALCANÇA a resposta HTTP — ou é calculado e descartado?
 *
 * Buraco medido ao falsificar uma sonda experimental na `omie-vendas-sync` (2026-08-23): trocar
 * `return new Response(JSON.stringify(respostaSonda(VERSAO)), …)` por
 * `console.log(respostaSonda(VERSAO)); return new Response(JSON.stringify({ ok: true }), …)`
 * deixava TODOS os gates VERDES — o de baixo afirmava que a função é CHAMADA e que a edge ramifica
 * em "sonda", e nenhum dos dois nota a diferença. Em produção isso é uma sonda que responde 200 SEM
 * o eco `probe:true` — e `probe:true` ausente é exatamente o corpo pelo qual a canária conclui
 * "bundle velho, e ele rodou o efeito caro" (docs/agent/deploy.md §Canárias, armadilha 1). A edge
 * passaria por instrumentada enquanto faz a canária dizer a mentira mais cara que existe.
 *
 * Por que NÃO enumerar os embrulhos (`JSON.stringify|jsonRes|jsonResponse`): a medição de
 * 2026-08-24 achou QUATRO formas legítimas entre as edges instrumentadas — as três acima e uma
 * INDIRETA (`ai-ops-agent`, `omie-financeiro`), em que o corpo vai para uma variável e o `return`
 * embrulha a VARIÁVEL, sem embrulho nenhum adjacente à chamada. Uma lista de nomes reprovaria essas
 * duas hoje e a próxima forma amanhã, e o conserto de um gate que reprova edge correta é sempre
 * afrouxá-lo. Por isso o teste aqui é POSICIONAL: exige que a chamada esteja na cadeia de um
 * `return`, não que o embrulho tenha nome conhecido. Embrulho novo passa sem tocar neste arquivo;
 * `console.log` não passa.
 */
function corpoDaSondaViraResposta(codigo: string): boolean {
  // `\w*` porque a resposta pode ter nome próprio: `generate-tactical-plan` exporta
  // `respostaSondaTactical()`. Exigir o nome exato reprovava uma edge que responde certo.
  const chamada = /respostaSonda\w*\(/g;
  for (let m = chamada.exec(codigo); m; m = chamada.exec(codigo)) {
    const prefixo = prefixoDaSentenca(codigo, m.index);
    // Forma direta (A/B/C): `return <embrulho>(… respostaSonda(VERSAO) …)`. O delimitador de
    // sentença é o que impede o falso verde: o `return` de uma LINHA anterior fica fora do prefixo.
    if (/\breturn\b/.test(prefixo)) return true;
    // Forma indireta (D): o corpo vai para uma variável e o `return` seguinte embrulha ELA. O
    // identificador exclui `$` de propósito — ele é metacaractere de regex, e um nome não
    // reconhecido aqui deixa o gate VERMELHO (falha segura), nunca verde por acidente.
    const atribuicao = /\b(?:const|let|var)\s+([A-Za-z_][\w]*)\s*=/.exec(prefixo);
    if (!atribuicao) continue;
    // O PRÓXIMO `return`, não qualquer um: um `return` distante que mencione um nome comum
    // (`corpo`) provaria coincidência de nome, não caminho de dados.
    const posReturn = codigo.indexOf("return", m.index);
    if (posReturn < 0) continue;
    const fim = codigo.indexOf(";", posReturn);
    const sentenca = codigo.slice(posReturn, fim < 0 ? codigo.length : fim);
    if (new RegExp(`\\b${atribuicao[1]}\\b`).test(sentenca)) return true;
  }
  return false;
}

Deno.test("toda edge instrumentada RESPONDE à sonda (chamar classificarSonda não basta)", () => {
  // Buraco encontrado ao falsificar a canária da `recommend`: apagar a linha que RESPONDE
  // (`if (decisao.tipo === "sonda") return ...respostaSonda(VERSAO)`) deixava todos os gates
  // VERDES. Os vizinhos afirmam que `classificarSonda` é CHAMADA e que vem antes do
  // `createClient` — nenhum afirma que a decisão vira RESPOSTA. Uma edge assim classifica a
  // sonda e segue para o fluxo real: o efeito caro roda, e quem sondou lê o resultado do
  // disparo como se fosse diagnóstico. É o pior desfecho que a sonda existe para evitar,
  // passando por instrumentado.
  for (const { nome } of EDGES) {
    const codigo = codigoDaEdge(nome);
    if (!/respostaSonda\w*\(/.test(codigo)) {
      throw new Error(`${nome}: classifica a sonda mas nunca chama respostaSonda — o diagnóstico não sai`);
    }
    // E o corpo montado tem de virar a RESPOSTA. Sem este assert, `console.log(respostaSonda(…))`
    // seguido de um `return` qualquer passa pelos dois vizinhos — ver `corpoDaSondaViraResposta`.
    if (!corpoDaSondaViraResposta(codigo)) {
      throw new Error(
        `${nome}: chama respostaSonda mas o corpo não alcança nenhum return — a sonda responde 200 SEM \`probe:true\`, e a canária lê isso como "bundle velho que rodou o efeito caro"`,
      );
    }
    if (!/["\x27]sonda["\x27]/.test(codigo)) {
      throw new Error(`${nome}: não ramifica no tipo "sonda" — a decisão é calculada e descartada`);
    }
  }
});

Deno.test("CALIBRAÇÃO: o gate de RESPOSTA reprova a forma `calcula e descarta`", () => {
  // Sem isto o gate acima nasceria cego igual ao que ele substitui: um predicado que devolve `true`
  // para tudo passa nas 32 edges reais sem afirmar nada. Cada forma abaixo é montada como TEXTO —
  // não dá para sabotar as edges reais de dentro do teste.
  const reprovadas: Array<[string, string]> = [
    [
      "console.log — a forma exata medida na omie-vendas-sync",
      'console.log(respostaSonda(VERSAO));\n  return new Response(JSON.stringify({ ok: true }), { status: 200 });',
    ],
    [
      "calcula, guarda e descarta",
      'const corpo = respostaSonda(VERSAO);\n  return new Response(JSON.stringify({ ok: true }), { status: 200 });',
    ],
    [
      "guarda numa variável e retorna OUTRA",
      'const corpo = respostaSonda(VERSAO);\n  const saida = { ok: true };\n  return jsonRes(saida, 200);',
    ],
  ];
  for (const [rotulo, forma] of reprovadas) {
    if (corpoDaSondaViraResposta(forma)) {
      throw new Error(`o gate aprovaria a forma que existe para barrar (${rotulo})`);
    }
  }

  // Controle positivo: as QUATRO formas reais medidas em 2026-08-24 têm de passar, senão o gate
  // reprova edge correta — e o conserto de um gate assim é afrouxá-lo até parar de medir.
  const aprovadas: Array<[string, string]> = [
    ["A: new Response(JSON.stringify(", 'if (d.tipo === "sonda") {\n  return new Response(JSON.stringify(respostaSonda(VERSAO)), { status: 200 });\n}'],
    ["B: jsonRes(", 'if (d.tipo === "sonda") return jsonRes(respostaSonda(VERSAO), 200);'],
    ["C: jsonResponse(", 'if (d.tipo === "sonda") return jsonResponse(respostaSonda(VERSAO), 200);'],
    [
      "D: indireta, o return embrulha a variável",
      'const ehSonda = d.tipo === "sonda";\n  const corpo = ehSonda\n    ? respostaSonda(VERSAO)\n    : { error: erroSondaAmbigua(d.valor, EFEITO) };\n  return new Response(JSON.stringify(corpo), {\n    status: ehSonda ? 200 : 400,\n  });',
    ],
    // Embrulho que ainda não existe: o gate é posicional de propósito, então a próxima edge não
    // precisa vir aqui pedir licença. Este caso é o que trava a volta para uma lista de nomes.
    ["embrulho novo, nome desconhecido", "return respostaJson(respostaSondaTactical(), 200);"],
    ["nome próprio (generate-tactical-plan)", "return new Response(JSON.stringify(respostaSondaTactical()), { status: 200 });"],
  ];
  for (const [rotulo, forma] of aprovadas) {
    if (!corpoDaSondaViraResposta(forma)) {
      throw new Error(`o gate reprovaria uma forma legítima (${rotulo}) — edge correta ficaria vermelha`);
    }
  }

  // O gate mede o código SEM comentário (`codigoDaEdge` passa pelo `removerComentarios`
  // compartilhado). Sem este caso, uma edge cuja única resposta certa está COMENTADA passaria — é
  // a mesma cegueira dos gates textuais de docs/historico/gates-textuais-cegos.md.
  const soEmComentario = '// return new Response(JSON.stringify(respostaSonda(VERSAO)), { status: 200 });\n  console.log(respostaSonda(VERSAO));\n  return new Response(JSON.stringify({ ok: true }), { status: 200 });';
  if (corpoDaSondaViraResposta(removerComentarios(soEmComentario))) {
    throw new Error("o gate aprovaria uma edge cuja resposta certa está COMENTADA");
  }
});

Deno.test("forma normalizada: a sonda decide por classificarSonda, não por `=== true` cru", () => {
  // Mesmo motivo do gate da generate-bundle-argument: o founder invoca do SQL Editor, onde
  // `jsonb_build_object('probe', true)` vira a STRING "true" com facilidade. Aqui o preço de cair
  // no fluxo real é criar placeholder+profile, reescrever saldo ou gravar projeção de caixa.
  for (const nome of FORMA_NORMALIZADA) {
    const codigo = codigoDaEdge(nome);
    if (!/classificarSonda\(/.test(codigo)) {
      throw new Error(`${nome}: não chama classificarSonda — a sonda não é fail-closed`);
    }
    if (/\bbody\.probe\s*===\s*true/.test(codigo)) {
      throw new Error(`${nome}: voltou o \`body.probe === true\` cru — "true" string cai no fluxo real`);
    }
  }
});

Deno.test("forma normalizada: a sonda responde ANTES do createClient do handler", () => {
  // O valor da sonda é ser o único caminho sem custo. Na `omie-sync-nfes-recebidas` o parse do
  // corpo estava DEPOIS do `createClient` e teve de subir; este gate é o que impede a volta.
  for (const nome of FORMA_NORMALIZADA) {
    const h = trechoDoHandler(nome);
    const ancora = ANCORA_CLIENT[nome] ?? "createClient(";
    const posSonda = h.indexOf("classificarSonda(");
    const posCliente = h.indexOf(ancora);
    if (posSonda < 0 || posCliente < 0) {
      throw new Error(
        `${nome}: âncoras não encontradas no handler (procurei \`${ancora}\`) — controle positivo vazio`,
      );
    }
    if (posSonda > posCliente) {
      throw new Error(`${nome}: a sonda desceu para depois do ${ancora} — deixou de ser IO-free`);
    }
  }
});

Deno.test("gate próprio: onde o gate da edge não aceita cron-secret, a sonda NÃO fica sem auth", () => {
  // `omie-cliente` e `omie-nfe-webhook` respondem a sonda ANTES do gate delas (por-ação numa,
  // `x-webhook-secret` na outra) — nenhum dos dois aceita `x-cron-secret`, que é como o founder
  // invoca do SQL Editor. O desvio só é legítimo porque a sonda traz gate PRÓPRIO. Sem este
  // assert, apagar a linha do `authorizeCronOrStaff` abriria um caminho anônimo — e na
  // `omie-cliente` ele seria PÚBLICO de fato, já que `buscar_por_documento` não exige JWT.
  for (const nome of GATE_PROPRIO) {
    const h = trechoDoHandler(nome);
    const posSonda = h.indexOf("classificarSonda(");
    const posResposta = h.indexOf("respostaSonda(");
    if (posSonda < 0 || posResposta < 0 || posResposta < posSonda) {
      throw new Error(`${nome}: âncoras da sonda não encontradas em ordem (controle positivo vazio)`);
    }
    if (!/authorizeCronOrStaff\(req\)/.test(h.slice(posSonda, posResposta))) {
      throw new Error(`${nome}: a sonda responde sem gate próprio entre a classificação e a resposta`);
    }
  }
});

/**
 * Edges cujo handler tem um `startsWith("Bearer ")` PRÓPRIO antes do fluxo real. Nelas a sonda
 * precisa vir antes dele, senão `x-cron-secret` nunca alcança o `authorizeCronOrStaff`. Virou
 * lista quando a segunda apareceu: herdar a regra é o que impede a terceira nessa forma de ficar
 * de fora em silêncio.
 */
const BEARER_NO_HANDLER = [
  // Depois do `authorizeCronOrStaff`, o handler testa `startsWith("Bearer ")` de usuário.
  "elevenlabs-scribe-token",
  "recommend",
  "analyze-unified-order",
  // 12ª leva: as quatro de IA têm o `startsWith` próprio, e nas quatro a sonda vem antes dele.
  "identify-tool",
  "analyze-services",
  "copilot-analyze",
  "elevenlabs-transcribe",
];

/**
 * A âncora do gate abaixo aceita as DUAS grafias de aspa. O literal `startsWith("Bearer ")`
 * casava só o arquivo que usa aspa dupla; `copilot-analyze` e `elevenlabs-transcribe` escrevem
 * `startsWith('Bearer ')` e cairiam no ramo "âncora não encontrada" — vermelho correto, mas
 * pela razão errada (a propriedade medida é a ORDEM sonda↔gate, não a aspa do arquivo).
 * Continua fail-closed: sem âncora, o gate para.
 */
const RE_BEARER_NO_HANDLER = /startsWith\((["'])Bearer \1\)/;

Deno.test("onde o handler tem gate de Bearer próprio, a sonda vem ANTES dele", () => {
  // Medido em prod (2026-08-22): `net.http_post` com `x-cron-secret` e SEM `Authorization`
  // devolveu 401 {"error":"Não autorizado"} — a mensagem do HANDLER, não do helper. Causa: o
  // `startsWith("Bearer ")` do handler estava ANTES da sonda, então o request morria ali e
  // nunca alcançava `authorizeCronOrStaff` — justamente quem sabe validar `x-cron-secret`.
  //
  // O efeito é uma credencial que o gate ACEITA no papel e o fluxo REJEITA na prática: das três
  // que o helper reconhece (cron secret, service role, JWT), só as que por acaso vêm em
  // `Authorization: Bearer` chegam até ele. O caminho documentado (SQL Editor via
  // net.http_post) é exatamente o que não passa.
  // A `analyze-unified-order` tem o MESMO desenho e chegou pelo #1622: gate de JWT de usuário +
  // `user_roles`, com o `startsWith("Bearer ")` respondendo antes de tudo.
  for (const nome of BEARER_NO_HANDLER) {
    const h = trechoDoHandler(nome);
    const posSonda = h.indexOf("classificarSonda(");
    const posBearer = h.search(RE_BEARER_NO_HANDLER);
    if (posSonda < 0 || posBearer < 0) {
      throw new Error(`${nome}: âncoras não encontradas (controle positivo vazio)`);
    }
    if (posSonda > posBearer) {
      throw new Error(
        `${nome}: a sonda está DEPOIS do gate de Bearer — x-cron-secret nunca chega ao authorizeCronOrStaff`,
      );
    }
  }
});

Deno.test("CALIBRAÇÃO: os gates da terceira leva reprovam a forma errada", () => {
  // Sem isto os três acima só provariam que os arquivos existem (deploy.md: "canária que não
  // discrimina é teatro verde"). Cada padrão é exercitado contra a forma que ele existe para
  // barrar, montada aqui como texto — não dá para sabotar as edges reais dentro do teste.
  const handlerErrado = 'Deno.serve(async (req) => {\n  const c = createClient(a, b);\n  classificarSonda(body);\n';
  const iSonda = handlerErrado.indexOf("classificarSonda(");
  const iCliente = handlerErrado.indexOf("createClient(");
  if (!(iSonda > iCliente)) {
    throw new Error("o gate de posição não reprovaria uma sonda depois do createClient");
  }
  const semGate = 'classificarSonda(body);\n  return jsonRes(respostaSonda(VERSAO), 200);';
  if (/authorizeCronOrStaff\(req\)/.test(semGate.slice(0, semGate.indexOf("respostaSonda(")))) {
    throw new Error("o gate de auth não reprovaria uma sonda sem gate próprio");
  }
  const cru = "    if (body.probe === true) {";
  if (!/\bbody\.probe\s*===\s*true/.test(cru)) {
    throw new Error("o padrão do `=== true` cru não casa a própria forma que proíbe");
  }

  // A âncora DECLARADA (`ANCORA_CLIENT`) tem de reprovar igual à padrão. Sem este caso, trocar o
  // valor do mapa por uma string que não existe no arquivo faria o gate cair no ramo de âncora
  // ausente para SEMPRE — vermelho, mas por não achar nada, e um gate que nunca mede vira ruído
  // que a próxima pessoa silencia.
  const handlerFabrica = 'Deno.serve(async (req) => {\n  const c = makeClient();\n  classificarSonda(body);\n';
  const ancoraFabrica = ANCORA_CLIENT["omie-sync-status-produtos"];
  if (handlerFabrica.indexOf(ancoraFabrica) < 0) {
    throw new Error("a âncora declarada não casa nem a forma que ela existe para medir");
  }
  if (!(handlerFabrica.indexOf("classificarSonda(") > handlerFabrica.indexOf(ancoraFabrica))) {
    throw new Error("o gate de posição não reprovaria uma sonda depois da fábrica de client");
  }
});

Deno.test("omie-cliente: o EFEITO precisa nomear `profiles` — o discriminante dos aliases fiscais", () => {
  // É a lição mais cara do repo já redescoberta 2× (CLAUDE.md §Armadilhas / database.md §5): a
  // AUSÊNCIA de `profiles` é o que separa os ~1.633 aliases fiscais `@placeholder.local` de lixo
  // de import. Esta edge CRIA os dois (auth.users + profiles). Se a recusa não nomear `profiles`,
  // quem tomar o 400 lê "sincroniza clientes" e retenta achando que o custo é uma chamada ao Omie.
  if (!/profiles/i.test(omieCliente.EFEITO)) {
    throw new Error(`EFEITO não menciona profiles: ${omieCliente.EFEITO}`);
  }
  if (!/auth\.users/i.test(omieCliente.EFEITO)) {
    throw new Error(`EFEITO não menciona auth.users: ${omieCliente.EFEITO}`);
  }
});

Deno.test("omie-sync-nfes-recebidas: o EFEITO precisa avisar que o run FABRICA frescor", () => {
  // `fin_sync_log` é lido SEM filtro de `action` por `_data_health_compute` e
  // `fin_calcular_confiabilidade` (só o `fin_sync_heartbeat` filtra) — o mesmo desenho que fez a
  // probe do `omie-financeiro` precisar do `PROBE_ACTIONS`/`logId=""`. Um run supérfluo aqui não
  // custa só tempo: sobe a confiabilidade que o financeiro exibe.
  if (!/fin_sync_log/.test(syncNfes.EFEITO)) {
    throw new Error(`EFEITO não menciona fin_sync_log: ${syncNfes.EFEITO}`);
  }
});

Deno.test("omie-sync-estoque: o EFEITO precisa dizer que o run APAGA o sinal de que foi ruim", () => {
  // Ela avança o marcador de frescor do Sentinela junto com o saldo. É a falha silenciosa por
  // desenho: o run parcial escreve saldo pela metade E carimba "fresco", então o próprio sensor
  // que deveria acusar passa a atestar. Sem isto no texto, a recusa parece falar de um upsert
  // qualquer — e a decisão de retentar sai errada.
  if (!/sync_state|frescor|marcador/i.test(syncEstoque.EFEITO)) {
    throw new Error(`EFEITO não menciona o marcador de frescor: ${syncEstoque.EFEITO}`);
  }
});

Deno.test("a resposta da sonda IDENTIFICA a edge que respondeu", () => {
  // O bug que este gate fecha (2026-08-18): `versao` sozinho NÃO identifica quem respondeu — o
  // marcador nasce igual em toda uma leva (o gate de marcadores acima até assere isso). Dez sondas
  // voltaram 200 com corpos byte a byte idênticos e o veredito por edge foi IMPOSSÍVEL de emitir;
  // nada no banco desfaz o empate (`net._http_response` não guarda a URL, a fila é esvaziada, os
  // headers são só do Cloudflare). Ver `docs/historico/verificar-sonda-versao.md` §7.
  for (const { nome, mod } of EDGES) {
    const corpo = mod.respostaSonda?.(mod.VERSAO) ?? mod.respostaSondaTactical?.();
    if (!corpo) {
      throw new Error(`${nome}: não exporta respostaSonda nem respostaSondaTactical`);
    }
    if (corpo.edge !== nome) {
      throw new Error(
        `${nome}: a sonda se identifica como ${JSON.stringify(corpo.edge)} — o nome tem de ser o do ` +
          `diretório da function, senão o veredito aponta para a edge errada`,
      );
    }
    if (corpo.probe !== true) throw new Error(`${nome}: sonda sem o eco probe:true`);
    if (corpo.versao !== mod.VERSAO) {
      throw new Error(`${nome}: sonda devolve versao ${JSON.stringify(corpo.versao)} ≠ VERSAO`);
    }
  }
});

Deno.test("duas edges NUNCA produzem respostas de sonda idênticas", () => {
  // A asserção que falha no desenho antigo: sem o campo `edge`, todas as edges de uma mesma leva
  // devolviam exatamente o mesmo corpo. É esta indistinguibilidade — não a ausência do nome em si —
  // que destrói a verificação quando mais de uma sonda é disparada.
  const porCorpo = new Map<string, string[]>();
  for (const { nome, mod } of EDGES) {
    const corpo = mod.respostaSonda?.(mod.VERSAO) ?? mod.respostaSondaTactical?.();
    const chave = JSON.stringify(corpo);
    porCorpo.set(chave, [...(porCorpo.get(chave) ?? []), nome]);
  }
  const colisoes = [...porCorpo.values()].filter((edges) => edges.length > 1);
  if (colisoes.length > 0) {
    throw new Error(
      `respostas de sonda indistinguíveis entre edges: ${
        colisoes.map((e) => e.join(" ≡ ")).join("; ")
      }`,
    );
  }
});

// ─────────────────────────────────────────────────────────────────────────────
// Oitava leva (#1889/#1901) — o que é específico DESTA fatia. Os gates de FORMA acima já varrem
// as 7 novas; o que sobra aqui é o que elas trouxeram de próprio: o BUMP como pré-requisito, o
// parse de corpo que teve de subir, e a cobertura do conjunto que serve o `paginate.ts`.
// ─────────────────────────────────────────────────────────────────────────────

/** As 7 que nasceram com sensor nesta fatia — o `FORMA_NORMALIZADA` as varre, isto as NOMEIA. */
const OITAVA_LEVA = [
  "calculate-scores",
  "ai-ops-agent",
  "omie-sync-status-produtos",
  "sync-reprocess",
  ...FAN_OUT_QUE_ESCREVE,
];

Deno.test("bump #1889/#1901: as 3 edges com sonda pré-existente não podem voltar ao marcador antigo", () => {
  // A regra que este gate materializa (docs/historico/deploy-no-op-por-desenho.md, lição 1): o
  // #1889 é no-op por DESENHO — enquanto o `max-rows` de prod for 1000, bundle novo e velho
  // devolvem bytes idênticos, então nenhuma canária de comportamento discrimina o deploy. Só o
  // marcador prova, e marcador IGUAL na `main` e em prod responde a mesma string tendo o deploy
  // acontecido ou não. Era exatamente a situação destas três: `omie-cliente` e
  // `reposicao-depara-sayerlack-auto` presas em `v1.0-sensor-inicial`, e `generate-tactical-plan`
  // em `v1.0-custo-fora-do-browser` desde o #1754.
  //
  // Um `git revert` do bump devolveria a sonda a "responde verde sem provar nada" — o pior estado,
  // porque parece verificado. O gate lê o valor ANTIGO literal para que a regressão seja nomeada.
  const BUMPADAS: Array<{ nome: string; mod: ModSonda; antigo: string }> = [
    { nome: "omie-cliente", mod: omieCliente, antigo: "v1.0-sensor-inicial" },
    { nome: "reposicao-depara-sayerlack-auto", mod: deparaAuto, antigo: "v1.0-sensor-inicial" },
    { nome: "generate-tactical-plan", mod: tactical, antigo: "v1.0-custo-fora-do-browser" },
  ];
  for (const { nome, mod, antigo } of BUMPADAS) {
    if (mod.VERSAO === antigo) {
      throw new Error(
        `${nome}: marcador REGREDIU para ${antigo} — o valor que já respondia em produção. A sonda ` +
          `volta a responder igual com ou sem deploy, e o #1889 não tem canária que discrimine.`,
      );
    }
  }
});

Deno.test("bump v1.1-corpo-tipado: analyze-unified-order não pode voltar ao marcador congelado do #1930", () => {
  // Mesma classe do gate acima, mas o congelamento aqui aconteceu SEM ninguém reverter nada: o
  // #1930 escreveu `v1.0-prompt-invertido-cacheado` e o #1938 alterou a edge sem bumpar. A sonda
  // então provava "≥ #1930" e nada mais — respondia byte-idêntico para os dois bundles. Medido em
  // prod 2026-08-25 (request_id 59657): `versao=v1.0-prompt-invertido-cacheado`, uma resposta que
  // não distingue o bundle de #1930 do de #1938.
  //
  // ⚠️ O que este gate cobre e o que NÃO cobre. Ele impede a REGRESSÃO (voltar ao valor que já
  // respondia em produção); ele não força o bump na PRÓXIMA fatia, porque nenhum gate que lê só o
  // estado ATUAL do repo sabe se o valor mudou — e foi a OMISSÃO, não a regressão, que aconteceu
  // no #1938.
  //
  // Essa outra metade tem dono desde então, e não é humana: `scripts/sonda-versao-bump-gate.ts`
  // (`bun run sonda:bump`, no job `validate`) lê o DIFF contra o merge-base e reprova quando o
  // corpo servido de uma edge instrumentada muda sem o `VERSAO` mudar junto. Os dois gates são
  // complementares e nenhum cobre o outro: este aqui nomeia o valor antigo LITERAL (sobrevive a um
  // `git revert` que restaure a fatia inteira, diff incluso); o outro não sabe qual valor é
  // proibido, mas sabe que mudou.
  //
  // A canária de preço NÃO substitui isto: o `contrato` dela (`praticado-vence-omie-v1`) nomeia a
  // fatia do MERGE DE PREÇO, não a do corpo/prompt, e responde igual antes e depois desta entrega.
  // `: string` é NECESSÁRIO, não ruído — mesma razão documentada no gate da `generate-tactical-plan`
  // acima: `VERSAO` é `const`, o TS a estreita ao tipo literal e recusa a comparação com TS2367
  // ("no overlap"), porque o compilador já sabe que HOJE difere. O que este teste guarda é a
  // mudança FUTURA, que é runtime. (O `BUMPADAS` logo acima escapa disso por passar pelo tipo
  // `ModSonda`, cujo `VERSAO: string` já alarga.)
  const ANTIGO = "v1.0-prompt-invertido-cacheado";
  const versaoAnalyze: string = analyzeOrder.VERSAO;
  if (versaoAnalyze === ANTIGO) {
    throw new Error(
      `analyze-unified-order: marcador REGREDIU para ${ANTIGO} — o valor que ficou congelado do ` +
        `#1930 ao #1938. A sonda volta a responder igual com ou sem deploy, e a canária de preço ` +
        `não discrimina esta fatia (o contrato dela é o do merge de preço).`,
    );
  }
});

Deno.test("bump v1.1-mapa-codigo-sem-alias: omie-analytics-sync não pode voltar ao marcador do #1905", () => {
  // Terceira ocorrência da MESMA classe, e a que prova que o gate acima é rede-de-baixo e não
  // regra: ele mergeou às 01:24 UTC de 2026-08-25 e o #1971 repetiu a omissão às 01:31 — 7 minutos
  // depois, noutra edge. O `v1.0-sensor-inicial` nasceu no #1905 e o #1971 alterou o `index.ts`
  // (removeu a fonte `customer_canonical_alias` do `fetchCodigoUserMap`) sem tocar o marcador.
  //
  // ⚠️ Este bump NÃO recupera a discriminação do #1971 — ela está perdida. Quem sondar prod e
  // receber `v1.0-sensor-inicial` continua sem saber se o bundle é o do #1905 ou o do #1971. O que
  // o bump devolve é o sentido POSITIVO: `v1.1-mapa-codigo-sem-alias` na resposta prova que o
  // bundle inclui esta entrega e, por ancestralidade, o #1971. Falso NEGATIVO (marcador velho num
  // bundle que já tem o #1971) segue possível até o próximo deploy, e é o lado certo da assimetria:
  // ele faz continuar verificando, ao contrário do falso positivo, que encerra.
  // ⚠️ SEGUNDO valor aposentado nesta mesma edge (auditoria dos contratos de canária, 2026-08-25).
  // O `v1.1-mapa-codigo-sem-alias` congelou por sua vez: o #1992 (c63820508) mudou o teto de
  // páginas de products (10 → 500), o `status` complete/partial e o caminho de full sync, sem
  // tocar o marcador. Passou porque o gate por diff (#1993) mergeou DEPOIS dele — gate de
  // TRANSIÇÃO não vê omissão antiga. Terceira ocorrência na MESMA edge.
  //
  // O comentário original deste teste dizia que a `doc_ambiguo_probe` é "NÃO-versionada": isso
  // deixou de valer em 2026-08-23 (d8cf07152 versionou as 3 que faltavam). A conclusão continua
  // de pé por outro motivo — o `contrato` dela está parado em d8cf07152 e a edge andou três
  // fatias desde então, então ela discrimina "≥ d8cf07152" e nada além.
  const APOSENTADOS = ["v1.0-sensor-inicial", "v1.1-mapa-codigo-sem-alias"];
  const versaoAnalytics: string = analyticsSync.VERSAO;
  if (APOSENTADOS.includes(versaoAnalytics)) {
    throw new Error(
      `omie-analytics-sync: marcador REGREDIU para ${versaoAnalytics} — valor já aposentado ` +
        `(congelados: v1.0-sensor-inicial do #1905→#1971, v1.1-mapa-codigo-sem-alias do ` +
        `#1971→#1992). A canária desta edge (doc_ambiguo_probe) carrega um contrato PRÓPRIO, ` +
        `parado em d8cf07152, então ela não cobre o deploy destas fatias: sem o marcador da ` +
        `sonda andando, nada discrimina o bundle servido.`,
    );
  }
});

Deno.test("bump 8ee8afa15: as 2 edges Sayerlack não podem voltar ao marcador congelado", () => {
  // Quarta e quinta ocorrências da classe, achadas pela auditoria do #1982 (o critério: último
  // commit em `index.ts` mais novo que o último que alterou a linha `VERSAO`). O 8ee8afa15 mudou
  // 203 linhas numa e 85 na outra — reescreveu o pós-login do portal — e nenhuma foi bumpada.
  //
  // Marcadores DISTINTOS de propósito, apesar de a fatia ser a mesma: as duas edges deployam
  // separado, então marcador compartilhado não discriminaria o deploy de cada uma. É o caso que o
  // gate "marcadores são únicos por edge" descreve no comentário mas não pega — ele só afere o
  // valor inicial.
  const CONGELADO = "v1.0-sensor-inicial";
  const PARES: Array<{ nome: string; versao: string }> = [
    { nome: "enviar-pedido-portal-sayerlack", versao: portalSayerlack.VERSAO },
    { nome: "sayerlack-captura-precos", versao: capturaPrecos.VERSAO },
  ];
  for (const { nome, versao } of PARES) {
    if (versao === CONGELADO) {
      throw new Error(
        `${nome}: marcador REGREDIU para ${CONGELADO} — o valor em que ficou congelado enquanto o ` +
          `8ee8afa15 reescrevia o pós-login. Estas edges EFETIVAM no portal do FORNECEDOR, então ` +
          `deploy não provado aqui é pedido real que ninguém sabe se saiu do bundle certo.`,
      );
    }
  }
});

Deno.test("oitava leva: o corpo do Request é lido UMA vez só", () => {
  // O corpo de um `Request` só se lê uma vez: a segunda chamada devolve `{}` (ou lança). Como a
  // sonda obrigou o parse a SUBIR para antes do client, toda leitura que existia depois teve de
  // passar a reusar a variável. Um `req.json()` a mais reintroduz o bug em SILÊNCIO — na
  // `omie-sync-status-produtos` ele faria o `empresa` do corpo ser ignorado e o sync mudar de
  // escopo sem erro nenhum; na `sync-reprocess`, o `action` sumiria e todo run viraria
  // "Ação desconhecida".
  for (const nome of OITAVA_LEVA) {
    const ocorrencias = trechoDoHandler(nome).match(/req\.json\(\)/g) ?? [];
    if (ocorrencias.length !== 1) {
      throw new Error(
        `${nome}: o handler lê req.json() ${ocorrencias.length}× — o corpo só se lê UMA vez, ` +
          `a segunda leitura devolve vazio e o parâmetro é descartado em silêncio`,
      );
    }
  }
});

Deno.test("sync-reprocess: o parse que subiu PRESERVA o throw do corpo inválido", () => {
  // Aqui o parse não pôde ser `.catch(() => ({}))` como nas outras seis. O código original era
  // `await req.json()` PELADO dentro do try geral: corpo quebrado virava 500 com a mensagem do
  // catch. Engolir o erro mudaria o desfecho para `action: undefined` → `400 "Ação desconhecida"`,
  // que manda o chamador consertar a coisa errada (a mesma armadilha que o `corpoJsonInvalido` do
  // `fin-funding` existe para evitar). O erro é guardado e RELANÇADO no ponto antigo.
  const h = trechoDoHandler("sync-reprocess");
  if (!/throw erroParseCorpo/.test(h)) {
    throw new Error(
      "sync-reprocess: o erro de parse não é relançado — corpo JSON quebrado passou a responder " +
        "'Ação desconhecida' em vez do 500 original",
    );
  }
  const posSonda = h.indexOf("classificarSonda(");
  const posThrow = h.indexOf("throw erroParseCorpo");
  if (posSonda < 0 || posThrow < 0) {
    throw new Error("sync-reprocess: âncoras não encontradas (controle positivo vazio)");
  }
  if (posThrow < posSonda) {
    throw new Error(
      "sync-reprocess: o relance subiu para ANTES da sonda — corpo inválido passaria a dar 500 " +
        "sem nem classificar o probe, e a sonda ficaria refém do JSON do chamador",
    );
  }
});

/**
 * Dependente do `paginate.ts` cuja prova de deploy NÃO é sonda, e sim canária VERSIONADA.
 *
 * Só a `omie-vendas-sync`: o `identidade_probe` dela responde um `contrato` versionado,
 * um marcador que nomeia a fatia — logo discrimina bundle novo de velho, que é tudo o que se pede
 * aqui. Exigir sonda dela seria exigir um segundo sensor para responder a mesma pergunta.
 *
 * O valor no mapa é conferido CONTRA O ARQUIVO: uma exceção que aponta para um contrato que a edge
 * não emite mais é pior que exceção nenhuma, porque some da lista de pendências parecendo resolvida.
 */
const VERIFICAVEL_POR_CANARIA: Record<string, string> = {
  // VAZIO desde 2026-08-25, e o mapa FICA: ele é a válvula para uma edge nova que sirva o
  // `paginate.ts` e prove deploy só por canária. A única entrada era a `omie-vendas-sync`, que
  // ganhou `versao.ts` nesta fatia — com sonda ela é pulada pelo `registradas.has(...)` antes de
  // o mapa ser consultado, então manter a entrada seria letra morta se passando por cobertura.
};

Deno.test("nenhuma edge que serve o paginate.ts fica SEM prova de deploy", () => {
  // O gate que fecha a classe, em vez de fechar os 7 casos de hoje. O problema desta fatia não foi
  // "faltou sonda em 7 edges" — foi que ninguém percebia a falta até precisar verificar um deploy,
  // e aí já era tarde (o marcador tem de existir ANTES). Uma edge NOVA que passe a importar o
  // helper nasce agora com o sensor obrigatório, ou fica vermelha com o próprio nome no erro.
  //
  // Mede o import LITERAL do `_shared/paginate.ts` — inclusive o `import type`, que é como as
  // edges que paginam via `_shared/mapas-paginados.ts` aparecem. NÃO resolve o grafo transitivo:
  // uma dependência que chegue só por um terceiro módulo escapa daqui, e fechar isso exigiria um
  // resolvedor de módulos, não um regex. É um piso, e está declarado como piso.
  const registradas = new Set(EDGES.map((e) => e.nome));
  const semProva: string[] = [];
  const excecaoPodre: string[] = [];

  for (const entrada of Deno.readDirSync("supabase/functions")) {
    if (!entrada.isDirectory || entrada.name === "_shared") continue;
    let codigo: string;
    try {
      codigo = Deno.readTextFileSync(`supabase/functions/${entrada.name}/index.ts`);
    } catch {
      continue; // diretório sem index.ts não é uma edge
    }
    if (!codigo.includes("_shared/paginate.ts")) continue;
    if (registradas.has(entrada.name)) continue;

    const contrato = VERIFICAVEL_POR_CANARIA[entrada.name];
    if (!contrato) {
      semProva.push(entrada.name);
    } else if (!codigo.includes(contrato)) {
      excecaoPodre.push(`${entrada.name} (não emite mais \`${contrato}\`)`);
    }
  }

  if (excecaoPodre.length > 0) {
    throw new Error(
      `exceção de VERIFICAVEL_POR_CANARIA apontando para contrato que a edge não emite: ` +
        `${excecaoPodre.join(", ")} — a dispensa da sonda caducou junto`,
    );
  }
  if (semProva.length > 0) {
    throw new Error(
      `edges que servem o _shared/paginate.ts sem prova de deploy: ${semProva.join(", ")} — ` +
        `instale a sonda (\`_shared/sonda-versao.ts\`) e registre em EDGES, ou declare a canária ` +
        `VERSIONADA em VERIFICAVEL_POR_CANARIA. Sem marcador o deploy é inverificável, e o #1889 ` +
        `é no-op por desenho: não há canária de comportamento que discrimine.`,
    );
  }
});

// ─────────────────────────────────────────────────────────────────────────────
// Décima leva (2026-08-27) — os 5 steps do `omie-cron-diario`. Os gates de FORMA acima já varrem
// as 4 novas; o que sobra aqui é o que ELAS trazem de próprio: o eco PASSIVO de `versao` em toda
// resposta (a metade da prova que dispensa invocação) e o parse de corpo que teve de subir.
// Desde 2026-09-24 são 4 steps: o `omie-sync-sku-items` saiu (REDUNDANT com o step NFe) e ganhou
// cron próprio — segue no ECO, agora pelo corpo que o cron dele deixa em `net._http_response`.
// ─────────────────────────────────────────────────────────────────────────────

/**
 * Os steps do `omie-cron-diario`, na ordem em que ele os chama, com a `key` sob a qual cada um
 * aparece em `resultados.<key>.body` da resposta do orquestrador.
 *
 * A `key` está aqui — e não só o nome da edge — porque é ela que o SQL de verificação usa. Uma
 * chave errada devolve `versao` NULL, que é byte a byte a assinatura de "bundle pré-sensor": o
 * falso NEGATIVO que manda redeployar edge money-path à toa.
 */
const STEPS_CRON_DIARIO: Array<{ edge: string; key: string }> = [
  { edge: "omie-sync-pedidos-compra", key: "pedidos" },
  { edge: "omie-sync-nfes-recebidas", key: "nfes" },
  { edge: "omie-sync-ctes-recebidos", key: "ctes" },
  { edge: "omie-sync-vendas-items", key: "vendas" },
];

/**
 * TODA edge cuja resposta carrega o marcador, e não só a da sonda — o conjunto que os gates de ECO
 * abaixo varrem.
 *
 * Os 5 steps do cron diário o estrearam, mas a propriedade que os gates exigem não é "ser step do
 * `omie-cron-diario`": é o corpo desta edge chegar a `net._http_response`, onde se lê PASSIVAMENTE.
 * A `analytics-outbox-drain` (#2035, instrumentada em 2026-08-28) cumpre isso por uma via mais
 * curta e mais frequente que a dos steps — o cron dela faz `net.http_post` DIRETO nela a cada 5
 * minutos, sem orquestrador no meio, então nem a identidade depende da `key` que um pai escolheu.
 *
 * Extrair a lista, em vez de dar um gate próprio à edge nova, é o que impede o eco de virar duas
 * verdades: um segundo bloco de asserts envelheceria separado, e a metade sem teste é a que deixa
 * de valer.
 */
const ECOAM_VERSAO: string[] = [
  ...STEPS_CRON_DIARIO.map((s) => s.edge),
  "analytics-outbox-drain",
  // Ex-step (2026-09-24): saiu do orquestrador, mas o corpo dela segue chegando a
  // `net._http_response` — agora DIRETO, pelos crons `afiacao_omie_oben_sku_items_2h` e jobid 53.
  "omie-sync-sku-items",
  // O próprio orquestrador: o jobid 52 o chama direto, então o corpo dele JÁ é o que fica gravado.
  "omie-cron-diario",
  // PR-5 (2026-12-11): chamada direta pelo cron `whatsapp-status-pedido` — o corpo vai a `net._http_response`.
  "whatsapp-status-pedido",
];

/** O helper de resposta anexa o marcador a TODO corpo, e não só ao da sonda? */
function ecoaVersaoEmTodaResposta(codigo: string): boolean {
  // O helper é `function jsonRes(...) { return new Response(JSON.stringify({ ...body, versao: VERSAO }), …) }`.
  // Medir o SPREAD junto com o campo é o que separa "anexa a todo corpo" de "monta um corpo com
  // versao dentro" — a segunda forma serviria só a resposta que o autor lembrou de tocar.
  return /\.\.\.\s*\w+\s*,\s*versao:\s*VERSAO/.test(codigo);
}

Deno.test("as edges do ECO carregam `versao` em toda resposta, não só na da sonda", () => {
  // O ponto principal da décima leva, e a metade que dispensa invocação. O `omie-cron-diario` faz
  // `JSON.parse` do corpo de cada step e o devolve inteiro em `resultados.<key>.body`, então o
  // marcador viaja para `net._http_response` no tick de 2h do jobid 52 — prova de deploy sem
  // chamar nada, sem cron secret e sem pagar o efeito caro. Sem este eco sobra só a sonda, e
  // sondar um bundle PRÉ-sensor nestas edges DISPARA o fluxo real (nenhuma roteia por `action`):
  // a única prova barata só serviria DEPOIS do deploy que ela existe para verificar.
  //
  // A `analytics-outbox-drain` entrou depois (2026-08-28) por uma via mais curta: o cron dela bate
  // DIRETO na edge a cada 5 minutos, sem orquestrador, então o corpo daqui já É o que fica em
  // `net._http_response`. Nela o argumento do custo não vale (sondar adianta um tick do `*/5`) — o
  // que vale é o outro: sem eco, uma fatia interna à edge não deixa discriminador nenhum.
  for (const edge of ECOAM_VERSAO) {
    const codigo = codigoDaEdge(edge);
    if (!ecoaVersaoEmTodaResposta(codigo)) {
      throw new Error(
        `${edge}: nenhuma resposta anexa \`versao: VERSAO\` ao corpo — o marcador não viaja no ` +
          `body que o omie-cron-diario grava em net._http_response, e o deploy volta a só se ` +
          `provar sondando (o que aqui dispara a varredura inteira)`,
      );
    }
    // E o eco tem de alcançar o fluxo REAL: um handler que ainda monte respostas com
    // `new Response(JSON.stringify(` por fora do helper deixa justamente a resposta do run — a
    // que o cron coleta — sem marcador, enquanto o gate acima fica verde pelo helper.
    const h = trechoDoHandler(edge);
    if (/new Response\(\s*JSON\.stringify\(/.test(h)) {
      throw new Error(
        `${edge}: o handler ainda monta resposta JSON por fora do helper — essa resposta sai SEM ` +
          `\`versao\`, e é a que o omie-cron-diario coleta`,
      );
    }
  }
});

Deno.test("CALIBRAÇÃO: o gate do eco reprova o marcador que só a sonda carrega", () => {
  // Sem isto o gate acima só provaria que os arquivos existem. As formas abaixo são montadas como
  // TEXTO — não dá para sabotar as edges reais de dentro do teste.
  const reprovadas: Array<[string, string]> = [
    [
      "só a sonda carrega o marcador (a forma PRÉ-fatia das 4)",
      'if (d.tipo === "sonda") return new Response(JSON.stringify(respostaSonda(VERSAO)), { status: 200 });\n' +
        "  return new Response(JSON.stringify({ ok: true, summary }), { status: 200 });",
    ],
    [
      "corpo montado à mão com versao dentro — serve só a resposta que o autor lembrou",
      "return new Response(JSON.stringify({ ok: true, versao: VERSAO }), { status: 200 });",
    ],
  ];
  for (const [rotulo, forma] of reprovadas) {
    if (ecoaVersaoEmTodaResposta(forma)) {
      throw new Error(`o gate aprovaria a forma que existe para barrar (${rotulo})`);
    }
  }
  const aprovada = "return new Response(JSON.stringify({ ...body, versao: VERSAO }), { status });";
  if (!ecoaVersaoEmTodaResposta(aprovada)) {
    throw new Error("o gate reprovaria o helper legítimo — edge correta ficaria vermelha");
  }
});

Deno.test("edges do ECO: o corpo do Request é lido UMA vez só", () => {
  // Mesmo motivo do gate homônimo da oitava leva: a sonda obrigou o parse a SUBIR para antes do
  // client, e toda leitura que existia depois teve de passar a reusar a variável. Um `req.json()`
  // a mais reintroduz o bug em SILÊNCIO — nos steps do cron diário ele faria `empresa`/`dias`/
  // `trigger` do corpo serem ignorados, e o step mudaria de escopo (ou de modo
  // incremental×completo) sem erro nenhum. É a classe "ausente ≠ zero" na leitura de parâmetro.
  //
  // Na `analytics-outbox-drain` o gate é PREVENTIVO e não corretivo: ela não lia o corpo antes da
  // sonda, então a única leitura é a que a sonda trouxe. É justamente aí que a segunda leitura
  // entra sem ninguém notar — o primeiro parâmetro que essa edge vier a aceitar (um `p_limite` do
  // SQL Editor, digamos) nasceria lido de um corpo já consumido, ou seja, vazio.
  for (const edge of ECOAM_VERSAO) {
    const ocorrencias = trechoDoHandler(edge).match(/req\.json\(\)/g) ?? [];
    if (ocorrencias.length !== 1) {
      throw new Error(
        `${edge}: o handler lê req.json() ${ocorrencias.length}× — o corpo só se lê UMA vez, ` +
          `a segunda leitura devolve vazio e o parâmetro é descartado em silêncio`,
      );
    }
  }
});

Deno.test("o orquestrador chama exatamente estes 4 steps, com estas chaves", () => {
  // O mapa acima é o que a receita de verificação usa para ler `resultados.<key>.body.versao`. Se
  // o `omie-cron-diario` ganhar um step, ou renomear uma `key`, este gate falha nomeando a
  // divergência — em vez de a receita devolver NULL, que se lê como "bundle pré-sensor". É também
  // o que impede o `sku_items` de VOLTAR a ser step sem ninguém decidir (REDUNDANT, 2026-09-24).
  const cron = removerComentarios(
    Deno.readTextFileSync("supabase/functions/omie-cron-diario/index.ts"),
  );
  const declarados = [...cron.matchAll(/key:\s*"([a-z_]+)",\s*name:\s*"([a-z0-9-]+)"/g)]
    .map((m) => ({ key: m[1], edge: m[2] }));
  const esperado = JSON.stringify(STEPS_CRON_DIARIO.map((s) => [s.key, s.edge]));
  const achado = JSON.stringify(declarados.map((s) => [s.key, s.edge]));
  if (esperado !== achado) {
    throw new Error(
      `os steps do omie-cron-diario divergem do mapa deste arquivo:\n  esperado ${esperado}\n  ` +
        `achado   ${achado}\n— a receita de verificação lê resultados.<key>.body.versao, e chave ` +
        `errada devolve NULL, que é a assinatura de "bundle pré-sensor"`,
    );
  }
});

Deno.test("o ECO identifica a edge e a FONTE — `versao` sozinho não diz QUEM nem de QUE fonte", () => {
  // Dois furos do eco do #2063, fechados juntos (achados do `/codex`):
  //
  // 1. `edge` — as edges da leva nasceram no MESMO marcador, então o eco não dizia QUEM respondeu:
  //    a identidade vinha da CHAVE que o `omie-cron-diario` escolhe, ou seja, era confiada ao PAI.
  //    É o furo que o campo `edge` de `criarRespostaSonda` já fechava na sonda; o eco replicou
  //    metade do desenho (`verificar-sonda-versao.md` §7).
  // 2. `fonte` — fatia que chegue INTEIRA por `_shared/` não move o `VERSAO` (o `sonda:bump` exclui
  //    `_shared/` por medição), e o eco responderia idêntico nos dois bundles. O `fonte` é derivado
  //    do fecho transitivo e o CI o regrava, então não depende de disciplina.
  for (const edge of ECOAM_VERSAO) {
    const codigo = codigoDaEdge(edge);
    if (!/\.\.\.\s*\w+\s*,\s*versao:\s*VERSAO\s*,\s*edge:\s*EDGE\s*,\s*fonte:\s*FONTE/.test(codigo)) {
      throw new Error(
        `${edge}: o eco não carrega \`edge: EDGE, fonte: FONTE\` ao lado do \`versao\` — quem lê o ` +
          `corpo depende da chave do orquestrador para saber quem respondeu, e não enxerga mudança ` +
          `vinda de _shared/`,
      );
    }
  }
});

Deno.test("o EDGE declarado é o nome do diretório da function", () => {
  // Um `EDGE` errado é pior que nenhum: o eco passa a AFIRMAR identidade falsa, e o veredito aponta
  // para a edge errada com toda a confiança.
  for (const edge of ECOAM_VERSAO) {
    const fonte = Deno.readTextFileSync(`supabase/functions/${edge}/versao.ts`);
    const m = /export const EDGE = "([^"]+)"/.exec(fonte);
    if (!m) throw new Error(`${edge}: versao.ts não exporta EDGE`);
    if (m[1] !== edge) {
      throw new Error(`${edge}: EDGE declara "${m[1]}" — tem de ser o nome do diretório`);
    }
  }
});

Deno.test("o FONTE do eco sai da MESMA fábrica que a sonda serve", () => {
  // Se o `FONTE` fosse uma cópia literal do hash, ele congelaria: o CI regrava o mapa, e um valor
  // transcrito à mão passaria a mentir silenciosamente na primeira mudança de `_shared/` — que é
  // exatamente o furo que este campo existe para fechar.
  for (const edge of ECOAM_VERSAO) {
    const fonte = Deno.readTextFileSync(`supabase/functions/${edge}/versao.ts`);
    if (!/export const FONTE = respostaSonda\(VERSAO\)\.fonte;/.test(removerComentarios(fonte))) {
      throw new Error(
        `${edge}: FONTE não é derivado de respostaSonda — um hash transcrito à mão congela e mente`,
      );
    }
  }
});

/**
 * ── Sonda de deploy POR CRON: o ramo vive DENTRO do bloco `OPTIONS` ────────────────────────────
 *
 * Spec `docs/superpowers/specs/2026-09-05-sonda-por-cron-fail-closed-design.md` §4.2. O bloco
 * `OPTIONS` é o único lugar em que uma edge pode responder "qual bundle sou eu" sem risco: é a
 * primeira instrução do handler em todo template Supabase, antes do gate de auth e de qualquer IO,
 * e já era assim antes de o sensor existir — por isso bundle velho responde só o CORS.
 *
 * Fora do bloco, o ramo deixa de ser estrutural. Depois do `return` do CORS, vira código morto e o
 * cron fica em silêncio para sempre (o pior estado: PARECE instrumentado). Este gate fecha os dois.
 */
Deno.test("sonda por cron: o ramo atenderSondaOptions vive DENTRO do bloco OPTIONS, antes do CORS, e o CORS não mudou", () => {
  for (const { edge } of SONDA_CRON_ALVOS) {
    const h = trechoDoHandler(edge);
    const bloco = h.match(/if \(req\.method === ['"]OPTIONS['"]\) \{([\s\S]*?)\n\s*\}/);
    if (!bloco) throw new Error(`${edge}: bloco OPTIONS não encontrado no handler`);
    const corpo = bloco[1];
    const posRamo = corpo.indexOf("atenderSondaOptions(");
    // O corpo do preflight NÃO é `null` em toda edge: `reposicao-depara-sayerlack-auto`,
    // `carteira-positivacao-snapshot` e `omie-nfe-webhook` respondem `'ok'` desde sempre. Casar a
    // forma literal `null` obrigaria a MUDAR o preflight dessas edges para o gate passar — o
    // oposto do que ele protege. O que importa é que o fallback de CORS continue existindo, com
    // corpo LITERAL (nada de chamada), e venha DEPOIS do ramo da sonda.
    const mCors = /return new Response\((?:null|'[^']*'|"[^"]*"|`[^`]*`), \{ headers: corsHeaders \}\)/
      .exec(corpo);
    const posCors = mCors ? mCors.index : -1;
    if (posRamo < 0) {
      throw new Error(`${edge}: o bloco OPTIONS não chama atenderSondaOptions — o cron nunca atesta esta edge`);
    }
    if (posCors < 0) {
      throw new Error(`${edge}: a resposta de CORS do bloco OPTIONS mudou de forma — o preflight do browser tem de continuar idêntico`);
    }
    if (posRamo > posCors) {
      throw new Error(`${edge}: atenderSondaOptions está DEPOIS do return de CORS — código morto, o cron ficaria em silêncio`);
    }
    if (!/if \(sonda\) return sonda;/.test(corpo)) {
      throw new Error(`${edge}: o resultado de atenderSondaOptions não é devolvido`);
    }
    const returns = (corpo.match(/return /g) ?? []).length;
    if (returns !== 2) {
      throw new Error(`${edge}: o bloco OPTIONS tem ${returns} returns — têm de ser exatamente 2 (sonda e CORS)`);
    }
    if (/req\.json\(|req\.text\(|createClient\(|fetch\(/.test(corpo)) {
      throw new Error(`${edge}: IO dentro do bloco OPTIONS — o ramo tem de continuar sem custo`);
    }
  }
});

Deno.test("sayerlack-encerrar-cancelado-portal: o EFEITO diz que ENCERRA e que não escreve no Omie", () => {
  // O efeito caro é encerrar o pedido no app (sem volta pela tela); a recusa da sonda tem de dizer isso e o Omie.
  if (!/encerra/i.test(encerrarCanceladoPortal.EFEITO) || !/omie/i.test(encerrarCanceladoPortal.EFEITO)) {
    throw new Error(`EFEITO não menciona o encerramento e o Omie: ${encerrarCanceladoPortal.EFEITO}`);
  }
});

Deno.test("omie-cliente-trocar-vendedor: o EFEITO diz que ALTERA o vendedor no Omie", () => {
  // O efeito caro é regravar o cadastro do cliente no ERP; a recusa da sonda tem de dizer isso.
  if (!/altera/i.test(trocarVendedorOmie.EFEITO) || !/omie/i.test(trocarVendedorOmie.EFEITO) || !/vendedor/i.test(trocarVendedorOmie.EFEITO)) {
    throw new Error(`EFEITO não menciona a alteração do vendedor no Omie: ${trocarVendedorOmie.EFEITO}`);
  }
});

Deno.test("omie-pv-exclusao-reconciliar: o EFEITO diz que DÁ BAIXA, libera a reserva e não escreve no Omie", () => {
  // O efeito caro é ocultar a venda e liberar estoque no app; a recusa da sonda tem de dizer isso e o Omie.
  const e = pvExclusaoOmie.EFEITO;
  if (!/baixa/i.test(e) || !/reserva/i.test(e) || !/omie/i.test(e)) {
    throw new Error(`EFEITO não menciona a baixa, a reserva e o Omie: ${e}`);
  }
});
