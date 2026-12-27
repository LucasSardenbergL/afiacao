import { describe, expect, it, vi } from 'vitest';

vi.mock('@/integrations/supabase/client', () => ({ supabase: {} }));

import { lerRespostaBusca, notaPrecoPortal, temItemParaBuscar } from '../preco-portal';

const item = (p: Partial<Parameters<typeof notaPrecoPortal>[0]> = {}) => ({
  preco_unitario: 12.5,
  preco_portal_unitario: 12.5,
  preco_portal_lido_em: '2026-12-26T23:30:00Z',
  preco_portal_condicao: '000 - TESTE',
  preco_portal_motivo: null,
  ...p,
});

describe('notaPrecoPortal', () => {
  it('diz origem, dia de São Paulo e condição', () => {
    expect(notaPrecoPortal(item())).toEqual({ tipo: 'origem', texto: 'Portal · 26/12 · 000 - TESTE' });
    expect(notaPrecoPortal(item({ preco_portal_lido_em: '2026-12-27T01:30:00Z' }))?.texto).toContain('26/12');
  });
  it('preço trocado depois (pessoa ou envio) deixa de ser "do portal"', () => {
    expect(notaPrecoPortal(item({ preco_unitario: 13 }))).toBeNull();
  });
  it('preço de outra origem não ganha nota', () => {
    expect(notaPrecoPortal(item({ preco_portal_unitario: null }))).toBeNull();
  });
  it('sem preço mostra o motivo, e nada quando não há motivo', () => {
    const semPreco = { preco_unitario: null, preco_portal_unitario: null };
    expect(notaPrecoPortal(item({ ...semPreco, preco_portal_motivo: 'x' }))).toEqual({ tipo: 'motivo', texto: 'Sem preço: x' });
    expect(notaPrecoPortal(item(semPreco))).toBeNull();
  });
});

describe('temItemParaBuscar', () => {
  it('só com item sem preço que seja do portal', () => {
    expect(temItemParaBuscar([item()])).toBe(false);
    expect(temItemParaBuscar([item({ preco_unitario: null })])).toBe(false);
    expect(temItemParaBuscar([item(), item({ preco_unitario: null, preco_portal_motivo: 'x' })])).toBe(true);
  });
});

describe('lerRespostaBusca', () => {
  it('leitura que falhou ainda conta quem ficou sem preço', () => {
    expect(lerRespostaBusca({ ok: false, aplicado: { com_preco: 0, sem_preco: 1 } })).toEqual({ comPreco: 0, semPreco: 1 });
  });
  it('recusa conhecida vira frase; resposta vazia não vira sucesso', () => {
    expect(() => lerRespostaBusca({ ok: false, motivo: 'envio_em_curso' })).toThrow('sendo enviado ao portal');
    expect(() => lerRespostaBusca(null)).toThrow('não rodou');
  });
});
