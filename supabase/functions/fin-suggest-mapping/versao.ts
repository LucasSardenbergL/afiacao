// Marcador de versão da edge `fin-suggest-mapping`.
// Classificador da sonda (money-path, compartilhado): `_shared/sonda-versao.ts`.
//
// Sugere o mapeamento de categorias Omie → linha da DRE. Leitura pura: não escreve.
// Ficou sem sonda até 2026-10-14: sem ela, nenhum deploy desta edge tinha prova de estar no ar
// (plano de melhorias 2026-09-05, §0.4 Lote C — as 4 do financeiro de leitura).
//
// O gate desta edge já é `authorizeCronOrStaff` (cópia inline do `_shared/auth.ts`), que aceita o
// `x-cron-secret`: a sonda vem DEPOIS dele, sem gate próprio. O front chama por GET com query
// string; a sonda é um POST com corpo, então o fluxo real não muda.

export { classificarSonda, erroSondaAmbigua } from "../_shared/sonda-versao.ts";
import { criarRespostaSonda } from "../_shared/sonda-versao.ts";

/** Resposta da sonda desta edge, com a identidade embutida (ver `criarRespostaSonda`). */
export const respostaSonda = criarRespostaSonda("fin-suggest-mapping");

/** Atualize a cada mudança relevante de comportamento — é o que distingue bundle novo de velho. */
// v1.2 (2026-11-22): `nao_resultado` nunca é sugerido entre empresas (decisão por empresa, como fora_dre).
// v1.3 (2026-11-27): sugestão cruzada exige mesma DESCRIÇÃO além do código (código é reusado
//   para naturezas distintas entre as empresas); guarda do teto de 1.000 linhas do PostgREST.
// v1.4 (2026-12-04): parecer Codex do #4299 — sugestão cruzada NUNCA 'alta' (o lote do front a
//   gravava às cegas: INSS/IRRF retidos da SC iam para despesa); ded_icms sugerível no Simples;
//   palavra-chave com limite de palavra ("iss" ≠ "Comissões"; "Aplicação" fora de receita);
//   normalização preserva o sinal "(+)/(−)"; ICMS→ded_icms (DIFAL na SC não vira DAS); ISSQN;
//   nome em NFC; das sugerível no Presumido (DAS histórico).
export const VERSAO = "v1.4-cruzada-media-e-palavra-inteira";

/** Efeito citado no 400 de `probe` ambíguo. */
export const EFEITO =
  "esta edge lê as categorias e os lançamentos do mês para sugerir o mapeamento da DRE; não escreve, mas a sugestão orienta a classificação contábil";
