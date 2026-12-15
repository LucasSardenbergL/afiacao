import { describe, expect, it } from 'vitest';
import { situacaoConversao } from './conversao';

const base = { quantidade_nfe: 54, unidade_nfe: 'L', unidade_estoque: null, quantidade_esperada: null };

describe('situacaoConversao', () => {
  it('conhecida: 54 L = 3 UN, contável, com a conta à vista', () => {
    expect(situacaoConversao({ ...base, conversao_status: 'conhecida', quantidade_esperada: 3, unidade_estoque: 'UN' }))
      .toEqual({ contavel: true, esperada: 3, badge: null, detalhe: 'NF: 54 L = 3 UN' });
  });

  it('desconhecida NUNCA vira 0 nem a quantidade da NF, e não é contável', () => {
    const s = situacaoConversao({ ...base, conversao_status: 'desconhecida' });
    expect(s.contavel).toBe(false);
    expect(s.esperada).toBeNull();
    expect(s.badge).toBe('Conversão desconhecida');
    expect(s.detalhe).toBe('NF: 54 L');
  });

  it.each([
    ['divergente', 'Conversão divergente do Omie'],
    ['fracionada', 'Conversão não fecha em unidades'],
    ['nao_movimenta', 'Não movimenta estoque'],
  ])('%s: badge próprio, não contável', (status, badge) => {
    const s = situacaoConversao({ ...base, conversao_status: status });
    expect(s).toMatchObject({ contavel: false, esperada: null, badge });
  });

  it('estado resolvido sem esperada positiva (dado incoerente) não é contável', () => {
    expect(situacaoConversao({ ...base, conversao_status: 'conhecida', quantidade_esperada: 0, unidade_estoque: 'UN' }).contavel)
      .toBe(false);
  });

  it('status desconhecido pelo front cai em "Conversão desconhecida", nunca em contável', () => {
    expect(situacaoConversao({ ...base, conversao_status: 'novo_estado', quantidade_esperada: 3 }))
      .toMatchObject({ contavel: false, badge: 'Conversão desconhecida' });
  });

  it('mesma_unidade: contável sem linha de conversão', () => {
    expect(situacaoConversao({ quantidade_nfe: 5, unidade_nfe: 'UN', unidade_estoque: 'UN', quantidade_esperada: 5, conversao_status: 'mesma_unidade' }))
      .toEqual({ contavel: true, esperada: 5, badge: null, detalhe: null });
  });

  it('legado (pré-1.1, status NULL) segue como antes', () => {
    expect(situacaoConversao({ ...base, conversao_status: null, quantidade_esperada: 54 }))
      .toEqual({ contavel: true, esperada: 54, badge: null, detalhe: null });
  });
});
