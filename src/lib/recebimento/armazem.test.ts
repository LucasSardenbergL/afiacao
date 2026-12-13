import { describe, expect, it } from 'vitest';
import { contaOmieDoArmazem, resolverArmazem, type ArmazemRecebimento } from './armazem';

// Ordem por `code`, como a query devolve: CC vem ANTES de OB — o bug D6 era justamente
// a lista auto-selecionar o primeiro (CC) enquanto o topo dizia OBEN.
const CC: ArmazemRecebimento = { id: 'id-cc', code: 'CC', name: 'Colacor' };
const OB: ArmazemRecebimento = { id: 'id-ob', code: 'OB', name: 'Oben' };
const LISTA = [CC, OB];

describe('resolverArmazem', () => {
  it('sem código na URL cai em OB, não no primeiro da lista (CC)', () => {
    expect(resolverArmazem(LISTA, '')).toBe(OB);
    expect(resolverArmazem(LISTA, null)).toBe(OB);
    expect(resolverArmazem(LISTA, undefined)).toBe(OB);
  });

  it('respeita o código da URL, sem diferenciar caixa nem espaços', () => {
    expect(resolverArmazem(LISTA, 'CC')).toBe(CC);
    expect(resolverArmazem(LISTA, ' cc ')).toBe(CC);
    expect(resolverArmazem(LISTA, 'OB')).toBe(OB);
  });

  it('código desconhecido (link velho, ex. ?armazem=OBEN) cai no padrão OB', () => {
    expect(resolverArmazem(LISTA, 'OBEN')).toBe(OB);
    expect(resolverArmazem(LISTA, 'XX')).toBe(OB);
  });

  it('sem OB cadastrado, usa o primeiro armazém ativo', () => {
    expect(resolverArmazem([CC], 'XX')).toBe(CC);
  });

  it('lista vazia ou ausente é ausência (null), nunca um armazém inventado', () => {
    expect(resolverArmazem([], 'OB')).toBeNull();
    expect(resolverArmazem(undefined, 'OB')).toBeNull();
    expect(resolverArmazem(null, null)).toBeNull();
  });
});

describe('contaOmieDoArmazem', () => {
  it('OB → oben; CC → afiacao (credenciais Colacor SC, as mesmas da sync do armazém CC)', () => {
    expect(contaOmieDoArmazem('OB')).toBe('oben');
    expect(contaOmieDoArmazem('cc')).toBe('afiacao');
  });

  it('armazém sem conta conhecida → null (a aba não chuta Oben)', () => {
    expect(contaOmieDoArmazem('ZZ')).toBeNull();
    expect(contaOmieDoArmazem(undefined)).toBeNull();
    expect(contaOmieDoArmazem('')).toBeNull();
  });
});
