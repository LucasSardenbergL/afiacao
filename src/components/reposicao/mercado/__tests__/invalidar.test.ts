import { describe, it, expect } from "vitest";
import { QueryClient } from "@tanstack/react-query";
import { invalidarMercado } from "../invalidar";

describe("invalidarMercado", () => {
  it("marca os números do Mercado e não toca no resto", async () => {
    const qc = new QueryClient();
    const doMercado = [
      ["mercado-oportunidades", "OBEN"], ["mercado-promocoes-vigentes", "OBEN"], ["mercado-aumentos-30d", "OBEN"],
      ["negociacao-paralela-sugestoes-count", "OBEN"], ["oportunidades-hoje", "OBEN"], ["ciclo-hoje", "OBEN"],
      ["promocao-campanhas", "__all__", "__all__", ""], ["aumentos", "__all__", "__all__", ""],
      ["oportunidades-diagnostico-vazio", "OBEN"], ["neg-paralela-andamento", "OBEN"], ["aumentos-ativos-count"],
    ];
    const fora = [["pedidos-pendentes-count"], ["promocao-campanha", "7"], ["sku-parametros-count", "OBEN"]];
    for (const k of [...doMercado, ...fora]) qc.setQueryData(k, 1);
    await invalidarMercado(qc);
    for (const k of doMercado) expect(qc.getQueryState(k)?.isInvalidated, k[0]).toBe(true);
    for (const k of fora) expect(qc.getQueryState(k)?.isInvalidated, k[0]).toBe(false);
  });
});
