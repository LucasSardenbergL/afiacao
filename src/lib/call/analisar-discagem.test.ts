import { describe, expect, it } from 'vitest';
import { analisarDiscagem } from './analisar-discagem';

describe('analisarDiscagem (E2: o discador não transforma em silêncio)', () => {
  it('vazio', () => {
    expect(analisarDiscagem('').estado).toBe('vazio');
    expect(analisarDiscagem('   ').estado).toBe('vazio');
  });

  it.each([
    ['(37) 99999-1234', '37999991234'],
    ['37 3221-4455', '3732214455'],
    ['37.3221.4455', '3732214455'],
    ['11999998888', '11999998888'],
  ])('válido sem aviso: %s', (entrada, numero) => {
    const r = analisarDiscagem(entrada);
    expect(r.estado).toBe('valido');
    expect(r.numero).toBe(numero);
    expect(r.avisos).toEqual([]);
  });

  it('+55 é removido COM aviso', () => {
    const r = analisarDiscagem('+55 37 99999-1234');
    expect(r.estado).toBe('valido');
    expect(r.numero).toBe('37999991234');
    expect(r.avisos).toEqual(['+55 removido']);
  });

  it('0 de longa distância é removido COM aviso (antes virava 01133334444 e discava lixo)', () => {
    const r = analisarDiscagem('011 3333-4444');
    expect(r.estado).toBe('valido');
    expect(r.numero).toBe('1133334444');
    expect(r.avisos).toEqual(['0 inicial removido']);
  });

  it('sem DDD aplica o 37 COM aviso', () => {
    const r = analisarDiscagem('99999-1234');
    expect(r.estado).toBe('valido');
    expect(r.numero).toBe('37999991234');
    expect(r.avisos).toEqual(['DDD 37 aplicado']);
  });

  it.each([
    ['*2 3333', '*'],
    ['3732214455#', '#'],
    ['ramal 3732214455', 'r'],
  ])('caractere não aceito é inválido e nomeado: %s', (entrada, char) => {
    const r = analisarDiscagem(entrada);
    expect(r.estado).toBe('invalido');
    expect(r.numero).toBeNull();
    expect(r.motivo).toBe(`Caractere não aceito: ${char}`);
  });

  it('+ só vale no início', () => {
    expect(analisarDiscagem('37+99999-1234').estado).toBe('invalido');
  });

  it('dígitos a mais é inválido (antes 12 dígitos passavam em length >= 10)', () => {
    const r = analisarDiscagem('37 99999-12345');
    expect(r.estado).toBe('invalido');
    expect(r.motivo).toBe('Dígitos a mais');
  });

  it('celular de 11 dígitos sem o 9 é inválido', () => {
    const r = analisarDiscagem('37 89999-1234');
    expect(r.estado).toBe('invalido');
    expect(r.motivo).toBe('Celular precisa começar com 9 depois do DDD');
  });

  it('fixo de 10 dígitos fora de 2-5 é inválido (celular antigo sem o 9)', () => {
    const r = analisarDiscagem('37 9999-1234');
    expect(r.estado).toBe('invalido');
    expect(r.motivo).toBe('Fixo começa com 2, 3, 4 ou 5; celular precisa do 9');
  });

  it('DDD com zero é inválido', () => {
    expect(analisarDiscagem('30 3221-4455').motivo).toBe('DDD inválido');
    expect(analisarDiscagem('(10) 3221-4455').motivo).toBe('DDD inválido');
  });

  it('poucos dígitos é incompleto, não inválido (ainda digitando)', () => {
    const r = analisarDiscagem('3221');
    expect(r.estado).toBe('incompleto');
    expect(r.numero).toBeNull();
  });
});
