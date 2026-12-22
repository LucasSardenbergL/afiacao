// Tudo que o Mercado mostra e que uma escrita em promoção, aumento ou negociação pode mudar.
// Cada tela invalidava só a própria lista: ativar uma campanha no detalhe deixava os KPIs do topo e
// as oportunidades com o número anterior até o staleTime vencer.
import type { QueryClient } from "@tanstack/react-query";

/** 1º segmento da queryKey. O prefixo `mercado-` (KPIs do topo) entra por regra, não por lista. */
const CHAVES_DO_MERCADO: ReadonlySet<unknown> = new Set([
  "oportunidades-hoje",
  "oportunidades-diagnostico-vazio",
  "ciclo-hoje",
  "historico-promocoes-count",
  "promocao-campanhas",
  "promocao-fornecedores",
  "aumentos",
  "aumentos-fornecedores",
  "aumentos-ativos-count", // badge da sidebar
  "negociacao-paralela-sugestoes-count", // KPI + banner + badge da sidebar
  "neg-paralela-andamento",
]);

export function invalidarMercado(qc: QueryClient): Promise<void> {
  return qc.invalidateQueries({
    predicate: ({ queryKey: [chave] }) =>
      CHAVES_DO_MERCADO.has(chave) || (typeof chave === "string" && chave.startsWith("mercado-")),
  });
}
