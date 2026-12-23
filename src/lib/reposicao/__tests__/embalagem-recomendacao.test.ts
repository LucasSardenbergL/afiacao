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
    expect(semEstoque.dias_escoamento_sobra).toBeCloseTo(10, 6); // 2 da necessidade + 2 da sobra
    const cheio = decidir(2, 81.7068, 306.4977, 0.4, 200);
    expect(compra(cheio)).toBe('2× QT'); // 510 dias parado comem o desconto
    const gl = cheio.planos.find((p) => p.excedente_base > 0);
    expect(gl?.capital_carrego).toBeCloseTo(2 * (306.4977 / 4) * 0.2575 * (510 / 365), 6);
  });
  it('WP69, 3, 7 e 11 unidades: a necessidade sai antes da sobra, então não leva um galão a mais', () => {
    const wp69 = (n: number) => decidir(n, 94.675, 338.1248, 0.0111 / 0.81, 3.77);
    expect(compra(wp69(3))).toBe('3× QT');
    expect(compra(wp69(7))).toBe('1× GL + 3× QT');
    expect(compra(wp69(11))).toBe('2× GL + 3× QT');
  });
  it('na mistura, os galões da própria compra também saem antes da sobra do quartinho', () => {
    const d = decidir(5.5, 90, 355, 0.5, 2);
    expect(compra(d)).toBe('1× GL + 2× QT');
    expect(d.excedente_base).toBeCloseTo(0.5, 9);
    expect(d.dias_escoamento_sobra).toBeCloseTo((2 + 5.5 + 0.5) / 0.5, 6);
    expect(d.capital_estimado).toBeCloseTo(0.5 * 90 * 0.2575 * (16 / 365), 6);
  });
  it('estoque não lido é sinalizado', () => {
    expect(decidir(2, 81.7068, 306.4977, 0.4, null).flags).toContain('estoque_nao_lido');
    expect(decidir(2, 81.7068, 306.4977, 0.4, 0).flags).not.toContain('estoque_nao_lido');
  });
});

describe('nunca pagar mais para levar menos', () => {
  it('galão abaixo de 3 quartinhos: leva o galão, mesmo com giro lento e prateleira cheia', () => {
    const d = decidir(3, 88.62, 205.29, 0.0051, 14.1);
    expect(compra(d)).toBe('1× GL');
    expect(d.status).toBe('ok');
    expect(d.economia_vs_alternativa).toBeCloseTo(3 * 88.62 - 205.29, 6);
    expect(d.flags).not.toContain('economia_estimada'); // é diferença de caixa
  });
  it('varredura: nenhuma recomendação custa mais no caixa e entrega menos que outra', () => {
    for (const razao of [1.5, 2.2, 2.9, 3.57, 4, 4.3]) for (const giro of [null, 0.005, 0.05, 1]) for (const est of [0, 15]) {
      for (let n = 0.5; n <= 13; n += 0.5) {
        const d = decidir(n, 100, 100 * razao, giro, est);
        expect(d.planos.some((p) => p.custo_direto < d.custo_direto - 0.01 && p.excedente_base >= d.excedente_base)).toBe(false);
      }
    }
  });
});

describe('vantagem', () => {
  it('com sobra no meio é estimada; é medida contra a 2ª opção', () => {
    const d = decidir(2, 81.7068, 306.4977, 0.4, 0);
    expect(d.flags).toContain('economia_estimada');
    expect(d.economia_vs_alternativa).toBeCloseTo(d.planos[1].custo_total_ajustado - d.planos[0].custo_total_ajustado, 9);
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
  it('a validade é de 3 dias', () => {
    const com = (em: string) => giroEmUnidadeBase([m(1, 0.81, 0.81, em), m(4, 3.24, null)], agora);
    expect(com('2026-12-19T22:00:00Z')).toBeCloseTo(1, 9);
    expect(com('2026-12-19T20:00:00Z')).toBeNull();
  });
  it('giro zero lido continua zero', () => {
    expect(giroEmUnidadeBase([m(1, 0.81, 0), m(4, 3.24, null)], agora)).toBe(0);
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

describe('embalagem inativa no Omie', () => {
  const op = (sku: string, fator: number, preco: number | null, inativa = false) =>
    ({ sku_codigo_omie: sku, fator_para_base: fator, preco, preco_status: 'ok' as const, inativa });
  const decidir = (opcoes: ReturnType<typeof op>[], giro: number | null = null) => escolherEmbalagemEconomica({
    necessidade_base: 5, opcoes,
    params: { custo_capital_anual: 0.2575, limiar_minimo_economia_rs: 5, demanda_base_diaria: giro, estoque_base: 0 },
  });
  it('sai da indicação e dos planos; a ativa sozinha basta', () => {
    const d = decidir([op('QT', 1, 90), op('GL', 4, 330, true)]);
    expect(d.compra).toEqual([{ sku_codigo_omie: 'QT', qtd: 5 }]);
    expect(d.planos).toHaveLength(1);
    expect(d.custo_direto).toBeCloseTo(450);
  });
  it('não barateia o crédito da sobra: a reposição é ao preço da ativa', () => {
    const sobra = decidir([op('GL', 4, 330), op('QT', 1, 10, true)], 10);
    expect(sobra.compra).toEqual([{ sku_codigo_omie: 'GL', qtd: 2 }]);
    expect(sobra.opcoes[0].credito_reposicao).toBeCloseTo(3 * 330 / 4);
  });
  it('ativa sem preço: indisponível, não cai na inativa', () => {
    const d = decidir([op('QT', 1, null), op('GL', 4, 330, true)]);
    expect([d.status, d.flags]).toEqual(['indisponivel', ['preco_indisponivel']]);
  });
  it('todas inativas: indisponível com o motivo próprio', () => {
    expect(decidir([op('QT', 1, 90, true), op('GL', 4, 330, true)]).flags).toEqual(['todas_inativas']);
  });
  it('sem inativa, um preço só continua sem decisão', () => {
    expect(decidir([op('QT', 1, 90), op('GL', 4, null)]).status).toBe('indisponivel');
  });
});
