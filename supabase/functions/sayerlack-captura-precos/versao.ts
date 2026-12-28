// Marcador de versão da edge `sayerlack-captura-precos`.
// Classificador da sonda (money-path, compartilhado): `_shared/sonda-versao.ts`.
//
// Efeito desta edge: ela abre sessão autenticada no portal do FORNECEDOR (Sayerlack) via
// Browserless e, para cada SKU, monta uma linha no pedido — é assim que o preço aparece — e
// cancela a linha em seguida. O custo de rodar por engano não é banco nosso: é um terceiro vendo
// atividade na conta, e um aborto no meio (budget estourado, timeout do portal) deixando linhas
// em rascunho que o operador humano confunde com pedido próprio (o código já trata esse caso em
// `classificarLinhasRascunho`, o que confirma que ele acontece). Consome quota Browserless e
// grava preço, que é money-path: alimenta a troca QT→GL do motor de embalagem econômica.
//
// ⚠️ O cabeçalho do index.ts promete que "não existe caminho de código que finalize/grave pedido
// no portal" — e diferente das duas armadilhas conhecidas (`dry_run` do disparar-pedidos-aprovados,
// modo `ECO` do enviar-pedido-portal-sayerlack), esta promessa É verificada: o teste-invariante
// `src/lib/reposicao/__tests__/embalagem-captura-edge-invariants.test.ts` quebra o CI se um token
// de finalização aparecer no arquivo. Promessa com fiador, não comentário solto.

export { classificarSonda, erroSondaAmbigua } from "../_shared/sonda-versao.ts";
import { criarRespostaSonda } from "../_shared/sonda-versao.ts";

/** Resposta da sonda desta edge, com a identidade embutida (ver `criarRespostaSonda`). */
export const respostaSonda = criarRespostaSonda("sayerlack-captura-precos");

/**
 * Atualize a cada mudança relevante de comportamento — é o que distingue bundle novo de velho.
 *
 * `v1.1-pos-login-na-captura` (8ee8afa15): o pós-login deixou de inferir sucesso de `url_changed` e passou a
 * classificar por SINAIS do DOM (menu do sidebar e campos de senha), via `_shared/sayerlack-pos-login.ts`. Antes, troca de
 * senha exigida pelo portal virava exceção — o `url_changed` mudava e lia como dashboard.
 *
 * ⚠️ Este bump é TARDIO: o 8ee8afa15 mergeou em 2026-08-21 e o marcador ficou em
 * `v1.0-sensor-inicial`, então a sonda não discriminava aquele deploy. Ele NÃO recupera a
 * discriminação perdida — reata só o sentido positivo, do próximo deploy em diante
 * (`docs/historico/sonda-marcador-congelado.md`).
 *
 * `v1.4-espera-loader`: login e Novo Pedido esperam o div#loader do portal sair de cima antes do clique (2026-12-24:
 * 2 de 2 capturas morriam no login com "Node is covered by <div#loader>").
 *
 * `v1.5-le-item-escolhido`: a conferência do item lê só a opção escolhida da linha, não a lista inteira de produtos.
 *
 * `v1.6-clique-real-no-item`: o item é escolhido com clique real de mouse; o click() do DOM não escolhia nada no select2.
 *
 * `v1.7-espera-preco`: espera o preço MAIOR que zero ("0,0000" passava como pronto), registra as células lidas e só grava
 * preço cuja conta fecha para UMA embalagem.
 *
 * `v1.8-segura-worker`: a captura completa passa dos 150s do gateway; o waitUntil mantém o worker vivo até gravar.
 *
 * `v1.9-avisa-embalagem`: avisa por e-mail quando embalagem inativa no Omie volta ao portal mais barata que a comprada.
 *
 * `v2.0-item-sem-preco`: modo 'sem_preco' busca o item sem preço de pedido sugerido e leva o preço a ele; toda leitura
 * registra a condição de pagamento da tela; modo desconhecido é recusado em vez de virar captura completa.
 *
 * `v2.1-portal-fechado`: de sábado 12h a segunda 6h (SP) o portal está desligado e nada é tentado (`portal_fechado`).
 *
 * `v2.2-linha-propria`: só apaga linha que é desta leitura; declara a `situacao` da rodada (queda, recusa ou incerta);
 * recusa rodada com duas condições de pagamento e retira de pedido pendente o preço de condição antiga.
 */
export const VERSAO = "v2.2-linha-propria";

/** Efeito caro citado no 400 de `probe` ambíguo. */
export const EFEITO =
  "esta edge abre sessão no portal do FORNECEDOR Sayerlack e monta linhas de pedido para ler " +
  "preço; um aborto no meio deixa rascunho que o operador humano confunde com pedido próprio, " +
  "e a corrida queima quota Browserless";
