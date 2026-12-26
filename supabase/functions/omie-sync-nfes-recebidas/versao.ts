// Marcador de versão da edge `omie-sync-nfes-recebidas`.
// Classificador da sonda (money-path, compartilhado): `_shared/sonda-versao.ts`.
//
// Efeito desta edge: ela escreve o RASTREIO da nota contra o pedido de compra —
// `purchase_orders_tracking` (insert e update) e `fin_sync_log`. É o que fecha o ciclo
// "pedido disparado → nota chegou", e portanto o que o financeiro e a reposição leem para saber
// o que ainda está em trânsito.
//
// Por que a sonda importa aqui: além da escrita, o run é PESADO — enumera recebimentos e faz
// N chamadas `ConsultarRecebimento` no Omie. Não existe caminho barato de perguntar "qual bundle
// está no ar" sem pagar essa varredura inteira. E `fin_sync_log` é lido SEM filtro de `action`
// por `_data_health_compute`/`fin_calcular_confiabilidade`: um run supérfluo fabrica frescor.
// Por isso a sonda responde ANTES do `createClient` — ela não abre linha em `fin_sync_log`.
//
// O gate desta edge é um `authorizeCronOrStaff` INLINE (não o de `_shared/auth.ts`), e ele JÁ
// aceita `x-cron-secret`: a sonda entra logo APÓS ele, sem gate próprio.

export { classificarSonda, erroSondaAmbigua } from "../_shared/sonda-versao.ts";
import { criarRespostaSonda } from "../_shared/sonda-versao.ts";

/** Resposta da sonda desta edge, com a identidade embutida (ver `criarRespostaSonda`). */
export const respostaSonda = criarRespostaSonda("omie-sync-nfes-recebidas");

/**
 * A identidade desta edge, para o ECO carregá-la junto do `versao`.
 *
 * Achado do `/codex` sobre o #2063: o eco anexava só `versao`, e as 4 edges da leva nasceram no
 * MESMO marcador — logo o eco não dizia QUEM respondeu. A identidade vinha da CHAVE que o
 * `omie-cron-diario` escolhe (`resultados.ctes`), ou seja, era confiada ao PAI: um pai com step
 * trocado põe a string certa sob a chave errada, e o gate que fixa `key`↔edge protege a `main`, não
 * o bundle do pai em PRODUÇÃO. É o mesmo furo que o campo `edge` de `criarRespostaSonda` já fechava
 * na SONDA — o eco tinha replicado metade do desenho (`verificar-sonda-versao.md` §7: 10 sondas com
 * corpos byte a byte idênticos e nenhum veredito por edge possível).
 */
export const EDGE = "omie-sync-nfes-recebidas";

/**
 * Atualize a cada mudança relevante de comportamento — é o que distingue bundle novo de velho.
 *
 * BUMP (coleira de relógio, sequela do #2018/#2025): o `callOmie` passou a levar `AbortSignal.timeout`
 * com deadline COMPARTILHADO — dois, aliás, um por fase: `MAIN_LOOP_GUARD_MS` no loop principal e
 * `TIMEOUT_GUARD_MS` no backfill, ambos do mesmo `t0`. Sem bump, a sonda responderia a MESMA string
 * tendo esta fatia subido ou não, e é justamente aqui que a prova importa: o sintoma que a coleira
 * corrige (request pendurado) é INDISTINGUÍVEL de "o Omie estava lento" quando se olha só o
 * resultado — sem saber qual bundle está no ar, não dá para dizer se a coleira falhou ou nem subiu.
 *
 * v1.4 (2026-10-05, parte B): o CT-e (modelo 57 na chave CRUA E no `cModeloNFe`) sai na resposta do
 * `ListarRecebimentos`, antes do sono, do `ConsultarRecebimento` e de toda escrita — deixa de virar
 * linha órfã do rastreio. `results` ganha `ctes_ignorados`, `modelo_divergente` e `modelo_ausente`;
 * `nfes_processadas` passa a contar só NF-e. Ver _shared/modelo-documento-fiscal.ts.
 *
 * v1.5 (2026-10-16): todo run (inclusive `apenas_backfill`) reconcilia as NFs ÓRFÃS com o pedido
 * v1.9: gate de auth canônico (`_shared/auth.ts`) no lugar da cópia local; teste negativo de handler (lote H).
 * que apareceu DEPOIS, relendo o `itensRecebimento` do raw_data da órfã — sem chamada à Omie. Só
 * preenche pedido SEM NF (compare-and-set); pedido com outra NF fica intocado. `results` ganha
 * `reconciliacao`. Ver reconciliacao.ts.
 */
// v1.6: sombra da associação NF↔PO (associacao.ts/sombra.ts) — classifica e publica em recebimento_associacao_sombra; nada vai ao Omie.
// v1.7: revisita da janela LARGA (revisita.ts) quando o body pede `revisita_dias` — a NF que o laço de 3 dias
// nunca mais vê (casada em parte; lançada depois da janela). Conhecida vincula pelos contratos da listagem, sem
// ConsultarRecebimento; só preenche linha sem NF. `results` ganha `revisita`.
// v1.8: a janela explícita (`revisita_de`/`revisita_ate`) chegava à listagem SEM datas — `{de, ate}` lido como
// `{dataDe, dataAte}`. O caminho diário (`revisita_dias`) não era afetado.
// v1.10: a revisita preenche o t4 da NF CONHECIDA e recebida (mesma chave, t4 nulo, ≠ CANCELADO) — o backfill
// grava `nid_receb` antes do recebimento e nunca mais volta à linha. `results.revisita` ganha `t4_preenchidos`.
// v1.11: a fase da sombra relê (ConsultarRecebimento, só leitura) as NFs que a tabela ainda tem `pendente`, as mais
// antigas primeiro, até 20 por run — antes congelavam ao sair da janela de 3 dias. Consulta que falha não publica.
// `results.sombra` ganha `pendentes`.
// v1.13: toda rodada relê as notas SEM pedido ainda sem t4 (até 30 dias, teto de 20) e grava o recebimento — antes só
// a revisita diária o fazia, e o motor contava a mercadoria no físico e na nota até lá. `results` ganha `vivas`.
export const VERSAO = "v1.13-t4-das-notas-vivas";

/**
 * O fingerprint da FONTE, para o ECO carregá-lo também — não só a sonda.
 *
 * Fecha o último furo do caminho passivo: fatia que chegue INTEIRA por `_shared/` não move o
 * `VERSAO` (o `sonda:bump` exclui `_shared/` por medição, ~12 bumps à mão por PR), então o eco
 * responderia idêntico nos dois bundles. O `fonte` é derivado do fecho transitivo dos imports —
 * `_shared/` incluso — e o CI o regrava, logo não depende de disciplina nenhuma.
 *
 * Sai de `respostaSonda` em vez de reimportar o mapa: UM lugar decide o que a edge serve como
 * identidade, e o `?? "nao-mapeada"` de `criarRespostaSonda` (auto-denunciante) vale para os dois
 * caminhos sem ser reescrito aqui.
 */
export const FONTE = respostaSonda(VERSAO).fonte;

/** Efeito caro citado no 400 de `probe` ambíguo. */
export const EFEITO =
  "esta edge reescreve o rastreio nota-contra-pedido (purchase_orders_tracking) e abre linha em " +
  "fin_sync_log, que o cálculo de frescor lê SEM filtrar action — um run supérfluo fabrica " +
  "confiabilidade — e paga uma varredura pesada de N ConsultarRecebimento no Omie";
