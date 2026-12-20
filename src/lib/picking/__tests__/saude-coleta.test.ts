import { describe, expect, it } from "vitest";
import { saudeDaColeta, slugColeta, type ExecucaoColeta } from "../saude-coleta";

const ex = (iniciado_em: string, status = "sucesso", completa: string | null = "true", aplicada: string | null = "true"): ExecucaoColeta => ({
  status,
  iniciado_em,
  completa,
  aplicada,
});

describe("saudeDaColeta — janela, não a última linha", () => {
  it("leitura que falhou (null) → null, nunca '0 erros'", () => {
    expect(saudeDaColeta(null, null)).toBeNull();
  });

  it("janela vazia → taxa null ('—'), não 0%", () => {
    expect(saudeDaColeta([], null)).toEqual({
      ultimaCompletaEm: null,
      execucoes24h: 0,
      erros24h: 0,
      incompletas24h: 0,
      taxaErro24h: null,
    });
  });

  it("conta erros e sucessos SEM listagem completa; a última completa ignora a incompleta mais nova", () => {
    const s = saudeDaColeta(
      [
        ex("2026-12-12T21:55:00+00:00", "sucesso", "false"),
        ex("2026-12-12T21:49:00+00:00", "erro", null, null),
        ex("2026-12-12T21:40:00+00:00"),
        ex("2026-12-12T21:30:00+00:00", "sucesso", "true", "false"),
      ],
      ex("2026-12-11T10:00:00+00:00"),
    );
    expect(s).toEqual({
      ultimaCompletaEm: "2026-12-12T21:40:00+00:00",
      execucoes24h: 4,
      erros24h: 1,
      incompletas24h: 2,
      taxaErro24h: 0.25,
    });
  });

  it("sem completa na janela usa a última completa anterior", () => {
    const s = saudeDaColeta([ex("2026-12-12T21:55:00+00:00", "erro", null, null)], ex("2026-12-10T08:00:00+00:00"));
    expect(s?.ultimaCompletaEm).toBe("2026-12-10T08:00:00+00:00");
  });

  it("slug do ledger por conta", () => {
    expect(slugColeta("oben")).toBe("picking_fila.sincronizar_oben");
  });
});
