import { describe, expect, it } from 'vitest';
import type { PrimeContratoCliente } from '@/lib/prime/borda';
import type { PrimeExtratoMensal } from '@/types/prime';
import {
  extratoCongelado,
  formatMultiplo,
  multiploDaMensalidade,
  resumirExtratoCliente,
} from './extrato-cliente';

function linha(p: Partial<PrimeExtratoMensal>): PrimeExtratoMensal {
  return {
    assinatura_id: 'a1',
    customer_user_id: 'c1',
    status: 'ativa',
    competencia: '2026-11-01',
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

function contrato(p: Partial<PrimeContratoCliente>): PrimeContratoCliente {
  return { id: 'a1', status: 'ativa', data_inicio: '2026-10-01', data_fim: null, suspensa_em: null, ...p };
}

describe('resumirExtratoCliente', () => {
  it('sem contrato e sem linha = não é assinante (null), nunca um extrato zerado', () => {
    expect(resumirExtratoCliente([], [])).toBeNull();
  });

  it('linha sem contrato correspondente LANÇA (leituras discordam)', () => {
    expect(() => resumirExtratoCliente([linha({ assinatura_id: 'fantasma' })], [contrato({})])).toThrow(
      'sem contrato correspondente',
    );
    expect(() => resumirExtratoCliente([linha({})], [])).toThrow('sem contrato correspondente');
  });

  it('o topo é o mês mais recente do contrato vigente, venha a ordem que vier', () => {
    const r = resumirExtratoCliente(
      [linha({ competencia: '2026-10-01' }), linha({ competencia: '2026-12-01' }), linha({ competencia: '2026-11-01' })],
      [contrato({})],
    );
    expect(r?.atual?.competencia).toBe('2026-12-01');
    expect(r?.historico.map((l) => l.competencia)).toEqual(['2026-12-01', '2026-11-01', '2026-10-01']);
    expect(r?.variosContratos).toBe(false);
  });

  it('cancelou e recontratou no mesmo mês: a ATIVA vence mesmo com id "maior"', () => {
    const r = resumirExtratoCliente(
      [
        linha({ assinatura_id: 'zz-nova', status: 'ativa', competencia: '2026-12-01', mensalidade_contratada: 129 }),
        linha({ assinatura_id: 'aa-velha', status: 'cancelada', competencia: '2026-12-01', mensalidade_contratada: 99 }),
      ],
      [
        contrato({ id: 'aa-velha', status: 'cancelada', data_inicio: '2026-08-01' }),
        contrato({ id: 'zz-nova', status: 'ativa', data_inicio: '2026-12-15' }),
      ],
    );
    expect(r?.contrato.id).toBe('zz-nova');
    expect(r?.atual?.mensalidade_contratada).toBe(129);
    expect(r?.historico.map((l) => l.assinatura_id)).toEqual(['zz-nova', 'aa-velha']);
    expect(r?.variosContratos).toBe(true);
  });

  it('defesa: status vigente pesa ANTES da data (ativa antiga vence cancelada de início mais novo)', () => {
    const r = resumirExtratoCliente(
      [],
      [
        contrato({ id: 'cancelada-nova', status: 'cancelada', data_inicio: '2026-12-01' }),
        contrato({ id: 'ativa-antiga', status: 'ativa', data_inicio: '2026-01-01' }),
      ],
    );
    expect(r?.contrato.id).toBe('ativa-antiga');
  });

  it('duas canceladas: vence a de início mais RECENTE, não a de id menor', () => {
    const r = resumirExtratoCliente(
      [],
      [
        contrato({ id: 'aa', status: 'cancelada', data_inicio: '2026-01-01' }),
        contrato({ id: 'zz', status: 'cancelada', data_inicio: '2026-06-01' }),
      ],
    );
    expect(r?.contrato.id).toBe('zz');
  });

  it('contrato que ainda não começou: atual = null (não é "não assinante")', () => {
    const r = resumirExtratoCliente([], [contrato({ data_inicio: '2099-01-01' })]);
    expect(r).not.toBeNull();
    expect(r?.atual).toBeNull();
  });

  it('não muta o array recebido', () => {
    const entrada = [linha({ competencia: '2026-10-01' }), linha({ competencia: '2026-12-01' })];
    resumirExtratoCliente(entrada, [contrato({})]);
    expect(entrada[0].competencia).toBe('2026-10-01');
  });
});

describe('multiploDaMensalidade', () => {
  it('mês sem lançamento com valor → null (ausente ≠ 0×)', () => {
    expect(multiploDaMensalidade(linha({ monetizado_total: null }))).toBeNull();
  });

  it('valor dos benefícios ÷ mensalidade contratada', () => {
    expect(multiploDaMensalidade(linha({ monetizado_total: 238, mensalidade_contratada: 119 }))).toBe(2);
  });

  it('com dentes além da franquia → null (o excedente é faturado à parte; o múltiplo seria inflado)', () => {
    expect(
      multiploDaMensalidade(linha({ monetizado_total: 150, mensalidade_contratada: 100, dentes_excedentes: 50 })),
    ).toBeNull();
  });

  it('mensalidade não positiva → null (sem razão a afirmar)', () => {
    expect(multiploDaMensalidade(linha({ monetizado_total: 100, mensalidade_contratada: 0 }))).toBeNull();
  });
});

describe('formatMultiplo / extratoCongelado', () => {
  it('uma casa, vírgula; positivo abaixo de 0,1 nunca vira "0,0×"', () => {
    expect(formatMultiplo(2)).toBe('2,0×');
    expect(formatMultiplo(2.44)).toBe('2,4×');
    expect(formatMultiplo(0.01)).toBe('menos de 0,1×');
    expect(formatMultiplo(0)).toBe('0,0×');
  });

  it('só a ativa anda; suspensa e cancelada estão congeladas', () => {
    expect(extratoCongelado('ativa')).toBe(false);
    expect(extratoCongelado('suspensa')).toBe(true);
    expect(extratoCongelado('cancelada')).toBe(true);
  });
});
