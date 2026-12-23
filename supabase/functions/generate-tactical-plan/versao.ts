// Marcador de versão da edge `generate-tactical-plan`.
// Classificador da sonda (money-path, compartilhado): `_shared/sonda-versao.ts`.
//
// POR QUE ESTE ARQUIVO EXISTE — a sonda daqui NÃO nasceu hoje, ela nasceu CEGA (2026-08-14).
// O `{"probe":true}` já existia desde o #1618 (migração p/ Anthropic), mas respondia uma CONSTANTE
// (`motor:'anthropic'`), então provava só "bundle ≥ #1618" e mais nada. Todo deploy posterior
// respondia byte-idêntico: é a armadilha 2 de `docs/agent/deploy.md` §Canárias — sem version
// marker, a resposta não discrimina reversão de fatia e MENTE VERDE.
//
// Medido no fecho do FU4-F fase 3: o último commit a tocar esta edge é o `9f7e8962` (#1520), e a
// sonda responde IGUAL antes e depois dele. Não houve como provar o deploy; a verificação caiu em
// "o founder confirmou" — confirmação verbal, que o CLAUDE.md proíbe tratar como validação. O
// frontend do mesmo PR foi provado por bytes; a edge não tinha equivalente. Este marcador é o
// equivalente.
//
// ⚠️ O sensor só prova versões A PARTIR DE SI MESMO: um bundle anterior a este PR responde a sonda
// VELHA (sem `versao`). Ausência do campo = bundle pré-marcador, não "versão errada".

// As irmãs re-exportam `respostaSonda` também, porque o `index.ts` delas chama `respostaSonda(VERSAO)`
// direto. Aqui não: a resposta passa pelo composer abaixo (que acrescenta os campos do #1618), então
// re-exportar seria export sem consumidor — o `knip` do CI barra, e com razão.
export { classificarSonda, erroSondaAmbigua } from "../_shared/sonda-versao.ts";

import { criarRespostaSonda } from "../_shared/sonda-versao.ts";

/** Local, não exportado: a resposta desta edge sai pelo composer abaixo (knip barraria o export). */
const respostaSonda = criarRespostaSonda("generate-tactical-plan");
import { MODELO, toolDoModo } from "./plano-helpers.ts";

/**
 * Marcador de versão servido pela edge. **Atualize a cada mudança relevante de comportamento** —
 * é ele que distingue um bundle novo de um velho em produção.
 *
 * `v1.0-custo-fora-do-browser` foi o contrato do #1520 (FU4-F fase 3 PR-B: o custo sai do browser
 * e `product_costs` fecha) — nasceu nomeando aquela fatia de propósito, porque era a entrega que
 * não se conseguiu provar.
 *
 * BUMP #1889/#1901 (paginação): aquele marcador já era o que respondia em produção, e marcador
 * igual na `main` e em prod responde idêntico tendo o deploy acontecido ou não. Como o #1889 é
 * no-op por DESENHO (enquanto o `max-rows` de prod for 1000, bundle novo e velho devolvem os
 * mesmos bytes), nenhuma canária de comportamento discrimina esta viagem — nem a canária de margem
 * desta própria edge, cujo `contrato` é o marcador daqui. O bump é PRÉ-REQUISITO do deploy.
 * → `docs/historico/deploy-no-op-por-desenho.md`
 *
 * `v1.2-sonda-cron-onda2` nomeia os dois fixes que a fatia carrega: EOF por página VAZIA
 * (não mais página curta, #1889) e cursor comparado à PRIMEIRA linha da página (#1901). Um bundle
 * que responde esta string é necessariamente ≥ esta fatia — e, por transitividade, ≥ o #1520.
 *
 * `v1.5-margem-fora-do-prompt` (FU4-F, plano tático): a margem do cliente, a dos pares e a do bundle
 * saem do contexto do modelo nos DOIS modos (`insumosSemMargem`), o system prompt ganha a regra
 * "margem é dado interno" e a tool estratégica deixa de pedir cenários de margem (`expected_result`).
 *
 * `v1.8-mixgap-por-familia` (Amplitude de mix, 2026-11-21): o `mixGap` deixa de ser `8 − category_count`
 * (PRODUTOS distintos) e passa a `6 − famílias distintas em 12 meses` pela RPC `familias_12m_clientes`
 * (migration 20261121230000); não medido (nunca comprou / itens sem família) → null, sem expansao_mix.
 *
 * `v1.9-perfil-por-familia` (2026-11-22): `classifyProfile` deixa de usar `category_count` (produtos
 * distintos) e decide qualidade (≤3) / produtividade (≥4) por famílias distintas em 12 meses, a mesma
 * linha da RPC do mixGap (`familiasDoPerfil`). Sem linha / família null → o perfil não afirma mix.
 *
 * `v1.10-pii-fora-do-log`: o texto bruto do modelo e o objetivo livre que ele devolveu saem do log
 * (ficam tamanho e o objetivo já validado). Só log: resposta e gravação iguais.
 */
export const VERSAO = "v1.10-pii-fora-do-log";

/** Efeito caro citado no 400 de `probe` ambíguo. */
export const EFEITO =
  "esta edge chama o modelo Anthropic (custo por token) e GRAVA plano em farmer_tactical_plans";

/**
 * Corpo da sonda desta edge: o contrato compartilhado (`ok`/`probe`/`versao`) MAIS os campos que a
 * sonda do #1618 já servia.
 *
 * Os quatro campos antigos ficam de propósito — a sonda é um SUPERSET, não uma troca. Quem tiver o
 * `curl` do #1618 anotado (o comentário que estava no `index.ts` documentava exatamente esse
 * comando) continua lendo `motor:'anthropic'` e concluindo a mesma coisa; o que muda é que agora
 * existe também a resposta para "qual versão?". Remover algum deles quebraria uma verificação que
 * já está em uso sem melhorar em nada a nova.
 */
export function respostaSondaTactical(): {
  ok: true;
  probe: true;
  versao: string;
  edge: string;
  motor: "anthropic";
  modelo: string;
  tool: string;
  fallback_fabricado: false;
} {
  return {
    ...respostaSonda(VERSAO),
    motor: "anthropic",
    modelo: MODELO,
    tool: toolDoModo("estrategico").name,
    fallback_fabricado: false,
  };
}
