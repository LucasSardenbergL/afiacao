// Sugestão cruzada de mapeamento DRE (v1.3): o que OUTRA empresa do grupo mapeou só vale como
// sugestão se for a MESMA categoria — mesmo código E mesma descrição. Código puro mentia: o plano
// de contas das 3 empresas reusa o código para naturezas distintas (2.01.99 = "Compra de Ativo
// Imobilizado"→nao_resultado na colacor, "Compra de Material de Uso e Consumo"→despesa na oben;
// 1.02.99 = "Estorno" na colacor, "Entrada de Aplicação" na oben). Precisão > recall: descrição
// ausente de qualquer lado ⇒ sem sugestão cruzada (cai na keyword de confiança baixa).

/**
 * Comparação tolerante só a forma (caixa, acento, pontuação, espaço) — nunca a plural/sinônimo.
 * v1.4: o SINAL contábil "(+)"/"(−)" vira palavra antes de a pontuação sumir — "Variação cambial
 * (+)" e "(−)" são naturezas opostas (ganho × perda) e não podem se confundir.
 */
export function normalizarDescricao(s: string | null | undefined): string | null {
  if (s == null) return null;
  const n = s
    .replace(/\(\s*\+\s*\)/g, " sinalmais ")
    .replace(/\(\s*[-\u2212\u2013\u2014]\s*\)/g, " sinalmenos ")
    .normalize("NFD")
    .replace(/[̀-ͯ]/g, "")
    .toLowerCase()
    .replace(/[^a-z0-9]+/g, " ")
    .trim();
  return n === "" ? null : n;
}

export type MapeamentoOutraEmpresa = { company: string; dre_linha: string };

/**
 * Filtra os mapeamentos de outras empresas para o mesmo código, exigindo descrição igual.
 * `descricaoDe(company, codigo)` devolve a descrição da categoria NA EMPRESA-FONTE (fin_categorias).
 */
export function mapeamentosComMesmaDescricao(
  categoriaNome: string | null | undefined,
  candidatos: MapeamentoOutraEmpresa[],
  codigo: string,
  descricaoDe: (company: string, codigo: string) => string | null | undefined,
): MapeamentoOutraEmpresa[] {
  const alvo = normalizarDescricao(categoriaNome);
  if (alvo == null) return [];
  return candidatos.filter((m) => normalizarDescricao(descricaoDe(m.company, codigo)) === alvo);
}

/**
 * Decide a sugestão cruzada: só quando TODAS as fontes com mesmo código e descrição concordam na
 * linha DRE. Divergência ⇒ null — a ordem dos candidatos é arbitrária (escolher o 1º seria
 * sorteio). Quem chama entrega com confiança `media` (v1.4), nunca `alta`: o lote não a grava.
 */
export function decidirSugestaoCruzada(
  categoriaNome: string | null | undefined,
  candidatos: MapeamentoOutraEmpresa[],
  codigo: string,
  descricaoDe: (company: string, codigo: string) => string | null | undefined,
  sugerivel: (linha: string) => boolean,
): MapeamentoOutraEmpresa | null {
  // A divergência decide-se sobre TODAS as fontes (inclusive quem mapeou fora_dre/nao_resultado);
  // só a linha vencedora passa por `sugerivel`. Filtrar antes esconderia a divergência e
  // entregaria a outra linha como se houvesse consenso.
  const iguais = mapeamentosComMesmaDescricao(categoriaNome, candidatos, codigo, descricaoDe);
  if (iguais.length === 0) return null;
  const linhas = new Set(iguais.map((m) => m.dre_linha));
  if (linhas.size !== 1) return null;
  return sugerivel(iguais[0].dre_linha) ? iguais[0] : null;
}

// Sugestão cruzada (o que OUTRA empresa mapeou) só copia linha que vale para a empresa-alvo:
// fora_dre/nao_resultado NUNCA (decisão de natureza por empresa — INSS/IRRF retidos são
// nao_resultado na SC e despesa nas outras) e imposto específico só se o regime da alvo o oferece
// (IRPJ/CSLL/PIS/COFINS/ISS/IPI no Simples sumiriam do resultado).
// ded_icms vale nos DOIS regimes: ICMS fora da guia (ST/DIFAL) no Simples — espelha
// `linhasDreMapeaveis` de src/lib/financeiro/dre-helpers.ts.
export const REGIME_POR_EMPRESA: Record<string, "simples" | "presumido"> = { colacor: "presumido", oben: "presumido", colacor_sc: "simples" };
const SO_PRESUMIDO = new Set<string>(["ded_iss", "ded_pis", "ded_cofins", "ded_ipi", "irpj", "csll"]);
export function sugerivelPara(linha: string, company: string): boolean {
  if (linha === "fora_dre" || linha === "nao_resultado") return false;
  const regime = REGIME_POR_EMPRESA[company];
  if (SO_PRESUMIDO.has(linha)) return regime === "presumido";
  // `das` nos dois: o Presumido tem DAS HISTÓRICO (colacor até 2022) e a tela o oferece.
  return true;
}

/**
 * v1.4 (parecer Codex do #4299): a sugestão cruzada NUNCA sai `alta`. O front grava em lote toda
 * `alta` sem olhar uma a uma, e o mapa de outra empresa não conhece a natureza local — INSS/IRRF
 * retidos são nao_resultado na SC e despesa nas outras; categoria renomeada no Omie herda pelo
 * código a decisão antiga. `media` = aceite individual.
 */
export const CONFIANCA_CRUZADA = "media" as const;
