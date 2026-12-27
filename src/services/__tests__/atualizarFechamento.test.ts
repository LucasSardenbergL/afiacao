import { beforeEach, describe, expect, it, vi } from 'vitest';

/** A RLS filtra a linha de quem não pode fechar e devolve 0 linhas, sem erro: isso não pode virar "sucesso" nem entrar no log. */
const m = vi.hoisted(() => ({ alteradas: [] as Array<{ id: string }>, log: vi.fn() }));
vi.mock('@/integrations/supabase/client', () => ({
  supabase: {
    auth: { getUser: async () => ({ data: { user: { id: 'u1' } } }) },
    from: (tabela: string) => tabela === 'fin_fechamento_log'
      ? { insert: async (l: unknown) => { m.log(l); return { error: null }; } }
      : { update: () => ({ eq: () => ({ select: async () => ({ data: m.alteradas, error: null }) }) }) },
  },
}));

import { atualizarFechamento } from '../financeiroV2Service';

describe('atualizarFechamento', () => {
  beforeEach(() => { m.log.mockClear(); });

  it('nenhuma linha alterada é falha, sem registro no log', async () => {
    m.alteradas = [];
    await expect(atualizarFechamento('f1', 'reabrir', { motivo: 'x' })).rejects.toThrow('Nada foi alterado');
    expect(m.log).not.toHaveBeenCalled();
  });

  it('linha alterada segue e registra', async () => {
    m.alteradas = [{ id: 'f1' }];
    await atualizarFechamento('f1', 'reabrir', { motivo: 'x' });
    expect(m.log).toHaveBeenCalledTimes(1);
  });
});
