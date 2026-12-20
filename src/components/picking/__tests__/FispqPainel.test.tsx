import { describe, it, expect, vi, beforeEach } from "vitest";
import { render, screen } from "@testing-library/react";
import { QueryClient, QueryClientProvider } from "@tanstack/react-query";

// FispqPainel (I1): os três desfechos nunca se confundem — com FISPQ (link do PDF), sem FISPQ
// cadastrada (aviso claro, sem link) e falha de leitura ("não consegui verificar", NÃO "sem FISPQ").
// E o sensor de uso dispara com o resultado.

const track = vi.fn();
const consultar = vi.fn();
const link = vi.fn();
vi.mock("@/lib/analytics", () => ({ track: (...a: unknown[]) => track(...a) }));
vi.mock("@/lib/picking/fispq", async (orig) => {
  const real = await orig<typeof import("@/lib/picking/fispq")>();
  return {
    ...real,
    consultarFispq: (...a: unknown[]) => consultar(...a),
    linkAssinadoFispq: (...a: unknown[]) => link(...a),
  };
});

import { FispqPainel } from "../FispqPainel";

function montar() {
  const qc = new QueryClient({ defaultOptions: { queries: { retry: false, gcTime: 0 } } });
  return render(
    <QueryClientProvider client={qc}>
      <FispqPainel conta="colacor" omieCodigoProduto={101} origem="qr" />
    </QueryClientProvider>,
  );
}

const produto = { codigo: "FO20.6827.00GL", descricao: "VERNIZ GL", ativo: true };

describe("FispqPainel", () => {
  beforeEach(() => {
    track.mockReset();
    consultar.mockReset();
    link.mockReset();
  });

  it("com FISPQ: mostra revisão e o link do PDF assinado", async () => {
    consultar.mockResolvedValue({
      tipo: "com_fispq",
      produto,
      fispq: { id: "d1", vinculoId: "v1", arquivoPath: "fispq/x.pdf", produtoNome: "Verniz FO20", fabricante: "Sayerlack", revisaoEm: "2026-01-10" },
    });
    link.mockResolvedValue("https://assinado.exemplo/x.pdf?token=t");
    montar();
    const a = await screen.findByRole("link", { name: "Abrir FISPQ (PDF)" });
    expect(a.getAttribute("href")).toBe("https://assinado.exemplo/x.pdf?token=t");
    expect(screen.getByText(/Revisão de 10\/01\/2026/)).toBeTruthy();
    expect(consultar).toHaveBeenCalledWith("colacor", 101, "qr");
    expect(link).toHaveBeenCalledWith("fispq/x.pdf");
    expect(track).toHaveBeenCalledWith("fispq.consultada", { origem: "qr", resultado: "com_fispq", conta: "colacor" });
  });

  it("sem FISPQ: aviso claro e nenhum link", async () => {
    consultar.mockResolvedValue({ tipo: "sem_fispq", produto });
    montar();
    expect(await screen.findByText("Nenhuma FISPQ cadastrada para este produto.")).toBeTruthy();
    expect(screen.queryByRole("link", { name: /Abrir FISPQ/ })).toBeNull();
    expect(link).not.toHaveBeenCalled();
    expect(track).toHaveBeenCalledWith("fispq.consultada", { origem: "qr", resultado: "sem_fispq", conta: "colacor" });
  });

  it("falha de leitura NÃO vira 'sem FISPQ'", async () => {
    consultar.mockRejectedValue(new Error("permission denied"));
    montar();
    expect(await screen.findByText("Não consegui verificar a FISPQ deste produto.")).toBeTruthy();
    expect(screen.queryByText("Nenhuma FISPQ cadastrada para este produto.")).toBeNull();
    expect(track).not.toHaveBeenCalled();
  });

  it("SKU inexistente: diz que o produto não foi encontrado", async () => {
    consultar.mockResolvedValue({ tipo: "sku_inexistente" });
    montar();
    expect(await screen.findByText("Produto não encontrado")).toBeTruthy();
  });
});
