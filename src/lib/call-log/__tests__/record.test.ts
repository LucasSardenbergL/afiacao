import { describe, it, expect, vi, beforeEach } from 'vitest';

// Cadeia PostgREST fake: toda chamada devolve a própria cadeia; o await resolve `resposta`.
const { estado } = vi.hoisted(() => ({
  estado: { resposta: { data: null, error: null } as unknown, lancar: false, ultimoUpdate: null as unknown },
}));
vi.mock('@/integrations/supabase/client', () => {
  const cadeia: Record<string, unknown> = {};
  for (const m of ['upsert', 'update', 'eq', 'in', 'is']) {
    cadeia[m] = (arg: unknown) => {
      if (estado.lancar) throw new Error('rede');
      if (m === 'update') estado.ultimoUpdate = arg;
      return cadeia;
    };
  }
  cadeia.then = (ok: (v: unknown) => unknown) => Promise.resolve(estado.resposta).then(ok);
  return { supabase: { from: () => cadeia } };
});

import { logCallStart, logClosed } from '../record';

const args = {
  farmerId: 'u1', direction: 'outbound' as const, provider: 'nvoip_sip' as const, phoneRaw: '37999998888',
  party: { kind: 'desconhecido' as const, customerUserId: null, matchConfidence: 'none' as const, phoneNormalized: '37999998888' },
  recorded: false, sipCallId: 'sid-1',
};

beforeEach(() => {
  estado.resposta = { data: null, error: null };
  estado.lancar = false;
  estado.ultimoUpdate = null;
});

describe('record — erro do PostgREST não some', () => {
  it('logCallStart: { error } do banco vira ok:false com etapa e código', async () => {
    estado.resposta = { data: null, error: { code: '42501', message: 'rls' } };
    expect(await logCallStart(args)).toEqual({ ok: false, etapa: 'inicio', codigo: '42501' });
  });

  it('logCallStart: exceção vira ok:false codigo=excecao', async () => {
    estado.lancar = true;
    expect(await logCallStart(args)).toEqual({ ok: false, etapa: 'inicio', codigo: 'excecao' });
  });

  it('logCallStart: sucesso vira ok:true', async () => {
    expect(await logCallStart(args)).toEqual({ ok: true });
  });

  it('logClosed: { error } do banco vira ok:false etapa=fechar', async () => {
    estado.resposta = { data: null, error: { code: 'PGRST204', message: 'x' } };
    expect(await logClosed('sid-1', { answered: false, durationSeconds: 0 }))
      .toEqual({ ok: false, etapa: 'fechar', codigo: 'PGRST204' });
  });

  it('logClosed com failed=true grava status failed (falha antes do INVITE)', async () => {
    expect(await logClosed('sid-1', { answered: false, failed: true, durationSeconds: 0 })).toEqual({ ok: true });
    expect(estado.ultimoUpdate).toMatchObject({ status: 'failed', duration_seconds: 0 });
  });
});
