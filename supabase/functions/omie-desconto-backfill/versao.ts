// Marcador de versão da edge `omie-desconto-backfill`.
// Classificador da sonda (money-path, compartilhado): `_shared/sonda-versao.ts`.
//
// Esta edge nasce COM sensor: cada execução devolve o denominador (alvos, apurados, e as recusas
// por motivo) e o `cursor` de onde parou. "Rodou e não deu erro" não é sinal de nada aqui — o
// modo de falha característico do backfill é apurar POUCO e parecer bem-sucedido.
// v1.6 (2026-10-10, picking v2 Fase 0.2) — `ListarPedidos` pede a vez na trava `omie_cota_metodo`
// (_shared/omie-cota.ts); vez negada LANÇA (chamada não feita). Migration 20261010204708 antes.
// v1.7 (2026-12-06, alerta 801) — `_shared/omie-cota.ts`: vez OCUPADA (outra edge no meio de UMA chamada)
// passa a ser consultada a cada 2 s até o teto de espera, em vez de desistir pelo vencimento do lease (150 s).
export const VERSAO = "v1.7-cota-ocupada-espera";

// v1.5 — a conferência com o total do Omie deixa de ser só diagnóstico e vira PORTÃO: pedido cujo
// `total_pedido.valor_descontos` não confere com a soma dos itens não tem linha nenhuma no plano —
// cada uma sai como recusa `total_nao_confere` (Codex r2, P1: o 7638, com R$ 292,26 nos itens e
// R$ 0,00 no total, seguia inteiro para a RPC). A conferência passa a ser em centavos inteiros e por
// IGUALDADE: a folga de um centavo por item escondia desconto inteiro (100 itens zerados contra
// R$ 0,69 davam `confere`) e o ponto flutuante criava divergência de 1 centavo que não existia.
// E a invocação aceita `excluir_ids` (só estreita; forma inválida é 400) para conflito documental
// fora do alcance da edge — os pedidos 12305 e 12787, desconto no pedido e nota no bruto. A
// resposta devolve o detalhe da conferência de todo pedido (`pedidos_total_detalhe`) e o eco da
// exclusão aplicada (`excluir_ids_recebidos`).
// E, depois do Codex r3: (1) o corpo é lido INTEIRO antes de qualquer efeito — JSON ilegível ou
// não-objeto é 400, `dry_run` é obrigatório (o padrão era escrever: um corpo quebrado virava escrita
// sem exclusão e com 12 páginas), parâmetro presente e inválido é 400, e `excluir_ids: null` também;
// (2) a ESCRITA exige `plano_aprovado` [id, valor] — o portão só deixa gravar a linha cujo valor, em
// centavos, está no plano do dry-run aprovado; o resto vira recusa `fora_do_plano_aprovado`. É o
// vínculo PREVENTIVO: a comparação depois da escrita só detectaria o valor já gravado. (3) A ESCRITA
// exige `max_paginas: 1` explícito: o lote acumula entre páginas, e o pedido da fronteira relido
// chegaria duas vezes à mesma RPC ([P1] do #2478, fechado aqui para a escrita; dry-run segue multipágina).

// v1.4 — as recusas da ESCRITA deixam de ser um número só. `recusadas` da RPC junta a linha cuja
// base mudou (conserto: reler o Omie) e a que outro writer ou um run anterior já tinha apurado
// (conserto: nenhum), e a edge somava as duas em `escrita_recusada_base_mudou` nos dois caminhos
// (lote e retry linha a linha). Agora ela lê `ja_apuradas` — contado certo desde o #2475 — e
// reparte em `escrita_recusada_base_mudou` e `escrita_recusada_ja_apurada`. Retorno sem
// `ja_apuradas` legível vai inteiro para `escrita_recusada_nao_classificada`, com a causa em
// `diagnostico.escrita_retornos_nao_classificados`; retorno sem `aplicadas`/`recusadas` legíveis
// derruba a execução (HTTP 500) em vez de virar "0 aplicadas".

// v1.3 —a resposta passa a dizer DE ONDE saiu o número apurado, não só quantos: separa o 0 que o
// Omie informou do 0 que saiu da AUSÊNCIA dos campos de desconto (`diagnostico.zero_por_campos`),
// confere cada pedido contra o `total_pedido.valor_descontos` do próprio Omie, traz amostra de
// positivas (um representante por combinação tipo × qtd>1) com o nº do pedido para conferência à
// mão, reconfere as linhas que a ingestão já gravou, e devolve o PLANO por id (`desfechos`).
// Motivo: a 1ª execução real (2026-09-10, dry-run da pág. 1) apurou 215/215 com zero recusas —
// número que é o MESMO se os campos de desconto não viessem na resposta.
// E a ESCRITA fica restrita à janela que o denominador mede (`pedidoNaJanela`): o filtro do Omie é
// por inclusão OU alteração, e um pedido antigo alterado na janela entrava no plano (Codex).

// O que a sonda prova quando responde: que o bundle no ar conhece a régua de conciliação por trio
// E que o preflight já está na forma canônica — a guarda `atenderSondaOptions` DENTRO do bloco
// `if (req.method === "OPTIONS")`, que é a única que o `gateG1` de `scripts/sonda-cron-prova.ts`
// sabe medir. Esse é o pré-requisito de forma para a edge entrar na allowlist do cron (F4 onda 5)
// e passar a ser atestada passivamente, em vez de por sonda humana a cada PR que a toca.
// A edge é de EFEITO (escreve `order_items.desconto_valor`), então a sonda NUNCA escreve: ela
// responde o marcador e sai, sem tocar no Omie e sem tocar no banco.
export const EFEITO =
  "esta edge REESCREVE order_items.desconto_valor do acervo: ela relê pedidos do Omie e grava o " +
  "desconto apurado nas linhas que ainda estão NULL, via desconto_backfill_aplicar — um run não " +
  "pedido consome quota da API do Omie e carimba desconto em milhares de linhas de venda, que é " +
  "a base da receita líquida do fin-valor-cockpit; `dry_run: true` roda a conciliação inteira e " +
  "devolve as contagens e o plano por id SEM escrever nada";

import { criarRespostaSonda } from "../_shared/sonda-versao.ts";
export { classificarSonda, erroSondaAmbigua } from "../_shared/sonda-versao.ts";

export const respostaSonda = criarRespostaSonda("omie-desconto-backfill");
