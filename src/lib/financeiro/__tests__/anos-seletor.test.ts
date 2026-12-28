import { describe, it, expect } from 'vitest';
import { anosDoSeletor } from '../anos-seletor';

describe('anosDoSeletor', () => {
  it('em 2026 devolve exatamente as listas que estavam escritas à mão', () => {
    const hoje = new Date(2026, 11, 31, 23, 59);
    expect(anosDoSeletor(2024, hoje)).toEqual([2024, 2025, 2026]);
    expect(anosDoSeletor(2025, hoje)).toEqual([2025, 2026]);
  });

  it('na virada do ano inclui 2027 sem perder os anteriores', () => {
    const hoje = new Date(2027, 0, 1, 0, 0);
    expect(anosDoSeletor(2024, hoje)).toEqual([2024, 2025, 2026, 2027]);
    expect(anosDoSeletor(2025, hoje)).toEqual([2025, 2026, 2027]);
  });

  it('relógio anterior ao primeiro ano ainda oferece uma opção', () => {
    expect(anosDoSeletor(2025, new Date(2020, 5, 1))).toEqual([2025]);
  });
});
