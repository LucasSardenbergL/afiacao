import { describe, it, expect, vi } from "vitest";
import { render, screen, fireEvent } from "@testing-library/react";
import { TooltipProvider } from "@/components/ui/tooltip";
// O estado vazio tem diagnóstico próprio (query + router) — testado em mercado/__tests__/abas.test.tsx.
vi.mock("../components", async (orig) => ({
  ...(await orig<typeof import("../components")>()),
  EstadoVazio: () => <div data-testid="estado-vazio-stub" />,
}));
import { Sheet, SheetContent } from "@/components/ui/sheet";
import { DrawerConteudo } from "../components";
import { OportunidadesTable } from "../OportunidadesTable";
import type { OportunidadeComDecisao } from "../types";
import type { useNavigate } from "react-router-dom";

const navigate = vi.fn() as unknown as ReturnType<typeof useNavigate>;

const op = {
  empresa: "OBEN",
  sku_codigo_omie: 999,
  sku_descricao: "Verniz Premium",
  fornecedor_nome: "SAYERLACK",
  cenario: "promo_flat",
  desconto_total_perc: 12.5,
  desconto_promo_perc: 10,
  aumento_evitado_perc: 0,
  tem_negociacao_extra: false,
  data_limite_acao: "2026-01-20",
  dias_ate_limite: 3,
  demanda_diaria: 2,
  qtde_base: 10,
  qtde_oportunidade: 30,
  economia_bruta_estimada: 500,
  decisao: {
    empresa: "OBEN",
    sku: "999",
    fornecedor: "SAYERLACK",
    q_base: 10,
    q_candidata: 30,
    q_extra: 20,
    dias_cobertura_extra: 10,
    desconto_rs: 0,
    aumento_evitado_rs: 0,
    ruptura_evitada_rs: 0,
    capital_extra_rs: 0,
    impacto_prazo_rs: 0,
    frete_incremental_rs: 0,
    beneficio_liquido_rs: 0,
    recomendacao: "manter_base",
    escopo: "sku",
    eoq_recalculo_ignorado: true,
    flags: [],
    confianca: { nivel: "media", motivos: [] },
  },
} as unknown as OportunidadeComDecisao;

function noop() { /* */ }
const renderTab = (ui: React.ReactElement) => render(<TooltipProvider>{ui}</TooltipProvider>);

describe("OportunidadesTable", () => {
  it("loading → Carregando…", () => {
    renderTab(<OportunidadesTable semLeitura={null} isLoading totalCount={0} rows={[]} navigate={navigate} onOpenDrawer={noop} onIgnorar={noop} />);
    expect(screen.getByText("Carregando…")).toBeTruthy();
  });

  it("totalCount=0 → estado vazio (sem cabeçalho da tabela)", () => {
    renderTab(<OportunidadesTable semLeitura={null} isLoading={false} totalCount={0} rows={[]} navigate={navigate} onOpenDrawer={noop} onIgnorar={noop} />);
    expect(screen.queryByText("SKU / Descrição")).toBeNull();
    expect(screen.getByTestId("estado-vazio-stub")).toBeTruthy();
  });

  it("filtros sem match → mensagem; com linha → dados e clique abre drawer", () => {
    const onOpenDrawer = vi.fn();
    const { rerender } = renderTab(
      <OportunidadesTable semLeitura={null} isLoading={false} totalCount={1} rows={[]} navigate={navigate} onOpenDrawer={onOpenDrawer} onIgnorar={noop} />
    );
    expect(screen.getByTestId("vazio-por-filtro").textContent).toBe("Os filtros atuais escondem o 1 SKU com oportunidade.");

    rerender(
      <TooltipProvider>
        <OportunidadesTable semLeitura={null} isLoading={false} totalCount={1} rows={[op]} navigate={navigate} onOpenDrawer={onOpenDrawer} onIgnorar={noop} />
      </TooltipProvider>
    );
    expect(screen.getByText("Verniz Premium")).toBeTruthy();
    expect(screen.getByText("999")).toBeTruthy();
    expect(screen.getByText(/500,00/)).toBeTruthy();
    // primeiro botão da linha (ChevronRight) abre o drawer
    const chevronBtn = screen.getAllByRole("button")[0];
    fireEvent.click(chevronBtn);
    expect(onOpenDrawer).toHaveBeenCalledWith(op);
  });

  it("falta_dado → quantidade e ganho líquido saem '—', não '0 → 0' nem R$ 0,00", () => {
    const tabela = (decisao: Partial<OportunidadeComDecisao["decisao"]>) => (
      <OportunidadesTable semLeitura={null} isLoading={false} totalCount={1} navigate={navigate} onOpenDrawer={noop} onIgnorar={noop}
        rows={[{ ...op, decisao: { ...op.decisao, ...decisao } }]} />
    );
    const controle = renderTab(tabela({}));
    expect(controle.container.textContent).toContain("10 → 30");
    expect(controle.container.textContent).toMatch(/R\$\s0,00/);
    controle.unmount();

    const { container } = renderTab(tabela({ recomendacao: "falta_dado", q_base: 0, q_candidata: 0 }));
    expect(container.textContent).toContain("Falta dado");
    expect(container.textContent).not.toContain("0 → 0");
    expect(container.textContent).not.toMatch(/R\$\s0,00/);
  });

  it("detalhe em falta_dado → sem parcelas zeradas; o motivo aparece", () => {
    const painel = (decisao: Partial<OportunidadeComDecisao["decisao"]>) => (
      <Sheet open><SheetContent><DrawerConteudo navigate={navigate} o={{ ...op, decisao: { ...op.decisao, ...decisao } }} /></SheetContent></Sheet>
    );
    const controle = renderTab(painel({}));
    expect(screen.getByText("Net R$")).toBeTruthy();
    expect(screen.getByText("10 → 30")).toBeTruthy();
    controle.unmount();

    renderTab(painel({ recomendacao: "falta_dado", q_base: 0, q_candidata: 0, flags: ["Número inválido em: frete %"] }));
    expect(screen.getByText("Falta dado")).toBeTruthy();
    expect(screen.getByText("Número inválido em: frete %")).toBeTruthy();
    expect(screen.queryByText("Net R$")).toBeNull();
    expect(screen.queryByText("0 → 0")).toBeNull();
  });

  it("vazio POR FILTRO oferece 'Limpar filtros'", () => {
    const onLimparFiltros = vi.fn();
    renderTab(<OportunidadesTable semLeitura={null} isLoading={false} totalCount={3} rows={[]} navigate={navigate} onOpenDrawer={noop} onIgnorar={noop} onLimparFiltros={onLimparFiltros} />);
    expect(screen.getByTestId("vazio-por-filtro").textContent).toBe("Os filtros atuais escondem os 3 SKUs com oportunidade.");
    fireEvent.click(screen.getByRole("button", { name: "Limpar filtros" }));
    expect(onLimparFiltros).toHaveBeenCalled();
  });
});
