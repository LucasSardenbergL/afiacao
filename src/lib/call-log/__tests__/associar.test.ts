import { describe, it, expect, vi, beforeEach } from 'vitest';

// Cadeia PostgREST fake que REGISTRA os filtros; o await resolve `resposta`.
const { estado } = vi.hoisted(() => ({
  estado: { resposta: { data: null, error: null } as unknown, lancar: false, chamadas: [] as [string, unknown[]][] },
}));
vi.mock('@/integrations/supabase/client', () => {
  const cadeia: Record<string, unknown> = {};
  for (const m of ['update', 'eq', 'is', 'select']) {
    cadeia[m] = (...args: unknown[]) => {
      if (estado.lancar) throw new Error('rede');
      estado.chamadas.push([m, args]);
      return cadeia;
    };
  }
  cadeia.then = (ok: (v: unknown) => unknown) => Promise.resolve(estado.resposta).then(ok);
  return { supabase: { from: () => cadeia } };
});

import { associarLigacaoACliente } from '../associar';

const args = { farmerId: 'u1', callId: 'r1', phoneNormalized: '37999878190', customerUserId: 'c1', prospectId: null as string | null };

beforeEach(() => {
  estado.resposta = { data: [{ id: 'r1' }, { id: 'r2' }], error: null };
  estado.lancar = false;
  estado.chamadas = [];
});

describe('associarLigacaoACliente (D4)', () => {
  it('grava o dono em todas as linhas SEM dono do número, da própria vendedora', async () => {
    expect(await associarLigacaoACliente(args)).toEqual({ ok: true, linhas: 2 });
    expect(estado.chamadas).toEqual([
      ['update', [{ customer_user_id: 'c1' }]],
      ['eq', ['farmer_id', 'u1']],
      ['is', ['customer_user_id', null]],
      ['eq', ['phone_normalized', '37999878190']],
      ['is', ['prospect_id', null]],
      ['select', ['id']],
    ]);
  });

  it('linha de prospect (3.5): só alcança as linhas do MESMO prospect, nunca as de outro', async () => {
    await associarLigacaoACliente({ ...args, prospectId: 'p1' });
    expect(estado.chamadas).toContainEqual(['eq', ['prospect_id', 'p1']]);
    expect(estado.chamadas.some(([m, a]) => m === 'is' && a[0] === 'prospect_id')).toBe(false);
  });

  it('sem número → só a própria linha', async () => {
    await associarLigacaoACliente({ ...args, phoneNormalized: null });
    expect(estado.chamadas).toContainEqual(['eq', ['id', 'r1']]);
    expect(estado.chamadas.some(([m, a]) => m === 'eq' && a[0] === 'phone_normalized')).toBe(false);
  });

  it('0 linhas (RLS silenciosa) é FALHA, nunca sucesso', async () => {
    estado.resposta = { data: [], error: null };
    expect(await associarLigacaoACliente(args)).toMatchObject({ ok: false, codigo: 'nenhuma_linha' });
  });

  it('erro do PostgREST volta com o código', async () => {
    estado.resposta = { data: null, error: { code: '42501', message: 'rls' } };
    expect(await associarLigacaoACliente(args)).toMatchObject({ ok: false, codigo: '42501' });
  });

  it('exceção vira ok:false, não estoura na tela', async () => {
    estado.lancar = true;
    expect(await associarLigacaoACliente(args)).toMatchObject({ ok: false, codigo: 'excecao' });
  });
});
