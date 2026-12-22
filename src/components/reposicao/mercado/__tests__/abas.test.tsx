import { describe, it, expect, vi, beforeEach } from "vitest";
import { render, screen, fireEvent } from "@testing-library/react";
import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { MemoryRouter, Route, Routes } from "react-router-dom";

/**
 * Onda 2 do Mercado: dentro do Mercado, o estado vazio troca de ABA (não sai da tela) e diz por que
 * está vazio; na rota própria, navega para a rota antiga como antes.
 */
type Resp = { data: unknown; error: { message: string } | null; count: number | null };
let respostas: Record<string, Resp>;

function builder(tabela: string) {
  const q: Record<string, unknown> = {};
  for (const m of ["select", "eq", "in", "lte", "gte", "gt", "order", "limit"]) q[m] = () => q;
  q.then = (ok: (r: Resp) => unknown, ko?: (e: unknown) => unknown) => Promise.resolve(respostas[tabela]).then(ok, ko);
  return q;
}
vi.mock("@/integrations/supabase/client", () => ({ supabase: { from: (t: string) => builder(t) } }));

import { MercadoAbasProvider } from "../abas";
import { EstadoVazio } from "../../oportunidades/components";

function renderVazio(irPara?: (aba: string) => void) {
  const qc = new QueryClient({ defaultOptions: { queries: { retry: false, gcTime: 0 } } });
  const vazio = irPara ? <MercadoAbasProvider irPara={irPara}><EstadoVazio /></MercadoAbasProvider> : <EstadoVazio />;
  return render(
    <QueryClientProvider client={qc}>
      <MemoryRouter initialEntries={["/admin/reposicao/oportunidades"]}>
        <Routes>
          <Route path="/admin/reposicao/oportunidades" element={vazio} />
          <Route path="/admin/reposicao/promocoes" element={<div>ROTA-PROMOCOES</div>} />
        </Routes>
      </MemoryRouter>
    </QueryClientProvider>,
  );
}

beforeEach(() => {
  respostas = {
    promocao_campanha: { data: [{ data_fim: "2026-06-30" }], error: null, count: 0 },
    fornecedor_aumento_anunciado: { data: null, error: null, count: 0 },
  };
});

describe("EstadoVazio + abas do Mercado", () => {
  it("diz o porquê (campanha vencida em 30/06/2026, 0 aumentos) e, embutido, troca de aba", async () => {
    const irPara = vi.fn();
    renderVazio(irPara);
    expect(await screen.findByText(/a última terminou em 30\/06\/2026/)).toBeTruthy();
    fireEvent.click(screen.getByRole("button", { name: "Cadastrar promoção" }));
    expect(irPara).toHaveBeenCalledWith("promocoes");
    expect(screen.queryByText("ROTA-PROMOCOES")).toBeNull();
  });

  it("CONTROLE: fora do Mercado (sem provider), navega para a rota antiga", async () => {
    renderVazio();
    fireEvent.click(await screen.findByRole("button", { name: "Cadastrar promoção" }));
    expect(await screen.findByText("ROTA-PROMOCOES")).toBeTruthy();
  });

  it("diagnóstico falhou → texto genérico, sem afirmar 'nenhuma promoção vigente'", async () => {
    respostas.fornecedor_aumento_anunciado = { data: null, error: { message: "boom" }, count: null };
    renderVazio(vi.fn());
    expect(await screen.findByRole("button", { name: "Ver promoções" })).toBeTruthy();
    expect(screen.queryByText(/Nenhuma promoção vigente/)).toBeNull();
  });
});
