import { describe, expect, it } from 'vitest';
import { descreverPrevia } from './previa-numero';

const linha = (o: Partial<{ customer_user_id: string | null; candidatos: number; contato_nome: string | null; contato_cargo: string | null }>) => ({
  customer_user_id: null, candidatos: 1, contato_nome: null, contato_cargo: null, ...o,
});

describe('descreverPrevia (E4: quem é o número antes de ligar)', () => {
  const nomes = new Map([['c1', 'Marcenaria Silva']]);

  it('falha da RPC é "não consegui identificar", NUNCA "desconhecido" (D9)', () => {
    expect(descreverPrevia({ ok: false }, nomes)).toEqual({ tom: 'erro', texto: 'Não consegui identificar o número' });
  });

  it('sem dono → desconhecido', () => {
    expect(descreverPrevia({ ok: true, linha: null }, nomes)).toEqual({ tom: 'desconhecido', texto: 'Número desconhecido' });
  });

  it('dono da carteira → nome do cliente', () => {
    expect(descreverPrevia({ ok: true, linha: linha({ customer_user_id: 'c1' }) }, nomes))
      .toEqual({ tom: 'conhecido', texto: 'Marcenaria Silva' });
  });

  it('dono fora da carteira carregada → cliente cadastrado (não inventa nome)', () => {
    expect(descreverPrevia({ ok: true, linha: linha({ customer_user_id: 'c9' }) }, nomes).texto).toBe('Cliente cadastrado');
  });

  it('contato da pessoa aparece junto', () => {
    expect(descreverPrevia({ ok: true, linha: linha({ customer_user_id: 'c1', contato_nome: 'Ana', contato_cargo: 'compradora' }) }, nomes).texto)
      .toBe('Marcenaria Silva · Ana (compradora)');
  });

  it('telefone compartilhado → diz quantos, sem escolher um', () => {
    expect(descreverPrevia({ ok: true, linha: linha({ customer_user_id: null, candidatos: 3 }) }, nomes))
      .toEqual({ tom: 'conhecido', texto: 'Telefone de 3 clientes' });
  });
});
