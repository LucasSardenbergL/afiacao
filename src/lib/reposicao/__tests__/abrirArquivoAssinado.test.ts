import { describe, it, expect, vi, beforeEach, afterEach } from "vitest";

const createSignedUrl = vi.fn();
const from = vi.fn((_bucket: string) => ({ createSignedUrl }));
vi.mock("@/integrations/supabase/client", () => ({
  supabase: { storage: { from: (bucket: string) => from(bucket) } },
}));
const toastError = vi.fn();
vi.mock("sonner", () => ({ toast: { error: (...a: unknown[]) => toastError(...a) } }));

import { abrirArquivoAssinado, VALIDADE_LINK_ARQUIVO_S } from "../abrirArquivoAssinado";

type AbaFalsa = { opener: unknown; location: { href: string }; close: ReturnType<typeof vi.fn> };
function abaFalsa(): AbaFalsa {
  return { opener: {}, location: { href: "" }, close: vi.fn() };
}

describe("abrirArquivoAssinado", () => {
  // projeto vitest "node" (arquivo .ts): não há `window` — o helper só usa `window.open`.
  const openSpy = vi.fn();
  beforeEach(() => {
    createSignedUrl.mockReset();
    from.mockClear();
    toastError.mockReset();
    openSpy.mockReset();
    vi.stubGlobal("window", { open: openSpy });
  });
  afterEach(() => vi.unstubAllGlobals());

  it("o link vale 60 segundos", () => {
    expect(VALIDADE_LINK_ARQUIVO_S).toBe(60);
  });

  it("abre a aba ANTES de assinar (síncrono, no gesto do clique) e só depois define a URL", async () => {
    const aba = abaFalsa();
    openSpy.mockReturnValue(aba as unknown as Window);
    let resolver!: (v: unknown) => void;
    createSignedUrl.mockReturnValue(new Promise((r) => (resolver = r)));

    const promessa = abrirArquivoAssinado({ bucket: "promocoes", path: "a/b.pdf" });
    // ainda não resolveu a assinatura e a aba já foi aberta, em branco
    expect(openSpy).toHaveBeenCalledTimes(1);
    expect(openSpy).toHaveBeenCalledWith("", "_blank");
    expect(aba.location.href).toBe("");

    resolver({ data: { signedUrl: "https://x.test/assinada" }, error: null });
    await expect(promessa).resolves.toBe(true);

    expect(from).toHaveBeenCalledWith("promocoes");
    expect(createSignedUrl).toHaveBeenCalledWith("a/b.pdf", 60);
    expect(aba.location.href).toBe("https://x.test/assinada");
    expect(aba.opener).toBeNull();
    expect(aba.close).not.toHaveBeenCalled();
    expect(toastError).not.toHaveBeenCalled();
  });

  it("erro de assinatura: fecha a aba e avisa com toast", async () => {
    const aba = abaFalsa();
    openSpy.mockReturnValue(aba as unknown as Window);
    createSignedUrl.mockResolvedValue({ data: null, error: { message: "Object not found" } });

    await expect(abrirArquivoAssinado({ bucket: "promocoes", path: "x.pdf" })).resolves.toBe(false);

    expect(aba.close).toHaveBeenCalledTimes(1);
    expect(aba.location.href).toBe("");
    expect(toastError).toHaveBeenCalledTimes(1);
    expect(String(toastError.mock.calls[0][0])).toContain("Não consegui abrir o arquivo");
  });

  it("assinatura sem URL (data vazio, sem erro): fecha a aba e avisa", async () => {
    const aba = abaFalsa();
    openSpy.mockReturnValue(aba as unknown as Window);
    createSignedUrl.mockResolvedValue({ data: null, error: null });

    await expect(abrirArquivoAssinado({ bucket: "promocoes", path: "x.pdf" })).resolves.toBe(false);
    expect(aba.close).toHaveBeenCalledTimes(1);
    expect(toastError).toHaveBeenCalledTimes(1);
  });

  it("exceção de rede na assinatura: fecha a aba e avisa", async () => {
    const aba = abaFalsa();
    openSpy.mockReturnValue(aba as unknown as Window);
    createSignedUrl.mockRejectedValue(new Error("Failed to fetch"));

    await expect(abrirArquivoAssinado({ bucket: "promocoes", path: "x.pdf" })).resolves.toBe(false);
    expect(aba.close).toHaveBeenCalledTimes(1);
    expect(toastError).toHaveBeenCalledTimes(1);
  });

  it("pop-up bloqueado (window.open devolve null): não assina e avisa", async () => {
    openSpy.mockReturnValue(null);

    await expect(abrirArquivoAssinado({ bucket: "promocoes", path: "x.pdf" })).resolves.toBe(false);
    expect(createSignedUrl).not.toHaveBeenCalled();
    expect(String(toastError.mock.calls[0][0])).toContain("bloqueou");
  });

  it("sem path: não abre aba nem assina", async () => {
    await expect(abrirArquivoAssinado({ bucket: "promocoes", path: "" })).resolves.toBe(false);
    expect(openSpy).not.toHaveBeenCalled();
    expect(createSignedUrl).not.toHaveBeenCalled();
  });
});
