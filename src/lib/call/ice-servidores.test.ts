import { describe, it, expect, vi, afterEach } from 'vitest';
import { buscarIceServers, CacheIce, MARGEM_LIGACAO_MS, type ResultadoBuscaIce } from './ice-servidores';

const SERVIDORES: RTCIceServer[] = [
  { urls: ['turns:turn.cloudflare.com:443?transport=tcp'], username: 'u', credential: 'c' },
];
const AGORA = Date.UTC(2026, 11, 13, 12, 0, 0);
const DOZE_H = 12 * 60 * 60 * 1000;

describe('buscarIceServers', () => {
  afterEach(() => vi.useRealTimers());

  it('resposta da edge vira lista + validade em ms', async () => {
    const r = await buscarIceServers(async () => ({
      data: { ok: true, iceServers: SERVIDORES, expiraEm: new Date(AGORA + DOZE_H).toISOString() },
      error: null,
    }));
    expect(r).toEqual({ ok: true, iceServers: SERVIDORES, expiraEmMs: AGORA + DOZE_H });
  });

  it('503 da edge dormente → turn_nao_configurado; 403 → sem_ramal; outro status → http_N; sem status → rede', async () => {
    const com = (status?: number) => async () => ({ data: null, error: { context: status ? { status } : undefined } });
    expect(await buscarIceServers(com(503))).toEqual({ ok: false, codigo: 'turn_nao_configurado' });
    expect(await buscarIceServers(com(403))).toEqual({ ok: false, codigo: 'sem_ramal' });
    expect(await buscarIceServers(com(502))).toEqual({ ok: false, codigo: 'http_502' });
    expect(await buscarIceServers(com())).toEqual({ ok: false, codigo: 'rede' });
  });

  it('edge dormente responde 200 com ok:false → código do corpo, não resposta_invalida', async () => {
    expect(await buscarIceServers(async () => ({ data: { ok: false, codigo: 'turn_nao_configurado' }, error: null })))
      .toEqual({ ok: false, codigo: 'turn_nao_configurado' });
    expect(await buscarIceServers(async () => ({ data: { ok: false }, error: null })))
      .toEqual({ ok: false, codigo: 'resposta_invalida' });
  });

  it('lista vazia ou sem expiraEm → resposta_invalida', async () => {
    expect(await buscarIceServers(async () => ({ data: { iceServers: [], expiraEm: 'x' }, error: null })))
      .toEqual({ ok: false, codigo: 'resposta_invalida' });
    expect(await buscarIceServers(async () => ({ data: { iceServers: SERVIDORES }, error: null })))
      .toEqual({ ok: false, codigo: 'resposta_invalida' });
  });

  it('invocação que lança → excecao, nunca rejeita', async () => {
    await expect(buscarIceServers(async () => { throw new Error('boom'); })).resolves.toEqual({ ok: false, codigo: 'excecao' });
  });

  it('demora além do teto → timeout e aborta o pedido', async () => {
    vi.useFakeTimers();
    let sinal: AbortSignal | null = null;
    const p = buscarIceServers((s) => { sinal = s; return new Promise(() => {}); }, 1500);
    await vi.advanceTimersByTimeAsync(1499);
    expect(sinal!.aborted).toBe(false);
    await vi.advanceTimersByTimeAsync(1);
    expect(await p).toEqual({ ok: false, codigo: 'timeout' });
    expect(sinal!.aborted).toBe(true);
  });
});

describe('CacheIce', () => {
  const ok = (expiraEmMs: number): ResultadoBuscaIce => ({ ok: true, iceServers: SERVIDORES, expiraEmMs });

  it('busca uma vez e reusa enquanto a credencial durar uma ligação inteira', async () => {
    const buscar = vi.fn(async () => ok(AGORA + DOZE_H));
    const cache = new CacheIce(buscar, vi.fn());
    expect(await cache.garantir(AGORA)).toEqual(SERVIDORES);
    expect(await cache.garantir(AGORA + DOZE_H - MARGEM_LIGACAO_MS)).toEqual(SERVIDORES);
    expect(buscar).toHaveBeenCalledTimes(1);
  });

  it('a menos da margem de uma ligação, busca de novo (a Cloudflare corta a alocação no vencimento)', async () => {
    const buscar = vi.fn(async () => ok(AGORA + DOZE_H));
    const cache = new CacheIce(buscar, vi.fn());
    await cache.garantir(AGORA);
    expect(cache.paraLigar(AGORA + DOZE_H - MARGEM_LIGACAO_MS + 1)).toBeNull();
    await cache.garantir(AGORA + DOZE_H - MARGEM_LIGACAO_MS + 1);
    expect(buscar).toHaveBeenCalledTimes(2);
  });

  it('buscas simultâneas viram uma só', async () => {
    let soltar: (r: ResultadoBuscaIce) => void = () => {};
    const buscar = vi.fn(() => new Promise<ResultadoBuscaIce>((res) => { soltar = res; }));
    const cache = new CacheIce(buscar, vi.fn());
    const a = cache.garantir(AGORA);
    const b = cache.garantir(AGORA);
    soltar(ok(AGORA + DOZE_H));
    expect(await a).toEqual(SERVIDORES);
    expect(await b).toEqual(SERVIDORES);
    expect(buscar).toHaveBeenCalledTimes(1);
  });

  it('falha avisa o código e devolve null (o SipClient fica no STUN)', async () => {
    const aoFalhar = vi.fn();
    const cache = new CacheIce(async () => ({ ok: false, codigo: 'turn_nao_configurado' }), aoFalhar);
    expect(await cache.garantir(AGORA)).toBeNull();
    expect(aoFalhar).toHaveBeenCalledWith('turn_nao_configurado');
  });

  it('busca que falhou não descarta a credencial que ainda dura uma ligação', async () => {
    const buscar = vi.fn<() => Promise<ResultadoBuscaIce>>()
      .mockResolvedValueOnce(ok(AGORA + MARGEM_LIGACAO_MS + 60_000))
      .mockResolvedValueOnce({ ok: false, codigo: 'timeout' });
    const cache = new CacheIce(buscar, vi.fn());
    await cache.garantir(AGORA);
    // força a 2ª busca: só a margem estrita sobra 1 min — ainda vale para ligar
    expect(cache.paraLigar(AGORA + 30_000)).toEqual(SERVIDORES);
    expect(await cache.garantir(AGORA + 120_000)).toBeNull();
    expect(cache.paraLigar(AGORA + 30_000)).toEqual(SERVIDORES);
  });
});
