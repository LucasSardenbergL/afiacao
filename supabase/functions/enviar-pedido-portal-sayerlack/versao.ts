// Marcador de versão da edge `enviar-pedido-portal-sayerlack`.
// Classificador da sonda (money-path, compartilhado): `_shared/sonda-versao.ts`.
//
// Efeito irreversível desta edge: ela SUBMETE o pedido no portal do fornecedor via Browserless —
// o fornecedor recebe de verdade, e não há desfazer. Depois disso ainda chama
// `disparar-pedidos-aprovados` para registrar o PO no Omie. Não existe caminho de diagnóstico
// barato sem a sonda.

export { classificarSonda, erroSondaAmbigua } from "../_shared/sonda-versao.ts";
import { criarRespostaSonda } from "../_shared/sonda-versao.ts";

/** Resposta da sonda desta edge, com a identidade embutida (ver `criarRespostaSonda`). */
export const respostaSonda = criarRespostaSonda("enviar-pedido-portal-sayerlack");

/**
 * Atualize a cada mudança relevante de comportamento — é o que distingue bundle novo de velho.
 * O CHANGELOG de cada versão vive em `docs/historico/versao-enviar-pedido-portal-sayerlack.md`
 * (aqui ele afundava o arquivo: cada bump só acrescenta comentário, e o gate `limpeza-fonte`
 * acusou 6 linhas de código em 66). Resumo: v1.1 pós-login por sinais do DOM · v1.2 fator de
 * embalagem · v1.3 fator aprovado ≠ vivo · v1.4 captura de custo deixou de ser cega ·
 * v1.5 escrita do custo em RPC transacional com CAS · v1.6 Preço Venda é o total da linha ·
 * v1.7 enviado = aprovado na quantidade (NULL lê-se 1:1; qtde fora do múltiplo recusa; normalização sai) ·
 * v1.8 itens+de-para por caminho único (a RPC inexistente e a instrumentação `[DEBUG_*]` saíram) · v1.9 prova sem mudança e sensor do unitário · v1.10 IPI por NCM: a prova soma o IPI e a RPC grava a decomposição.
 * v1.12: gate de auth canônico (`_shared/auth.ts`) no lugar da cópia local; teste negativo de handler (lote H).
 * v1.13: lê a condição de pagamento do formulário do portal (só leitura) e a aplica ao pedido pela RPC
 * `sayerlack_aplicar_condicao_portal` antes do PO (D-1, pontos cegos Onda 2).
 * v1.14: enxerga a recusa por lote mínimo e aborta (Fase 0). v1.15: sobe ao lote, prova pela grade, efetiva e
 * registra a divergência portal ≠ Omie em `pedido_portal_ajuste_qtde` (Fase 1). Detalhe no changelog.
 * v1.16: recusa GRUPO_LEADTIME_MISMATCH grava a prova estruturada (`grupoLeadtime`) e chama a RPC
 * `reposicao_regrupar_por_recusa_portal`: corrige o grupo do SKU e cancela o pedido (o ciclo regera).
 * v1.17: senha do portal do Vault. v1.18: autoriza o e-mail automático ao CRS (Fase 2a, `ajuste_lote_email_autorizar`)
 * e o alerta do ajuste de lote passa a dizer "NÃO envie à mão" quando o envio é automático.
 * v1.20: login e Novo Pedido esperam o div#loader do portal sair de cima antes do clique.
 */
// v1.21: só anotações de tipo (erros do build-errors.log do Lovable). O JavaScript gerado do index.ts é idêntico ao da anterior.
// v1.22 (grade-sem-linha-a-mais): para antes de efetivar quando a grade do portal tem mais linhas que o pedido aprovado.
// v1.23: envio só com pedido_id (o lote, sem as conferências do disparo, responde 410); nada reservado = accepted false, e a trava ocupada pelo gerador
// também, em vez do 500 que virava falha_envio.
// v1.24: confere a reserva de novo antes de chamar o portal; pedido cancelado ou dado como incerto no meio do caminho não é enviado.
// v1.25: escolhe o item pelo código EXATO, e não pela primeira opção da lista; não efetiva se faltar na grade algum código aprovado.
export const VERSAO = "v1.25-codigo-exato";

/** Efeito caro citado no 400 de `probe` ambíguo. */
export const EFEITO =
  "esta edge SUBMETE o pedido no portal do fornecedor (Browserless) — o fornecedor recebe de verdade";
