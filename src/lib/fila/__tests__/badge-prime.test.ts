import { describe, expect, it } from 'vitest';
import { badgesPrimeDaCarteira, rotuloBadgePrime, type LinhaBadgePrime } from '../badge-prime';

const MES = '2026-12-01';
const linha = (o: Partial<LinhaBadgePrime> = {}): LinhaBadgePrime => ({
  customer_user_id: 'c1',
  status: 'ativa',
  competencia: MES,
  franquia_total: 200,
  dentes_restantes: 200,
  dentes_excedentes: 0,
  n_registros: 0,
  ...o,
});

describe('badgesPrimeDaCarteira', () => {
  it('sem registro no mês é "sem uso registrado", nunca franquia cheia', () => {
    const b = badgesPrimeDaCarteira([linha()], MES).get('c1');
    expect(b).toEqual({ tipo: 'sem_uso_registrado', franquia: 200 });
    expect(rotuloBadgePrime(b!)).toBe('Prime · sem uso registrado no mês');
  });

  it('com registro mostra os dentes restantes', () => {
    const b = badgesPrimeDaCarteira([linha({ n_registros: 2, dentes_restantes: 120 })], MES).get('c1');
    expect(b).toEqual({ tipo: 'restam', restantes: 120, franquia: 200 });
    expect(rotuloBadgePrime(b!)).toBe('Prime · restam 120 de 200 dentes');
  });

  it('franquia zerada vira "esgotada" com o excedente', () => {
    const b = badgesPrimeDaCarteira([linha({ n_registros: 3, dentes_restantes: 0, dentes_excedentes: 30 })], MES).get('c1');
    expect(b).toEqual({ tipo: 'esgotada', excedentes: 30, franquia: 200 });
    expect(rotuloBadgePrime(b!)).toBe('Prime · franquia esgotada (+30 dentes)');
    expect(rotuloBadgePrime({ tipo: 'esgotada', excedentes: 0, franquia: 200 })).toBe('Prime · franquia esgotada');
  });

  it('suspensa, cancelada e mês passado não geram badge', () => {
    const m = badgesPrimeDaCarteira(
      [
        linha({ customer_user_id: 's', status: 'suspensa' }),
        linha({ customer_user_id: 'x', status: 'cancelada' }),
        linha({ customer_user_id: 'p', competencia: '2026-11-01' }),
      ],
      MES,
    );
    expect(m.size).toBe(0);
  });

  it('duas assinaturas ativas no mesmo mês: não escolhe uma, diz só "Prime"', () => {
    const b = badgesPrimeDaCarteira([linha(), linha({ n_registros: 1, dentes_restantes: 10 })], MES).get('c1');
    expect(b).toEqual({ tipo: 'ambigua' });
    expect(rotuloBadgePrime(b!)).toBe('Prime');
  });

  it('cliente sem linha não tem entrada no mapa', () => {
    expect(badgesPrimeDaCarteira([linha()], MES).has('outro')).toBe(false);
  });
});
