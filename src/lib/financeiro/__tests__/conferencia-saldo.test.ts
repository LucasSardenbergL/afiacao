import { describe, expect, it } from 'vitest';
import {
  ContratoConferenciaInvalido,
  lerConferenciaSaldo,
  mesFechadoAnterior,
  resumirConferencia,
  seloN1,
  seloN2,
} from '@/lib/financeiro/conferencia-saldo';

const conta = {
  omie_ncodcc: 101, descricao: 'Itaú', ativo: true, saldo_inicio: 1000, saldo_fim: 1175, lido_em: '2026-11-28T12:00:00+00:00',
  variacao_omie: 175, entradas_espelho: 225, saidas_espelho: 50, linhas_espelho: 3, variacao_espelho: 175,
  n1_diferenca: 0, n1_estado: 'confere', banco_conta_id: null, saldo_banco_fim: null, saldo_omie_fim_banco: null,
  n2_diferenca: null, n2_estado: 'sem_extrato',
};
const resp = (contas: unknown[]) => ({ versao: 'conferencia-saldo-v1', tolerancia: 0.01, contas });

/** Exige a classe do contrato e o detalhe (a marca do ramo), não "lançou algo". */
function contrato(fn: () => unknown, detalhe: string) {
  let erro: unknown = null;
  try { fn(); } catch (e) { erro = e; }
  expect(erro).toBeInstanceOf(ContratoConferenciaInvalido);
  expect((erro as Error).message).toContain(`(${detalhe})`);
}

describe('lerConferenciaSaldo — ausente ≠ zero', () => {
  it('lê a conta conferida e a tolerância do banco', () => {
    const r = lerConferenciaSaldo(resp([conta]));
    expect(r.tolerancia).toBe(0.01);
    expect(r.contas[0]).toMatchObject({ omieNcodcc: 101, n1: 'confere', n1Diferenca: 0, n2: 'sem_extrato', saldoBancoFim: null });
  });

  it('sem leitura do Omie: saldos NULL, nunca 0', () => {
    const r = lerConferenciaSaldo(resp([{ ...conta, saldo_fim: null, variacao_omie: null, n1_diferenca: null, n1_estado: 'sem_leitura' }]));
    expect(r.contas[0]).toMatchObject({ saldoFim: null, variacaoOmie: null, n1Diferenca: null });
  });

  it('fora do contrato LANÇA', () => {
    contrato(() => lerConferenciaSaldo(null), 'não é objeto');
    contrato(() => lerConferenciaSaldo({ ...resp([conta]), versao: 'v2' }), 'versão');
    contrato(() => lerConferenciaSaldo(resp([{ ...conta, n1_estado: 'ok' }])), 'n1_estado ok');
    contrato(() => lerConferenciaSaldo(resp([{ ...conta, saldo_fim: '1175' }])), 'saldo_fim não numérico');
    contrato(() => lerConferenciaSaldo(resp([{ ...conta, n1_diferenca: null }])), 'n1 comparado sem diferença');
    contrato(() => lerConferenciaSaldo(resp([{ ...conta, n2_estado: 'diverge' }])), 'n2 comparado sem saldo do banco');
    contrato(() => lerConferenciaSaldo({ versao: 'conferencia-saldo-v1', contas: [] }), 'tolerancia ausente');
  });
});

describe('selos', () => {
  const [c] = lerConferenciaSaldo(resp([conta])).contas;

  it('N1 confere / diverge com e sem movimento', () => {
    expect(seloN1(c)).toMatchObject({ rotulo: 'Omie confere', tom: 'sucesso' });
    expect(seloN1({ ...c, n1: 'diverge', linhasEspelho: 0 }).texto).toBe('O saldo mudou no Omie, mas não há movimentação desta conta no mês.');
    expect(seloN1({ ...c, n1: 'diverge' }).tom).toBe('erro');
    expect(seloN1({ ...c, n1: 'sem_leitura' })).toMatchObject({ rotulo: 'Sem leitura do Omie', tom: 'neutro' });
  });

  it('N2 nasce "sem extrato" (neutro), nunca R$ 0', () => {
    expect(seloN2(c)).toMatchObject({ rotulo: 'Sem extrato', tom: 'neutro' });
    expect(seloN2({ ...c, n2: 'sem_vinculo' }).rotulo).toBe('Sem conta bancária');
    expect(seloN2({ ...c, n2: 'diverge' }).tom).toBe('erro');
  });

  it('resumo conta cada estado', () => {
    const contas = lerConferenciaSaldo(resp([
      conta,
      { ...conta, omie_ncodcc: 102, n1_estado: 'diverge', n1_diferenca: 5 },
      { ...conta, omie_ncodcc: 103, saldo_fim: null, variacao_omie: null, n1_diferenca: null, n1_estado: 'sem_leitura', n2_estado: 'sem_vinculo' },
    ])).contas;
    expect(resumirConferencia(contas)).toEqual({
      total: 3, n1Confere: 1, n1Diverge: 1, n1SemLeitura: 1, n2Confere: 0, n2Diverge: 0, n2SemExtrato: 2, n2SemVinculo: 1,
      n2SemLeitura: 0,
    });
  });
});

describe('mesFechadoAnterior', () => {
  it('volta um mês, atravessando o ano', () => {
    expect(mesFechadoAnterior('2026-11-28')).toBe('2026-10');
    expect(mesFechadoAnterior('2027-01-05')).toBe('2026-12');
  });
});
