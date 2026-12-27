// Marcador de versão da edge `sync-reprocess`.
// Classificador da sonda (money-path, compartilhado): `_shared/sonda-versao.ts`.
//
// Oitava leva (#1889/#1901, paginação): uma das 7 edges dependentes do `_shared/paginate.ts` sem
// sensor nenhum. No-op por DESENHO ⇒ só o marcador prova o deploy
// (`docs/historico/deploy-no-op-por-desenho.md`).
//
// CUSTO DO BUNDLE VELHO IGNORANDO `probe`: BAIXO — a única das sete nessa condição, e por desenho,
// não por sorte. Ela roteia por `action`, e um corpo sem `action` conhecida cai no
// `default: 400 "Ação desconhecida"`. O bundle pré-sensor paga só o `createClient` e UMA leitura de
// config (`loadReprocessConfig`) antes de recusar — nenhuma escrita, nenhuma chamada ao Omie. Mesma
// propriedade que tornou baratas as sondas da `omie-analytics-sync` e da `omie-financeiro`, e o
// veredito fica binário:
//     {ok,probe:true,versao,edge}   → bundle COM sensor
//     400 "Ação desconhecida"       → bundle PRÉ-sensor, o deploy não subiu
//
// O gate é `authorizeCron` (só `x-cron-secret`, comparação de env pura) — aceita exatamente o
// caminho do SQL Editor, então a sonda vem DEPOIS dele e não precisa de gate próprio.
//
// ⚠️ O parse do corpo SUBIU para antes do `createClient` (o gate estrutural de FORMA exige que a
// sonda responda antes dele), e o corpo de um `Request` só se lê UMA vez. O `throw` de um JSON
// inválido é PRESERVADO e relançado no ponto antigo, para que a resposta continue sendo o 500 do
// catch geral — mudar isso trocaria a mensagem de erro de quem manda corpo quebrado.

// ⚠️ v1.1 — o EFEITO abaixo mudou de FORMA, não só de texto. Antes, a reconciliação de um pedido
// eram N+M+2 escritas PostgREST soltas, e um run interrompido no meio deixava o pedido com itens
// da revisão velha convivendo com os da nova (e o `order_items` apagado não voltava pela mesma
// chamada). Agora ela é UMA transação por pedido (RPC `reconciliar_pedidos_omie`, migration
// 20260830190000): a falha reverte o pedido INTEIRO, que fica na revisão anterior completa.
// ⚠️ v1.2 — o challenge Codex ao PR #2134 derrubou 4 P1 da v1.1, e dois mudam o COMPORTAMENTO
// observável: (1) pedido com `omie_codigo_produto` duplicado — no payload OU já no banco (1.049
// pedidos vivos medidos em prod) — deixa de ser reconciliado por completo e fica congelado na
// revisão anterior, surfaçando em `error_message`; (2) a reconciliação passa a ser compare-and-set
// pelo instante da leitura, então uma página buscada mais cedo NÃO sobrescreve o que uma busca
// mais recente publicou. Bundle novo + migration velha (2 argumentos) = a RPC não resolve e a
// reconciliação LANÇA.
// ⚠️ Esta edge depende de uma migration MANUAL. Bundle novo + migration não aplicada = a RPC não
// existe e a reconciliação de pedidos LANÇA (por desenho — ver `if (rpcErr)` no index). v1.22 (2026-11-21): status_omie = 'cancelado' quando o Omie marca infoCadastro.cancelado='S', em qualquer etapa (canon statusOmieReconciliavel); sem pré-condição de banco.

export { classificarSonda, erroSondaAmbigua } from "../_shared/sonda-versao.ts";
import { criarRespostaSonda } from "../_shared/sonda-versao.ts";

/** Resposta da sonda desta edge, com a identidade embutida (ver `criarRespostaSonda`). */
export const respostaSonda = criarRespostaSonda("sync-reprocess");

// ⚠️ v1.4 — IDENTIDADE DE LINHA (a v1.3 é a do preço ausente, entrega #2224 — não a substitua). A edge passa a extrair `det.ide.codigo_item` de cada item do
// `ListarPedidos` e a mandá-lo à RPC, que ganhou casamento em DOIS níveis (identidade primeiro,
// SKU só onde é 1-1 entre os remanescentes nos dois lados). Duas consequências observáveis:
// (1) pedido com SKU repetido — 1.049 vivos em prod, e a duplicidade é LEGÍTIMA (o payload do
// Omie repete o SKU em 1.177 dos 1.179 pares) — volta a reconciliar QUANDO o payload traz a
// identidade, em vez de ficar congelado; (2) a coluna `order_items.omie_codigo_item` é adotada
// incrementalmente pela própria reconciliação, sem backfill.
// ⚠️ O bundle novo é INERTE se o `ListarPedidos` não devolver o campo: sem ele nada muda de
// comportamento, e `metadata.itens_com_codigo_item / itens_lidos` do log é quem responde — essa
// medição é o motivo de a entrega ser segura de subir sem a resposta na mão.
// ⚠️ Bundle novo + a migration da identidade NÃO aplicada: a RPC antiga não conhece o argumento
// `omie_codigo_item` no item, e o ignora — não lança, mas a identidade nunca é gravada e os dois
// sensores ficam em zero para sempre. É o falso-negativo a vigiar ao ler o log.
// ⚠️ v1.7 — SUBTOTAL LÍQUIDO (2026-09-10). O `total` que a edge manda à RPC passa a ser Σ (qtd·preço
// − desconto da régua), não mais `qtd·preço·(1 − prod.desconto/100)` — `desconto` pelado não existe
// na API do Omie e o total saía BRUTO. Consequência observável na PRIMEIRA run: todo pedido COM
// desconto de item da janela é reescrito para o líquido (`total`/`subtotal`). Sem desconto, o número
// é bit a bit o antigo e nada é reescrito. Pedido com desconto ILEGÍVEL não é reconciliado (nem
// itens nem cabeçalho) e surfaça em `error_message` + `metadata.desconto_ilegivel[_amostra]`.
// ⚠️ Não conte a conversão pelo `divergences_found`: a RPC também grava total quando só o carimbo
// do CAS avança, sem contar divergência. A prova da conversão é SQL (total × Σ das linhas).
// ⚠️ ORDEM DE DEPLOY: esta ANTES da `omie-vendas-sync` v1.7 (ver o versao.ts de lá).
// ⚠️ v1.8 — DESCONTO DA LINHA + COERÊNCIA POR PEDIDO (2026-09-14). Quatro mudanças observáveis:
// (1) cada item enviado à RPC leva `desconto_valor` (a régua sobre qty·preço, a base do subtotal).
//     Com a migration 20260914180104 aplicada, a linha recebe o desconto lido — inclusive quando SÓ
//     ele mudou no Omie, caso em que antes o pai ganhava o total líquido novo sobre a linha velha;
// (2) pedido com item SEM código de produto utilizável não é reconciliado (nem itens nem cabeçalho):
//     o items-jsonb o carregaria e as linhas não, e o banco recusa esse agregado. Surfaça em
//     `metadata.item_sem_codigo[_amostra]` e no `error_message`;
// (3) página com UM só pedido que falha na RPC não derruba mais a run — uma falha não prova falha
//     sistêmica nessa cardinalidade —, e a amostra das falhas vai a `metadata.falhas_amostra`;
// (4) `metadata.desconto_apurado`/`desconto_corrigido`: números com a migration nova, `null` com a
//     RPC antiga. É assim que se lê, no log, que a edge subiu antes da migration.
// ⚠️ ORDEM: livre, mas o defeito do desconto só fecha com as DUAS no ar — edge nova + RPC antiga
// ignora a chave; RPC nova + edge velha recebe payload sem a chave e segue a regra antiga.
// v1.10/v1.11 (2026-09-27) — desfazem os commits do bot do Lovable que reaplicavam
// `omie_pedido_id: Number(codigoPedido)` (money-path: ausente viraria 0); a v1.11 só tipa, JS idêntico.
// v1.17 (2026-10-06) — junta DUAS entregas: `desconto_corrigido_para_null`, SUBCONJUNTO de `desconto_corrigido`
// (nunca somar as duas), ausente enquanto a RPC no ar não separar. → sensor-que-mede-mudanca-nao-responde-nulificacao.md
// v1.18 (2026-10-10, picking v2 Fase 0.2) — `ListarPedidos` pede a vez na trava `omie_cota_metodo`
// (_shared/omie-cota.ts); vez negada LANÇA (chamada não feita). Migration 20261010204708 antes.
/** Atualize a cada mudança relevante de comportamento — é o que distingue bundle novo de velho. v1.28 (2026-12-27, alerta 914) — "não existem registros" na página 1 do `ListarPedidos` (HTTP 500, Client-5113, mensagem exata) é janela sem pedido: a run fecha `complete` com 0, não `error` (./resposta-omie.ts); página > 1, estoque e produtos seguem lançando. Sem pré-condição de banco. v1.27 (2026-12-14) — `products` grava `produto_lote`/`dias_validade_lote` no metadata (helper do omie-sync-metadados): o upsert destrutivo das 02:30 apagava as chaves; ausente ⇒ null. v1.25 (2026-12-04, fatia dos escritores) — subtotal em centavos EXATOS (`_shared/centavos-exato.ts`); linha fora do inteiro seguro = não publica. v1.21 (2026-11-21) — o zero confirmado (_shared/zeramento-estoque.ts) também resolve `omie_products.estoque IS NULL` (produto novo, migration 20261121220100): trilha NULL com loader e CAS `IS NULL` próprios, fora do limite de anomalia, teto de custo de 250 por rodada; metadata ganha `zeramento_candidatos_nulos`/`zeramento_nulos_pulado`. Adversarial Codex: confirmação com paginação/data contraditória invalida o lote; cada lote é interpretado contra os próprios códigos; catálogo não zera se o CAS do espelho recusou; acima do orçamento, janela rotativa; loader NULL que falha não cancela a trilha ≠ 0; `zerados_estoque_nulo` + o corpo com `account` fora de oben/colacor é recusado com 400 antes de ler/escrever (./conta.ts). Sem migration, sem ordem de deploy. v1.23 (2026-11-28, /sales leva 3 C, L2-a) — pedido com item (com código) de quantidade que o Omie não informou/informou ilegível NÃO reconcilia (era `|| 1`); metadata ganha `quantidade_ilegivel`/`quantidade_ilegivel_amostra` e o error_message a linha do motivo. Sem pré-condição de banco/ordem. */
export const VERSAO = "v1.28-janela-sem-pedido";

/** Efeito caro citado no 400 de `probe` ambíguo. */
export const EFEITO = // v1.12 (2026-09-27, P2 Codex): run de pedidos que ABORTA grava o metadata apurado até o abort (não apurado = null, nunca 0) — ./apuracao-pedidos.ts. Nota aqui e não na linha do VERSAO: `scripts/sonda-versao-sql.ts` exige aquela linha limpa até o fim.
  "esta edge reprocessa pedidos, produtos e estoque do Omie: reconcilia order_items e sales_orders " +
  "(agora numa transação por pedido, via RPC reconciliar_pedidos_omie) e faz upsert em " +
  "product_costs — a tabela de custo que a margem e o motor de recomendação leem; um run não " +
  "pedido reescreve custo e item de pedido usando a janela de dias que a config resolver sozinha";
