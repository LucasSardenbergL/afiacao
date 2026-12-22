import { describe, expect, it } from 'vitest';
import { descreverCompra, escolherEmbalagemEconomica, estoqueEmUnidadeBase, giroEmUnidadeBase } from '../embalagem-helpers';

// Preços e giros de produção em 22/12/2026.
const decidir = (n: number, qt: number, gl: number, giro: number | null, estoque: number | null = 0) =>
  escolherEmbalagemEconomica({
    necessidade_base: n,
    opcoes: [
      { sku_codigo_omie: 'QT', fator_para_base: 1, preco: qt, preco_status: 'ok' },
      { sku_codigo_omie: 'GL', fator_para_base: 4, preco: gl, preco_status: 'ok' },
    ],
    params: { custo_capital_anual: 0.2575, limiar_minimo_economia_rs: 5, demanda_base_diaria: giro, estoque_base: estoque },
  });
const compra = (d: ReturnType<typeof decidir>) => descreverCompra(d.compra, String);

describe('sem giro: vence a compra de menor custo hoje', () => {
  it('WP88 e WP04, 1 quartinho: não manda comprar o galão', () => {
    const wp88 = decidir(1, 566.0743, 2178.4411, null);
    expect(compra(wp88)).toBe('1× QT');
    expect(wp88.custo_direto).toBeCloseTo(566.0743, 4);
    expect(wp88.flags).toContain('escoamento_nao_estimado');
    expect(wp88.flags).not.toContain('economia_estimada'); // é diferença de caixa
    expect(compra(decidir(1, 94.2762, 339.0801, null))).toBe('1× QT');
  });
  it('o galão ainda vence quando custa menos no caixa que os quartinhos', () => {
    expect(compra(decidir(3, 120, 339, null))).toBe('1× GL');
    expect(compra(decidir(4, 94.2762, 339.0801, null))).toBe('1× GL');
  });
});

describe('mistura de galão com quartinho', () => {
  it('WP02, 5 unidades: 1 GL + 1 QT, R$ 421,28 sem sobra', () => {
    const d = decidir(5, 90.8587, 330.417, 0.0137);
    expect(compra(d)).toBe('1× GL + 1× QT');
    expect(d.custo_direto).toBeCloseTo(421.2757, 4);
    expect(d.excedente_base).toBe(0);
    expect(d.recomendada).toBeNull();
    expect(d.planos).toHaveLength(3);
  });
  it('WP06, 9 unidades: 2 GL + 1 QT', () => {
    expect(compra(decidir(9, 129.318, 492.0568, 0.0137))).toBe('2× GL + 1× QT');
  });
  it('múltiplo exato ou menos de um galão: não inventa mistura', () => {
    expect(decidir(8, 90, 330, null).planos).toHaveLength(2);
    expect(decidir(3, 90, 330, null).planos).toHaveLength(2);
  });
  it('resto fracionário arredonda só o quartinho', () => {
    const d = decidir(5.5, 90.8587, 330.417, null);
    expect(compra(d)).toBe('1× GL + 2× QT');
    expect(d.excedente_base).toBeCloseTo(0.5, 9);
  });
  it('galão mais caro por unidade: só quartinho', () => {
    expect(compra(decidir(9, 74.4348, 306.4977, 0.467))).toBe('9× QT');
  });
});

describe('estoque atual entra no prazo da sobra', () => {
  it('a sobra só começa a sair depois da prateleira', () => {
    const semEstoque = decidir(2, 81.7068, 306.4977, 0.4, 0);
    expect(compra(semEstoque)).toBe('1× GL');
    expect(semEstoque.dias_escoamento_sobra).toBeCloseTo(5, 6);
    const cheio = decidir(2, 81.7068, 306.4977, 0.4, 200);
    expect(compra(cheio)).toBe('2× QT'); // 505 dias parado comem o desconto
    const gl = cheio.planos.find((p) => p.excedente_base > 0);
    expect(gl?.capital_carrego).toBeCloseTo(2 * (306.4977 / 4) * 0.2575 * (505 / 365), 6);
  });
  it('estoque não lido é sinalizado', () => {
    expect(decidir(2, 81.7068, 306.4977, 0.4, null).flags).toContain('estoque_nao_lido');
    expect(decidir(2, 81.7068, 306.4977, 0.4, 0).flags).not.toContain('estoque_nao_lido');
  });
});

describe('conversões', () => {
  const agora = Date.parse('2026-12-22T21:00:00Z');
  const m = (f: number, u: number | null, d: number | null, em: string | null = '2026-12-22T09:00:00Z') =>
    ({ fator_para_base: f, unidades_omie: u, demanda_omie: d, calculado_em: em });
  it('WP01: litros ÷ 0,81', () => {
    expect(giroEmUnidadeBase([m(1, 0.81, 0.2483), m(4, 3.24, 0.1302)], agora)).toBeCloseTo(0.46728, 4);
  });
  it('WP69: o giro parado desde junho não conta', () => {
    expect(giroEmUnidadeBase([m(1, 0.81, 0.009, '2026-06-28T09:00:00Z'), m(4, 3.24, 0.0111)], agora)).toBeCloseTo(0.0137, 4);
  });
  it('nenhum giro atual: null, nunca zero', () => {
    expect(giroEmUnidadeBase([m(1, 0.81, 0.009, '2026-05-15T09:00:00Z'), m(4, 3.24, 0.009, null)], agora)).toBeNull();
    expect(giroEmUnidadeBase([m(1, 0.81, null), m(4, 3.24, null)], agora)).toBeNull();
  });
  it('litragem ausente ou incoerente e número inválido: null', () => {
    expect(giroEmUnidadeBase([m(1, 0.81, 1), m(4, null, 1)], agora)).toBeNull();
    expect(giroEmUnidadeBase([m(1, 0.9, 1), m(4, 3.24, 1)], agora)).toBeNull();
    expect(giroEmUnidadeBase([m(1, 0.81, NaN), m(4, 3.24, 1)], agora)).toBeNull();
    expect(giroEmUnidadeBase([m(1, 0.81, -1), m(4, 3.24, 0)], agora)).toBeNull();
  });
  it('estoque: soma em unidade-base; membro sem leitura → null', () => {
    const e = (f: number, u: number, x: number | null) => ({ fator_para_base: f, unidades_omie: u, estoque_omie: x });
    expect(estoqueEmUnidadeBase([e(1, 0.81, 0.81), e(4, 3.24, 3.24)])).toBeCloseTo(5, 9);
    expect(estoqueEmUnidadeBase([e(1, 0.81, 0.81), e(4, 3.24, null)])).toBeNull();
    expect(estoqueEmUnidadeBase([e(1, 0.81, -2), e(4, 3.24, 0)])).toBe(0);
  });
});
