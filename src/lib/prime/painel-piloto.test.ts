import { describe, expect, it } from 'vitest';
import type { PrimeExtratoMensal } from '@/types/prime';
import {
  coberturaDoExtrato,
  formatVariacao,
  resumirPainelPiloto,
  type LinhaPainelPiloto,
} from './painel-piloto';

const CORRENTE = '2027-03-01';

function linha(p: Partial<LinhaPainelPiloto>): LinhaPainelPiloto {
  return {
    grupo: 'assinante',
    competencia: '2026-12-01',
    inicio_piloto: '2027-01-10',
    clientes: 2,
    clientes_com_receita: 1,
    receita_pedidos: 0,
    receita_servicos_sc: 0,
    receita_total: 0,
    receita_media_por_cliente: 0,
    controle_contaminado: 0,
    ...p,
  };
}

/** base = out..dez (3 meses), piloto fechado = jan..fev, corrente = mar (fora). */
function serie(grupo: 'assinante' | 'controle', base: number, piloto: number, corrente: number, clientes = 2) {
  return [
    ...['2026-10-01', '2026-11-01', '2026-12-01'].map((c) =>
      linha({ grupo, competencia: c, receita_media_por_cliente: base, clientes }),
    ),
    ...['2027-01-01', '2027-02-01'].map((c) =>
      linha({ grupo, competencia: c, receita_media_por_cliente: piloto, clientes }),
    ),
    linha({ grupo, competencia: CORRENTE, receita_media_por_cliente: corrente, clientes }),
  ];
}

describe('resumirPainelPiloto', () => {
  it('sem linha = piloto não começou (null), nunca um painel de zeros', () => {
    expect(resumirPainelPiloto([], CORRENTE)).toBeNull();
  });

  it('base × piloto por grupo; o mês corrente (parcial) fica FORA da média do piloto', () => {
    const r = resumirPainelPiloto([...serie('assinante', 100, 125, 99999), ...serie('controle', 100, 105, 99999)], CORRENTE);
    expect(r?.mesesBase).toBe(3);
    expect(r?.mesesPilotoFechados).toBe(2);
    expect(r?.assinante.mediaBase).toBe(100);
    expect(r?.assinante.mediaPiloto).toBe(125);
    expect(r?.assinante.variacao).toBeCloseTo(0.25, 10);
    expect(r?.controle?.variacao).toBeCloseTo(0.05, 10);
    expect(r?.diferencaEmPontos).toBeCloseTo(0.2, 10);
  });

  it('o mês de INÍCIO conta como piloto mesmo com início no meio do mês', () => {
    const r = resumirPainelPiloto(serie('assinante', 100, 200, 0), CORRENTE);
    expect(r?.assinante.mediaPiloto).toBe(200);
  });

  it('sem grupo controle → controle null e diferença null (não "0 pontos")', () => {
    const r = resumirPainelPiloto(serie('assinante', 100, 125, 0), CORRENTE);
    expect(r?.controle).toBeNull();
    expect(r?.diferencaEmPontos).toBeNull();
  });

  it('controle com 0 clientes (todos viraram assinantes) → null', () => {
    const r = resumirPainelPiloto(
      [...serie('assinante', 100, 125, 0), ...serie('controle', 0, 0, 0, 0)],
      CORRENTE,
    );
    expect(r?.controle).toBeNull();
  });

  it('base zero → variação null (divisão sem sentido), não Infinity nem 0', () => {
    const r = resumirPainelPiloto(serie('assinante', 0, 125, 0), CORRENTE);
    expect(r?.assinante.mediaBase).toBe(0);
    expect(r?.assinante.variacao).toBeNull();
  });

  it('piloto ainda sem mês fechado → mediaPiloto e variação null', () => {
    const r = resumirPainelPiloto(
      [
        linha({ competencia: '2026-12-01', receita_media_por_cliente: 100, inicio_piloto: '2027-03-05' }),
        linha({ competencia: CORRENTE, receita_media_por_cliente: 999, inicio_piloto: '2027-03-05' }),
      ],
      CORRENTE,
    );
    expect(r?.mesesPilotoFechados).toBe(0);
    expect(r?.assinante.mediaPiloto).toBeNull();
    expect(r?.assinante.variacao).toBeNull();
  });

  it('repassa o controle contaminado', () => {
    const r = resumirPainelPiloto(serie('assinante', 1, 1, 1).map((l) => ({ ...l, controle_contaminado: 2 })), CORRENTE);
    expect(r?.controleContaminado).toBe(2);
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
  it('sem mês fechado → null', () => {
    expect(coberturaDoExtrato([ext({ competencia: CORRENTE })], CORRENTE)).toBeNull();
  });

  it('conta ≥ mensalidade; "nenhum registrado" entra no denominador e não alcança; corrente fora', () => {
    const r = coberturaDoExtrato(
      [
        ext({ competencia: '2027-01-01', monetizado_total: 119 }), // alcançou (igual)
        ext({ competencia: '2027-02-01', monetizado_total: 118.99 }), // não
        ext({ competencia: '2027-02-01', assinatura_id: 'a2', monetizado_total: null }), // não, mas conta
        ext({ competencia: CORRENTE, monetizado_total: 9999 }), // fora
      ],
      CORRENTE,
    );
    expect(r).toEqual({ alcancou: 1, total: 3 });
  });
});

describe('formatVariacao', () => {
  it('sinal explícito, uma casa, vírgula', () => {
    expect(formatVariacao(0.25)).toBe('+25,0%');
    expect(formatVariacao(-0.04)).toBe('−4,0%');
    expect(formatVariacao(0)).toBe('0,0%');
  });
});
