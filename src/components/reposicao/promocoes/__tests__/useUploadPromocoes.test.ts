/**
 * @vitest-environment jsdom
 *
 * Exceção ao particionamento por extensão (`projects` em vitest.config.ts): este é um
 * `.ts` — logo, no ambiente `node` por padrão — mas toca DOM. O docblock sobrepõe o
 * project e é local ao arquivo, então não vira ímã de conflito entre worktrees.
 */
import { describe, it, expect, vi, beforeEach } from "vitest";
import { renderHook, act } from "@testing-library/react";

// Upload por imagem é escrita em compras: só o master. `auth` é mutável para cobrir os dois papéis.
const auth: { isMaster?: boolean } = { isMaster: true };
vi.mock("@/contexts/AuthContext", () => ({ useAuth: () => auth }));
const invoke = vi.fn();
vi.mock("@/integrations/supabase/client", () => ({
  supabase: { functions: { invoke: (...a: unknown[]) => invoke(...a) } },
}));
const toastError = vi.fn();
vi.mock("sonner", () => ({ toast: { error: (...a: unknown[]) => toastError(...a), success: vi.fn(), info: vi.fn() } }));

import { useUploadPromocoes } from "../useUploadPromocoes";

beforeEach(() => {
  auth.isMaster = true;
  invoke.mockReset().mockResolvedValue({ data: { campanha_id: 1, extracao: { items_extraidos: 2, confianca: 0.9 } }, error: null });
  toastError.mockReset();
});

function fileEvent(files: File[]) {
  return { target: { files } } as unknown as React.ChangeEvent<HTMLInputElement>;
}

describe("useUploadPromocoes", () => {
  it("estado inicial vazio e podeIniciar=false", () => {
    const { result } = renderHook(() => useUploadPromocoes(vi.fn()));
    expect(result.current.items).toEqual([]);
    expect(result.current.totalItens).toBe(0);
    expect(result.current.podeIniciar).toBe(false);
    expect(result.current.todosFinalizados).toBe(false);
  });

  it("handleFileChange adiciona itens aguardando e habilita podeIniciar", () => {
    const { result } = renderHook(() => useUploadPromocoes(vi.fn()));
    const f = new File(["x"], "promo.pdf", { type: "application/pdf" });
    act(() => result.current.handleFileChange(fileEvent([f])));
    expect(result.current.totalItens).toBe(1);
    expect(result.current.aguardando).toBe(1);
    expect(result.current.items[0].status).toBe("aguardando");
    expect(result.current.podeIniciar).toBe(true);
  });

  it("removerItem e resetUpload limpam a fila", () => {
    const { result } = renderHook(() => useUploadPromocoes(vi.fn()));
    const f1 = new File(["a"], "a.pdf", { type: "application/pdf" });
    const f2 = new File(["b"], "b.pdf", { type: "application/pdf" });
    act(() => result.current.handleFileChange(fileEvent([f1, f2])));
    expect(result.current.totalItens).toBe(2);
    const id0 = result.current.items[0].id;
    act(() => result.current.removerItem(id0));
    expect(result.current.totalItens).toBe(1);
    act(() => result.current.resetUpload());
    expect(result.current.totalItens).toBe(0);
  });

  describe("só o master envia (a edge promocao-extrair-via-vision recusa o resto)", () => {
    const pdf = () => new File(["x"], "promo.pdf", { type: "application/pdf" });

    it("master: podeEnviar, e iniciarProcessamento chama a edge", async () => {
      const onProcessed = vi.fn();
      const { result } = renderHook(() => useUploadPromocoes(onProcessed));
      expect(result.current.podeEnviar).toBe(true);
      act(() => result.current.handleFileChange(fileEvent([pdf()])));
      expect(result.current.podeIniciar).toBe(true);
      await act(async () => { await result.current.iniciarProcessamento(); });
      expect(invoke).toHaveBeenCalledTimes(1);
      expect(invoke.mock.calls[0][0]).toBe("promocao-extrair-via-vision");
      expect(onProcessed).toHaveBeenCalledTimes(1);
    });

    it("funcionário: podeEnviar=false, podeIniciar=false e iniciarProcessamento NÃO chama a edge", async () => {
      auth.isMaster = false;
      const onProcessed = vi.fn();
      const { result } = renderHook(() => useUploadPromocoes(onProcessed));
      expect(result.current.podeEnviar).toBe(false);
      act(() => result.current.handleFileChange(fileEvent([pdf()])));
      expect(result.current.podeIniciar).toBe(false);
      await act(async () => { await result.current.iniciarProcessamento(); });
      expect(invoke).not.toHaveBeenCalled();
      expect(onProcessed).not.toHaveBeenCalled();
      expect(String(toastError.mock.calls[0][0])).toContain("Só o master aprova e dispara compras");
      expect(result.current.items[0].status).toBe("aguardando");
    });

    it("funcionário: tentarNovamente também não chama a edge", async () => {
      auth.isMaster = false;
      const { result } = renderHook(() => useUploadPromocoes(vi.fn()));
      act(() => result.current.handleFileChange(fileEvent([pdf()])));
      await act(async () => { await result.current.tentarNovamente(result.current.items[0].id); });
      expect(invoke).not.toHaveBeenCalled();
    });
  });
});
