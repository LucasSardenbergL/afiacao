// Upload de aumento por imagem (edge promocao-extrair-via-vision) é escrita em compras: só o master.
import { describe, it, expect, vi, beforeEach } from "vitest";
import { act, renderHook } from "@testing-library/react";
import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { MemoryRouter } from "react-router-dom";
import type { ReactNode } from "react";

const auth: { isMaster?: boolean } = { isMaster: true };
vi.mock("@/contexts/AuthContext", () => ({ useAuth: () => auth }));

const invoke = vi.fn();
function chain(): unknown {
  const c: Record<string, unknown> = {};
  for (const m of ["select", "eq", "in", "order", "range", "ilike", "or", "gte", "lte", "not", "limit"]) c[m] = () => c;
  c.then = (ok: (v: unknown) => unknown) => Promise.resolve({ data: [], error: null }).then(ok);
  return c;
}
vi.mock("@/integrations/supabase/client", () => ({
  supabase: { from: () => chain(), functions: { invoke: (...a: unknown[]) => invoke(...a) } },
}));
const toastError = vi.fn();
vi.mock("sonner", () => ({
  toast: { error: (...a: unknown[]) => toastError(...a), success: vi.fn(), info: vi.fn(), warning: vi.fn() },
}));

import { useAumentos } from "../useAumentos";

function wrapper({ children }: { children: ReactNode }) {
  const qc = new QueryClient({ defaultOptions: { queries: { retry: false, gcTime: 0 } } });
  return (
    <QueryClientProvider client={qc}>
      <MemoryRouter>{children}</MemoryRouter>
    </QueryClientProvider>
  );
}
const comArquivo = () => {
  const r = renderHook(() => useAumentos(), { wrapper });
  const pdf = new File(["x"], "aumento.pdf", { type: "application/pdf" });
  act(() => r.result.current.handleFileChange({ target: { files: [pdf] } } as unknown as React.ChangeEvent<HTMLInputElement>));
  return r;
};

beforeEach(() => {
  auth.isMaster = true;
  invoke.mockReset().mockResolvedValue({ data: { aumento_id: 3, extracao: { categorias_extraidas: 2, confianca: 0.9 } }, error: null });
  toastError.mockReset();
});

describe("useAumentos — só o master extrai aumento por imagem", () => {
  it("master: podeEnviar e handleExtrair chama a edge com tipo_documento=aumento", async () => {
    const { result } = comArquivo();
    expect(result.current.podeEnviar).toBe(true);
    await act(async () => { await result.current.handleExtrair(); });
    expect(invoke).toHaveBeenCalledTimes(1);
    expect(invoke.mock.calls[0][0]).toBe("promocao-extrair-via-vision");
    expect((invoke.mock.calls[0][1] as { body: { tipo_documento: string } }).body.tipo_documento).toBe("aumento");
  });

  it("funcionário: podeEnviar=false e handleExtrair NÃO chama a edge; explica em toast", async () => {
    auth.isMaster = false;
    const { result } = comArquivo();
    expect(result.current.podeEnviar).toBe(false);
    await act(async () => { await result.current.handleExtrair(); });
    expect(invoke).not.toHaveBeenCalled();
    expect(String(toastError.mock.calls[0][0])).toContain("Só o master aprova e dispara compras");
  });
});
