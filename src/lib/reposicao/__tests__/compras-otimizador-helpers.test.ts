import { describe, it, expect } from 'vitest';
import { qtdMinimaEfetiva, qtdBase, aplicarMinimoForcado, quantidadeCompraInteira, descontoAplicavel, prazoAplicavel, gerarCandidatos } from '../compras-otimizador-helpers';
import { capitalExtra, aumentoEvitadoRs, impactoPrazoRs, freteIncrementalRs, descontoIncrementalRs } from '../compras-otimizador-helpers';
import { avaliarComprarMais } from '../compras-otimizador-helpers';
import type { InsumoSku } from '../compras-otimizador-helpers';

describe('qtdMinimaEfetiva', () => {
  it('max(lote, forçado)', () => {
    expect(qtdMinimaEfetiva(50, 120)).toBe(120);
    expect(qtdMinimaEfetiva(50, null)).toBe(50);
    expect(qtdMinimaEfetiva(null, null)).toBe(0);
  });
});

describe('qtdBase', () => {
  it('= max(qtde_base operacional, mínimo efetivo), arredondado ao lote', () => {
    expect(qtdBase({ qtde_base: 100, lote_minimo_fornecedor: 50, minimo_forcado_manual: null })).toBe(100);
    expect(qtdBase({ qtde_base: 100, lote_minimo_fornecedor: 50, minimo_forcado_manual: 200 })).toBe(200);
    expect(qtdBase({ qtde_base: 30, lote_minimo_fornecedor: 50, minimo_forcado_manual: null })).toBe(50);
  });
  it('arredonda ao múltiplo do lote (spec §2/§8; a RPC entrega qtde não-arredondada — re-Codex)', () => {
    expect(qtdBase({ qtde_base: 101, lote_minimo_fornecedor: 50, minimo_forcado_manual: null })).toBe(150); // ceil(101/50)×50
    expect(qtdBase({ qtde_base: 110, lote_minimo_fornecedor: 50, minimo_forcado_manual: null })).toBe(150);
    expect(qtdBase({ qtde_base: 101, lote_minimo_fornecedor: null, minimo_forcado_manual: null })).toBe(101); // sem lote → ceil só
  });
});

describe('aplicarMinimoForcado — espelho do GREATEST(natural, COALESCE(min,0)) da RPC', () => {
  it('sem mínimo (null) → não força, retorna o natural', () => {
    expect(aplicarMinimoForcado(10, null)).toBe(10);
    expect(aplicarMinimoForcado(500, null)).toBe(500);
  });
  it('mínimo > natural → eleva ao mínimo', () => {
    expect(aplicarMinimoForcado(10, 200)).toBe(200);
    expect(aplicarMinimoForcado(0, 200)).toBe(200); // helper é só o GREATEST; a ativação é gated pelo filtro qtde_natural>0 na RPC
  });
  it('natural ≥ mínimo → mantém o natural', () => {
    expect(aplicarMinimoForcado(500, 200)).toBe(500);
    expect(aplicarMinimoForcado(200, 200)).toBe(200);
  });
  it('valor inválido (≤0 / NaN / Infinity) → não força (degradação honesta)', () => {
    expect(aplicarMinimoForcado(10, 0)).toBe(10);
    expect(aplicarMinimoForcado(10, -5)).toBe(10);
    expect(aplicarMinimoForcado(10, NaN)).toBe(10);
    expect(aplicarMinimoForcado(10, Infinity)).toBe(10);
  });
  it('natural negativo/inválido não vira número fabricado', () => {
    expect(aplicarMinimoForcado(-5, null)).toBe(-5); // GREATEST puro; a RPC filtra qtde_natural>0 antes
  });
});

describe('descontoAplicavel — melhor faixa cujo volume_minimo ≤ q', () => {
  const curva = [{ volume_minimo: 100, desconto_promo_perc: 5 }, { volume_minimo: 300, desconto_promo_perc: 8 }];
  it('q abaixo de tudo → 0', () => { expect(descontoAplicavel(curva, 50)).toBe(0); });
  it('q na 1ª faixa → 5', () => { expect(descontoAplicavel(curva, 150)).toBe(5); });
  it('q na 2ª faixa → 8 (melhor)', () => { expect(descontoAplicavel(curva, 400)).toBe(8); });
});

describe('prazoAplicavel — prazo da faixa de MAIOR volume aplicável (não a primeira)', () => {
  const curva = [{ volume_minimo: 100, desconto_promo_perc: 0, prazo_perc: 0 }, { volume_minimo: 300, desconto_promo_perc: 10, prazo_perc: 12 }];
  it('q atinge a faixa alta → prazo dela (12), não o da primeira (0)', () => { expect(prazoAplicavel(curva, 300)).toBe(12); });
  it('q só na faixa baixa → prazo da baixa (0)', () => { expect(prazoAplicavel(curva, 150)).toBe(0); });
  it('q abaixo de tudo → null (cai no padrão no caller)', () => { expect(prazoAplicavel(curva, 50)).toBeNull(); });
  it('nenhuma faixa com prazo_perc → null', () => { expect(prazoAplicavel([{ volume_minimo: 100, desconto_promo_perc: 5 }], 200)).toBeNull(); });
  it('faixa aplicável (maior volume) SEM prazo → null, NÃO herda o prazo de uma faixa menor (re-Codex)', () => {
    const c = [{ volume_minimo: 100, desconto_promo_perc: 0, prazo_perc: 12 }, { volume_minimo: 300, desconto_promo_perc: 10 }];
    expect(prazoAplicavel(c, 300)).toBeNull(); // faixa 300 (aplicável) não tem prazo → padrão, não o 12 da faixa 100
  });
  it('empate de volume → maior prazo (conservador, determinístico, independe da ordem)', () => {
    const c1 = [{ volume_minimo: 300, desconto_promo_perc: 5, prazo_perc: 2 }, { volume_minimo: 300, desconto_promo_perc: 5, prazo_perc: 7 }];
    const c2 = [{ volume_minimo: 300, desconto_promo_perc: 5, prazo_perc: 7 }, { volume_minimo: 300, desconto_promo_perc: 5, prazo_perc: 2 }];
    expect(prazoAplicavel(c1, 300)).toBe(7);
    expect(prazoAplicavel(c2, 300)).toBe(7);
  });
});

describe('gerarCandidatos — q_base + thresholds + limites de aumento/ruptura, arredondados ao lote', () => {
  it('inclui q_base e os volume_minimo ≥ q_base', () => {
    const c = gerarCandidatos({
      q_base: 100, lote: 50, demanda_diaria: 10,
      curva: [{ volume_minimo: 100, desconto_promo_perc: 5 }, { volume_minimo: 300, desconto_promo_perc: 8 }],
      dias_ate_aumento: null, ruptura_dias: null,
    });
    expect(c).toContain(100);
    expect(c).toContain(300);
    expect(c.every((q) => q >= 100)).toBe(true);
  });
  it('inclui o limite do aumento (demanda × dias_ate_aumento) arredondado ao lote', () => {
    const c = gerarCandidatos({ q_base: 100, lote: 50, demanda_diaria: 10, curva: [], dias_ate_aumento: 30, ruptura_dias: null });
    expect(c).toContain(300); // 10×30 = 300 ≥ q_base
  });
});

describe('capitalExtra — extra carrega desde o dia 0 (cobertura do q_base + ½ da própria)', () => {
  it('fórmula = valor_extra × cm × ((q_base/d) + 0,5×(q_extra/d))/365', () => {
    // valor_extra=10000, cm=0.365, d=10, q_base=100 (10 dias), q_extra=50 (5 dias)
    // dias efetivos = 10 + 0,5×5 = 12,5 → 10000×0,365×12,5/365 = 125
    const r = capitalExtra({ valor_extra: 10000, cm_anual: 0.365, demanda_diaria: 10, q_base: 100, q_extra: 50 });
    expect(r).toBeCloseTo(125, 2);
  });
  it('demanda 0/null → 0 (não dá pra dimensionar tempo)', () => {
    expect(capitalExtra({ valor_extra: 10000, cm_anual: 0.2, demanda_diaria: null, q_base: 100, q_extra: 50 })).toBe(0);
  });
});

describe('aumentoEvitadoRs — só a qtd consumida APÓS a vigência', () => {
  it('qtd elegível = max(0, q_cand − max(q_base, demanda×dias_ate_aumento))', () => {
    // q_base 100, demanda 10, dias_ate_aumento 30 → consumo até vigência = 300; q_cand 400 → elegível 100
    // aumento 10%, preço 50 → 100×50×0,10 = 500
    const r = aumentoEvitadoRs({ q_cand: 400, q_base: 100, demanda_diaria: 10, dias_ate_aumento: 30, aumento_perc: 10, preco_unit: 50 });
    expect(r).toBeCloseTo(500, 2);
  });
  it('sem aumento/dias → 0', () => {
    expect(aumentoEvitadoRs({ q_cand: 400, q_base: 100, demanda_diaria: 10, dias_ate_aumento: null, aumento_perc: null, preco_unit: 50 })).toBe(0);
  });
  it('aumento vigente HOJE (dias_ate_aumento = 0) → 0 (sem janela pra antecipar, não credita fictício)', () => {
    expect(aumentoEvitadoRs({ q_cand: 400, q_base: 100, demanda_diaria: 10, dias_ate_aumento: 0, aumento_perc: 10, preco_unit: 50 })).toBe(0);
  });
});

describe('impactoPrazoRs — (prazo_cand% − prazo_padrão%) × valor_candidato; +encargo=custo', () => {
  it('encargo maior que o padrão → custo positivo (a subtrair)', () => {
    const r = impactoPrazoRs({ prazo_cand_perc: 3, prazo_padrao_perc: 1, valor_candidato: 20000 });
    expect(r).toBeCloseTo(400, 2); // delta 2% × 20000
  });
});

describe('freteIncrementalRs — só o % do valor (fixo/taxa por-pedido são SUNK no mesmo pedido)', () => {
  it('% sobre o valor extra', () => {
    expect(freteIncrementalRs({ valor_extra: 10000, frete_perc_valor: 2 })).toBeCloseTo(200, 2);
  });
  it('frete_perc nulo → 0', () => {
    expect(freteIncrementalRs({ valor_extra: 10000, frete_perc_valor: null })).toBe(0);
  });
});

describe('descontoIncrementalRs — desc(q_cand) − desc(q_base), campo atômico', () => {
  it('= q_cand×preço×desc%(q_cand) − q_base×preço×desc%(q_base)', () => {
    const curva = [{ volume_minimo: 100, desconto_promo_perc: 5 }, { volume_minimo: 300, desconto_promo_perc: 8 }];
    // q_base 100 (5%): 100×50×0,05=250; q_cand 300 (8%): 300×50×0,08=1200 → incremental 950
    const r = descontoIncrementalRs({ curva, q_cand: 300, q_base: 100, preco_unit: 50 });
    expect(r).toBeCloseTo(950, 2);
  });
});

const base: InsumoSku = {
  empresa: 'oben', sku: '123', fornecedor: 'F', preco_unit: 50, demanda_diaria: 10,
  qtde_base: 100, lote_minimo_fornecedor: 50, minimo_forcado_manual: null, cm_anual: 0.18,
  prazo_padrao_perc: 0, frete_perc_valor: 0, frete_fixo: 0, frete_taxa_pedido: 0,
  aumento_evitado_perc: null, dias_ate_aumento: null, ruptura_valor_estimado: null, ruptura_dias: null,
  curva_desconto: [{ volume_minimo: 300, desconto_promo_perc: 8 }], escopo: 'sku',
};

describe('avaliarComprarMais', () => {
  it('desconto que supera o capital extra → comprar_mais com net > 0', () => {
    const r = avaliarComprarMais(base);
    expect(r.recomendacao).toBe('comprar_mais');
    expect(r.q_candidata).toBe(300);
    expect(r.beneficio_liquido_rs).toBeGreaterThan(0);
    expect(r.desconto_rs).toBeCloseTo(1200, 0); // 300×50×0,08
  });
  it('desconto pequeno e capital alto → manter_base', () => {
    const r = avaliarComprarMais({ ...base, curva_desconto: [{ volume_minimo: 300, desconto_promo_perc: 0.1 }], cm_anual: 2 });
    expect(r.recomendacao).toBe('manter_base');
    expect(r.q_candidata).toBe(r.q_base);
  });
  it('escopo grupo → simulacao_parcial mesmo com net > 0', () => {
    const r = avaliarComprarMais({ ...base, escopo: 'grupo' });
    expect(r.recomendacao).toBe('simulacao_parcial');
  });
  it('sem demanda/qtde_base → falta_dado', () => {
    const r = avaliarComprarMais({ ...base, demanda_diaria: null, qtde_base: null });
    expect(r.recomendacao).toBe('falta_dado');
  });
  it('ruptura sempre 0 na fase 1 + flag', () => {
    const r = avaliarComprarMais({ ...base, ruptura_valor_estimado: 99999, ruptura_dias: 20 });
    expect(r.ruptura_evitada_rs).toBe(0);
    expect(r.flags.join(' ')).toMatch(/ruptura/i);
  });
});

describe('avaliarComprarMais — oportunidade só de aumento', () => {
  it('candidato qtd_oportunidade cobre pós-vigência → aumento evitado > 0 e comprar_mais', () => {
    // q_base = max(qtde_base 100, lote 50) = 100; consumo até vigência = 10×20 = 200;
    // qtd_oportunidade 400 → elegível = 400 − max(100,200) = 200; aumento 10%, preço 50 → 200×50×0,10 = 1000
    const r = avaliarComprarMais({ ...base, curva_desconto: [], aumento_evitado_perc: 10, dias_ate_aumento: 20, qtd_oportunidade: 400, cm_anual: 0.18 });
    expect(r.q_candidata).toBe(400);
    expect(r.aumento_evitado_rs).toBeGreaterThan(0);
    expect(r.recomendacao).toBe('comprar_mais');
  });
});

// NaN não é pego por `<= 0`: a conta seguia e a linha saía "manter_base" com confiança ALTA e net R$ NaN —
// veredito fabricado sobre número desconhecido. Inválido é falta de dado, com o campo nomeado.
describe('avaliarComprarMais — número inválido (NaN/Infinity) vira falta_dado', () => {
  const comAumento: InsumoSku = { ...base, aumento_evitado_perc: 10, dias_ate_aumento: 20, qtd_oportunidade: 400 };
  const casos: Array<[string, RegExp, (v: number) => Partial<InsumoSku>]> = [
    ['demanda_diaria', /demanda diária/, (v) => ({ demanda_diaria: v })],
    ['qtde_base', /quantidade base/, (v) => ({ qtde_base: v })],
    ['lote_minimo_fornecedor', /lote mínimo/, (v) => ({ lote_minimo_fornecedor: v })],
    ['minimo_forcado_manual', /mínimo forçado/, (v) => ({ minimo_forcado_manual: v })],
    ['prazo_padrao_perc', /prazo padrão/, (v) => ({ prazo_padrao_perc: v })],
    ['frete_perc_valor', /frete %/, (v) => ({ frete_perc_valor: v })],
    ['aumento_evitado_perc', /aumento anunciado/, (v) => ({ aumento_evitado_perc: v })],
    ['dias_ate_aumento', /dias até o aumento/, (v) => ({ dias_ate_aumento: v })],
    ['ruptura_dias', /dias de ruptura/, (v) => ({ ruptura_dias: v })],
    ['qtd_oportunidade', /quantidade da oportunidade/, (v) => ({ qtd_oportunidade: v })],
    ['curva: volume', /curva de desconto/, (v) => ({ curva_desconto: [{ volume_minimo: v, desconto_promo_perc: 8 }] })],
    ['curva: desconto', /curva de desconto/, (v) => ({ curva_desconto: [{ volume_minimo: 300, desconto_promo_perc: v }] })],
    ['curva: prazo', /curva de desconto/, (v) => ({ curva_desconto: [{ volume_minimo: 300, desconto_promo_perc: 8, prazo_perc: v }] })],
  ];

  it('controle: o mesmo insumo com números válidos decide comprar_mais', () => {
    expect(avaliarComprarMais(comAumento).recomendacao).toBe('comprar_mais');
  });

  for (const [campo, rotulo, troca] of casos) {
    it.each([NaN, Infinity, -Infinity])(`${campo} = %s`, (v) => {
      const r = avaliarComprarMais({ ...comAumento, ...troca(v) });
      expect(r.recomendacao).toBe('falta_dado');
      expect(r.confianca.nivel).toBe('baixa');
      expect(r.confianca.motivos.join(' ')).toMatch(rotulo);
      expect(r.flags.join(' ')).toMatch(rotulo);
      // Nada de NaN/Infinity escapando para a tela (somas do KPI e ordenação incluídas).
      for (const n of Object.values(r).filter((x): x is number => typeof x === 'number')) expect(n).toSatisfy(Number.isFinite);
    });
  }

  it('nomeia TODOS os campos inválidos, não só o primeiro', () => {
    const r = avaliarComprarMais({ ...base, demanda_diaria: NaN, frete_perc_valor: NaN });
    expect(r.confianca.motivos.join(' ')).toMatch(/demanda diária.*frete %/);
  });

  // Número finito, mas absurdo, estoura a conta: a saída também não pode carregar NaN/Infinity.
  it.each([
    ['preço', { preco_unit: 1e308 }],
    ['quantidade base', { qtde_base: 1e308 }],
    ['desconto', { curva_desconto: [{ volume_minimo: 300, desconto_promo_perc: 1e308 }] }],
  ] as Array<[string, Partial<InsumoSku>]>)('conta que estoura (%s = 1e308) → falta_dado', (_, troca) => {
    const r = avaliarComprarMais({ ...base, ...troca });
    expect(r.recomendacao).toBe('falta_dado');
    expect(r.beneficio_liquido_rs).toBe(0);
    expect(r.confianca.motivos.join(' ')).toMatch(/fora de faixa/i);
  });

  it('null continua sendo ausência legítima: sem prazo, frete, lote nem aumento ainda decide', () => {
    const r = avaliarComprarMais({ ...base, lote_minimo_fornecedor: null, prazo_padrao_perc: null, frete_perc_valor: null });
    expect(r.recomendacao).toBe('comprar_mais');
  });

  it('frete fixo/taxa inválidos não travam a decisão: são SUNK, fora do net marginal', () => {
    const r = avaliarComprarMais({ ...base, frete_fixo: NaN, frete_taxa_pedido: NaN });
    expect(r.recomendacao).toBe('comprar_mais');
    expect(r.beneficio_liquido_rs).toBe(avaliarComprarMais(base).beneficio_liquido_rs);
  });
});

// Negativo finito passava: frete −5% virava CRÉDITO de R$ e podia levar a "comprar_mais" (issue 4758).
describe('avaliarComprarMais — negativo onde só cabe zero ou mais vira falta_dado', () => {
  const comAumento: InsumoSku = { ...base, aumento_evitado_perc: 10, dias_ate_aumento: 20, qtd_oportunidade: 400 };
  // Sem desconto nem aumento, comprar mais só custa capital: a base vence. É o caso que o frete negativo virava.
  const semGanho: InsumoSku = { ...base, curva_desconto: [{ volume_minimo: 300, desconto_promo_perc: 0 }] };

  it('frete % negativo não decide compra (controle: com frete 0 o mesmo insumo mantém a base)', () => {
    expect(avaliarComprarMais(semGanho).recomendacao).toBe('manter_base');
    const r = avaliarComprarMais({ ...semGanho, frete_perc_valor: -50 });
    expect(r.recomendacao).toBe('falta_dado');
    expect(r.beneficio_liquido_rs).toBe(0);
  });

  it.each([
    ['demanda diária', { demanda_diaria: -1 }],
    ['quantidade base', { qtde_base: -1 }],
    ['lote mínimo', { lote_minimo_fornecedor: -50 }],
    ['mínimo forçado', { minimo_forcado_manual: -1 }],
    ['frete %', { frete_perc_valor: -0.01 }],
    ['aumento anunciado', { aumento_evitado_perc: -10 }],
    ['dias de ruptura', { ruptura_dias: -1 }],
    ['quantidade da oportunidade', { qtd_oportunidade: -1 }],
    ['curva de desconto', { curva_desconto: [{ volume_minimo: -300, desconto_promo_perc: 8 }] }],
    ['curva de desconto', { curva_desconto: [{ volume_minimo: 300, desconto_promo_perc: -8 }] }],
  ] as Array<[string, Partial<InsumoSku>]>)('%s negativo → falta_dado com o campo nomeado', (rotulo, troca) => {
    expect(avaliarComprarMais(comAumento).recomendacao).toBe('comprar_mais');
    const r = avaliarComprarMais({ ...comAumento, ...troca });
    expect(r.recomendacao).toBe('falta_dado');
    expect(r.confianca.motivos).toEqual([`Número inválido em: ${rotulo}.`]);
  });

  it.each([
    ['prazo padrão (desconto à vista)', { prazo_padrao_perc: -3 }],
    ['prazo da faixa', { curva_desconto: [{ volume_minimo: 300, desconto_promo_perc: 8, prazo_perc: -3 }] }],
    ['dias até o aumento (já em vigor)', { dias_ate_aumento: -5 }],
    ['zero no frete', { frete_perc_valor: 0 }],
  ] as Array<[string, Partial<InsumoSku>]>)('%s é legítimo e não trava', (_, troca) => {
    expect(avaliarComprarMais({ ...comAumento, ...troca }).recomendacao).toBe('comprar_mais');
  });
});

// Correções do adversarial review (Codex, 2026-06) — bugs em caminhos NÃO-testados.
// (Confirmados no spec 2026-05-25-otimizador-compras-design.md; semântica "comprar mais = aumentar
// o MESMO pedido" confirmada pelo founder → frete fixo/taxa por-pedido são SUNK, não incrementais.)
describe('avaliarComprarMais — correções do review adversarial (Codex)', () => {
  it('bug 1: frete fixo/taxa NÃO rebaixa comprar_mais (mesmo pedido → sunk, não incremental)', () => {
    // o frete_fixo/taxa seria pago no pedido base de qualquer forma → não é custo marginal de comprar mais.
    const r = avaliarComprarMais({ ...base, frete_fixo: 999999, frete_taxa_pedido: 999999 });
    expect(r.recomendacao).toBe('comprar_mais');
    expect(r.frete_incremental_rs).toBe(0); // só o % do valor entra; aqui frete_perc=0
  });
  it('bug 3: prazo da faixa de MAIOR volume aplicável, não a primeira (.find pegava a 1ª)', () => {
    // curva: 100→prazo 0, 300→prazo 12 (encargo). Comprando 300 o prazo aplicável é 12, não 0.
    const r = avaliarComprarMais({ ...base, prazo_padrao_perc: 0,
      curva_desconto: [{ volume_minimo: 100, desconto_promo_perc: 0, prazo_perc: 0 }, { volume_minimo: 300, desconto_promo_perc: 50, prazo_perc: 12 }] });
    expect(r.q_candidata).toBe(300);
    expect(r.impacto_prazo_rs).toBeCloseTo(1800, 0); // (12−0)% × 15000 (faixa 300), NÃO 0 (faixa 100)
  });
  it('cm_anual ≤ 0 → falta_dado (sem custo de capital não neta o carregamento; não assume custo 0)', () => {
    const r = avaliarComprarMais({ ...base, cm_anual: 0 });
    expect(r.recomendacao).toBe('falta_dado');
    expect(r.flags.join(' ')).toMatch(/capital/i);
  });
  it('preco_unit ≤ 0 / não-finito → falta_dado (preço desconhecido não vira "manter_base")', () => {
    // CONTROLE na mesma invocação: o `base` com preço real NÃO cai em falta_dado.
    expect(avaliarComprarMais(base).recomendacao).not.toBe('falta_dado');
    for (const preco_unit of [0, -1, Number.NaN]) {
      const r = avaliarComprarMais({ ...base, preco_unit });
      expect(r.recomendacao).toBe('falta_dado');
      expect(r.flags.join(' ')).toMatch(/Preço unitário ausente/);
    }
  });
});

describe('quantidadeCompraInteira', () => {
  it('arredonda PRA CIMA a poeira decimal do estoque (o bug 3,99996 → 4)', () => {
    expect(quantidadeCompraInteira(3.99996)).toBe(4);
    expect(quantidadeCompraInteira(9.99996)).toBe(10);
  });
  it('inteiro permanece inteiro (idempotente)', () => {
    expect(quantidadeCompraInteira(4)).toBe(4);
    expect(quantidadeCompraInteira(18)).toBe(18);
  });
  it('fração genuína também sobe (nunca sub-pedir)', () => {
    expect(quantidadeCompraInteira(3.01)).toBe(4);
    expect(quantidadeCompraInteira(0.0001)).toBe(1);
  });
  it('zero/negativo/limpo → 0 (linha zerada, sem fração)', () => {
    expect(quantidadeCompraInteira(0)).toBe(0);
    expect(quantidadeCompraInteira(-0.5)).toBe(0);
    expect(quantidadeCompraInteira(null)).toBe(0);
    expect(quantidadeCompraInteira(undefined)).toBe(0);
  });
  it('NaN/Infinity → 0 (degradação honesta, nunca propaga lixo)', () => {
    expect(quantidadeCompraInteira(NaN)).toBe(0);
    expect(quantidadeCompraInteira(Infinity)).toBe(0);
  });
});
