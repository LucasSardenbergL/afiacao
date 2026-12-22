import { describe, it, expect, vi, beforeEach } from "vitest";
import { fireEvent, render, screen, waitFor } from "@testing-library/react";
import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { MemoryRouter, Route, Routes } from "react-router-dom";

/**
 * Encerrar uma campanha / expirar um aumento no DETALHE volta para a lista. A tela saía sem invalidar
 * nada: por até 60s a lista e os KPIs do Mercado seguiam mostrando o estado anterior.
 */
vi.mock("@/integrations/supabase/client", async () => ({
  supabase: (await import("@/components/reposicao/mercado/__tests__/postgrest-falso")).supabaseFalso,
}));
vi.mock("@/contexts/AuthContext", () => ({ useAuth: () => ({ user: { email: "teste@example.com" } }) }));
vi.mock("sonner", () => ({ toast: { success: vi.fn(), error: vi.fn(), info: vi.fn() } }));

import { banco, zerarBanco } from "@/components/reposicao/mercado/__tests__/postgrest-falso";
import AdminReposicaoAumentoDetail from "../AdminReposicaoAumentoDetail";
import AdminReposicaoPromocaoDetail from "../AdminReposicaoPromocaoDetail";

const NUMEROS = [["mercado-promocoes-vigentes", "OBEN"], ["oportunidades-hoje", "OBEN"], ["promocao-campanhas"], ["aumentos"]];

function abrir(rota: string) {
  const qc = new QueryClient({ defaultOptions: { queries: { retry: false } } });
  for (const k of NUMEROS) qc.setQueryData(k, 1);
  render(
    <QueryClientProvider client={qc}>
      <MemoryRouter initialEntries={[rota]}>
        <Routes>
          <Route path="/admin/reposicao/promocoes/:id" element={<AdminReposicaoPromocaoDetail />} />
          <Route path="/admin/reposicao/aumentos/:id" element={<AdminReposicaoAumentoDetail />} />
          <Route path="*" element={<div>LISTA</div>} />
        </Routes>
      </MemoryRouter>
    </QueryClientProvider>,
  );
  return () => NUMEROS.map((k) => qc.getQueryState(k)?.isInvalidated);
}

beforeEach(() => {
  zerarBanco();
  banco.linhas = {
    promocao_campanha: [{ id: 7, nome: "Campanha", empresa: "OBEN", estado: "ativa", tipo_origem: "fornecedor_impoe", data_inicio: "2026-12-01", data_fim: "2026-12-31" }],
    fornecedor_aumento_anunciado: [{ id: 7, nome: "Aumento", empresa: "OBEN", estado: "vigente", fornecedor_nome: "X", data_vigencia: "2026-12-01" }],
  };
});

describe("detalhe → números do Mercado", () => {
  it.each([
    ["encerrar campanha", "/admin/reposicao/promocoes/7", /Encerrar agora/],
    ["expirar aumento", "/admin/reposicao/aumentos/7", /Marcar como expirado/],
  ])("%s invalida KPIs, oportunidades e listas antes de sair", async (_n, rota, botao) => {
    const invalidadas = abrir(rota);
    const b = await screen.findByRole("button", { name: botao });
    expect(invalidadas()).toEqual([false, false, false, false]);
    fireEvent.click(b);
    expect(await screen.findByText("LISTA")).toBeTruthy();
    await waitFor(() => expect(invalidadas()).toEqual([true, true, true, true]));
  });
});
