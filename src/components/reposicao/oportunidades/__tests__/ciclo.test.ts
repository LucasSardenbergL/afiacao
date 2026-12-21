import { describe, it, expect } from "vitest";
import { lerResultadoCiclo, descreverMotivo } from "../ciclo";

// Forma REAL do PostgREST para `RETURNS TABLE(...)` de ciclo_oportunidade_do_dia: lista de 1 linha.
describe("lerResultadoCiclo — retorno da RPC ciclo_oportunidade_do_dia", () => {
  it("executou: lê pedidos_gerados/skus_incluidos/economia_estimada da 1ª linha", () => {
    const r = lerResultadoCiclo([
      { executou: true, motivo: "promo", pedidos_gerados: 2, skus_incluidos: 7, economia_estimada: 1234.5 },
    ]);
    expect(r).toEqual({ tipo: "executou", motivo: "promo", pedidos: 2, skus: 7, valor: 1234.5 });
  });

  it("numeric do PostgREST como string também é lido", () => {
    const r = lerResultadoCiclo([
      { executou: true, motivo: null, pedidos_gerados: 1, skus_incluidos: 3, economia_estimada: "99.90" },
    ]);
    expect(r).toMatchObject({ tipo: "executou", valor: 99.9 });
  });

  it("executou=false NÃO é sucesso: vira nao_executou com o motivo", () => {
    const r = lerResultadoCiclo([
      { executou: false, motivo: "sem_eventos_hoje", pedidos_gerados: 0, skus_incluidos: 0, economia_estimada: 0 },
    ]);
    expect(r).toEqual({ tipo: "nao_executou", motivo: "sem_eventos_hoje" });
    expect(descreverMotivo("sem_eventos_hoje")).toMatch(/janela/);
  });

  it("campo numérico ausente vira null (\"—\"), nunca 0", () => {
    const r = lerResultadoCiclo([{ executou: true, motivo: "x" }]);
    expect(r).toEqual({ tipo: "executou", motivo: "x", pedidos: null, skus: null, valor: null });
  });

  it("a forma que a tela antiga esperava (objeto com pedidos_criados/valor_total) é forma_inesperada", () => {
    expect(lerResultadoCiclo({ pedidos_criados: 2, valor_total: 10 })).toEqual({ tipo: "forma_inesperada" });
  });

  it("lista vazia, null e lixo são forma_inesperada", () => {
    expect(lerResultadoCiclo([])).toEqual({ tipo: "forma_inesperada" });
    expect(lerResultadoCiclo(null)).toEqual({ tipo: "forma_inesperada" });
    expect(lerResultadoCiclo("ok")).toEqual({ tipo: "forma_inesperada" });
  });
});
