/** Bucket PRIVADO das capturas do portal Sayerlack — o mesmo que a edge
 *  `enviar-pedido-portal-sayerlack` (`uploadScreenshot`) usa para gravar. */
export const BUCKET_PORTAL_SCREENSHOTS = "portal_screenshots";

/** Validade do link da captura, assinado ao abrir o drawer. */
export const VALIDADE_LINK_SCREENSHOT_S = 300;

const PREFIXO_ASSINADA = `/storage/v1/object/sign/${BUCKET_PORTAL_SCREENSHOTS}/`;

/** Host (minúsculo) de uma URL; `null` se não for URL. */
export function hostDe(url: string | null | undefined): string | null {
  if (!url) return null;
  try {
    return new URL(url).host.toLowerCase() || null;
  } catch {
    return null;
  }
}

/** Path de objeto aceitável: relativo, sem esquema, sem query e sem subir diretório. */
function pathValido(path: string): boolean {
  if (!path || path.startsWith("/") || path.endsWith("/")) return false;
  // eslint-disable-next-line no-control-regex
  if (/[?#\\\u0000-\u001f]/.test(path)) return false;
  if (/^[a-z][a-z0-9+.-]*:/i.test(path)) return false; // http:, data:, javascript:…
  return path.split("/").every((seg) => seg !== "" && seg !== "." && seg !== "..");
}

/**
 * `pedido_compra_sugerido.portal_screenshot_url` tem DOIS formatos:
 *  - novo: o PATH do objeto no bucket (`pedido_123_1766400000000.png`);
 *  - legado: URL assinada de 30 dias
 *    (`https://<projeto>/storage/v1/object/sign/portal_screenshots/<path>?token=…`).
 *
 * Em ambos devolve só o PATH — a tela assina de novo, na hora e com prazo curto, sob a
 * sessão do próprio usuário. A URL legada NUNCA é usada como está (o token dela abre sem login).
 * Valor irreconhecível (outro host, outro bucket, lixo) → `null`.
 *
 * `hostDoProjeto` é o host do Supabase do app; sem ele a URL legada não é reconhecida (fail-closed).
 */
export function extrairPathScreenshotPortal(
  valor: string | null | undefined,
  hostDoProjeto: string | null,
): string | null {
  const v = (valor ?? "").trim();
  if (!v) return null;

  if (/^https?:\/\//i.test(v)) {
    let url: URL;
    try {
      url = new URL(v);
    } catch {
      return null;
    }
    if (url.protocol !== "https:") return null;
    if (!hostDoProjeto || url.host.toLowerCase() !== hostDoProjeto.toLowerCase()) return null;
    if (!url.pathname.startsWith(PREFIXO_ASSINADA)) return null;
    let path: string;
    try {
      path = decodeURIComponent(url.pathname.slice(PREFIXO_ASSINADA.length));
    } catch {
      return null;
    }
    return pathValido(path) ? path : null;
  }

  return pathValido(v) ? v : null;
}
