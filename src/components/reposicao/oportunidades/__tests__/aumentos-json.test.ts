import { describe, it, expect } from "vitest";
import { aumentosDe } from "../types";

// Forma REAL de v_oportunidade_economica_hoje.aumentos_json (prod, 2026-12): jsonb_agg de
// aumentos_detalhes, que já é jsonb_agg(jsonb_build_object('aumento_id','categoria','perc','vigencia')).
const DA_VIEW = [
  [{ aumento_id: 11, categoria: "SELADORES", perc: 6.5, vigencia: "2027-01-10" }],
  [
    { aumento_id: 12, categoria: "VERNIZES", perc: 4, vigencia: "2027-02-01" },
    { aumento_id: 12, categoria: "TINGIDORES", perc: 5, vigencia: "2027-02-01" },
  ],
];

describe("aumentosDe — aumentos_json aninhado da view", () => {
  it("achata um nível e lê perc/vigencia como aumento_perc/data_vigencia", () => {
    expect(aumentosDe(DA_VIEW, "SKU 1")).toEqual([
      { aumento_id: 11, aumento_nome: undefined, categoria: "SELADORES", aumento_perc: 6.5, data_vigencia: "2027-01-10" },
      { aumento_id: 12, aumento_nome: undefined, categoria: "VERNIZES", aumento_perc: 4, data_vigencia: "2027-02-01" },
      { aumento_id: 12, aumento_nome: undefined, categoria: "TINGIDORES", aumento_perc: 5, data_vigencia: "2027-02-01" },
    ]);
  });

  it("forma plana antiga (aumento_perc/data_vigencia) continua aceita", () => {
    expect(aumentosDe([{ aumento_id: 3, aumento_perc: 2, data_vigencia: "2027-03-01" }], "SKU 2")).toEqual([
      { aumento_id: 3, aumento_nome: undefined, categoria: undefined, aumento_perc: 2, data_vigencia: "2027-03-01" },
    ]);
  });

  it("null segue null (sem aumento)", () => {
    expect(aumentosDe(null, "SKU 3")).toBeNull();
  });

  it("elemento sem aumento_id numérico continua LANÇANDO (forma desconhecida ≠ sem aumento)", () => {
    expect(() => aumentosDe([[{ categoria: "X", perc: 1 }]], "SKU 4")).toThrow(/sem aumento_id numérico/);
    expect(() => aumentosDe({ aumento_id: 1 }, "SKU 5")).toThrow(/não é lista/);
  });
});
