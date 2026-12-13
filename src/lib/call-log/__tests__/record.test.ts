import { describe, it, expect, vi, beforeEach } from 'vitest';

// Cadeia PostgREST fake: toda chamada devolve a própria cadeia; o await resolve `resposta`.
const { estado } = vi.hoisted(() => ({
  estado: { resposta: { data: null, error: null } as unknown, lancar: false, ultimoUpdate: null as unknown, chamadas: [] as Array<[string, unknown[]]> },
}));
vi.mock('@/integrations/supabase/client', () => {
  const cadeia: Record<string, unknown> = {};
  for (const m of ['upsert', 'update', 'eq', 'in', 'is', 'select']) {
    cadeia[m] = (arg: unknown, ...resto: unknown[]) => {
      if (estado.lancar) throw new Error('rede');
      estado.chamadas.push([m, [arg, ...resto]]);
      if (m === 'update') estado.ultimoUpdate = arg;
      return cadeia;
    };
  }
  cadeia.then = (ok: (v: unknown) => unknown) => Promise.resolve(estado.resposta).then(ok);
  return { supabase: { from: () => cadeia } };
});

import { logCallStart, logClosed, logAnswered, acknowledgeMissedIds, vincularFarmerCall } from '../record';

const args = {
  farmerId: 'u1', direction: 'outbound' as const, provider: 'nvoip_sip' as const, phoneRaw: '37999998888',
  party: { kind: 'desconhecido' as const, customerUserId: null, matchConfidence: 'none' as const, phoneNormalized: '37999998888' },
  recorded: false, sipCallId: 'sid-1',
};

beforeEach(() => {
  estado.resposta = { data: null, error: null };
  estado.lancar = false;
  estado.ultimoUpdate = null;
  estado.chamadas = [];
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
    expect(await logClosed('sid-1', { status: 'missed', durationSeconds: 0 }))
      .toEqual({ ok: false, etapa: 'fechar', codigo: 'PGRST204' });
  });

  it('logClosed grava o status decidido pelo caller (falha antes do INVITE = failed)', async () => {
    expect(await logClosed('sid-1', { status: 'failed', durationSeconds: 0 })).toEqual({ ok: true });
    expect(estado.ultimoUpdate).toMatchObject({ status: 'failed', duration_seconds: 0 });
  });
});

describe('A5 — status monotônico (terminal não sobrescreve terminal)', () => {
  const filtrosStatus = () => estado.chamadas.filter(([m, a]) => (m === 'in' || m === 'eq') && a[0] === 'status');

  it('logClosed só fecha linha ringing/answered (um busy/rejected já gravado fica)', async () => {
    await logClosed('sid-1', { status: 'busy', durationSeconds: 0 });
    expect(filtrosStatus()).toEqual([['in', ['status', ['ringing', 'answered']]]]);
  });

  it('logAnswered só promove ringing (nunca reabre uma linha já terminal)', async () => {
    await logAnswered('sid-1');
    expect(filtrosStatus()).toEqual([['eq', ['status', 'ringing']]]);
  });
});

describe('acknowledgeMissedIds — baixa POR ITEM (D7)', () => {
  const filtros = () => estado.chamadas.filter(([m]) => m !== 'update' && m !== 'select');

  it('filtra pelos ids pedidos E pela própria vendedora/perdida/não lida (nunca ack em massa)', async () => {
    estado.resposta = { data: [{ id: 'c1' }, { id: 'c2' }], error: null };
    expect(await acknowledgeMissedIds('u1', ['c1', 'c2'])).toEqual({ ok: true });
    expect(filtros()).toEqual([
      ['in', ['id', ['c1', 'c2']]],
      ['eq', ['farmer_id', 'u1']],
      ['eq', ['direction', 'inbound']],
      ['eq', ['status', 'missed']],
      ['is', ['acknowledged_at', null]],
    ]);
    expect(Object.keys(estado.ultimoUpdate as object)).toEqual(['acknowledged_at']);
  });

  it('0 linhas atualizadas (RLS silenciosa) é FALHA visível, não sucesso', async () => {
    estado.resposta = { data: [], error: null };
    expect(await acknowledgeMissedIds('u1', ['c1'])).toEqual({ ok: false, etapa: 'ack', codigo: 'zero_linhas' });
  });

  it('resposta sem data também é falha (ausente ≠ sucesso)', async () => {
    estado.resposta = { data: null, error: null };
    expect(await acknowledgeMissedIds('u1', ['c1'])).toEqual({ ok: false, etapa: 'ack', codigo: 'zero_linhas' });
  });

  it('{ error } do banco vira ok:false etapa=ack com o código', async () => {
    estado.resposta = { data: null, error: { code: '42501', message: 'rls' } };
    expect(await acknowledgeMissedIds('u1', ['c1'])).toEqual({ ok: false, etapa: 'ack', codigo: '42501' });
  });

  it('lista vazia NÃO vira update sem filtro de id', async () => {
    expect(await acknowledgeMissedIds('u1', [])).toEqual({ ok: false, etapa: 'ack', codigo: 'sem_ids' });
    expect(estado.chamadas).toEqual([]);
  });
});

describe('vincularFarmerCall — call_log aponta para a sessão da MESMA ligação (A9)', () => {
  it('grava o farmer_call_id só na linha da ligação e só se ainda sem vínculo', async () => {
    estado.resposta = { data: [{ id: 'linha-1' }], error: null };
    expect(await vincularFarmerCall('sid-1', 'fc-1')).toEqual({ ok: true });
    expect(estado.ultimoUpdate).toEqual({ farmer_call_id: 'fc-1' });
    expect(estado.chamadas).toContainEqual(['eq', ['sip_call_id', 'sid-1']]);
    expect(estado.chamadas).toContainEqual(['is', ['farmer_call_id', null]]);
    expect(estado.chamadas).toContainEqual(['select', ['id']]);
  });

  it('0 linhas (RLS recusa em silêncio ou já vinculada) é falha, não sucesso', async () => {
    estado.resposta = { data: [], error: null };
    expect(await vincularFarmerCall('sid-1', 'fc-1')).toEqual({ ok: false, etapa: 'vincular', codigo: 'zero_linhas' });
  });

  it('erro do banco vira ok:false com o código', async () => {
    estado.resposta = { data: null, error: { code: '42501', message: 'rls' } };
    expect(await vincularFarmerCall('sid-1', 'fc-1')).toEqual({ ok: false, etapa: 'vincular', codigo: '42501' });
  });

  it('exceção vira ok:false codigo=excecao', async () => {
    estado.lancar = true;
    expect(await vincularFarmerCall('sid-1', 'fc-1')).toEqual({ ok: false, etapa: 'vincular', codigo: 'excecao' });
  });
});
