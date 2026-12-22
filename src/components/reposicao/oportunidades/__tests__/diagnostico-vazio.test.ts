import { describe, it, expect } from "vitest";
import { explicarVazio, type DiagnosticoVazio } from "../diagnostico-vazio";

const base: DiagnosticoVazio = {
  promocoesVigentes: 0,
  promocoesFuturas: 0,
  ultimaPromocaoFim: null,
  campanhasTotal: 0,
  campanhasRascunho: 0,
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
    expect(e.descricao).toMatch(/^Nenhuma promoção vigente \(nenhuma campanha cadastrada\) — /);
    expect(e.acoes).toEqual([{ rotulo: "Cadastrar promoção", aba: "promocoes" }]);
  });

  it("só falta aumento", () => {
    const e = explicarVazio(d({ promocoesVigentes: 3, campanhasTotal: 3 }));
    expect(e.descricao).toMatch(/^Nenhum aumento de fornecedor anunciado — /);
    expect(e.acoes).toEqual([{ rotulo: "Registrar aumento", aba: "aumentos" }]);
  });

  it("há insumo mas nada virou oportunidade → aponta o vínculo item→SKU", () => {
    const e = explicarVazio(d({ promocoesVigentes: 2, campanhasTotal: 2, aumentosVigentes: 1, aumentosCadastrados: 1 }));
    expect(e.titulo).toBe("Nenhum SKU afetado hoje");
    expect(e.descricao).toMatch(/vínculo dos itens/);
  });

  it("o caso REAL de prod (2026-12-22): 2 rascunhos → manda revisar, não cadastrar", () => {
    const e = explicarVazio(d({ ultimaPromocaoFim: "2026-06-30", campanhasTotal: 17, campanhasRascunho: 2 }));
    expect(e.descricao).toBe(
      "Nenhuma promoção vigente (a última terminou em 30/06/2026); 2 campanhas em rascunho aguardam ativação e nenhum aumento de fornecedor anunciado — sem isso o motor não tem desconto nem aumento para capturar.",
    );
    expect(e.acoes[0]).toEqual({ rotulo: "Revisar rascunhos", aba: "promocoes" });
  });

  it("só campanha futura (nenhuma terminou): não diz 'nenhuma cadastrada' nem inventa data", () => {
    const e = explicarVazio(d({ promocoesFuturas: 1, campanhasTotal: 1, aumentosVigentes: 1, aumentosCadastrados: 1 }));
    expect(e.descricao).toMatch(/^Nenhuma promoção vigente; 1 campanha começa em breve — /);
  });

  it("aumentos cadastrados fora do recorte do motor → não afirma 'há aumento ativo'", () => {
    const e = explicarVazio(d({ promocoesVigentes: 1, campanhasTotal: 1, aumentosCadastrados: 3 }));
    expect(e.titulo).toBe("Nenhuma oportunidade ativa");
    expect(e.descricao).toMatch(/^Nenhum dos 3 aumentos cadastrados está vigente e confirmado — /);
    expect(e.acoes).toEqual([{ rotulo: "Revisar aumentos", aba: "aumentos" }]);
  });
});
