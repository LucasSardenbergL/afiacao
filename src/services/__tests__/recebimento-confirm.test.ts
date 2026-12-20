import { describe, it, expect, vi, beforeEach } from 'vitest';

// Fake mínimo de `from(t).insert(p)` e `from(t).update(p).eq(..).eq(..)[.select()]` que REGISTRA
// cada escrita com TODOS os filtros. O defeito desta classe é coluna inexistente no payload
// (PGRST204: nada grava) ou UPDATE que não casa linha (error null, 0 linhas) — então se assere o
// payload, os filtros e a contagem devolvida.
interface Escrita { tabela: string; op: 'insert' | 'update'; payload: unknown; filtros?: [string, unknown][] }
const escritas: Escrita[] = [];
const erroPorTabela = new Map<string, unknown>();
let linhasDoItem = 1;

vi.mock('@/integrations/supabase/client', () => ({
  supabase: {
    from: (tabela: string) => ({
      insert: (payload: unknown) => {
        escritas.push({ tabela, op: 'insert', payload });
        return Promise.resolve({ error: erroPorTabela.get(tabela) ?? null });
      },
      update: (payload: unknown) => {
        const escrita: Escrita = { tabela, op: 'update', payload, filtros: [] };
        escritas.push(escrita);
        const resposta = () => ({ error: erroPorTabela.get(tabela) ?? null });
        const cadeia = {
          eq: (coluna: string, valor: unknown) => {
            escrita.filtros!.push([coluna, valor]);
            return cadeia;
          },
          select: () => Promise.resolve({
            ...resposta(),
            data: erroPorTabela.has(tabela) ? null : Array.from({ length: linhasDoItem }, (_, i) => ({ id: `r${i}` })),
          }),
          then: (ok: (v: unknown) => unknown, falha?: (e: unknown) => unknown) =>
            Promise.resolve(resposta()).then(ok, falha),
        };
        return cadeia;
      },
    }),
  },
}));

import { confirmUnit, type ConfirmUnitVars } from '../recebimento-confirm';

const vars: ConfirmUnitVars = {
  nfeId: 'nfe-1',
  itemId: 'item-1',
  userId: 'user-1',
  loteNumero: 'L-2026-01',
  loteFabricacao: null,
  loteValidade: '2027-03-01',
  metodoLeitura: 'manual',
  newConferida: 4,
  newStatusItem: 'em_conferencia',
  updateNfeStatusToEmConferencia: false,
};

beforeEach(() => {
  escritas.length = 0;
  erroPorTabela.clear();
  linhasDoItem = 1;
});

describe('confirmUnit', () => {
  it('1.5 — sem lote: conta a unidade e NÃO grava linha em nfe_lotes_escaneados', async () => {
    await confirmUnit({ ...vars, loteNumero: null, loteValidade: null });

    expect(escritas.map((e) => e.tabela)).toStrictEqual(['nfe_recebimento_itens']);
    expect(escritas[0].payload).toStrictEqual({ quantidade_conferida: 4, status_item: 'em_conferencia' });
  });

  it('1.5 — lote só com espaços conta como sem lote (numero_lote é NOT NULL; linha vazia seria lixo)', async () => {
    await confirmUnit({ ...vars, loteNumero: '   ' });

    expect(escritas.some((e) => e.tabela === 'nfe_lotes_escaneados')).toBe(false);
  });

  it('insere o lote só com colunas de nfe_lotes_escaneados — sem nfe_recebimento_id, que a tabela não tem', async () => {
    await confirmUnit(vars);

    // O lote chega à NF-e pelo ITEM (nfe_recebimento_item_id → nfe_recebimento_itens).
    expect(escritas[0]).toStrictEqual({
      tabela: 'nfe_lotes_escaneados',
      op: 'insert',
      payload: {
        nfe_recebimento_item_id: 'item-1',
        numero_lote: 'L-2026-01',
        data_fabricacao: null,
        data_validade: '2027-03-01',
        metodo_leitura: 'manual',
        escaneado_por: 'user-1',
      },
    });
    expect(escritas[0].payload).not.toHaveProperty('nfe_recebimento_id');
  });

  it('atualiza o item DEPOIS do lote, com valores absolutos, preso à NF-e', async () => {
    await confirmUnit(vars);

    expect(escritas[1]).toStrictEqual({
      tabela: 'nfe_recebimento_itens',
      op: 'update',
      payload: { quantidade_conferida: 4, status_item: 'em_conferencia' },
      filtros: [['id', 'item-1'], ['nfe_recebimento_id', 'nfe-1']],
    });
  });

  it.each([0, 2])('1.5 — UPDATE do item que casa %i linhas lança e NÃO promove a NF-e', async (n) => {
    linhasDoItem = n;

    await expect(confirmUnit({ ...vars, loteNumero: null, updateNfeStatusToEmConferencia: true })).rejects.toThrow(
      `(${n} linhas atualizadas) — a unidade NÃO foi contada`,
    );
    expect(escritas.map((e) => e.tabela)).toEqual(['nfe_recebimento_itens']);
  });

  it('só promove a NF-e a em_conferencia quando a flag vem ligada — e só se ainda estiver pendente', async () => {
    await confirmUnit(vars);
    expect(escritas.map((e) => e.tabela)).toEqual(['nfe_lotes_escaneados', 'nfe_recebimento_itens']);

    escritas.length = 0;
    await confirmUnit({ ...vars, updateNfeStatusToEmConferencia: true });
    expect(escritas[2]).toStrictEqual({
      tabela: 'nfe_recebimentos',
      op: 'update',
      payload: { status: 'em_conferencia' },
      filtros: [['id', 'nfe-1'], ['status', 'pendente']],
    });
  });

  it('erro no insert do lote propaga e a unidade NÃO conta: não toca item nem NF-e (re-verificação 1.5 P1)', async () => {
    erroPorTabela.set('nfe_lotes_escaneados', { code: 'PGRST204', message: 'coluna desconhecida' });

    await expect(confirmUnit({ ...vars, updateNfeStatusToEmConferencia: true })).rejects.toMatchObject({
      code: 'PGRST204',
    });
    expect(escritas.map((e) => e.tabela)).toEqual(['nfe_lotes_escaneados']);
  });

  it('erro no UPDATE do item propaga e não promove a NF-e', async () => {
    erroPorTabela.set('nfe_recebimento_itens', { code: '42501', message: 'rls' });

    await expect(confirmUnit({ ...vars, updateNfeStatusToEmConferencia: true })).rejects.toMatchObject({ code: '42501' });
    expect(escritas.map((e) => e.tabela)).toEqual(['nfe_lotes_escaneados', 'nfe_recebimento_itens']);
  });
});
