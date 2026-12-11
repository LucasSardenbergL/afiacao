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
