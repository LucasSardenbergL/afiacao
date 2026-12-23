import { describe, it, expect } from "vitest";
import { BUCKET_PORTAL_SCREENSHOTS, extrairPathScreenshotPortal, hostDe } from "../portalScreenshot";

const HOST = "abcd1234.supabase.co";
const legado = (resto: string, host = HOST) => `https://${host}/storage/v1/object/sign/${resto}`;

describe("extrairPathScreenshotPortal", () => {
  it("o bucket é o que a edge enviar-pedido-portal-sayerlack usa", () => {
    expect(BUCKET_PORTAL_SCREENSHOTS).toBe("portal_screenshots");
  });

  describe("formato novo: PATH do objeto", () => {
    it.each([
      ["pedido_123_1766400000000.png"],
      ["pedido_123_1766400000000_pre_login.png"],
      ["2026/12/pedido_9.png"],
    ])("%s → o próprio path", (path) => {
      expect(extrairPathScreenshotPortal(path, HOST)).toBe(path);
    });

    it("apara espaço em volta", () => {
      expect(extrairPathScreenshotPortal("  pedido_1_2.png \n", HOST)).toBe("pedido_1_2.png");
    });

    it("path não depende do host do projeto", () => {
      expect(extrairPathScreenshotPortal("pedido_1_2.png", null)).toBe("pedido_1_2.png");
    });
  });

  describe("formato legado: URL assinada de 30 dias", () => {
    it("extrai o path e descarta o token", () => {
      expect(
        extrairPathScreenshotPortal(legado("portal_screenshots/pedido_55_1700000000000.png?token=eyJhbGciOi.x.y"), HOST),
      ).toBe("pedido_55_1700000000000.png");
    });

    it("path com caractere codificado é decodificado (o SDK recodifica ao assinar)", () => {
      expect(
        extrairPathScreenshotPortal(legado("portal_screenshots/pasta%20a/pedido%2B1_%C3%A7.png?token=t"), HOST),
      ).toBe("pasta a/pedido+1_ç.png");
    });

    it("sem ?token ainda extrai (o token não é usado)", () => {
      expect(extrairPathScreenshotPortal(legado("portal_screenshots/pedido_1_2.png"), HOST)).toBe("pedido_1_2.png");
    });

    it("host comparado sem diferenciar caixa", () => {
      expect(
        extrairPathScreenshotPortal(legado("portal_screenshots/p.png?token=t", "ABCD1234.supabase.co"), HOST),
      ).toBe("p.png");
    });
  });

  describe("irreconhecível → null (a tela mostra 'captura indisponível')", () => {
    it.each([
      ["null", null],
      ["undefined", undefined],
      ["string vazia", ""],
      ["só espaço", "   "],
      ["outro bucket", legado("promocoes/pedido_1_2.png?token=t")],
      ["bucket com prefixo parecido", legado("portal_screenshots_x/pedido_1_2.png?token=t")],
      ["URL de outro host", legado("portal_screenshots/pedido_1_2.png?token=t", "evil.example.com")],
      ["host que só TERMINA igual", legado("portal_screenshots/p.png?token=t", `x${HOST}`)],
      ["rota pública, não a de assinatura", `https://${HOST}/storage/v1/object/public/portal_screenshots/p.png`],
      ["URL assinada sem path", legado("portal_screenshots/?token=t")],
      ["http (sem TLS)", `http://${HOST}/storage/v1/object/sign/portal_screenshots/p.png?token=t`],
      ["percent-encoding quebrado", legado("portal_screenshots/p%E0%A4%A.png?token=t")],
      ["sobe diretório codificado", legado("portal_screenshots/..%2F..%2Fpromocoes%2Fx.pdf?token=t")],
      ["path com ..", "../promocoes/x.pdf"],
      ["path absoluto", "/pedido_1_2.png"],
      ["path com query", "pedido_1_2.png?token=t"],
      ["data URL", "data:image/png;base64,AAAA"],
      ["javascript:", "javascript:alert(1)"],
      ["protocol-relative", `//${HOST}/storage/v1/object/sign/portal_screenshots/p.png`],
      ["barra invertida", "pasta\\p.png"],
    ])("%s", (_nome, valor) => {
      expect(extrairPathScreenshotPortal(valor, HOST)).toBeNull();
    });

    it("URL legada sem host do projeto conhecido (env ausente) → null, fail-closed", () => {
      expect(extrairPathScreenshotPortal(legado("portal_screenshots/p.png?token=t"), null)).toBeNull();
    });
  });
});

describe("hostDe", () => {
  it("extrai o host em minúsculas", () => {
    expect(hostDe("https://ABCD1234.supabase.co")).toBe("abcd1234.supabase.co");
  });
  it.each([[undefined], [null], [""], ["não é url"]])("%s → null", (v) => {
    expect(hostDe(v)).toBeNull();
  });
});
