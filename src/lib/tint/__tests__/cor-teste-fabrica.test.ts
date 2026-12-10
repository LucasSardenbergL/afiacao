import { describe, it, expect, vi } from 'vitest';
import {
  PADRAO_COR_TESTE_FABRICA,
  ehCorDeTesteDaFabrica,
  semCorDeTesteDaFabrica,
} from '../cor-teste-fabrica';

describe('cor de teste da fábrica (CK)', () => {
  it.each([
    '26.0349.CK.FO20 - BS',
    '25.1839.CK.FO50',
    '26.2411.CK.FOA10',
    '24.0982.CK.JO20 - BS',
    'CK.0001',
    'TESTE CK',
  ])('%s é teste', (cor) => {
    expect(ehCorDeTesteDaFabrica(cor)).toBe(true);
  });

  it.each([
    // casos reais de prod que contêm "CK" mas são cor de verdade
    'CERAMIIK BERNECK LUCIANO ZA',
    'OPERA BERNECK',
    'BLACK',
    '649Y',
    '26.2549.FO20',
    // sem caixa: "ck" minúsculo não existe como token em prod e não é o código
    '26.0349.ck.FO20',
    '',
  ])('%s não é teste', (cor) => {
    expect(ehCorDeTesteDaFabrica(cor)).toBe(false);
  });

  it('ausente não é teste (não inventa)', () => {
    expect(ehCorDeTesteDaFabrica(null)).toBe(false);
    expect(ehCorDeTesteDaFabrica(undefined)).toBe(false);
  });

  it('o filtro da query nega por regex o MESMO padrão, na coluna cor_id', () => {
    const q = { not: vi.fn() };
    q.not.mockReturnValue(q);
    expect(semCorDeTesteDaFabrica(q)).toBe(q);
    expect(q.not).toHaveBeenCalledWith('cor_id', 'match', PADRAO_COR_TESTE_FABRICA);
  });
});
