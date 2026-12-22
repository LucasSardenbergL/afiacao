import { describe, it, expect } from "vitest";
import { explicarVazio } from "../diagnostico-vazio";

describe("explicarVazio — a tela vazia diz POR QUE", () => {
  it("leitura do diagnóstico falhou (null) → texto genérico, sem afirmar nada sobre o mundo", () => {
    const e = explicarVazio(null);
    expect(e.descricao).toMatch(/^Não há promoções ou aumentos ativos/);
    expect(e.acoes.map((a) => a.aba)).toEqual(["promocoes", "aumentos"]);
  });

  it("o caso de prod (2026-12): campanhas vencidas + 0 aumentos → os dois motivos e as duas ações", () => {
    const e = explicarVazio({ promocoesVigentes: 0, promocoesFuturas: 0, ultimaPromocaoFim: "2026-06-30", aumentosAtivos: 0 });
    expect(e.descricao).toBe(
      "Nenhuma promoção vigente (a última terminou em 30/06/2026) e nenhum aumento de fornecedor anunciado — sem isso o motor não tem desconto nem aumento para capturar.",
    );
    expect(e.acoes).toEqual([
      { rotulo: "Cadastrar promoção", aba: "promocoes" },
      { rotulo: "Registrar aumento", aba: "aumentos" },
    ]);
  });

  it("nenhuma campanha cadastrada e 1 futura", () => {
    const e = explicarVazio({ promocoesVigentes: 0, promocoesFuturas: 1, ultimaPromocaoFim: null, aumentosAtivos: 2 });
    expect(e.descricao).toMatch(/^Nenhuma promoção vigente \(nenhuma campanha cadastrada\); 1 campanha começa em breve — /);
    expect(e.acoes).toEqual([{ rotulo: "Cadastrar promoção", aba: "promocoes" }]);
  });

  it("só falta aumento", () => {
    const e = explicarVazio({ promocoesVigentes: 3, promocoesFuturas: 0, ultimaPromocaoFim: "2026-12-30", aumentosAtivos: 0 });
    expect(e.descricao).toMatch(/^Nenhum aumento de fornecedor anunciado — /);
    expect(e.acoes).toEqual([{ rotulo: "Registrar aumento", aba: "aumentos" }]);
  });

  it("há insumo mas nada virou oportunidade → aponta o vínculo item→SKU", () => {
    const e = explicarVazio({ promocoesVigentes: 2, promocoesFuturas: 0, ultimaPromocaoFim: "2026-12-30", aumentosAtivos: 1 });
    expect(e.titulo).toBe("Nenhum SKU afetado hoje");
    expect(e.descricao).toMatch(/vínculo dos itens/);
  });
});
