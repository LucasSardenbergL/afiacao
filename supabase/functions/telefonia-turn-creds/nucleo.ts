// Núcleo PURO da edge `telefonia-turn-creds` (Fase 7, F3 — plano 2026-12-13-telefonia-fase-7-infra).
// Sem Deno.env, sem rede: monta o pedido à Cloudflare e filtra a resposta. Testado em nucleo_test.ts.

/**
 * 12 h. A Cloudflare DESCONECTA a alocação TURN quando a credencial expira, e renovar o cache do
 * navegador não troca a credencial de uma ligação em curso. Então a credencial precisa durar a
 * ligação inteira: o front só usa a que ainda tem ≥3 h (MARGEM_LIGACAO_MS em ice-servidores.ts).
 */
export const TTL_SEGUNDOS = 43_200;

const API = "https://rtc.live.cloudflare.com/v1/turn/keys";

export function montarPedidoCloudflare(
  keyId: string,
  token: string,
  ttlSegundos: number,
): { url: string; init: RequestInit } {
  return {
    url: `${API}/${encodeURIComponent(keyId)}/credentials/generate-ice-servers`,
    init: {
      method: "POST",
      headers: { Authorization: `Bearer ${token}`, "Content-Type": "application/json" },
      body: JSON.stringify({ ttl: ttlSegundos }),
    },
  };
}

interface IceServer {
  urls: string[];
  username?: string;
  credential?: string;
}

export type ResultadoFiltro =
  | { ok: true; iceServers: IceServer[] }
  | { ok: false; codigo: "resposta_invalida" };

const ESQUEMAS = ["stun:", "turn:", "turns:"] as const;

/** Host da URL ICE (`turns:turn.cloudflare.com:443?transport=tcp` → `turn.cloudflare.com`). */
function hostDe(url: string): string | null {
  const esquema = ESQUEMAS.find((e) => url.startsWith(e));
  if (!esquema) return null;
  const resto = url.slice(esquema.length).split("?")[0];
  const host = resto.split(":")[0].toLowerCase();
  return host.length > 0 ? host : null;
}

function urlAceita(url: unknown): url is string {
  if (typeof url !== "string") return false;
  const host = hostDe(url);
  return host !== null && (host === "cloudflare.com" || host.endsWith(".cloudflare.com"));
}

function ehTurn(url: string): boolean {
  return url.startsWith("turn:") || url.startsWith("turns:");
}

/**
 * Filtra a resposta da Cloudflare. Fica só URL stun:/turn:/turns: em host *.cloudflare.com; entrada
 * TURN sem username/credential cai inteira. Exige ao menos um `turns:` na 443 — é ele que passa por
 * rede que bloqueia UDP, a razão de existir do TURN aqui. Sem isso: `resposta_invalida`.
 */
export function filtrarIceServers(resposta: unknown): ResultadoFiltro {
  const bruto = (resposta as { iceServers?: unknown } | null)?.iceServers;
  const lista: unknown[] = Array.isArray(bruto) ? bruto : bruto && typeof bruto === "object" ? [bruto] : [];
  const saida: IceServer[] = [];
  for (const item of lista) {
    if (!item || typeof item !== "object") continue;
    const { urls, username, credential } = item as Record<string, unknown>;
    const todas = Array.isArray(urls) ? urls : [urls];
    const aceitas = todas.filter(urlAceita);
    if (aceitas.length === 0) continue;
    const temTurn = aceitas.some(ehTurn);
    if (temTurn) {
      if (typeof username !== "string" || typeof credential !== "string" || !username || !credential) continue;
      saida.push({ urls: aceitas, username, credential });
    } else {
      saida.push({ urls: aceitas });
    }
  }
  const temTurns443 = saida.some((s) =>
    s.urls.some((u) => u.startsWith("turns:") && /:443(\?|$)/.test(u))
  );
  return temTurns443 ? { ok: true, iceServers: saida } : { ok: false, codigo: "resposta_invalida" };
}

export function expiraEm(agoraMs: number, ttlSegundos: number): string {
  return new Date(agoraMs + ttlSegundos * 1000).toISOString();
}
