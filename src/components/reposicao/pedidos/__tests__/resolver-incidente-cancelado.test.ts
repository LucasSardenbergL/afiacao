import { describe, expect, it } from 'vitest';
import { interpretarResolucaoIncidente, justificativaValida } from '../resolver-incidente-cancelado';

describe('interpretarResolucaoIncidente', () => {
  it('resolvido:true → resolvido', () => {
    expect(interpretarResolucaoIncidente({ resolvido: true }, null).desfecho).toBe('resolvido');
  });
  it('resolvido:false → ja_resolvido (outro master resolveu antes)', () => {
    expect(interpretarResolucaoIncidente({ resolvido: false }, null).desfecho).toBe('ja_resolvido');
  });
  it('42501 → recusado citando master', () => {
    const r = interpretarResolucaoIncidente(null, { code: '42501', message: '[INCIDENTE-MASTER]' });
    expect(r).toEqual({ desfecho: 'recusado', mensagem: 'Só um usuário master resolve este alerta.' });
  });
  it('22023 → recusado citando a justificativa', () => {
    expect(interpretarResolucaoIncidente(null, { code: '22023' }).mensagem).toContain('10 a 1000');
  });
  it('outro erro → erro, com a mensagem do servidor', () => {
    const r = interpretarResolucaoIncidente(null, { code: '57014', message: 'timeout' });
    expect(r.desfecho).toBe('erro');
    expect(r.mensagem).toContain('timeout');
  });
  it.each([[null], [{}], [[]], [{ resolvido: 'sim' }]])('sem contrato (%j) → erro, nunca resolvido', (d) => {
    expect(interpretarResolucaoIncidente(d, null).desfecho).toBe('erro');
  });
});

describe('justificativaValida (mesma régua da RPC)', () => {
  it.each([
    ['123456789', false],
    ['  123456789  ', false],
    ['1234567890', true],
    ['x'.repeat(1000), true],
    ['x'.repeat(1001), false],
  ])('%j → %s', (j, esperado) => {
    expect(justificativaValida(j)).toBe(esperado);
  });
});
