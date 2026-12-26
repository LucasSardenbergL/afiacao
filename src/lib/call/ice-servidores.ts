// src/lib/call/ice-servidores.ts
//
// Credencial TURN efêmera para a ligação (Fase 7, F3 — plano 2026-12-13-telefonia-fase-7-infra).
// A edge `telefonia-turn-creds` devolve `{ iceServers, expiraEm }` (Cloudflare, TTL 12 h).
// Regras:
// - NUNCA bloqueia a ligação: falha ou demora → `null`, e o SipClient usa o STUN padrão.
// - A Cloudflare CORTA a alocação quando a credencial expira, e uma ligação em curso não troca de
//   credencial. Por isso só serve para ligar a credencial com ≥ MARGEM_LIGACAO_MS de vida.
// - Buscas simultâneas viram uma só; uma busca que falhou não descarta a credencial ainda válida.
// - Não usa o `invokeFunction`: ele manda todo não-2xx ao logger de erro, e o staff sem ramal
//   (403) encheria o Sentry a cada página aberta.
// - Edge dormente (founder ainda não cadastrou o secret) = 200 com `ok:false` + `codigo`; até a
//   v1.0 dela era 503, e os dois formatos são lidos.

export const MARGEM_LIGACAO_MS = 3 * 60 * 60 * 1000;
const TIMEOUT_BUSCA_MS = 1500;

export type ResultadoBuscaIce =
  | { ok: true; iceServers: RTCIceServer[]; expiraEmMs: number }
  | { ok: false; codigo: string };

/** Formato do `supabase.functions.invoke` (só o que se lê aqui). */
export type InvocarEdge = (signal: AbortSignal) => Promise<{ data: unknown; error: unknown }>;

function codigoDoErro(error: unknown): string {
  const status = (error as { context?: { status?: unknown } } | null)?.context?.status;
  if (status === 503) return 'turn_nao_configurado';
  if (status === 403) return 'sem_ramal';
  if (typeof status === 'number') return `http_${status}`;
  return 'rede';
}

function listaValida(v: unknown): v is RTCIceServer[] {
  return Array.isArray(v) && v.length > 0 &&
    v.every((s) => s && typeof s === 'object' && (typeof s.urls === 'string' || Array.isArray(s.urls)));
}

/** Uma busca, com teto de tempo. Nunca lança. */
export async function buscarIceServers(
  invocar: InvocarEdge,
  timeoutMs: number = TIMEOUT_BUSCA_MS,
): Promise<ResultadoBuscaIce> {
  const controle = new AbortController();
  let timer: ReturnType<typeof setTimeout> | undefined;
  const estouro = new Promise<ResultadoBuscaIce>((resolve) => {
    timer = setTimeout(() => {
      controle.abort();
      resolve({ ok: false, codigo: 'timeout' });
    }, timeoutMs);
  });
  const busca = (async (): Promise<ResultadoBuscaIce> => {
    try {
      const { data, error } = await invocar(controle.signal);
      if (error) return { ok: false, codigo: codigoDoErro(error) };
      const corpo = data as { iceServers?: unknown; expiraEm?: unknown; ok?: unknown; codigo?: unknown } | null;
      if (corpo?.ok === false && typeof corpo.codigo === 'string') return { ok: false, codigo: corpo.codigo };
      const expiraEmMs = typeof corpo?.expiraEm === 'string' ? Date.parse(corpo.expiraEm) : NaN;
      if (!listaValida(corpo?.iceServers) || !Number.isFinite(expiraEmMs)) {
        return { ok: false, codigo: 'resposta_invalida' };
      }
      return { ok: true, iceServers: corpo.iceServers, expiraEmMs };
    } catch {
      return { ok: false, codigo: 'excecao' };
    }
  })();
  try {
    return await Promise.race([busca, estouro]);
  } finally {
    clearTimeout(timer);
  }
}

export class CacheIce {
  private atual: { iceServers: RTCIceServer[]; expiraEmMs: number } | null = null;
  private emVoo: Promise<RTCIceServer[] | null> | null = null;

  constructor(
    private readonly buscar: () => Promise<ResultadoBuscaIce>,
    private readonly aoFalhar: (codigo: string) => void,
  ) {}

  /** Lista que ainda dura uma ligação inteira, ou null. */
  paraLigar(agoraMs: number): RTCIceServer[] | null {
    if (!this.atual || this.atual.expiraEmMs - agoraMs < MARGEM_LIGACAO_MS) return null;
    return this.atual.iceServers;
  }

  /** Garante uma credencial que dure a ligação; busca só se precisar. Nunca lança. */
  garantir(agoraMs: number): Promise<RTCIceServer[] | null> {
    const pronta = this.paraLigar(agoraMs);
    if (pronta) return Promise.resolve(pronta);
    if (this.emVoo) return this.emVoo;
    this.emVoo = this.buscar()
      .then((r) => {
        if (r.ok) {
          this.atual = { iceServers: r.iceServers, expiraEmMs: r.expiraEmMs };
        } else {
          this.aoFalhar(r.codigo);
        }
        return this.paraLigar(agoraMs);
      })
      .finally(() => {
        this.emVoo = null;
      });
    return this.emVoo;
  }
}
