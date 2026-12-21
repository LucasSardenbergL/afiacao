import { describe, it, expect, vi } from "vitest";
import { render, screen, fireEvent } from "@testing-library/react";
import { GerarCicloDialog } from "../GerarCicloDialog";

function noop() { /* */ }

describe("GerarCicloDialog", () => {
  it("fechado → não renderiza", () => {
    render(<GerarCicloDialog open={false} onOpenChange={noop} oportunidadesCount={5} totalEconomia={1000} executando={false} onConfirm={noop} />);
    expect(screen.queryByText("Gerar ciclo de oportunidade do dia")).toBeNull();
  });

  it("aberto → título, contagem, economia; Confirmar dispara onConfirm", () => {
    const onConfirm = vi.fn();
    render(<GerarCicloDialog open onOpenChange={noop} oportunidadesCount={5} totalEconomia={1000} executando={false} onConfirm={onConfirm} />);
    expect(screen.getByText("Gerar ciclo de oportunidade do dia")).toBeTruthy();
    expect(screen.getByText(/5 SKUs/)).toBeTruthy();
    expect(screen.getByText(/1\.000,00/)).toBeTruthy();
    fireEvent.click(screen.getByRole("button", { name: /Confirmar e gerar/ }));
    expect(onConfirm).toHaveBeenCalled();
  });

  it("economia PARCIAL: a confirmação diz que é parcial e quantos ficaram fora", () => {
    render(<GerarCicloDialog open onOpenChange={noop} oportunidadesCount={10} totalEconomia={700} economiaSemEstimativa={3} executando={false} onConfirm={noop} />);
    expect(screen.getByText(/estimada parcial/)).toBeTruthy();
    expect(screen.getByTestId("ciclo-economia-parcial").textContent).toMatch(/3 SKUs sem estimativa/);
  });

  it("NENHUMA estimativa: conta os SKUs, não imprime R$ 0 nem diz que a lista falhou", () => {
    render(<GerarCicloDialog open onOpenChange={noop} oportunidadesCount={4} totalEconomia={null} economiaSemEstimativa={4} executando={false} onConfirm={noop} />);
    expect(screen.getByText(/4 SKUs/)).toBeTruthy();
    expect(screen.getByTestId("ciclo-sem-estimativa")).toBeTruthy();
    expect(screen.queryByText(/R\$/)).toBeNull();
    expect(screen.queryByText(/não pôde ser carregada/)).toBeNull();
  });

  it("CONTROLE: tudo conhecido → 'total estimada', sem aviso de parcial", () => {
    render(<GerarCicloDialog open onOpenChange={noop} oportunidadesCount={5} totalEconomia={1000} executando={false} onConfirm={noop} />);
    expect(screen.getByText(/total estimada/)).toBeTruthy();
    expect(screen.queryByTestId("ciclo-economia-parcial")).toBeNull();
  });

  it("singular: '1 SKU' e '1 SKU sem estimativa ficou fora'", () => {
    render(<GerarCicloDialog open onOpenChange={noop} oportunidadesCount={1} totalEconomia={null} economiaSemEstimativa={1} executando={false} onConfirm={noop} />);
    expect(screen.getByText("1 SKU")).toBeTruthy();
    expect(screen.getByTestId("ciclo-sem-estimativa").textContent).toMatch(/^Ele não tem economia estimada$/);
  });
  it("parcial no singular: 'ficou fora da soma'", () => {
    render(<GerarCicloDialog open onOpenChange={noop} oportunidadesCount={3} totalEconomia={70} economiaSemEstimativa={1} executando={false} onConfirm={noop} />);
    expect(screen.getByTestId("ciclo-economia-parcial").textContent).toMatch(/1 SKU sem estimativa ficou fora da soma/);
  });
});
