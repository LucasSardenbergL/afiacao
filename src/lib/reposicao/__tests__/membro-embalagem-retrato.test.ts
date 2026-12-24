import { describe, expect, it } from 'vitest';
import { descreverMotivo, diagnosticarMembro, type LeituraMembro, referenciaDoSync } from '../membro-embalagem-retrato';

// Espelha os casos V3/I1–I9 de db/test-gate-estoque-nao-confirmado.sh: a tela tem de apontar quem o motor travou.
const REF = '2026-12-22T15:00:00Z';
const AGORA = Date.parse(REF);
const FUTURO = '2026-12-25T15:00:00Z';
const VELHO = '2026-11-22T15:00:00Z';
const H23 = '2026-12-21T16:00:00Z';
const m = (o: Partial<LeituraMembro> & { fis?: number; pend?: number; em?: string | null }): LeituraMembro => ({
  ativoNoOmie: o.ativoNoOmie === undefined ? false : o.ativoNoOmie,
  estoque: o.estoque === undefined ? { fisico: o.fis ?? 0, pendente: o.pend ?? 0, sincronizadoEm: o.em === undefined ? REF : o.em } : o.estoque,
  posicao: o.posicao ?? null,
});
const motivo = (l: LeituraMembro, ref: string | null = REF) => diagnosticarMembro(l, ref, AGORA).motivo;

describe('diagnosticarMembro — mesmo voto do motor', () => {
  it.each([
    ['V3 ativo velho alto', m({ ativoNoOmie: true, fis: 90, em: VELHO }), 'retrato_antigo'],
    ['ativo velho zerado também trava', m({ ativoNoOmie: true, em: VELHO }), 'retrato_antigo'],
    ['status ausente conta como ativo', m({ ativoNoOmie: null, em: VELHO }), 'retrato_antigo'],
    ['I1 inativo físico velho', m({ fis: 90, em: VELHO }), 'retrato_antigo'],
    ['I2 inativo pendente velho', m({ pend: 90, em: VELHO }), 'retrato_antigo'],
    ['I3 inativo fresco', m({ fis: 90 }), null],
    ['I4 inativo velho zerado', m({ em: VELHO }), 'retrato_antigo_zerado'],
    ['I5 posição velha de inativo', m({ posicao: { saldo: 90, sincronizadoEm: VELHO } }), 'posicao_congelada'],
    ['I7 posição fresca de inativo', m({ posicao: { saldo: 90, sincronizadoEm: REF } }), null],
    ['I8 posição velha zero', m({ posicao: { saldo: 0, sincronizadoEm: VELHO } }), null],
    ['I9 posição (data ausente ou no futuro)', m({ posicao: { saldo: 90, sincronizadoEm: null } }), 'posicao_congelada'],
    ['posição velha ABAIXO do físico não soma', m({ fis: 90, posicao: { saldo: 10, sincronizadoEm: VELHO } }), null],
    ['posição velha de membro ATIVO não vota no motor', m({ ativoNoOmie: true, posicao: { saldo: 90, sincronizadoEm: VELHO } }), null],
    ['23 h está dentro do limiar', m({ fis: 90, em: H23 }), null],
    ['estoque sem data é de época desconhecida', m({ fis: 90, em: null }), 'retrato_antigo'],
    ['estoque com data no futuro também', m({ fis: 90, em: FUTURO }), 'retrato_antigo'],
    ['posição com data no futuro também', m({ posicao: { saldo: 90, sincronizadoEm: FUTURO } }), 'posicao_congelada'],
    ['meia hora à frente está na folga', m({ fis: 90, em: '2026-12-22T15:30:00Z' }), null],
  ] as const)('%s', (_n, leitura, esperado) => {
    expect(motivo(leitura)).toBe(esperado);
  });

  it('sem sync de referência, retrato não é velho', () => {
    expect(motivo(m({ fis: 90, em: VELHO }), null)).toBeNull();
    expect(motivo(m({ fis: 90, em: null }), null)).toBeNull();
  });

  it('com o sync inteiro adiantado, a data igual à referência é fresca', () => {
    expect(motivo(m({ fis: 90, em: FUTURO }), FUTURO)).toBeNull();
    expect(motivo(m({ fis: 90, em: REF }), FUTURO)).toBe('retrato_antigo');
  });

  it('data no futuro não é mostrada como se fosse a do número', () => {
    expect(descreverMotivo(diagnosticarMembro(m({ fis: 9, em: FUTURO }), REF, AGORA))).toBe('estoque sem atualização (data ausente ou no futuro)');
  });

  it('nada lido é null, nunca zero', () => {
    expect(diagnosticarMembro(m({ estoque: null }), REF, AGORA).somaNoGrupo).toBeNull();
    expect(diagnosticarMembro(m({}), REF, AGORA).somaNoGrupo).toBe(0);
  });

  it('soma o maior entre posição e físico, mais o pendente', () => {
    expect(diagnosticarMembro(m({ fis: 3, pend: 2, posicao: { saldo: 5, sincronizadoEm: REF } }), REF, AGORA).somaNoGrupo).toBe(7);
  });

  it('descreve com data, e sem data quando não há', () => {
    expect(descreverMotivo(diagnosticarMembro(m({ fis: 9, em: VELHO }), REF, AGORA))).toBe('estoque sem atualização desde 22/11/2026');
    expect(descreverMotivo(diagnosticarMembro(m({ posicao: { saldo: 9, sincronizadoEm: null } }), REF, AGORA))).toBe('posição de estoque parada (data ausente ou no futuro)');
    expect(descreverMotivo(diagnosticarMembro(m({}), REF, AGORA))).toBeNull();
  });
});

describe('referenciaDoSync — o relógio adiantado não vira referência', () => {
  const agora = Date.parse('2026-12-23T12:00:00Z');
  it.each([
    ['uma linha isolada no futuro: para em agora', '2026-12-26T12:00:00Z', { futuras: 1, recentes: 500 }, '2026-12-23T12:00:00.000Z'],
    ['maioria no futuro (relógio do sync): vale a própria data', '2026-12-26T12:00:00Z', { futuras: 500, recentes: 510 }, '2026-12-26T12:00:00Z'],
    ['metade exata: ainda é minoria, igual ao motor', '2026-12-26T12:00:00Z', { futuras: 5, recentes: 10 }, '2026-12-23T12:00:00.000Z'],
    ['no passado: vale a própria data', '2026-12-23T09:00:00Z', { futuras: 0, recentes: 0 }, '2026-12-23T09:00:00Z'],
    ['sem sync: sem referência', null, { futuras: 0, recentes: 0 }, null],
  ])('%s', (_n, ultima, linhas, esperado) => { expect(referenciaDoSync(ultima, agora, linhas)).toBe(esperado); });
});
