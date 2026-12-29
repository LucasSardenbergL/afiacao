import { describe, it, expect } from "vitest";
import { render, screen } from "@testing-library/react";
import { ResultadoPorEmpresa } from "../ResultadoPorEmpresa";
import type { FinDRE } from "@/services/financeiroService";

const dre = {
  company: "oben",
  mes: 3,
  receita_liquida: 100000,
  lucro_bruto: 40000,
  resultado_operacional: 20000,
  resultado_liquido: 15000,
  detalhamento: {
    impostos: { ded_icms: 1800 },
    regime_tributario: "presumido",
  },
} as unknown as FinDRE;

describe("ResultadoPorEmpresa", () => {
  it("mostra placeholder sem DRE", () => {
    render(<ResultadoPorEmpresa dreConsolidado={[]} confiabilidade={[]} />);
    expect(screen.getByText("Sem DRE calculado. Recalcule na aba DRE.")).toBeTruthy();
  });

  it("renderiza linha de DRE com MB, mês, receita e dedução", () => {
    render(<ResultadoPorEmpresa dreConsolidado={[dre]} confiabilidade={[]} />);
    expect(screen.getByText("40.0%")).toBeTruthy(); // margem bruta
    expect(screen.getByText("Mar")).toBeTruthy();
    expect(screen.getByText("R$ 100.0k")).toBeTruthy(); // receita
    expect(screen.getByText("ICMS")).toBeTruthy(); // dedução
  });

  it("teórico do presumido mostra o TOTAL uma vez e rotula o Δ como IRPJ+CSLL", () => {
    const d = { ...dre, detalhamento: { ...(dre as unknown as { detalhamento: object }).detalhamento,
      imposto_teorico: { irpj: 400, csll: 360, pis: 650, cofins: 3000, total: 4410 }, delta_imposto_pct: 0.1 } } as unknown as FinDRE;
    render(<ResultadoPorEmpresa dreConsolidado={[d]} confiabilidade={[]} />);
    const linha = screen.getByText(/Imposto teórico esperado/);
    expect(linha.textContent).toMatch(/4\.410,00/);
    expect(linha.textContent).not.toMatch(/8\.820/);
    expect(linha.textContent).toMatch(/Δ IRPJ\+CSLL 10% vs realizado/);
  });

  it("teórico do simples com DAS desconhecido → indisponível, nunca R$ 0", () => {
    const d = { ...dre, detalhamento: { impostos: {}, regime_tributario: "simples", imposto_teorico: { das: null } } } as unknown as FinDRE;
    render(<ResultadoPorEmpresa dreConsolidado={[d]} confiabilidade={[]} />);
    expect(screen.getByText(/Imposto teórico esperado/).textContent).toMatch(/indisponível/);
  });

  const comDetalhe = (extra: object) =>
    ({ ...dre, detalhamento: { ...(dre as unknown as { detalhamento: object }).detalhamento, ...extra } }) as unknown as FinDRE;

  it("conferência do imposto diz o período da guia e substitui o Δ antigo", () => {
    render(<ResultadoPorEmpresa confiabilidade={[]} dreConsolidado={[comDetalhe({
      imposto_teorico: { total: 4410 }, delta_imposto_pct: -1,
      conferencia_imposto: { imposto: "IRPJ+CSLL", periodo: "2º trimestre de 2026", esperado: 24289, lancado: 0, delta_pct: -1, situacao: "nada_lancado" },
    })]} />);
    const linha = screen.getByText(/2º trimestre de 2026/);
    expect(linha.textContent).toMatch(/0,00 no Omie, esperado R\$\s*24\.289,00/);
    expect(linha.className).toContain("text-status-warning");
    expect(screen.getByText(/Imposto teórico esperado/).textContent).not.toMatch(/Δ/);
  });

  it("entradas sem título aparecem com valor e quantidade; sem o balde, nada aparece", () => {
    const { unmount } = render(<ResultadoPorEmpresa confiabilidade={[]} dreConsolidado={[comDetalhe({ extrato: { receita_sem_titulo: { qtd: 84, valor: 68038.39 } } })]} />);
    expect(screen.getByText(/origem a confirmar/).textContent).toMatch(/68\.038,39 em 84 entrada/);
    unmount();
    render(<ResultadoPorEmpresa confiabilidade={[]} dreConsolidado={[comDetalhe({ extrato: {} })]} />);
    expect(screen.queryByText(/origem a confirmar/)).toBeNull();
  });
});
