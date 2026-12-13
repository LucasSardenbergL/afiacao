import { describe, expect, it } from "vitest";
import { coortesDeAdocao, type EventoAdocao, type TarefaAdocao } from "../adocao-coorte";

// Datas ao meio-dia local: a semana é seg–dom no fuso de quem vê; meio-dia não cruza a borda.
const SEG = "2026-12-07T12:00:00";
const QUA = "2026-12-09T12:00:00";
const SEG_SEGUINTE = "2026-12-14T12:00:00";

const criada = (tarefa_id: string, criado_em = SEG): EventoAdocao => ({ tarefa_id, tipo: "criada", para_status: "aguardando", criado_em });
const concluir = (tarefa_id: string, para_status = "separado"): EventoAdocao => ({ tarefa_id, tipo: "concluir", para_status, criado_em: QUA });
const tarefa = (id: string, extra: Partial<TarefaAdocao> = {}): TarefaAdocao => ({
  id,
  status: "aguardando",
  ausente_rodadas: 0,
  incluido_em: "2026-12-06T12:00:00",
  ...extra,
});

describe("coortesDeAdocao — sensor B2", () => {
  it("conta TAREFAS distintas que concluíram com sucesso (concluir repetido conta 1)", () => {
    const [c] = coortesDeAdocao(
      [criada("a"), criada("b"), concluir("a"), concluir("a"), concluir("b", "em_separacao")],
      [tarefa("a", { status: "separado" }), tarefa("b", { status: "em_separacao" })],
    );
    expect(c).toMatchObject({ semana: "2026-12-07", admitidas: 2, concluidas: 1, denominador: 2, taxa: 0.5 });
  });

  it("ausentes ≥2× e bloqueadas por dado SEM concluir saem do denominador e aparecem à parte", () => {
    const [c] = coortesDeAdocao(
      [criada("a"), criada("b"), criada("c")],
      [tarefa("a"), tarefa("b", { ausente_rodadas: 2 }), tarefa("c", { status: "bloqueado_dado" })],
    );
    expect(c).toMatchObject({ admitidas: 3, denominador: 1, ausentesBloqueadas: 1, bloqueadasDado: 1, concluidas: 0, taxa: 0 });
  });

  it("concluída que depois ficou ausente segue contando como desfecho", () => {
    const [c] = coortesDeAdocao([criada("a"), concluir("a")], [tarefa("a", { ausente_rodadas: 2, status: "separado" })]);
    expect(c).toMatchObject({ concluidas: 1, denominador: 1, ausentesBloqueadas: 0, taxa: 1 });
  });

  it("corte de 30 dias: incluída no Omie >30 d antes da criação fica fora do denominador", () => {
    const [c] = coortesDeAdocao([criada("a"), criada("b")], [tarefa("a"), tarefa("b", { incluido_em: "2026-10-01T12:00:00" })]);
    expect(c).toMatchObject({ admitidas: 2, denominador: 1, foraDoCorte: 1 });
  });

  it("denominador 0 → taxa null ('—'), nunca 0%", () => {
    const [c] = coortesDeAdocao([criada("a")], [tarefa("a", { ausente_rodadas: 2 })]);
    expect(c.denominador).toBe(0);
    expect(c.taxa).toBeNull();
  });

  it("tarefa da coorte sem estado lido → taxa null (não calcula sobre denominador incompleto)", () => {
    const [c] = coortesDeAdocao([criada("a"), criada("b")], [tarefa("a")]);
    expect(c).toMatchObject({ semEstado: 1, denominador: 1, taxa: null });
  });

  it("separa por semana (seg–dom) e ordena da mais recente para a mais antiga", () => {
    const cs = coortesDeAdocao([criada("a", SEG), criada("b", SEG_SEGUINTE)], [tarefa("a"), tarefa("b")]);
    expect(cs.map((c) => c.semana)).toEqual(["2026-12-14", "2026-12-07"]);
  });
});
