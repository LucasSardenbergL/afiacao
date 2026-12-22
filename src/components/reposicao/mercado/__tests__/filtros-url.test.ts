import { describe, it, expect } from "vitest";
import { gravarCenarios, lerCenarios, lerOrdem } from "../../oportunidades/filtros-url";
import { CENARIOS } from "../../oportunidades/shared";
import { abaDaUrl } from "../abas";
import { comSelecionado, leituraDaLista, valorConhecido } from "../lista-filtrada";

const TODOS = CENARIOS.map((c) => c.value);

describe("filtros do Mercado na URL", () => {
  it("cenários: ida e volta de todos, um e NENHUM (vazio não pode voltar como todos)", () => {
    for (const s of [new Set(TODOS), new Set(TODOS.slice(0, 1)), new Set<(typeof TODOS)[number]>()]) {
      expect(lerCenarios(gravarCenarios(s))).toEqual(s);
    }
    expect(gravarCenarios(new Set(TODOS))).toBe("");
  });

  it("valor desconhecido cai no padrão; o conhecido ao lado sobrevive", () => {
    expect(lerCenarios("xyz")).toEqual(new Set(TODOS));
    expect(lerCenarios("xyz|promo_flat")).toEqual(new Set(["promo_flat"]));
    expect(lerOrdem("xyz")).toBe("net");
    expect(lerOrdem("sku")).toBe("sku");
    expect(valorConhecido("xyz", [{ value: "ativa" }], "ALL")).toBe("ALL");
    expect(valorConhecido("ativa", [{ value: "ativa" }], "ALL")).toBe("ativa");
  });

  it("tab inválido (inclusive nome herdado de Object) → oportunidades", () => {
    for (const t of [null, "", "xyz", "toString", "constructor"]) expect(abaDaUrl(t)).toBe("oportunidades");
    expect(abaDaUrl("aumentos")).toBe("aumentos");
  });

  it("fornecedor da URL fora da lista aparece no seletor", () => {
    expect(comSelecionado(["B"], "A", "ALL")).toEqual(["A", "B"]);
    expect(comSelecionado(["B"], "ALL", "ALL")).toEqual(["B"]);
  });

  it("lista anterior sem rede NÃO passa por leitura pronta", () => {
    const base = { status: "success", data: [1] } as const;
    expect(leituraDaLista({ ...base, fetchStatus: "paused", isPlaceholderData: true }).semLeitura).toBe("sem-rede");
    expect(leituraDaLista({ ...base, fetchStatus: "fetching", isPlaceholderData: true }).buscando).toBe(true);
    expect(leituraDaLista({ ...base, fetchStatus: "idle", isPlaceholderData: false })).toEqual({
      semLeitura: null, velha: null, buscando: false,
    });
    expect(leituraDaLista({ ...base, status: "error", fetchStatus: "idle", isPlaceholderData: false }).velha).toBe("erro");
  });
});
