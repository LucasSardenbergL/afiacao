import { describe, expect, it } from "vitest";
import {
  agruparFila,
  classificar,
  contaNaOperacao,
  formatarDuracao,
  kpisDaFila,
} from "../classificacao-fila";
import type { TarefaV2 } from "../borda-rpc";

type T = Pick<TarefaV2, "status" | "ausente_rodadas" | "incluido_em"> & { id: string };
const t = (id: string, status: TarefaV2["status"], ausente_rodadas = 0, incluido_em: string | null = null): T => ({
  id,
  status,
  ausente_rodadas,
  incluido_em,
});

describe("classificar — a mesma regra no desktop e no SeparacaoV2", () => {
  it("ausente 1× segue TRABALHÁVEL (a RPC aceita) e conta na operação", () => {
    expect(classificar(t("a", "aguardando", 1))).toBe("ausente_1x");
    expect(contaNaOperacao("ausente_1x")).toBe(true);
  });

  it("ausente ≥2× é bloqueada qualquer que seja o status (a RPC recusa antes do status)", () => {
    expect(classificar(t("a", "aguardando", 2))).toBe("ausente_bloqueada");
    expect(classificar(t("b", "em_separacao", 3))).toBe("ausente_bloqueada");
    expect(classificar(t("c", "bloqueado_dado", 2))).toBe("ausente_bloqueada");
    expect(contaNaOperacao("ausente_bloqueada")).toBe(false);
  });

  it("suspensa, aguardando ajuste e bloqueado por dado têm classe própria", () => {
    expect(classificar(t("a", "suspensa_alteracao"))).toBe("suspensa");
    expect(classificar(t("b", "aguardando_ajuste", 1))).toBe("aguardando_ajuste");
    expect(classificar(t("c", "bloqueado_dado"))).toBe("bloqueado_dado");
  });

  it("terminais saem da fila", () => {
    expect(classificar(t("a", "separado"))).toBe("fora_da_fila");
    expect(classificar(t("b", "interrompida_externa"))).toBe("fora_da_fila");
  });
});

describe("agruparFila — ausentes ≥2× recolhidas, nunca deletadas", () => {
  it("separa visíveis de recolhidas preservando a ordem e sem perder nenhuma aberta", () => {
    const fila = [t("1", "aguardando", 2), t("2", "aguardando"), t("3", "aguardando", 1), t("4", "em_separacao", 2), t("5", "separado")];
    const g = agruparFila(fila);
    expect(g.visiveis.map((x) => x.id)).toEqual(["2", "3"]);
    expect(g.recolhidas.map((x) => x.id)).toEqual(["1", "4"]);
  });
});

describe("kpisDaFila — ausente ≠ zero", () => {
  const AGORA = Date.parse("2026-12-13T12:00:00Z");

  it("leitura que não aconteceu (null/undefined) → null, nunca zeros", () => {
    expect(kpisDaFila(null, AGORA)).toBeNull();
    expect(kpisDaFila(undefined, AGORA)).toBeNull();
  });

  it("fila lida e vazia → zeros MEDIDOS, mas idade da mais velha é null ('—', não '0 min')", () => {
    expect(kpisDaFila([], AGORA)).toEqual({
      aguardando: 0,
      emSeparacao: 0,
      suspensasBloqueadas: 0,
      foraDaListagem: 0,
      idadeMaisVelhaMs: null,
    });
  });

  it("interrompida_externa (L9) não infla nenhum contador nem a idade, mesmo se chegar à fila", () => {
    const k = kpisDaFila(
      [t("1", "aguardando", 0, "2026-12-13T11:00:00Z"), t("2", "interrompida_externa", 0, "2026-12-01T00:00:00Z")],
      AGORA,
    );
    expect(k).toEqual({ aguardando: 1, emSeparacao: 0, suspensasBloqueadas: 0, foraDaListagem: 0, idadeMaisVelhaMs: 3_600_000 });
  });

  it("ausentes ≥2× ficam FORA dos contadores operacionais e da idade; ausente 1× conta", () => {
    const k = kpisDaFila(
      [
        t("1", "aguardando", 0, "2026-12-13T10:00:00Z"),
        t("2", "aguardando", 1, "2026-12-13T11:00:00Z"),
        t("3", "aguardando", 2, "2026-11-01T00:00:00Z"), // a mais antiga, mas bloqueada
        t("4", "em_separacao", 0, null),
        t("5", "suspensa_alteracao"),
        t("6", "aguardando_ajuste"),
        t("7", "bloqueado_dado"),
      ],
      AGORA,
    );
    expect(k).toEqual({
      aguardando: 2,
      emSeparacao: 1,
      suspensasBloqueadas: 3,
      foraDaListagem: 1,
      idadeMaisVelhaMs: 2 * 3_600_000,
    });
  });
});

describe("formatarDuracao", () => {
  it("null → '—'; minutos, horas e dias", () => {
    expect(formatarDuracao(null)).toBe("—");
    expect(formatarDuracao(undefined)).toBe("—");
    expect(formatarDuracao(5 * 60_000)).toBe("5 min");
    expect(formatarDuracao(125 * 60_000)).toBe("2 h 5 min");
    expect(formatarDuracao(50 * 3_600_000)).toBe("2 d 2 h");
  });
});
