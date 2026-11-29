import { describe, it, expect } from 'vitest';
import { lerRateioFolhaAno, celulaRateio, ajusteTtm, ContratoRateioInvalido } from '../rateio-folha';

const emp = (company: string, ajuste: number | null, extra: Record<string, unknown> = {}) => ({
  company, receita_bruta: 1000, receita_intercompany: 100, base: 900, receita_extrato_sem_contraparte: 0,
  folha_propria: 50, pct: ajuste === null ? null : 0.3, folha_rateada: ajuste === null ? null : 50 + ajuste, ajuste, ...extra,
});
const mes = (m: number, over: Record<string, unknown> = {}) => ({
  versao: 'rateio-folha-v1', ano: 2026, mes: m, rotulo: 'folha', criterio: 'pct_receita_bruta_sem_ic',
  origem: 'colacor_sc', motivo: null, confianca: 'alta', motivos_confianca: [], folha_grupo: 5300, base_grupo: 9800,
  empresas: [emp('colacor', 486.74), emp('oben', 2944.89), emp('colacor_sc', -3431.63)], ...over,
});
const degradado = (m: number, motivo = 'sem_snapshot') =>
  mes(m, { motivo, confianca: null, folha_grupo: null, base_grupo: null, empresas: [emp('colacor', null)] });
const ano = (f: (m: number) => unknown = (m) => mes(m)) => Array.from({ length: 12 }, (_, i) => f(i + 1));

describe('lerRateioFolhaAno — contrato rateio-folha-v1', () => {
  it('lê 12 meses com os números', () => {
    const r = lerRateioFolhaAno(ano());
    expect(r).toHaveLength(12);
    expect(r[9].empresas.find((e) => e.company === 'oben')?.ajuste).toBe(2944.89);
    expect(r[9].confianca).toBe('alta');
  });

  it('mês degradado: motivo e números nulos (ausente ≠ zero)', () => {
    const r = lerRateioFolhaAno(ano((m) => (m === 9 ? degradado(m) : mes(m))));
    expect(r[8].motivo).toBe('sem_snapshot');
    expect(r[8].folhaGrupo).toBeNull();
    expect(r[8].empresas[0].ajuste).toBeNull();
  });

  it('versão desconhecida LANÇA', () => {
    expect(() => lerRateioFolhaAno(ano((m) => mes(m, { versao: 'rateio-folha-v2' })))).toThrow(/versão "rateio-folha-v2"/);
  });

  it('Σ ajuste ≠ 0 LANÇA (a linha gerencial não pode criar folha)', () => {
    const quebrado = mes(10, { empresas: [emp('colacor', 486.74), emp('oben', 2944.9), emp('colacor_sc', -3431.63)] });
    expect(() => lerRateioFolhaAno(ano((m) => (m === 10 ? quebrado : mes(m))))).toThrow(/Σ ajuste/);
  });

  it('apurado com ajuste nulo LANÇA (meio-termo é contrato quebrado)', () => {
    const meio = mes(10, { empresas: [emp('colacor', null), emp('oben', 0)] });
    expect(() => lerRateioFolhaAno(ano((m) => (m === 10 ? meio : mes(m))))).toThrow(/incoerentes com o motivo/);
  });

  it('motivo desconhecido e tamanho errado LANÇAM', () => {
    expect(() => lerRateioFolhaAno(ano((m) => degradado(m, 'inventado')))).toThrow(/motivo desconhecido/);
    expect(() => lerRateioFolhaAno([mes(1)])).toThrow(ContratoRateioInvalido);
  });
});

describe('celulaRateio / ajusteTtm', () => {
  const meses = lerRateioFolhaAno(ano((m) => (m === 9 ? degradado(m) : mes(m))));

  it('célula com valor traz o ajuste da empresa', () => {
    const c = celulaRateio(meses[9], 'oben');
    expect(c).toMatchObject({ estado: 'valor', ajuste: 2944.89, confianca: 'alta' });
  });

  it('célula de mês degradado é ausente com o texto do motivo', () => {
    const c = celulaRateio(meses[8], 'oben');
    expect(c.estado).toBe('ausente');
    expect(c.texto).toMatch(/Falta a DRE de compet/);
  });

  it('TTM soma os ajustes da empresa', () => {
    const r = ajusteTtm([{ ano: 2026, mes: 10 }, { ano: 2026, mes: 11 }], meses, 'oben');
    expect(r).toEqual({ ttm: 5889.78, origem: 'colacor_sc' });
  });

  it('TTM com um mês sem rateio ⇒ null com o mês e o motivo (nunca soma 0)', () => {
    const r = ajusteTtm([{ ano: 2026, mes: 9 }, { ano: 2026, mes: 10 }], meses, 'oben');
    expect(r.ttm).toBeNull();
    expect('motivo' in r && r.motivo).toMatch(/^09\/2026:/);
  });

  it('TTM com mês fora do que foi carregado ⇒ null', () => {
    expect(ajusteTtm([{ ano: 2025, mes: 12 }], meses, 'oben').ttm).toBeNull();
  });
});
