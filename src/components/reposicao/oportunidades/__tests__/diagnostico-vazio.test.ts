import { describe, it, expect } from "vitest";
import { explicarVazio, type DiagnosticoVazio } from "../diagnostico-vazio";

const base: DiagnosticoVazio = {
  promocoesVigentes: 0,
  promocoesPrazoVencido: 0,
  promocoesFuturas: 0,
  ultimaPromocaoFim: null,
  campanhasTotal: 0,
  ultimaEncerradaAntes: false,
  campanhasAtivaveis: 0,
  aumentosVigentes: 0,
  aumentosCadastrados: 0,
};
const d = (o: Partial<DiagnosticoVazio>): DiagnosticoVazio => ({ ...base, ...o });

describe("explicarVazio — a tela vazia diz POR QUE", () => {
  it("leitura do diagnóstico falhou (null) → texto genérico, sem afirmar nada sobre o mundo", () => {
    const e = explicarVazio(null);
    expect(e.descricao).toMatch(/^Não há promoções ou aumentos ativos/);
    expect(e.acoes.map((a) => a.aba)).toEqual(["promocoes", "aumentos"]);
  });

  it("o caso de prod (2026-12): campanhas vencidas + 0 aumentos → os dois motivos e as duas ações", () => {
    const e = explicarVazio(d({ ultimaPromocaoFim: "2026-06-30", campanhasTotal: 15 }));
    expect(e.descricao).toBe(
      "Nenhuma promoção vigente (a última terminou em 30/06/2026) e nenhum aumento de fornecedor anunciado — sem isso o motor não tem desconto nem aumento para capturar.",
    );
    expect(e.acoes).toEqual([
      { rotulo: "Cadastrar promoção", aba: "promocoes" },
      { rotulo: "Registrar aumento", aba: "aumentos" },
    ]);
  });

  it("nenhuma campanha cadastrada", () => {
    const e = explicarVazio(d({ aumentosVigentes: 2, aumentosCadastrados: 2 }));
    expect(e.descricao).toMatch(/^Nenhuma promoção vigente \(nenhuma campanha cadastrada\)\. Há 2 aumento/);
    expect(e.acoes).toEqual([{ rotulo: "Cadastrar promoção", aba: "promocoes" }, { rotulo: "Ver aumentos", aba: "aumentos" }]);
  });

  it("só falta aumento", () => {
    const e = explicarVazio(d({ promocoesVigentes: 3, campanhasTotal: 3 }));
    expect(e.descricao).toMatch(/^Nenhum aumento de fornecedor anunciado\. Há 3 promoção/);
    expect(e.acoes).toEqual([{ rotulo: "Registrar aumento", aba: "aumentos" }, { rotulo: "Ver promoções", aba: "promocoes" }]);
  });

  it("há insumo mas nada virou oportunidade → aponta o vínculo item→SKU", () => {
    const e = explicarVazio(d({ promocoesVigentes: 2, campanhasTotal: 2, aumentosVigentes: 1, aumentosCadastrados: 1 }));
    expect(e.titulo).toBe("Nenhum SKU afetado hoje");
    expect(e.descricao).toMatch(/confirmados e vinculados a SKUs/);
  });

  it("campanhas ainda no prazo sem ativar → manda revisar, não cadastrar", () => {
    const e = explicarVazio(d({ ultimaPromocaoFim: "2026-06-30", campanhasTotal: 17, campanhasAtivaveis: 2 }));
    expect(e.descricao).toMatch(/30\/06\/2026\); 2 campanhas ainda no prazo aguardam ativação e nenhum aumento/);
    expect(e.acoes[0]).toEqual({ rotulo: "Revisar campanhas", aba: "promocoes" });
  });

  it("promoção na validade com prazo de pedido vencido: diz isso, não 'nenhuma vigente', e manda revisar", () => {
    const e = explicarVazio(d({ promocoesPrazoVencido: 1, ultimaPromocaoFim: "2026-12-31", ultimaEncerradaAntes: true, campanhasTotal: 1 }));
    expect(e.descricao).toMatch(/^A promoção vigente já passou do prazo de pedido e nenhum aumento/);
    expect(e.descricao).not.toMatch(/encerrada/);
    expect(e.acoes[0]).toEqual({ rotulo: "Revisar campanhas", aba: "promocoes" });
    expect(explicarVazio(d({ promocoesPrazoVencido: 2 })).descricao).toMatch(/^As 2 promoções vigentes já passaram do prazo de pedido/);
  });

  it("uma promoção aberta e outra com prazo vencido: cita as duas, com ou sem aumento", () => {
    const misto = { promocoesVigentes: 1, promocoesPrazoVencido: 1, campanhasTotal: 2 };
    expect(explicarVazio(d(misto)).descricao).toMatch(/Há 1 promoção\(ões\) vigente\(s\) \(e 1 com o prazo de pedido vencido\), mas/);
    expect(explicarVazio(d({ ...misto, aumentosVigentes: 1, aumentosCadastrados: 1 })).descricao).toMatch(/\(e 1 com o prazo de pedido vencido\) e 1 aumento/);
  });

  it("última encerrada à mão antes do prazo: não diz que 'terminou' numa data futura", () => {
    const e = explicarVazio(d({ ultimaPromocaoFim: "2026-12-31", ultimaEncerradaAntes: true, campanhasTotal: 1 }));
    expect(e.descricao).toMatch(/\(a última foi encerrada antes do prazo, 31\/12\/2026\)/);
    expect(e.descricao).not.toMatch(/terminou/);
  });

  it("só falta promoção: não nega o aumento que existe, e aponta o vínculo", () => {
    const e = explicarVazio(d({ aumentosVigentes: 1, aumentosCadastrados: 1 }));
    expect(e.descricao).not.toMatch(/nem aumento/);
    expect(e.descricao).toMatch(/Há 1 aumento\(s\) vigente\(s\), mas nenhum SKU foi afetado/);
    expect(e.acoes.map((a) => a.rotulo)).toEqual(["Cadastrar promoção", "Ver aumentos"]);
  });

  it("só campanha futura (nenhuma terminou): não diz 'nenhuma cadastrada' nem inventa data", () => {
    const e = explicarVazio(d({ promocoesFuturas: 1, campanhasTotal: 1, aumentosVigentes: 1, aumentosCadastrados: 1 }));
    expect(e.descricao).toMatch(/^Nenhuma promoção vigente; 1 campanha começa em breve\. Há 1 aumento/);
  });

  it("aumentos cadastrados fora do recorte do motor → não afirma 'há aumento ativo'", () => {
    const e = explicarVazio(d({ promocoesVigentes: 1, campanhasTotal: 1, aumentosCadastrados: 3 }));
    expect(e.titulo).toBe("Nenhuma oportunidade ativa");
    expect(e.descricao).toMatch(/^Nenhum dos 3 aumentos cadastrados está vigente e confirmado\. Há 1 promoção/);
    expect(e.acoes).toEqual([{ rotulo: "Revisar aumentos", aba: "aumentos" }, { rotulo: "Ver promoções", aba: "promocoes" }]);
  });
});
