import { describe, it, expect, vi } from "vitest";
import { render, screen, fireEvent } from "@testing-library/react";
import { KpiCards } from "../KpiCards";
import { somarEconomiaConhecida, somarGanhoLiquido } from "../shared";

function noop() { /* */ }
const PRONTAS = { oportunidades: "pronta", skusAtivos: "pronta", ciclo: "pronta" } as const;

describe("KpiCards", () => {
  it("renderiza economia, contagem e ciclo; clicar no badge dispara onGerarCiclo", () => {
    const onGerarCiclo = vi.fn();
    render(
      <KpiCards
        estados={PRONTAS}
        totalEconomia={1000}
        ganhoLiquidoPotencial={600}
        oportunidadesCount={5}
        totalSkusAtivos={50}
        dataLimiteMaisProxima="2026-01-20"
        diasAteLimite={3}
        cicloHoje={2}
        onGerarCiclo={onGerarCiclo}
      />
    );
    expect(screen.getByText("SKUs com oportunidade")).toBeTruthy();
    expect(screen.getByText("5")).toBeTruthy();
    expect(screen.getByText("de 50 SKUs ativos")).toBeTruthy();
    expect(screen.getByText("Ganho líquido potencial")).toBeTruthy();
    expect(screen.getByText(/600,00/)).toBeTruthy();
    expect(screen.getByText(/1\.000,00/)).toBeTruthy();
    expect(screen.getByText(/em 3 dias/)).toBeTruthy();
    expect(screen.getByText(/2 eventos pedem o ciclo hoje/)).toBeTruthy();
    fireEvent.click(screen.getByText("Gerar ciclo oportunidade"));
    expect(onGerarCiclo).toHaveBeenCalled();
  });

  it("sem data limite e sem ciclo → estados vazios", () => {
    render(
      <KpiCards
        estados={PRONTAS}
        totalEconomia={0}
        ganhoLiquidoPotencial={0}
        oportunidadesCount={0}
        totalSkusAtivos={0}
        dataLimiteMaisProxima={null}
        diasAteLimite={null}
        cicloHoje={0}
        onGerarCiclo={noop}
      />
    );
    expect(screen.getByText("Sem janelas ativas")).toBeTruthy();
    expect(screen.getByText("Sem ciclo hoje")).toBeTruthy();
  });
});

describe("economia: ausente ≠ zero (revisão Fable 2)", () => {
  it("soma só as conhecidas e conta as desconhecidas", () => {
    expect(somarEconomiaConhecida([
      { economia_bruta_estimada: 100 }, { economia_bruta_estimada: null }, { economia_bruta_estimada: 50 },
    ])).toEqual({ totalEconomia: 150, economiaSemEstimativa: 1 });
  });
  it("NENHUMA conhecida → total null, não R$ 0", () => {
    expect(somarEconomiaConhecida([
      { economia_bruta_estimada: null }, { economia_bruta_estimada: undefined },
    ])).toEqual({ totalEconomia: null, economiaSemEstimativa: 2 });
  });
  it("CONTROLE: lista vazia → 0 legítimo (nenhuma oportunidade)", () => {
    expect(somarEconomiaConhecida([])).toEqual({ totalEconomia: 0, economiaSemEstimativa: 0 });
  });

  const base = {
    estados: PRONTAS, ganhoLiquidoPotencial: 0, oportunidadesCount: 3, totalSkusAtivos: 10,
    dataLimiteMaisProxima: null, diasAteLimite: null, cicloHoje: 0, onGerarCiclo: noop,
  };
  it("card: parcial diz 'fora da soma'", () => {
    render(<KpiCards {...base} totalEconomia={150} economiaSemEstimativa={1} />);
    expect(screen.getByTestId("economia-sem-estimativa").textContent).toMatch(/1 SKU sem estimativa — fora da soma/);
  });
  it("card: nenhuma conhecida → sem R$ 0,00 e com o aviso", () => {
    // ganho ≠ 0 para que o único "R$ 0,00" possível fosse o da economia fabricada.
    render(<KpiCards {...base} ganhoLiquidoPotencial={600} totalEconomia={null} economiaSemEstimativa={3} />);
    expect(screen.getByTestId("economia-sem-estimativa").textContent).toMatch(/3 SKUs sem estimativa/);
    expect(screen.queryByText(/R\$\s*0,00/)).toBeNull();
  });
});

describe("ganho líquido e NaN: ausente ≠ zero (revisão Fable 3)", () => {
  const d = (recomendacao: string, beneficio_liquido_rs = 0) => ({ decisao: { recomendacao, beneficio_liquido_rs } });
  it("soma só comprar_mais e conta falta_dado", () => {
    expect(somarGanhoLiquido([d("comprar_mais", 100), d("falta_dado"), d("manter", 999)]))
      .toEqual({ ganhoLiquidoPotencial: 100, ganhoSemDado: 1 });
  });
  it("TODOS em falta_dado → null, não R$ 0", () => {
    expect(somarGanhoLiquido([d("falta_dado"), d("falta_dado")]))
      .toEqual({ ganhoLiquidoPotencial: null, ganhoSemDado: 2 });
  });
  it("CONTROLE: com dado e sem comprar_mais → 0 legítimo", () => {
    expect(somarGanhoLiquido([d("manter", 50)])).toEqual({ ganhoLiquidoPotencial: 0, ganhoSemDado: 0 });
  });
  it("economia não-numérica conta como desconhecida, não envenena a soma", () => {
    expect(somarEconomiaConhecida([
      { economia_bruta_estimada: 10 }, { economia_bruta_estimada: "abc" as unknown as number },
    ])).toEqual({ totalEconomia: 10, economiaSemEstimativa: 1 });
  });
  it("card do ganho avisa os SKUs sem dado (singular certo)", () => {
    render(<KpiCards estados={PRONTAS} totalEconomia={10} ganhoLiquidoPotencial={100} ganhoSemDado={1}
      oportunidadesCount={2} totalSkusAtivos={5} dataLimiteMaisProxima={null} diasAteLimite={null}
      cicloHoje={0} onGerarCiclo={noop} />);
    expect(screen.getByTestId("ganho-sem-dado").textContent).toMatch(/^1 SKU sem dado para decidir — fora da soma$/);
  });
});
