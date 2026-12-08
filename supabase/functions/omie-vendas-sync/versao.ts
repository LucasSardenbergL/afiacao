// Marcador de versão da edge `omie-vendas-sync`.
// Classificador da sonda (money-path, compartilhado): `_shared/sonda-versao.ts`.
//
// POR QUE ESTA EDGE GANHOU SONDA (2026-08-25) — ela era a ÚLTIMA das 6 canárias do repo cuja
// única prova de deploy era o `contrato`, e a auditoria do #2009 a nomeou como o caso restante:
//
//   • NÃO tinha `versao.ts` ⇒ ficava fora do `sonda:bump` (#1993) e do `sonda:fingerprint`
//     (#1998), que só varrem edge instrumentada;
//   • por tabela, era a única entrada de `VERIFICAVEL_POR_CANARIA` — a dispensa explícita que o
//     gate "nenhuma edge que serve o paginate.ts fica SEM prova de deploy" concede a quem tem
//     canária. A dispensa registrava a canária como prova; não dava discriminador de BUNDLE.
//
// O que faltava, em uma frase: o `contrato` é aceso à mão, então uma fatia que mude comportamento
// sem que alguém lembre de bumpá-lo responde a MESMA string. O `fonte` (fingerprint da fonte,
// #1998, servido por `criarRespostaSonda`) não depende de disciplina nenhuma — é ele que separa
// "respondeu" de "é o bundle que eu deployei", e é o que esta fatia instala.
//
// A CANÁRIA NÃO É SUBSTITUÍDA — mesma divisão de papéis que o #2009 assentou na `carteira-rebuild`:
// o `contrato` (`identidade-a2-client-to-user-v6`) nomeia a fatia que a FIXTURE verifica e pode
// ficar estável de forma legítima; o `VERSAO` prova QUAL BUNDLE está no ar e muda a cada fatia.
// Aqui os dois viajam JUNTOS na resposta da canária (o `identidade_probe` passa a ecoar `versao`),
// que é o desenho da `generate-tactical-plan`: quem verifica a canária lê o discriminador de
// bundle no mesmo lugar, sem uma segunda chamada — ressalva medida no #2026: isso vale para fatia
// EDGE-LOCAL. Mudança só em `_shared/` não bumpa `versao` nem `contrato` (e o `fonte`, que bumpa, não
// viaja na canária) ⇒ aí a verificação exige as DUAS chamadas. Detalhe em `docs/agent/deploy.md`.
//
// ⚠️ Substituir o `contrato` pelo `versao` NÃO era opção: o gate money-path
// (`src/__tests__/edge-money-path-invariants.test.ts`) exige a emissão literal do `contrato` E que
// a linha da tabela de `docs/agent/deploy.md` fixe o MESMO marcador, e a receita SQL documentada lê
// `canary`/`probe_no_ar`. Trocar quebraria os três — por isso o `versao` ACRESCENTA.
//
// ⚠️ SONDAR UM BUNDLE PRÉ-SENSOR AQUI É BARATO, ao contrário da `carteira-rebuild` — e a diferença
// é o roteamento: esta edge despacha por `action` e o `default` do switch faz
// `throw new Error("Ação desconhecida")`. Um bundle sem a sonda recebe `{probe:true}`, não acha
// `action`, e RECUSA — não dispara fluxo real nenhum. Mesma propriedade da `omie-analytics-sync`.
//
// O gate desta edge é o `authorizeCronOrStaff` de `_shared/auth.ts`, que JÁ aceita `x-cron-secret`:
// a sonda entra logo APÓS ele, sem gate próprio.

export { classificarSonda, erroSondaAmbigua } from "../_shared/sonda-versao.ts";
import { criarRespostaSonda } from "../_shared/sonda-versao.ts";

/** Resposta da sonda desta edge, com a identidade embutida (ver `criarRespostaSonda`). */
export const respostaSonda = criarRespostaSonda("omie-vendas-sync");

/**
 * Atualize a cada mudança relevante de comportamento — é o que distingue bundle novo de velho.
 *
 * `v1.0-sensor-inicial` foi HONESTO na fatia de 2026-08-25, em que o sensor de VERSÃO nasceu:
 * a canária pré-existente não muda isso — ela é sensor de COMPORTAMENTO, e a regra 1 de
 * `deploy.md` ("`v1.0-sensor-inicial` só é honesto quando o sensor NASCE ali") fala do marcador
 * que está nascendo, não de haver outro sensor na edge. Mesmo precedente da `omie-analytics-sync`
 * e da `carteira-rebuild`, que também tinham canária quando ganharam a sonda.
 *
 * `v1.1-guard-reenvio-criar-pedido` (2026-08-29): o `criar_pedido` passou a RECUSAR reenvio na
 * fronteira (linha já com `omie_pedido_id`, ou nascida no sync). Fatia EDGE-LOCAL ⇒ a canária
 * já ecoa este `versao`, e uma chamada basta para provar o bundle.
 *
 * `v1.7-subtotal-liquido-pela-regua` (2026-09-10): `sales_orders.subtotal`/`total` passam a ser
 * LÍQUIDOS do desconto de item — Σ (qtd·preço − desconto da régua), pela fórmula única de
 * `_shared/omie-pedido.ts` (`apurarSubtotalPedido`), no `sync_pedidos` E no `reparar_orfaos_itens`.
 * Antes o total saía BRUTO: a conta lia `prod.desconto`, chave que a API do Omie não tem. Pedido
 * com desconto de item ILEGÍVEL (a régua devolve null) deixa de ser publicado e aparece em
 * `pedidosDescontoIlegivel`/`amostraDescontoIlegivel` no resultado. Toca `_shared/` ⇒ a prova do
 * bundle exige as DUAS chamadas (canária + sonda de `fonte`), ver o cabeçalho deste arquivo.
 * ⚠️ ORDEM DE DEPLOY: `sync-reprocess` ANTES desta. Com esta nova e a reprocess velha no ar, a
 * reconciliação reescreveria de volta para BRUTO os pedidos novos da janela dela.
 *
 * `v1.8-edicao-recusa-desconto-do-omie` (2026-09-14): o `alterar_pedido` RECUSA editar pedido cuja
 * leitura atual do Omie mostra desconto de item ou de capa, ou não permite afirmar que não há —
 * `blocked: "desconto_omie"`, 200 estruturado, ANTES de qualquer mutação — porque a edição exclui e
 * reinclui os itens sem o trio de desconto e apagaria o desconto comercial no ERP. E confere a leitura
 * FINAL antes do write-back: desconto ali LANÇA em vez de gravar total bruto que o ERP desmente. Régua
 * de presença em `_shared/edicao-desconto-omie.ts` (arquivo novo, importado só por esta edge) ⇒ a prova
 * do bundle exige as DUAS chamadas (canária + sonda de `fonte`). Sem pré-condição de banco.
 *
 * `v1.9-edicao-transitorio-esgotado-lanca` (2026-09-18): as 4 mutações do `alterar_pedido`
 * (`ExcluirItemPedido`, `IncluirItemPedido`, `AlterarPedidoVenda`, `TotalizarPedido`) e as 2
 * `ConsultarPedido` passam `{ throwOnTransient: true }`. Sem ele, o rate-limit/transitório que
 * ESGOTA os 3 retries devolvia `null`, a action ignorava o retorno e seguia: com os MESMOS
 * SKU/quantidade/preço, uma exclusão e a inclusão correspondente falhando juntas deixavam o pedido
 * do Omie INTOCADO e a assinatura final (`codigo_produto:quantidade:valor_unitario`) APROVAVA —
 * "Pedido alterado com sucesso!" sem ter mutado nada (achado do challenge Codex na entrega do
 * v1.8, que fechou só o eixo do DESCONTO). Cada falha agora LANÇA com o estado PARCIAL esperado no
 * ERP — em CONFIRMAÇÕES, não em dano afirmado: transitório é ambíguo quanto ao efeito, a chamada
 * que falhou pode ter valido — e com a instrução de não re-salvar sem recarregar. Não toca
 * `_shared/` e não muda contrato: nenhuma pré-condição de banco, nenhuma ordem de deploy.
 *
 * v1.10 (2026-10-01) — o dia de SP (classe ii do fuso, fase 3) no `data_previsao` do IncluirPedido e do
 * AlterarPedidoVenda, no `dDtPrevisao` do IncluirOrdemProducao e no `dDataPosicao` do syncEstoque: saíam do
 * dia UTC do servidor, AMANHÃ das 21:00 às 23:59 BRT — e, sem dInc, o data_previsao vira o order_date_kpi.
 * Nenhuma pré-condição de banco, nenhuma ordem de deploy.
 * v1.12/13/15/16 (ATP 3.1–3.3) — write-back atômico; PV reconciliado divergente LANÇA; excluir só após o
 * cancelamento feito no Omie (o app não cancela). Migrations antes do edge. v1.17 (M-33 p3): relógio 140s; escrita = INDETERMINADA. v1.19: lease CERCADO + falha honesta (./cursor-lease.ts) — migrations 20261015221600+221700 ANTES do edge. v1.23: documentoParaCadastro com rótulo CPF/CNPJ explícito + alfabeto fechado (Codex ALTO #3180) no criar_cliente (lookup com docClean) e no buscar_cliente; sem pré-condição de banco/ordem. v1.24: criar_cliente grava a confirmação do servidor (./confirmacao-cadastro.ts) — edge ANTES da migration 20261021120000. v1.25: buscar_cliente confere o documento devolvido (OMIE_LOOKUP_DIVERGENTE); helper em _shared/lookup-documento.ts. v1.26: o documento DEVOLVIDO também passa pela gramática estrita (123ABC45678909 não casa mais pelos dígitos). v1.27: lookup ESTRITO no criar_cliente e no buscar_cliente (./lookup-cliente-estrito.ts — achado 4 do Codex no #3293): pagina até a página vazia, resposta inválida = OMIE_LOOKUP_INDETERMINADO, 2+ códigos = OMIE_LOOKUP_AMBIGUO (terminal no front); sem pré-condição de banco/ordem. v1.28: identidade do criar_pedido pelo MESMO lookup estrito (matchesDoPedido) — outro documento, registro sem código e resposta malformada deixam de virar cliente do pedido/ausência; rejeição "Pedido rejeitado: … (OMIE_LOOKUP_*)"; sem pré-condição de banco/ordem. v1.29: contexto comercial por documento pelo lookup estrito; `buscarClienteVendas` (1º registro) removida — nenhum lookup por documento desta edge usa mais o 1º registro; sem pré-condição de banco/ordem.  v1.30 (N2, plano v4 lote 6): upsert de `omie_products` que falha no `sync_products` deixa de virar sucesso — páginas/linhas contadas (./catalogo-gravacao.ts), run com falha responde 500 `success:false` (`FALHA_GRAVACAO_CATALOGO`), `nextPage` na 1ª página falha e `fin_sync_log` com status de erro; exceção do Omie depois da falha carrega a contagem na mensagem; caminho feliz byte-idêntico; sem pré-condição de banco/ordem. v1.31: sync_pedidos INCREMENTAL parado antes do fim real (transitório esgotado/anomalia/orçamento) = 500 + fin_sync_log 'error', não success (./desfecho-pedidos.ts). Sem pré-condição de banco. v1.32: removidas as actions `historico_produtos_cliente` e `buscar_itens_preferidos` (sem chamador; o C360 lê os preferidos de sales_orders). v1.33: criar_cliente recusa a razão mascarada do Radar (./razao-fiscal.ts); deploy antes da migration 20261111150000. v1.35 (2026-11-11): razão de MEI exibida sem CPF, a fiscal à parte em `razao_fiscal`; razão fiscal também da Colacor SC. v1.37 (2026-11-12): importado nasce com `created_by` NULL (antes: 1º is_employee do PostgREST) e o `codVend` do pedido vai para `vendedor_*` (./vendedor-pedido.ts) + action `backfill_vendedor` (só cron); migration 20261113120000 ANTES do edge (created_by NOT NULL recusaria o import). v1.39: mesmo comportamento da v1.37; o nome da RPC do vendedor fica literal em vendedor-pedido.ts (o wrapper `(fn,args)=>rpc(fn,args)` era indireção e o `preflight:rpcs` recusava o deploy). · v1.75: recibo (B1c) devolve aviso_previsao (PV da duplicidade com outra data) e aviso_parcela (parcela do Omie ≠ condicoes do recibo), parcela na prova — a migration 20261206230000 NÃO é pré-requisito (avisos só da edge)

 * v1.41: excluir sem PID com consulta indeterminada RECUSA · v1.43: claim atômico envio × exclusão — MIGRATION 20261120230001 ANTES desta edge (sem ela todo envio recusa) · v1.44: revisão de crédito antes do gate + parcela efetiva (docs/historico/credito-prazo-revisao-2026-11.md) — migration 20261121180000 antes (sem ela, segue o PR 1). · v1.45: sync_estoque sem `nSaldo` explícito NÃO grava o produto (era `?? 0` → "Est: 0" fabricado); conta em `totalSemSaldo` (./estoque-linhas.ts). Sem pré-condição de banco/ordem.  * v1.46 (2026-11-21): pedido com `infoCadastro.cancelado='S'` entra como 'cancelado' em QUALQUER etapa (o Omie congela o cancelado na etapa em que estava) — canon `omieStatusDoPedido` em _shared/omie-pedido.ts, no syncPedidos e no repararOrfaosItens. A recuperação de PV duplicado RECUSA vincular PV cancelado no Omie. Nenhuma pré-condição de banco, nenhuma ordem de deploy. · v1.47 (PR 2.3): tinta COM OC leva a cor no item; data prometida em frete.previsao_entrega (PV) e dDtPrevisao (OP); data_previsao segue o dia do envio. · v1.48 (PR 2.5): PV reconciliado por duplicata compara também a previsão de entrega (frete.previsao_entrega) e devolve `aviso_previsao` no resultado do criar_pedido só na divergência PROVADA — NÃO lança (lançar pulava a OP da Colacor; decisão do founder depois de 2 rodadas do Codex no #4174); `omie_payload` passa a gravar o PV que o Omie TEM (pedido_venda_produto da consulta), não o payload recusado. Nenhuma pré-condição de banco, nenhuma ordem de deploy. · v1.49 (crédito-IA 6b): `criar_pedido` (após tint/ATP, antes do claim) e `alterar_pedido` (fora do `edicaoExigeGate`, antes da fase destrutiva) chamam `credito_gate_v2_efetivo` (./gate-v2.ts). DORMENTE: flag desligado → `desligado` e o envio segue o caminho de hoje; RPC fora do ar SEGURA (erro retentável). Pré-condição de banco: migration 20261125230000 (já aplicada). Nenhuma ordem de deploy nova. · v1.50 (2026-11-26): `alterar_pedido` recusa recibo do app cujo gêmeo importado avançou, PV de outro cliente (âncora = codigo_cliente da criação), etapa viva ∉ {10,20}/cancelado/faturado, leitura incompleta, origem omie_* · status · conta desconhecida; reenvia etapa/previsão/frete/classificação LIDOS e manda o cabeçalho ANTES do delete+add (./edicao-omie.ts). Sem pré-condição de banco. · v1.51 (6b, opção b do founder 2026-11-26 "Deixar seguir"): sem veredito do `credito_gate_v2_efetivo` (transporte ou resposta sem forma) o envio SEGUE e grava `gate_indisponivel` em venda_bloqueio_credito_log — com o enforcement dormente o caminho de hoje fica intacto mesmo com a RPC fora do ar. Voltar a fail-closed é pré-requisito de ligar o flag. Sem pré-condição de banco. · v1.52 (PR 8.4): `criar_ordem_producao` honesta — desfecho por item (`criada`/`falhou` + tipo + motivo), `success` só sem falha, sem número "null" fabricado, mesmo produto em 2 linhas = 1 OP com a soma (linha inválida derruba o produto) (./ordem-producao.ts). Sem pré-condição de banco/ordem. · v1.53 (residual Codex r4 do #4215): o claim do `criar_pedido` passa a ser CONFERIDO (./claim-conferido.ts) — a versão da linha é lida ANTES do gate ATP e `sales_order_reivindicar_envio_conferido` só carimba se ela não mudou E os itens da linha (código, qtd, valor, cor; como multiconjunto) forem os que vão ao Omie; a pré-checagem recusa a foto velha antes de reservar estoque. Recusa LANÇA com `[pedido_alterado]` (tela aberta antes de outra salvar o orçamento). MIGRATION 20261126190127 ANTES desta edge (sem ela todo envio recusa). · v1.54 (/sales leva 1): alterar_pedido reserva pela versão da tela antes do Omie; sem versão recusa — ORDEM: edge ANTES do Publish. · v1.55 (/sales leva 1 PR 2): posse DURÁVEL da edição por (conta, PV) — reivindica antes das leituras e do crédito, despacha por RPC (gêmeo conferido), write-back com token conclui a tentativa, saída sem prova = divergente no banco; exclusão conferida. MIGRATION 20261127120100 ANTES desta edge (sem ela toda edição e exclusão recusam).  · v1.57 (onda D 4b-3): `listar_clientes` mascara documento, telefone, endereço, contato e a razão fiscal do cliente fora da carteira/cobertura do chamador (regra de `_shared/pii-carteira.ts`, a da omie-cliente; gestão vê tudo; cron/erro → tudo mascarado). Ação nova `revelar_cliente` {codigo_cliente}: abre o cadastro do cliente SELECIONADO — na carteira direto, fora dela pela `contato_cliente_operacional(novo_pedido)` com o JWT de quem chama (ledger) e só se o documento local casar com o da Omie. ORDEM: Publish ANTES desta edge (o front novo só chama `revelar_cliente` com `contato_visivel === false`, que a v1.56 não manda; o front velho com esta edge perderia o documento do cliente fora da carteira na seleção). · v1.58 (/sales leva 3 C, L2-a): quantidade do item Omie pela régua `quantidadeOmie` (_shared/omie-pedido.ts) — 0 informado fica 0, ausente/ilegível NÃO vira 1: pedido com item (com código) de quantidade desconhecida não se publica no `sync_pedidos` nem no `reparar_orfaos_itens` e aparece em `pedidosQuantidadeIlegivel`/`amostraQuantidadeIlegivel` (`quantidadeIlegivel`/`quantidadeIlegivelAmostra` no reparo); a base do desconto da edição idem. Toca `_shared/` ⇒ canária + sonda de `fonte`. Sem pré-condição de banco, sem ordem de deploy com a sync-reprocess (as duas só recusam publicar; nenhuma reescreve o que a outra gravou). · v1.59 (leva 7): liberar a divergência relê o PV e grava o recibo; CFOP por SKU; qtd > 0; fault de cliente no cabeçalho libera a posse — MIGRATION 20261129120000 ANTES. · v1.60 (leva 9 /sales, N1): liberar a divergência relê também `codigo_parcela` e `obs_venda` (./recibo-da-releitura.ts `cabecalhoDaReleitura`); sem parcela → `releitura_incompleta`; a observação relida vira a nota pela RPC de 11 args — MIGRATION 20261201113627 ANTES desta edge (sem ela a liberação recusa). · v1.61 (leva 10 /sales): o sync grava a CONDIÇÃO DE PAGAMENTO de cada pedido importado (./condicao-pedido.ts → `sales_orders_registrar_condicao_omie`) + action `backfill_condicao` (só cron); a liberação reconhece o padrão ANTIGO da Oben ("via App ColaCor") e a ligação com a RPC mora em `argsDaLiberacao` — MIGRATION 20261201223200 ANTES desta edge (sem ela o escritor falha a cada página, contado em `condicao_falhas`, sem derrubar o import). · v1.62 (2026-12-02, /sales leva 11): `alterar_pedido` recusa (`pv_mudou_no_omie`) quando os itens VIVOS do PV divergem do recibo local, antes da 1ª mutação (P1 da revisão final); total por centavos POR LINHA no canon do pedido, no write-back da edição e na releitura (P2-4) — MIGRATION da leva 11 ANTES desta edge (a RPC `aplicar_edicao_pedido_omie` passa a validar a soma por linha) · v1.63: recusa de CFOP com diagnóstico (pv_sem_cfop × pv_misto × sku_ambiguo) — N4/N5 da revisão final; sem banco, sem ordem de deploy · v1.64: kill switch da edição — `company_config.edicao_pedido_omie_desligada = 'true'` recusa `alterar_pedido` antes da reserva e do Omie; falha de leitura RECUSA (fail-closed); sem migration, sem ordem de deploy · v1.65 (#4427): a releitura final da edição confere o `codigo_parcela` relido com o enviado — divergente ou ausente LANÇA antes do write-back (posse divergente); sem migration, sem ordem de deploy · v1.66 (2026-12-04, fatia dos escritores): centavos EXATOS por linha (`_shared/centavos-exato.ts`) na ingestão, edição, recibo, chave e gate; ilegível = não publica/recusa/exige gate · v1.67 (PR-A1 do 2.2): `criar_pedido` com `recibo_id` envia do recibo por conta (`recibo-pv.ts`); o caminho nasce DESLIGADO no banco (`recibo_por_conta_habilitado` = false, liga no PR-B); sem `recibo_id` o antigo intacto — MIGRATION 20261203230000 ANTES desta edge · v1.68: N5 — só a Oben herda o CFOP do PV no SKU novo; na Colacor recusa `sku_novo_cfop_por_produto` · v1.69: RPCs do recibo com nome literal (pacote de deploy) · v1.71 (PR-B1a do 2.2): leitura do ERP registrada antes da consulta, cancelamento comprovado vira fato por (conta, chave), recuperação do recibo 'aberta' com PID local, exclusão sem PID não vincula PV cancelado — MIGRATION 20261205200000 ANTES desta edge (sem ela o envio por recibo recusa; com a flag desligada nada muda) · v1.72 (B1a r2, Codex r1 do código): exclusão de pedido SEM recibo volta a ser a de main (vincula e recusa); com recibo nunca vincula e só o 'S' com chave, PID e cliente ecoados vira fato; duplicidade legada volta a não gravar nada; recuperação com marca ilegível registra o documento existente · (na main, em paralelo: v1.71-cota-ocupada-espera, #4513 — o VERSAO deste merge fica acima dela) · v1.74 (B1b do 2.2, flag do recibo DESLIGADA): o recibo manda valor e linhas do ConsultarPedido de forma independente (sem det[] o valor não vai) e o aviso de estoque diz o que a reserva firmada NÃO cobria (`sem_cobertura`), também no replay — migration 20261206200000 ANTES desta edge (sem ela o campo novo só não aparece) · v1.76 (2.2 B4a): `criar_pedido` sem `recibo_id` recusa o PV nascido de rascunho (RPC `recibo_exigido`, fail-closed) — MIGRATION 20261207200000 ANTES desta edge · v1.77 (2.2 B5): action `resolver_recibo` — a saída do resolver_antes/contas_mudaram (0 despachos → sem_efeito sem HTTP; PV com despacho → ConsultarPedido pela chave: ausência afirmada → sem_efeito, achado → reconciliação do reenvio) e total 0 do ConsultarPedido = leitura inconclusiva — independe da migration 20261208120000 (as RPCs já existem); o front do B5 depende desta edge · v1.78 (2.2 B6): a recusa definitiva do Omie no IncluirPedido do recibo (FaultDefinitivoOmie: fault de resposta RECEBIDA, sem tentativa ambígua) fecha o despacho como `recusado` (antes `erro_transporte`, que prendia o vendedor 10 min em aguardar_omie); total 0 do ConsultarPedido vale quando o recibo mandou total 0 (desconto de 100%); o gate do dono do `resolver_recibo` e a classificação da consulta pela chave saem do index.ts para o recibo-pv.ts (com teste) — independe da migration 20261208200000 (concluir_despacho já aceita `recusado`)
 * · v1.79: B7 (P3-a da revisão do B6) — fault Client-N com texto de COTA do Omie (consumo redundante, "já existe uma requisição", API bloqueada por consumo indevido, rate limit) sem "Aguarde" segue transporte, não recusa: o despacho não fecha `recusado` e o resolver mantém a espera do PV tardio. "Cliente bloqueado" segue recusa. Sem migration. */
export const VERSAO = "v1.79-recibo-b7-cota";

/** Efeito caro citado no 400 de `probe` ambíguo. */
export const EFEITO =
  "esta edge escreve NO OMIE, fora do nosso banco e sem desfazer: `criar_pedido`, `alterar_pedido` " +
  "e `excluir_pedido` mexem no pedido de venda real, `criar_cliente` cria cadastro e " +
  "`criar_ordem_producao`/`finalizar_ordem_producao` movem ordem de produção; as actions de sync " +
  "(`sync_products`, `sync_estoque`, `sync_pedidos`) reescrevem o espelho que alimenta preço e " +
  "estoque na tela de venda";
