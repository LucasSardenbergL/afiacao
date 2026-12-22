import { describe, it, expect, vi, beforeEach, afterEach } from "vitest";
import { act, fireEvent, render, screen, waitFor, within } from "@testing-library/react";
import { QueryClient, QueryClientProvider, onlineManager } from "@tanstack/react-query";
import { MemoryRouter, Route, Routes, useLocation } from "react-router-dom";

/**
 * Onda 3 do Mercado, com as 4 abas REAIS sobre um PostgREST que aplica filtros:
 *  A. o mesmo número em todo lugar que o mostra; B. filtros na URL, busca com pausa, aba válida.
 */
vi.mock("@/integrations/supabase/client", async () => ({
  supabase: (await import("@/components/reposicao/mercado/__tests__/postgrest-falso")).supabaseFalso,
}));
vi.mock("@/contexts/AuthContext", () => ({ useAuth: () => ({ user: { email: "teste@example.com" } }) }));
vi.mock("sonner", () => ({ toast: { success: vi.fn(), error: vi.fn(), info: vi.fn(), warning: vi.fn() } }));
vi.mock("@/components/execucoes/UltimaExecucao", () => ({ UltimaExecucao: () => null }));
vi.mock("@/components/help/HelpDrawer", () => ({ HelpDrawer: () => null }));
const preCarga = vi.hoisted(() => vi.fn());
vi.mock("@/lib/preload-rota", async (orig) => ({
  ...(await orig<typeof import("@/lib/preload-rota")>()),
  prefetchComponente: preCarga,
}));

import { banco, FALHA, zerarBanco, type Linha } from "@/components/reposicao/mercado/__tests__/postgrest-falso";
import AdminReposicaoMercado from "../AdminReposicaoMercado";

const opp = (sku: number, extra: Linha = {}): Linha => ({
  empresa: "OBEN", sku_codigo_omie: sku, sku_descricao: `Verniz ${sku}`, fornecedor_nome: "SAYERLACK",
  cenario: "promo_flat", desconto_total_perc: 10, desconto_promo_perc: 10, data_limite_acao: "2026-12-30",
  dias_ate_limite: 3, demanda_diaria: 2, qtde_base: 10, qtde_oportunidade: 30, preco_item_eoq: 50,
  economia_bruta_estimada: 500, aumentos_json: null, promo_item_id: sku, ...extra,
});
const campanha = (id: number, nome: string, estado = "ativa", fornecedor_nome = "SAYERLACK"): Linha => ({
  id, nome, estado, fornecedor_nome, empresa: "OBEN", tipo_origem: "fornecedor_impoe",
  data_inicio: new Date().toISOString().slice(0, 10), data_fim: "2099-12-31", extracao_confianca: 0.9,
  criado_em: `2026-01-0${id}`,
});

const Url = () => <output data-testid="url">{useLocation().search}</output>;
const url = () => new URLSearchParams(screen.getByTestId("url").textContent ?? "");

function abrir(search = "") {
  const qc = new QueryClient({ defaultOptions: { queries: { retry: false, gcTime: 0 } } });
  return {
    qc,
    ...render(
      <QueryClientProvider client={qc}>
        <MemoryRouter initialEntries={[`/m${search}`]}>
          <Url />
          <Routes><Route path="/m" element={<AdminReposicaoMercado />} /></Routes>
        </MemoryRouter>
      </QueryClientProvider>,
    ),
  };
}
const valorDoKpi = async (id: string, valor: string) => {
  const card = await screen.findByTestId(id);
  await waitFor(() => expect(within(card).getByText(valor)).toBeTruthy());
};
const lidasDe = (tabela: string) => banco.leituras.filter((l) => l.startsWith(`${tabela}|`));

beforeEach(() => {
  zerarBanco();
  sessionStorage.clear();
  preCarga.mockClear();
});
afterEach(() => {
  onlineManager.setOnline(true);
  vi.unstubAllGlobals();
});

describe("Mercado — uma fonte por número", () => {
  it("KPI de oportunidades = linhas da tabela: conta prazo HOJE e sem prazo, exclui o que a tabela exclui", async () => {
    const linhas = [opp(1), opp(2, { dias_ate_limite: 0 }), opp(3, { dias_ate_limite: null, data_limite_acao: null })];
    banco.linhas = {
      v_otimizador_compras_insumos: linhas,
      v_oportunidade_economica_hoje: [...linhas, opp(4, { sku_descricao: "Verniz 405ML" })],
    };
    abrir();
    expect(await screen.findByText("Verniz 2")).toBeTruthy();
    expect(screen.getAllByText(/^Verniz \d$/)).toHaveLength(3);
    await valorDoKpi("kpi-oportunidades-ativas", "3");
  });

  it("negociação: KPI e banner contam só as novas", async () => {
    banco.linhas.v_sugestao_negociacao_ativa = ["nova", "visualizada", "acao_tomada"].map((status, id) => ({ id, status, empresa: "OBEN" }));
    abrir();
    await valorDoKpi("kpi-negociacoes-sugeridas", "1");
    expect((await screen.findByText(/foi sugerido/)).textContent).toMatch(/^1 SKU/);
  });

  it("acima de 1.000 linhas nada é cortado calado: itens da campanha e lista de oportunidades", async () => {
    banco.linhas = {
      promocao_campanha: [campanha(1, "Grande")],
      promocao_item: Array.from({ length: 1200 }, (_, id) => ({ id, campanha_id: 1 })),
      v_otimizador_compras_insumos: Array.from({ length: 1100 }, (_, i) => opp(i + 1, { economia_bruta_estimada: 0 })),
    };
    const { unmount, qc } = abrir();
    await waitFor(() => expect(qc.getQueryData<unknown[]>(["oportunidades-hoje", "OBEN"])).toHaveLength(1100));
    await valorDoKpi("kpi-oportunidades-ativas", "1100");
    unmount();
    abrir("?tab=promocoes");
    expect(await screen.findByText("1200")).toBeTruthy();
  });
});

describe("Mercado — filtros na URL e abas", () => {
  beforeEach(() => {
    banco.linhas.promocao_campanha = [campanha(1, "Verão"), campanha(2, "Inverno", "rascunho"), campanha(3, "Veraneio")];
  });

  it("F5 mantém o filtro; Limpar filtros volta ao total e preserva a aba e os filtros das outras", async () => {
    abrir("?tab=promocoes&pr_estado=cancelada&op_ordem=sku");
    expect(await screen.findByText("Nenhuma campanha com estes filtros.")).toBeTruthy();
    fireEvent.click(screen.getByRole("button", { name: "Limpar filtros" }));
    expect(await screen.findByText("Verão")).toBeTruthy();
    expect(url().toString()).toBe("tab=promocoes&op_ordem=sku");
  });

  it("trocar de aba preserva os filtros", async () => {
    abrir("?tab=promocoes&pr_estado=rascunho");
    expect(await screen.findByText("Inverno")).toBeTruthy();
    fireEvent.click(screen.getByTestId("kpi-link-aumentos-30d"));
    await waitFor(() => expect(url().get("tab")).toBe("aumentos"));
    expect(url().get("pr_estado")).toBe("rascunho");
  });

  it("tab desconhecido abre Oportunidades", async () => {
    abrir("?tab=xyz");
    expect((await screen.findByRole("tab", { name: "Oportunidades" })).getAttribute("data-state")).toBe("active");
    expect(await screen.findByText("Nenhuma oportunidade ativa")).toBeTruthy();
  });

  it("Oportunidades: o switch desligado sobrevive ao F5 e Limpar filtros traz as linhas", async () => {
    banco.linhas.v_otimizador_compras_insumos = [opp(1, { economia_bruta_estimada: 0 })];
    const { unmount } = abrir("?op_sem_economia=1");
    expect(await screen.findByText("Verniz 1")).toBeTruthy();
    unmount();
    abrir("?op_cenarios=nenhum");
    fireEvent.click(await screen.findByRole("button", { name: "Limpar filtros" }));
    expect(await screen.findByText("Verniz 1")).toBeTruthy();
    expect(url().toString()).toBe("op_sem_economia=1");
  });

  it("pré-carrega as abas no ocioso e ao apontar", async () => {
    let ocioso: () => void = () => {};
    vi.stubGlobal("requestIdleCallback", (f: () => void) => { ocioso = f; return 1; });
    vi.stubGlobal("cancelIdleCallback", () => {});
    const { unmount } = abrir();
    expect(preCarga).not.toHaveBeenCalled();
    fireEvent.pointerEnter(screen.getByRole("tab", { name: "Aumentos" }));
    expect(preCarga).toHaveBeenCalledTimes(1);
    act(() => ocioso());
    // apontar pediu 1; o ocioso pede as 4 (as já pedidas são ignoradas dentro de prefetchComponente)
    expect(preCarga).toHaveBeenCalledTimes(5);
    unmount(); // antes de o afterEach tirar o cancelIdleCallback falso
  });
});

describe("Mercado — busca", () => {
  const CAMPO = "Buscar por nome…";
  beforeEach(() => {
    banco.linhas.promocao_campanha = [campanha(1, "Verão"), campanha(2, "Inverno")];
  });
  /** Com intervalo entre as teclas: no mesmo tick, até pausa ZERO faria uma consulta só. */
  const digitar = async (texto: string) => {
    for (let i = 1; i <= texto.length; i++) {
      if (i > 1) await act(() => new Promise((r) => setTimeout(r, 40)));
      fireEvent.change(screen.getByPlaceholderText(CAMPO), { target: { value: texto.slice(0, i) } });
    }
  };

  it("digitar 4 letras faz UMA consulta, com o termo inteiro, e a lista anterior fica até a resposta", async () => {
    abrir("?tab=promocoes");
    await screen.findByText("Verão");
    await digitar("Inve");
    expect(screen.getByText("Verão")).toBeTruthy();
    await waitFor(() => expect(screen.queryByText("Verão")).toBeNull());
    expect(screen.getByText("Inverno")).toBeTruthy();
    expect(lidasDe("promocao_campanha").filter((l) => l.includes("ilike"))).toEqual([expect.stringContaining("nome.ilike.%Inve%")]);
    expect(url().toString()).toBe("tab=promocoes&pr_busca=Inve");
  });

  it("busca que FALHA avisa e tira a lista anterior", async () => {
    abrir("?tab=promocoes");
    await screen.findByText("Verão");
    banco.forcada.promocao_campanha = FALHA;
    await digitar("Inv");
    expect(await screen.findByTestId("aviso-leitura-campanhas")).toBeTruthy();
    expect(screen.queryByText("Verão")).toBeNull();
  });

  it("sem rede: a lista anterior não passa por resultado da busca", async () => {
    abrir("?tab=promocoes");
    await screen.findByText("Verão");
    act(() => onlineManager.setOnline(false));
    await digitar("Inv");
    expect((await screen.findByTestId("aviso-leitura-campanhas")).getAttribute("data-estado")).toBe("sem-rede");
    expect(screen.queryByText("Verão")).toBeNull();
  });

  it("sair do campo sobe o termo na hora — nada fica pendente para desfazer a troca de aba", async () => {
    abrir("?tab=promocoes");
    await screen.findByText("Verão");
    await digitar("In");
    expect(url().get("pr_busca")).toBeNull();
    fireEvent.blur(screen.getByPlaceholderText(CAMPO));
    expect(url().get("pr_busca")).toBe("In");
  });

  it("Aumentos: mesma pausa e mesma chave própria", async () => {
    banco.linhas.fornecedor_aumento_anunciado = [
      { id: 1, nome: "Reajuste A", empresa: "OBEN", estado: "ativo", fornecedor_nome: "X", data_vigencia: new Date().toISOString().slice(0, 10), criado_em: "2026-01-01" },
    ];
    abrir("?tab=aumentos&pr_busca=zz");
    await screen.findByText("Reajuste A");
    fireEvent.change(screen.getByPlaceholderText(/Buscar/), { target: { value: "nada" } });
    expect(await screen.findByText("Nenhum aumento com estes filtros.")).toBeTruthy();
    expect(url().get("au_busca")).toBe("nada");
    fireEvent.click(screen.getByRole("button", { name: "Limpar filtros" }));
    expect(await screen.findByText("Reajuste A")).toBeTruthy();
    expect(url().toString()).toBe("tab=aumentos&pr_busca=zz");
  });
});
