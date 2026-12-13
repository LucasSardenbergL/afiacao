import { describe, it, expect } from 'vitest';
import { classificarFalha, foiAtendida, statusFechamentoSaida, MIN_SEGUNDOS_ATENDIDA } from '../desfecho';

describe('classificarFalha (A6)', () => {
  it.each([
    ['Busy', 'busy', 'busy'],
    ['Rejected', 'busy', 'rejected'],
    ['No Answer', 'noanswer', 'missed'],
    ['Request Timeout', 'noanswer', 'missed'],
    ['Unavailable', 'noanswer', 'missed'],
    ['Canceled', 'canceled', 'canceled'],
    ['Not Found', 'failed', 'failed'],
  ])('%s → estado %s, call_log %s', (causa, estado, status) => {
    expect(classificarFalha(causa)).toMatchObject({ estado, status });
  });

  it('mensagens em pt-BR, nunca o inglês "Call failed"', () => {
    expect(classificarFalha('Busy').mensagem).toBe('O número está ocupado.');
    expect(classificarFalha('SIP Failure Code').mensagem).toBe('A ligação não completou (SIP Failure Code).');
    expect(classificarFalha(undefined).mensagem).toBe('A ligação não completou.');
  });

  it('cancelada pela vendedora não é erro (sem mensagem)', () => {
    expect(classificarFalha('Canceled').mensagem).toBeNull();
  });

  it('causa desconhecida ou ausente → failed', () => {
    expect(classificarFalha('Algo Novo')).toMatchObject({ estado: 'failed', status: 'failed' });
    expect(classificarFalha(null)).toMatchObject({ estado: 'failed', status: 'failed' });
  });
});

describe('foiAtendida (A10)', () => {
  it('borda: o mínimo conta como atendida; 1s abaixo não', () => {
    expect(MIN_SEGUNDOS_ATENDIDA).toBe(3);
    expect(foiAtendida({ aceita: true, duracaoSegundos: MIN_SEGUNDOS_ATENDIDA })).toBe(true);
    expect(foiAtendida({ aceita: true, duracaoSegundos: MIN_SEGUNDOS_ATENDIDA - 1 })).toBe(false);
  });

  it('sem accept nunca é atendida, por mais longa que seja', () => {
    expect(foiAtendida({ aceita: false, duracaoSegundos: 600 })).toBe(false);
  });

  it('duração ausente nunca vira atendida', () => {
    expect(foiAtendida({ aceita: true, duracaoSegundos: null })).toBe(false);
  });
});

describe('statusFechamentoSaida', () => {
  const ocupado = classificarFalha('Busy');
  it('atendida → ended', () => {
    expect(statusFechamentoSaida({ aceita: true, duracaoSegundos: 30, falha: null })).toBe('ended');
  });
  it('caixa postal (aceita e curta) → missed', () => {
    expect(statusFechamentoSaida({ aceita: true, duracaoSegundos: 1, falha: null })).toBe('missed');
  });
  it('falha classificada → status da causa', () => {
    expect(statusFechamentoSaida({ aceita: false, duracaoSegundos: null, falha: ocupado })).toBe('busy');
  });
  it('a vendedora desligou antes do accept → canceled', () => {
    expect(statusFechamentoSaida({ aceita: false, duracaoSegundos: null, falha: null })).toBe('canceled');
  });
});
