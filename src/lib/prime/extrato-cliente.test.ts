import { describe, expect, it } from 'vitest';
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

describe('resumirExtratoCliente', () => {
  it('sem linha = sem assinatura (null), nunca um extrato zerado', () => {
    expect(resumirExtratoCliente([])).toBeNull();
  });

  it('o topo é o mês mais recente, venha a ordem que vier', () => {
    const r = resumirExtratoCliente([
      linha({ competencia: '2026-10-01' }),
      linha({ competencia: '2026-12-01' }),
      linha({ competencia: '2026-11-01' }),
    ]);
    expect(r?.atual.competencia).toBe('2026-12-01');
    expect(r?.historico.map((l) => l.competencia)).toEqual(['2026-12-01', '2026-11-01', '2026-10-01']);
  });

  it('mesmo mês em duas assinaturas: a ativa vence a cancelada', () => {
    const r = resumirExtratoCliente([
      linha({ assinatura_id: 'velha', status: 'cancelada', competencia: '2026-12-01' }),
      linha({ assinatura_id: 'nova', status: 'ativa', competencia: '2026-12-01' }),
    ]);
    expect(r?.atual.assinatura_id).toBe('nova');
  });

  it('não muta o array recebido', () => {
    const entrada = [linha({ competencia: '2026-10-01' }), linha({ competencia: '2026-12-01' })];
    resumirExtratoCliente(entrada);
    expect(entrada[0].competencia).toBe('2026-10-01');
  });
});

describe('multiploDaMensalidade', () => {
  it('mês sem lançamento monetizável → null (ausente ≠ 0×)', () => {
    expect(multiploDaMensalidade(linha({ monetizado_total: null }))).toBeNull();
  });

  it('lançamento que soma zero é fato medido → 0', () => {
    expect(multiploDaMensalidade(linha({ monetizado_total: 0 }))).toBe(0);
  });

  it('valor de tabela ÷ mensalidade contratada', () => {
    expect(multiploDaMensalidade(linha({ monetizado_total: 238, mensalidade_contratada: 119 }))).toBe(2);
  });

  it('mensalidade não positiva → null (sem razão a afirmar)', () => {
    expect(multiploDaMensalidade(linha({ monetizado_total: 100, mensalidade_contratada: 0 }))).toBeNull();
  });
});

describe('formatMultiplo / extratoCongelado', () => {
  it('uma casa, vírgula', () => {
    expect(formatMultiplo(2)).toBe('2,0×');
    expect(formatMultiplo(1.25)).toMatch(/^1,[23]×$/);
  });

  it('só a ativa anda; suspensa e cancelada estão congeladas', () => {
    expect(extratoCongelado(linha({ status: 'ativa' }))).toBe(false);
    expect(extratoCongelado(linha({ status: 'suspensa' }))).toBe(true);
    expect(extratoCongelado(linha({ status: 'cancelada' }))).toBe(true);
  });
});
