import { describe, it, expect, vi, beforeEach } from 'vitest';

// Fake mínimo de `from(t).select(cols).eq(c, v)` que REGISTRA a forma da leitura.
const leituras: Array<{ tabela: string; colunas: string; filtro: [string, unknown] }> = [];
let resposta: { data: unknown; error: unknown } = { data: [], error: null };

vi.mock('@/integrations/supabase/client', () => ({
  supabase: {
    from: (tabela: string) => ({
      select: (colunas: string) => ({
        eq: (coluna: string, valor: unknown) => {
          leituras.push({ tabela, colunas, filtro: [coluna, valor] });
          return Promise.resolve(resposta);
        },
      }),
    }),
  },
}));

import { listarLotesDaConferencia } from '../recebimento-lotes';

beforeEach(() => {
  leituras.length = 0;
  resposta = { data: [], error: null };
});

describe('listarLotesDaConferencia (1.2: lote viaja no evento)', () => {
  it('lê a view agregada filtrando pela NF-e — não a tabela antiga de lotes', async () => {
    await listarLotesDaConferencia('nfe-1');
    expect(leituras).toHaveLength(1);
    expect(leituras[0].tabela).toBe('nfe_conferencia_lotes');
    expect(leituras[0].filtro).toEqual(['nfe_recebimento_id', 'nfe-1']);
  });

  it('devolve o SALDO do lote (bigint pode chegar como texto)', async () => {
    resposta = {
      data: [{ nfe_recebimento_item_id: 'item-1', lote: 'L1', saldo: '6', data_fabricacao: null, data_validade: '2027-03-01', validades_distintas: 1 }],
      error: null,
    };
    await expect(listarLotesDaConferencia('nfe-1')).resolves.toStrictEqual([{
      nfe_recebimento_item_id: 'item-1', numero_lote: 'L1', saldo: 6, data_fabricacao: null, data_validade: '2027-03-01', validades_distintas: 1,
    }]);
  });

  it('saldo ausente LANÇA — nunca vira 0 un.', async () => {
    resposta = { data: [{ nfe_recebimento_item_id: 'item-1', lote: 'L1', saldo: null, data_fabricacao: null, data_validade: null, validades_distintas: 1 }], error: null };
    await expect(listarLotesDaConferencia('nfe-1')).rejects.toThrow('saldo ausente');
  });

  it('1.000 linhas = possível corte do PostgREST: lança em vez de mostrar parcial', async () => {
    resposta = { data: Array.from({ length: 1000 }, () => ({})), error: null };
    await expect(listarLotesDaConferencia('nfe-1')).rejects.toThrow('possível corte');
  });

  it('erro da leitura propaga com o código — a tela decide o estado de falha', async () => {
    resposta = { data: null, error: { code: '42501', message: 'sem permissão' } };
    await expect(listarLotesDaConferencia('nfe-1')).rejects.toMatchObject({ code: '42501' });
  });
});
