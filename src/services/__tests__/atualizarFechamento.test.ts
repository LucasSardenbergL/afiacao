import { beforeEach, describe, expect, it, vi } from 'vitest';

/** A RLS filtra a linha de quem não pode fechar e devolve 0 linhas, sem erro: isso não pode virar "sucesso" nem entrar no log. */
const m = vi.hoisted(() => ({ alteradas: [] as Array<{ id: string }>, log: vi.fn(), erroLog: null as object | null, logCai: false, jaExiste: [] as unknown[], insert: vi.fn() }));
vi.mock('@/integrations/supabase/client', () => ({
  supabase: {
    auth: { getUser: async () => ({ data: { user: { id: 'u1' } } }) },
    from: (tabela: string) => tabela === 'fin_fechamento_log'
      ? { insert: async (l: unknown) => { m.log(l); if (m.logCai) throw new Error('rede'); return { error: m.erroLog }; } }
      : { select: () => { const c = { eq: () => c, limit: async () => ({ data: m.jaExiste, error: null }) }; return c; },
        insert: (l: unknown) => { m.insert(l); return { select: () => ({ single: async () => ({ data: { id: 'f1' }, error: null }) }) }; },
        update: () => ({ eq: () => ({ select: async () => ({ data: m.alteradas, error: null }) }) }) },
  },
}));

import { atualizarFechamento, criarFechamento } from '../financeiroV2Service';

describe('atualizarFechamento', () => {
  beforeEach(() => { m.log.mockClear(); m.erroLog = null; m.logCai = false; m.jaExiste = []; m.insert.mockClear(); });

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

  it('rede que cai no registro também não vira falha da ação', async () => {
    m.alteradas = [{ id: 'f1' }];
    m.logCai = true;
    expect(await atualizarFechamento('f1', 'aprovar')).toEqual({ historicoGravado: false });
  });
});

describe('criarFechamento', () => {
  beforeEach(() => { m.logCai = false; m.erroLog = null; m.insert.mockClear(); });

  it('mês já iniciado (aba desatualizada) não ganha segunda versão', async () => {
    m.jaExiste = [{ id: 'f0' }];
    await expect(criarFechamento('oben', 2026, 1)).rejects.toThrow('já foi iniciado');
    expect(m.insert).not.toHaveBeenCalled();
  });

  it('mês novo nasce aberto, versão 1', async () => {
    m.jaExiste = [];
    expect(await criarFechamento('oben', 2026, 1)).toEqual({ historicoGravado: true });
    expect(m.insert).toHaveBeenCalledWith({ company: 'oben', ano: 2026, mes: 1, status: 'aberto', versao: 1 });
  });
});
