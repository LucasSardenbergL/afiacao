import { describe, expect, it } from "vitest";
import {
  PARA_STATUS_AUDITORIA,
  faltaResolvida,
  linhaAuditoriaDeEvento,
  linhaAuditoriaDeLeitura,
  mesclarDuasFontes,
  movimentoDeEvento,
  movimentoDeLeitura,
  cursorInicial,
  type EventoV2,
  type LeituraV2,
} from "@/lib/picking/auditoria-movimentacoes";

function ev(p: Partial<EventoV2>): EventoV2 {
  return {
    id: "e1",
    tarefa_id: "t1",
    linha_id: null,
    tipo: "criada",
    de_status: null,
    para_status: "aguardando",
    operador_id: null,
    detalhe: {},
    criado_em: "2026-12-13T10:00:00+00:00",
    ...p,
  };
}

function le(p: Partial<LeituraV2>): LeituraV2 {
  return {
    id: "l1",
    tarefa_id: "t1",
    linha_id: "ln1",
    tipo: "bipe",
    codigo_lido: "789",
    unidades: 1,
    operador_id: "op1",
    aceita: true,
    motivo_rejeicao: null,
    recebido_em: "2026-12-13T10:00:00+00:00",
    ...p,
  };
}

describe("linhaAuditoriaDeEvento", () => {
  it("falta aceita vira linha de auditoria com faltante e observação", () => {
    const l = linhaAuditoriaDeEvento(
      ev({
        tipo: "falta",
        linha_id: "ln1",
        de_status: "em_separacao",
        para_status: "aguardando_ajuste",
        operador_id: "op1",
        detalhe: { resultado: { ok: true, faltante: 3, codigo_item: 9 }, observacao: " sem no endereço " },
      }),
    );
    expect(l).toMatchObject({ categoria: "falta", quantidade: 3, detalhe: "sem no endereço", linha_id: "ln1" });
  });

  it("falta RECUSADA (resultado.ok=false, para_status NULL) não é fato de auditoria", () => {
    const recusada = ev({
      tipo: "falta",
      de_status: "em_separacao",
      para_status: null,
      detalhe: { resultado: { ok: false, motivo: "linha_completa" } },
    });
    expect(linhaAuditoriaDeEvento(recusada)).toBeNull();
    // mesmo que o status de destino viesse preenchido, sem ok=true não há falta
    expect(linhaAuditoriaDeEvento({ ...recusada, para_status: "aguardando_ajuste" })).toBeNull();
  });

  it("faltante ausente fica null (ausente ≠ zero)", () => {
    const l = linhaAuditoriaDeEvento(
      ev({ tipo: "falta", para_status: "aguardando_ajuste", detalhe: { resultado: { ok: true } } }),
    );
    expect(l?.quantidade).toBeNull();
  });

  it("revisão do Omie em tarefa já pega = suspensão; revisão de tarefa na fila não é auditoria", () => {
    expect(
      linhaAuditoriaDeEvento(ev({ tipo: "linha_revisada", de_status: "em_separacao", para_status: "suspensa_alteracao" }))?.categoria,
    ).toBe("suspensao_omie");
    expect(
      linhaAuditoriaDeEvento(ev({ tipo: "recuperada", de_status: "interrompida_externa", para_status: "suspensa_alteracao" }))?.categoria,
    ).toBe("suspensao_omie");
    expect(linhaAuditoriaDeEvento(ev({ tipo: "linha_revisada", de_status: "aguardando", para_status: "aguardando" }))).toBeNull();
  });

  it("bloqueio: na entrada da fila (criada) e na revisão (bloqueada_dado), com o motivo", () => {
    expect(
      linhaAuditoriaDeEvento(ev({ tipo: "criada", para_status: "bloqueado_dado", detalhe: { motivo: "sem_itens" } })),
    ).toMatchObject({ categoria: "bloqueio", detalhe: "sem_itens" });
    expect(
      linhaAuditoriaDeEvento(ev({ tipo: "bloqueada_dado", de_status: "aguardando", para_status: "bloqueado_dado" }))?.categoria,
    ).toBe("bloqueio");
    // desbloqueio (bloqueado_dado → aguardando) não é ocorrência
    expect(linhaAuditoriaDeEvento(ev({ tipo: "linha_revisada", de_status: "bloqueado_dado", para_status: "aguardando" }))).toBeNull();
  });

  it("interrupção externa é auditoria; fluxo normal não", () => {
    expect(
      linhaAuditoriaDeEvento(ev({ tipo: "interrompida_externa", de_status: "em_separacao", para_status: "interrompida_externa" }))
        ?.categoria,
    ).toBe("interrompida_externa");
    for (const tipo of ["criada", "pegar", "retomar", "concluir", "saiu_da_etapa"]) {
      expect(linhaAuditoriaDeEvento(ev({ tipo, para_status: tipo === "concluir" ? "separado" : "aguardando" }))).toBeNull();
    }
  });

  it("toda categoria por evento sai de um para_status do filtro server-side", () => {
    const amostras = [
      ev({ tipo: "falta", para_status: "aguardando_ajuste", detalhe: { resultado: { ok: true } } }),
      ev({ tipo: "linha_revisada", para_status: "suspensa_alteracao" }),
      ev({ tipo: "interrompida_externa", para_status: "interrompida_externa" }),
      ev({ tipo: "bloqueada_dado", para_status: "bloqueado_dado" }),
    ];
    for (const a of amostras) {
      expect(linhaAuditoriaDeEvento(a)).not.toBeNull();
      expect(PARA_STATUS_AUDITORIA).toContain(a.para_status);
    }
  });
});

describe("linhaAuditoriaDeLeitura", () => {
  it("estorno aceito vira linha com quantidade em módulo", () => {
    expect(linhaAuditoriaDeLeitura(le({ tipo: "estorno", unidades: -2 }))).toMatchObject({ categoria: "estorno", quantidade: 2 });
  });
  it("bipe e estorno rejeitado não entram", () => {
    expect(linhaAuditoriaDeLeitura(le({ tipo: "bipe" }))).toBeNull();
    expect(linhaAuditoriaDeLeitura(le({ tipo: "estorno", unidades: null, aceita: false, motivo_rejeicao: "x" }))).toBeNull();
  });
});

describe("movimentos", () => {
  it("comando recusado aparece marcado, com o motivo", () => {
    const m = movimentoDeEvento(ev({ tipo: "pegar", para_status: null, operador_id: "op", detalhe: { resultado: { ok: false, motivo: "tarefa_ocupada" } } }));
    expect(m).toMatchObject({ recusado: true, motivo: "tarefa_ocupada", rotulo: "Pegou para separar" });
  });
  it("evento de coleta (sem resultado) não é recusado; tipo desconhecido aparece cru", () => {
    expect(movimentoDeEvento(ev({})).recusado).toBe(false);
    expect(movimentoDeEvento(ev({ tipo: "novo_tipo" })).rotulo).toBe("evento novo_tipo");
  });
  it("leitura rejeitada aparece marcada", () => {
    expect(movimentoDeLeitura(le({ aceita: false, unidades: null, motivo_rejeicao: "revisao_antiga" }))).toMatchObject({
      recusado: true,
      motivo: "revisao_antiga",
      fonte: "leitura",
    });
  });
});

describe("faltaResolvida", () => {
  it("resolvida quando a tarefa saiu de aguardando_ajuste; desconhecida fica null", () => {
    expect(faltaResolvida("aguardando_ajuste")).toBe(false);
    expect(faltaResolvida("separado")).toBe(true);
    expect(faltaResolvida(null)).toBeNull();
  });
});

describe("mesclarDuasFontes", () => {
  const q = (x: { t: string }) => x.t;
  const lista = (...ts: string[]) => ts.map((t) => ({ t }));

  it("intercala por data DESC, para no tamanho e avança cada cursor pelo que consumiu", () => {
    const a = lista("09", "07", "05");
    const b = lista("08", "06", "04");
    const p = mesclarDuasFontes(a, b, { a: 0, b: 0 }, 3, q, q);
    expect(p.itens.map((i) => i.item.t)).toEqual(["09", "08", "07"]);
    expect(p.proximo).toEqual({ a: 2, b: 1 });
  });

  it("fontes curtas (acabaram no servidor) e totalmente consumidas → fim", () => {
    const p = mesclarDuasFontes(lista("09"), lista("08"), { a: 0, b: 0 }, 3, q, q);
    expect(p.itens).toHaveLength(2);
    expect(p.proximo).toBeUndefined();
  });

  it("fonte cheia sem sobra ainda pode ter mais no servidor", () => {
    const p = mesclarDuasFontes(lista("09", "08"), lista(), { a: 4, b: 0 }, 2, q, q);
    expect(p.proximo).toEqual({ a: 6, b: 0 });
  });

  it("fonte fora do filtro (null) fica null e não segura a paginação", () => {
    const p = mesclarDuasFontes(lista("09"), null, { a: 0, b: null }, 3, q, q);
    expect(p.proximo).toBeUndefined();
    const p2 = mesclarDuasFontes(lista("09", "08"), null, { a: 0, b: null }, 2, q, q);
    expect(p2.proximo).toEqual({ a: 2, b: null });
  });

  it("paginar até o fim entrega tudo, sem repetir nem perder", () => {
    const a = lista("10", "08", "06", "04", "02");
    const b = lista("09", "07", "05", "03", "01", "00");
    let cursor: { a: number | null; b: number | null } | undefined = { a: 0, b: 0 };
    const visto: string[] = [];
    while (cursor) {
      const c: { a: number | null; b: number | null } = cursor;
      const pa = a.slice(c.a ?? 0, (c.a ?? 0) + 3);
      const pb = b.slice(c.b ?? 0, (c.b ?? 0) + 3);
      const p = mesclarDuasFontes(pa, pb, c, 3, q, q);
      visto.push(...p.itens.map((i) => i.item.t));
      cursor = p.proximo;
    }
    expect(visto).toEqual(["10", "09", "08", "07", "06", "05", "04", "03", "02", "01", "00"]);
  });
});

describe("cursorInicial (filtros)", () => {
  it("fonte e tipo decidem quais tabelas são lidas", () => {
    expect(cursorInicial({ fonte: "todas", tipo: "" })).toEqual({ a: 0, b: 0 });
    expect(cursorInicial({ fonte: "eventos", tipo: "" })).toEqual({ a: 0, b: null });
    expect(cursorInicial({ fonte: "leituras", tipo: "" })).toEqual({ a: null, b: 0 });
    expect(cursorInicial({ fonte: "todas", tipo: "estorno" })).toEqual({ a: null, b: 0 });
    expect(cursorInicial({ fonte: "todas", tipo: "falta" })).toEqual({ a: 0, b: null });
  });
});
