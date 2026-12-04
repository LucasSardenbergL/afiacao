// Follow-up 2 do #4426: a linha "Ajuste de arredondamento" do rodapé da quebra de desconto.
import { describe, it, expect } from 'vitest';
import { linhaDoAjuste } from '@/lib/format';

describe('linhaDoAjuste', () => {
  it('negativo e positivo saem com o sinal separado do valor', () => {
    expect(linhaDoAjuste(-0.01)).toEqual({ sinal: '-', valor: 0.01 });
    expect(linhaDoAjuste(0.02)).toEqual({ sinal: '+', valor: 0.02 });
  });
  it('zero, ausente ou não finito não vira linha', () => {
    expect(linhaDoAjuste(0)).toBeNull();
    expect(linhaDoAjuste(-0)).toBeNull();
    expect(linhaDoAjuste(undefined)).toBeNull();
    expect(linhaDoAjuste(null)).toBeNull();
    expect(linhaDoAjuste(Number.NaN)).toBeNull();
  });
});
