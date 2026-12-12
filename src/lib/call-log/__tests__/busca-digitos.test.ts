import { describe, it, expect } from 'vitest';
import { digitosDeBusca, padraoBuscaTelefone, MIN_DIGITOS_BUSCA } from '../busca-digitos';

describe('digitosDeBusca (D11)', () => {
  it('descarta formatação: o cadastro guarda hífen/parênteses, phone_normalized só dígitos', () => {
    expect(digitosDeBusca('(11) 99999-1234')).toBe('11999991234');
    expect(digitosDeBusca(' 9999-1234 ')).toBe('99991234');
  });

  it('tira o +55 de quem cola o número internacional (phone_normalized não guarda o 55)', () => {
    expect(digitosDeBusca('+55 11 99999-1234')).toBe('11999991234');
  });

  it('não tira um 55 que é DDD (número de 10/11 dígitos)', () => {
    expect(digitosDeBusca('55 99999-1234')).toBe('5599999' + '1234');
  });

  it(`abaixo de ${MIN_DIGITOS_BUSCA} dígitos não filtra (null), nem com letras`, () => {
    expect(digitosDeBusca('')).toBeNull();
    expect(digitosDeBusca('12')).toBeNull();
    expect(digitosDeBusca('joão')).toBeNull();
    expect(digitosDeBusca('ab1c2')).toBeNull();
  });
});

describe('padraoBuscaTelefone', () => {
  it('monta %dígitos% (contém) pelo helper do postgrest', () => {
    expect(padraoBuscaTelefone('9999-12')).toBe('%999912%');
  });

  it('curinga digitado nunca vira match-all: só dígitos sobrevivem', () => {
    expect(padraoBuscaTelefone('*%_')).toBeNull();
    expect(padraoBuscaTelefone('1*2%3_')).toBe('%123%');
  });
});
