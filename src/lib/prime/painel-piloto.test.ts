import { describe, expect, it } from 'vitest';
import type { PrimeExtratoMensal } from '@/types/prime';
import {
  coberturaDoExtrato,
  formatPontos,
  formatVariacao,
  resumirPainelPiloto,
  type LinhaPainelPiloto,
} from './painel-piloto';

function linha(p: Partial<LinhaPainelPiloto>): LinhaPainelPiloto {
  return {
    braco: 'oferta',
    mes_relativo: -1,
    clientes: 2,
    clientes_com_compra: 1,
    receita_pedidos: 0,
    receita_servicos_sc: 0,
    media_pedidos_por_cliente: 0,
    media_servicos_sc_por_cliente: 0,
    membros: 2,
    aderiram: 1,
    registrados_apos_convite: 0,
    sc_sem_cliente_valor: 0,
    membros_no_comparativo: 2,
    horizonte: 2,
    colisoes_identidade: 0,
    receita_itens: 0,
    receita_itens_cmc: 0,
    margem_cmc: 0,
    media_margem_cmc_por_cliente: 0,
    ...p,
  };
}

/** −2, −1 de base; 0 (mês do convite, misto); +1, +2 de piloto. Receita TOTAL do mês com 2 clientes. */
function braco(b: 'oferta' | 'controle', base: number, mes0: number, piloto: number, sc = 0) {
  return [
    linha({ braco: b, mes_relativo: -2, receita_pedidos: base, receita_servicos_sc: sc }),
    linha({ braco: b, mes_relativo: -1, receita_pedidos: base, receita_servicos_sc: sc }),
    linha({ braco: b, mes_relativo: 0, receita_pedidos: mes0 }),
    linha({ braco: b, mes_relativo: 1, receita_pedidos: piloto, receita_servicos_sc: sc * 2 }),
    linha({ braco: b, mes_relativo: 2, receita_pedidos: piloto, receita_servicos_sc: sc * 2 }),
  ];
}

/** Margem: base −2,−1 e piloto +1,+2; `cob` = cobertura de CMC (base, piloto) sobre receita de itens 1000/mês. */
function bracoMargem(b: 'oferta' | 'controle', mBase: number, mPiloto: number, cob: [number, number] = [0.9, 0.9]) {
  const l = (rel: number, m: number, c: number) =>
    linha({ braco: b, mes_relativo: rel, margem_cmc: m, receita_pedidos: 1000, receita_itens: 1000, receita_itens_cmc: 1000 * c });
  return [l(-2, mBase, cob[0]), l(-1, mBase, cob[0]), l(0, 99999, 0), l(1, mPiloto, cob[1]), l(2, mPiloto, cob[1])];
}

describe('margem só com CMC real, piso de 80% (PR-6)', () => {
  it('cobertura ≥ 80% nos 4 períodos: delta de margem = variação oferta − controle', () => {
    const r = resumirPainelPiloto([...bracoMargem('oferta', 200, 260), ...bracoMargem('controle', 200, 210)]);
    expect(r?.oferta?.margem.base).toBe(100);
    expect(r?.oferta?.margem.piloto).toBe(130);
    expect(r?.oferta?.margem.variacao).toBeCloseTo(0.3, 10);
    expect(r?.oferta?.coberturaCmc).toEqual({ base: 0.9, piloto: 0.9 });
    expect(r?.diferencaMargem).toBeCloseTo(0.25, 10);
  });

  it('exatamente 80% passa; 79,9% em QUALQUER período de QUALQUER braço suprime o delta', () => {
    expect(
      resumirPainelPiloto([...bracoMargem('oferta', 200, 260, [0.8, 0.8]), ...bracoMargem('controle', 200, 210, [0.8, 0.8])])
        ?.diferencaMargem,
    ).not.toBeNull();
    for (const [o, c] of [
      [[0.799, 0.9], [0.9, 0.9]],
      [[0.9, 0.799], [0.9, 0.9]],
      [[0.9, 0.9], [0.799, 0.9]],
      [[0.9, 0.9], [0.9, 0.799]],
    ] as [[number, number], [number, number]][]) {
      const r = resumirPainelPiloto([...bracoMargem('oferta', 200, 260, o), ...bracoMargem('controle', 200, 210, c)]);
      expect(r?.diferencaMargem).toBeNull();
    }
  });

  it('sem receita de itens no período = cobertura null, NÃO 0% nem 100% — e suprime', () => {
    const semItens = bracoMargem('controle', 200, 210).map((l) => ({ ...l, receita_itens: 0, receita_itens_cmc: 0 }));
    const r = resumirPainelPiloto([...bracoMargem('oferta', 200, 260), ...semItens]);
    expect(r?.controle?.coberturaCmc).toEqual({ base: null, piloto: null });
    expect(r?.diferencaMargem).toBeNull();
  });

  it('colisão de identidade suprime a margem também', () => {
    const r = resumirPainelPiloto(
      [...bracoMargem('oferta', 200, 260), ...bracoMargem('controle', 200, 210)].map((l) => ({ ...l, colisoes_identidade: 1 })),
    );
    expect(r?.diferencaMargem).toBeNull();
  });

  it('80% exato em ponto flutuante (0,04 ÷ 0,05) passa: comparação 5×coberta ≥ 4×total', () => {
    const tiny = (b: 'oferta' | 'controle', m: number) =>
      [-2, -1, 1, 2].map((rel) =>
        linha({ braco: b, mes_relativo: rel, margem_cmc: m, receita_pedidos: 0.05, receita_itens: 0.05, receita_itens_cmc: 0.04 }),
      );
    const r = resumirPainelPiloto([...tiny('oferta', 0.01), ...tiny('controle', 0.01)]);
    expect(r?.oferta?.motivoMargem).toBeNull();
    expect(r?.diferencaMargem).not.toBeNull();
  });

  it('itens ≠ total dos pedidos (pedido sem itens, preço nulo, desconto não apurado) suprime: nao_conciliado', () => {
    const lacuna = bracoMargem('oferta', 200, 260).map((l) =>
      l.mes_relativo === 1 ? { ...l, receita_pedidos: 1020 } : l,
    ); // piloto: 2020 de pedidos × 2000 de itens = 0,99% → passa; +1 vira 1020 sozinho
    expect(resumirPainelPiloto([...lacuna, ...bracoMargem('controle', 200, 210)])?.oferta?.motivoMargem).toBeNull();
    const grande = bracoMargem('oferta', 200, 260).map((l) =>
      l.mes_relativo === 1 ? { ...l, receita_pedidos: 1100 } : l,
    );
    const r = resumirPainelPiloto([...grande, ...bracoMargem('controle', 200, 210)]);
    expect(r?.oferta?.motivoMargem).toBe('nao_conciliado');
    expect(r?.oferta?.margem.variacao).toBeNull();
    expect(r?.diferencaMargem).toBeNull();
  });

  it('piloto com vendas mas NENHUM item com CMC: margem do piloto é null (não R$ 0) e a célula não afirma −100%', () => {
    const semCmc = bracoMargem('oferta', 200, 0).map((l) =>
      l.mes_relativo >= 1 ? { ...l, receita_itens_cmc: 0 } : l,
    );
    const r = resumirPainelPiloto([...semCmc, ...bracoMargem('controle', 200, 210)]);
    expect(r?.oferta?.margem.piloto).toBeNull();
    expect(r?.oferta?.margem.variacao).toBeNull();
    expect(r?.oferta?.motivoMargem).toBe('abaixo_piso');
    expect(r?.oferta?.coberturaCmc.piloto).toBe(0);
  });

  it('front publicado ANTES da migration (colunas de margem ausentes → NaN): margem NÃO afirmada', () => {
    const semColunas = (b: 'oferta' | 'controle') =>
      braco(b, 200, 0, 250).map((l) => {
        const { receita_itens: _a, receita_itens_cmc: _b, margem_cmc: _c, media_margem_cmc_por_cliente: _d, ...velha } = l;
        return velha as unknown as LinhaPainelPiloto;
      });
    const r = resumirPainelPiloto([...semColunas('oferta'), ...semColunas('controle')]);
    expect(r?.oferta?.motivoMargem).toBe('sem_itens');
    expect(r?.oferta?.margem).toEqual({ base: null, piloto: null, variacao: null });
    expect(r?.oferta?.coberturaCmc).toEqual({ base: null, piloto: null });
    expect(r?.diferencaMargem).toBeNull();
    expect(r?.diferencaPedidos).not.toBeNull(); // a receita (colunas antigas) segue funcionando
  });

  it('staff sem cap_custo_ler (colunas de custo NULL): sem_permissao, nunca "cobertura 0%" nem margem R$ 0', () => {
    const mascarar = (ls: LinhaPainelPiloto[]) =>
      ls.map((l) => ({ ...l, receita_itens_cmc: null, margem_cmc: null, media_margem_cmc_por_cliente: null }));
    const r = resumirPainelPiloto([...mascarar(bracoMargem('oferta', 200, 260)), ...mascarar(bracoMargem('controle', 200, 210))]);
    expect(r?.oferta?.motivoMargem).toBe('sem_permissao');
    expect(r?.oferta?.margem).toEqual({ base: null, piloto: null, variacao: null });
    expect(r?.oferta?.coberturaCmc).toEqual({ base: null, piloto: null });
    expect(r?.diferencaMargem).toBeNull();
  });

  it('o mês 0 fica fora da cobertura e da margem', () => {
    const r = resumirPainelPiloto([...bracoMargem('oferta', 200, 260), ...bracoMargem('controle', 200, 210)]);
    expect(r?.oferta?.margem.base).toBe(100); // 99999 do mês 0 não entrou
  });
});

describe('resumirPainelPiloto', () => {
  it('coorte vazia = null, nunca um painel de zeros', () => {
    expect(resumirPainelPiloto([])).toBeNull();
  });

  it('oferta × controle por série; o mês 0 (misto) fica FORA da base e do piloto', () => {
    const r = resumirPainelPiloto([...braco('oferta', 200, 99999, 250, 10), ...braco('controle', 200, 99999, 210)]);
    expect(r?.oferta?.pedidos).toEqual({ base: 100, piloto: 125, variacao: 0.25 });
    expect(r?.controle?.pedidos.variacao).toBeCloseTo(0.05, 10);
    expect(r?.diferencaPedidos).toBeCloseTo(0.2, 10);
    expect(r?.oferta?.servicosSc.variacao).toBeCloseTo(1, 10);
    expect(r?.diferencaServicosSc).toBeNull(); // controle sem SC na base → variação indefinida → sem diferença
    expect(r?.horizonte).toBe(2);
  });

  it('média ponderada por cliente-mês (entradas escalonadas), não média das médias', () => {
    const r = resumirPainelPiloto([
      linha({ mes_relativo: -1, clientes: 3, receita_pedidos: 300 }),
      linha({ mes_relativo: 1, clientes: 1, receita_pedidos: 300 }),
      linha({ mes_relativo: 2, clientes: 3, receita_pedidos: 300 }),
    ]);
    // (300+300)/(1+3) = 150; a média das médias seria (300+100)/2 = 200.
    expect(r?.oferta?.pedidos.piloto).toBe(150);
  });

  it('sem controle → controle null e diferença null (não "0 p.p.")', () => {
    const r = resumirPainelPiloto(braco('oferta', 200, 0, 250));
    expect(r?.controle).toBeNull();
    expect(r?.diferencaPedidos).toBeNull();
  });

  it('base zero → variação null (não Infinity nem 0); a base fica medida como 0', () => {
    const r = resumirPainelPiloto(braco('oferta', 0, 0, 250));
    expect(r?.oferta?.pedidos.base).toBe(0);
    expect(r?.oferta?.pedidos.variacao).toBeNull();
  });

  it('só até o mês 0 → piloto e variação null', () => {
    const r = resumirPainelPiloto(braco('oferta', 200, 999, 250).filter((l) => l.mes_relativo <= 0));
    expect(r?.oferta?.pedidos.piloto).toBeNull();
    expect(r?.oferta?.pedidos.variacao).toBeNull();
  });

  it('título SC sem cliente no período → delta SC suprimido (série parcial); pedidos seguem', () => {
    const r = resumirPainelPiloto(
      [...braco('oferta', 200, 0, 250, 10), ...braco('controle', 200, 0, 210, 10)].map((l) => ({ ...l, sc_sem_cliente_valor: 40 })),
    );
    expect(r?.diferencaServicosSc).toBeNull();
    expect(r?.diferencaPedidos).toBeCloseTo(0.2, 10);
  });

  it('colisão de identidade → os dois deltas suspensos', () => {
    const r = resumirPainelPiloto(
      [...braco('oferta', 200, 0, 250, 10), ...braco('controle', 200, 0, 210, 10)].map((l) => ({ ...l, colisoes_identidade: 1 })),
    );
    expect(r?.diferencaPedidos).toBeNull();
    expect(r?.diferencaServicosSc).toBeNull();
    expect(r?.colisoesIdentidade).toBe(1);
  });

  it('repassa adesão, registro tardio e o SC sem cliente', () => {
    const r = resumirPainelPiloto(
      braco('oferta', 1, 1, 1).map((l) => ({ ...l, membros: 5, aderiram: 3, registrados_apos_convite: 2, sc_sem_cliente_valor: 40 })),
    );
    expect(r?.oferta).toMatchObject({ membros: 5, noComparativo: 2, aderiram: 3, registradosAposConvite: 2 });
    expect(r?.scSemClienteValor).toBe(40);
  });
});

function ext(p: Partial<PrimeExtratoMensal>): PrimeExtratoMensal {
  return {
    assinatura_id: 'a1',
    customer_user_id: 'c1',
    status: 'ativa',
    competencia: '2027-01-01',
    mensalidade_contratada: 119,
    monetizado_total: null,
    dentes_usados: null,
    dentes_bonus: null,
    franquia_total: 200,
    dentes_restantes: 200,
    dentes_excedentes: 0,
    usos_operacionais: 0,
    n_registros: 0,
    ...p,
  };
}

describe('coberturaDoExtrato', () => {
  const CORRENTE = '2027-03-01';
  it('sem mês fechado → null', () => {
    expect(coberturaDoExtrato([ext({ competencia: CORRENTE })], CORRENTE)).toBeNull();
  });

  it('conta ≥ mensalidade; "nenhum registrado" entra no denominador e não alcança; corrente fora', () => {
    const r = coberturaDoExtrato(
      [
        ext({ competencia: '2027-01-01', monetizado_total: 119 }),
        ext({ competencia: '2027-02-01', monetizado_total: 118.99 }),
        ext({ competencia: '2027-02-01', assinatura_id: 'a2', monetizado_total: null }),
        ext({ competencia: CORRENTE, monetizado_total: 9999 }),
      ],
      CORRENTE,
    );
    expect(r).toEqual({ alcancou: 1, total: 3 });
  });
});

describe('formatação', () => {
  it('sinal explícito, uma casa, vírgula', () => {
    expect(formatVariacao(0.25)).toBe('+25,0%');
    expect(formatVariacao(-0.04)).toBe('−4,0%');
    expect(formatVariacao(0)).toBe('0,0%');
    expect(formatPontos(0.2)).toBe('+20,0 p.p.');
  });
});
