import { beforeEach, describe, expect, it, vi } from 'vitest';

/** A RLS filtra a linha de quem não pode fechar e devolve 0 linhas, sem erro: isso não pode virar "sucesso" nem entrar no log. */
const m = vi.hoisted(() => ({ alteradas: [] as Array<{ id: string }>, log: vi.fn(), erroLog: null as object | null }));
vi.mock('@/integrations/supabase/client', () => ({
  supabase: {
    auth: { getUser: async () => ({ data: { user: { id: 'u1' } } }) },
    from: (tabela: string) => tabela === 'fin_fechamento_log'
      ? { insert: async (l: unknown) => { m.log(l); return { error: m.erroLog }; } }
      : { update: () => ({ eq: () => ({ select: async () => ({ data: m.alteradas, error: null }) }) }) },
  },
}));

import { atualizarFechamento } from '../financeiroV2Service';

describe('atualizarFechamento', () => {
  beforeEach(() => { m.log.mockClear(); m.erroLog = null; });

  it('nenhuma linha alterada é falha, sem registro no log', async () => {
    m.alteradas = [];
    await expect(atualizarFechamento('f1', 'reabrir', { motivo: 'x' })).rejects.toThrow('Nada foi alterado');
    expect(m.log).not.toHaveBeenCalled();
  });

  it('linha alterada segue e registra', async () => {
    m.alteradas = [{ id: 'f1' }];
    expect(await atualizarFechamento('f1', 'reabrir', { motivo: 'x' })).toEqual({ historicoGravado: true });
    expect(m.log).toHaveBeenCalledTimes(1);
  });

  it('registro recusado não desfaz a ação, mas é dito a quem chamou', async () => {
    m.alteradas = [{ id: 'f1' }];
    m.erroLog = { code: '42501' };
    expect(await atualizarFechamento('f1', 'aprovar')).toEqual({ historicoGravado: false });
  });
});
