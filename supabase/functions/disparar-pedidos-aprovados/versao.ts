// Marcador de versão da edge `disparar-pedidos-aprovados`.
//
// O classificador da sonda (money-path, idêntico em toda edge) mora em `_shared/sonda-versao.ts` —
// um dono, um conjunto de testes. Aqui fica só o que é DESTA edge: a versão e a descrição do
// efeito caro que a recusa fail-closed cita.
//
// POR QUE A SONDA EXISTE AQUI (2026-08-14, #1747): esta edge não tinha caminho algum sem efeito.
// `dry_run` NÃO é dry-run — chama `IncluirPedCompra` incondicionalmente e CRIA PEDIDO DE COMPRA
// REAL no Omie (só troca cObs, cObsInt e o status para `disparado_simulado`); e mesmo com ZERO
// aprovados o fluxo expira oportunidades e grava `sync_reprocess_log`. A única prova de deploy era
// esperar um pedido ser disparado de verdade.

export { classificarSonda, erroSondaAmbigua } from "../_shared/sonda-versao.ts";
import { criarRespostaSonda } from "../_shared/sonda-versao.ts";

/** Resposta da sonda desta edge, com a identidade embutida (ver `criarRespostaSonda`). */
export const respostaSonda = criarRespostaSonda("disparar-pedidos-aprovados");

/**
 * Atualize a cada mudança relevante de comportamento — é o que distingue bundle novo de velho.
 * O CHANGELOG de cada versão vive em `docs/historico/versao-disparar-pedidos-aprovados.md`.
 * Última: v1.22 — recomprado com disparo anterior sem desfecho: só consulta o Omie (registra o PO ou recusa), nunca cria.
 */
// v1.26: "envio iniciado" só com o próprio pedido na lista reservada pelo portal; sem reserva, refaz a trava da recompra.
// v1.27: "Disparar" em pedido com resultado incerto não reinicia mais a espera de 15 min de "a fábrica não recebeu"; a resposta leva o
// motivo do que não saiu (`motivos_nao_disparados`).
// v1.28: fora a Sayerlack, pedido da OBEN não sai de sábado 0h a segunda 6h (`fim_de_semana`, sem write).
// v1.29: "Conferir no Omie" vale também para a falha sem desfecho que não foi recomprada (o banco passou a segurar a compra do item).
// Também: a conferência só grava sobre a pendência que leu (não apaga o aviso já dado ao fornecedor), e pedido com protocolo e disparo
// pendente nunca volta à fábrica: fecha o estado do portal e só registra no Omie.
export const VERSAO = "v1.30-divisao-recusada-nao-envia";

/** Efeito caro citado no 400 de `probe` ambíguo. */
export const EFEITO = "esta edge cria pedido de compra REAL no Omie, inclusive em dry_run";
