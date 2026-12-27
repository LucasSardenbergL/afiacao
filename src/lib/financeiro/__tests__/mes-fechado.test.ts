import { describe, expect, it } from 'vitest';
import { avisoMesesPulados, mensagemDeFechamento, mensagemEventoEmMesFechado } from '../mes-fechado';

const pulado = (company: string, mes: number, regime: string, travado_por: string | null) =>
  ({ company, ano: 2026, mes, regime, recalculado: false, motivo: 'mes_fechado', travado_por });

describe('avisoMesesPulados', () => {
  it('nada pulado (ou edge antiga, sem o campo) não vira aviso', () => {
    expect(avisoMesesPulados({ meses_pulados: [] })).toBeNull();
    expect(avisoMesesPulados({ success: true })).toBeNull();
    expect(avisoMesesPulados(null)).toBeNull();
  });
  it('junta os regimes, separa as empresas e diz qual fechamento trava quando é outro mês', () => {
    expect(avisoMesesPulados({ meses_pulados: [
      pulado('oben', 3, 'caixa', '2026-03'), pulado('oben', 3, 'competencia', '2026-03'),
      pulado('colacor_sc', 1, 'caixa', '2026-12'),
    ] })).toBe('Não recalculado, porque está fechado: Oben 03/2026; Colacor SC 01/2026 no regime de caixa (pelo fechamento de 12/2026). Para recalcular, reabra o mês em Fechamento.');
  });
});

describe('mensagemEventoEmMesFechado', () => {
  const erro = { code: 'P0001', message: 'PERIOD_LOCKED: Período 11/2026 da empresa oben está fechado em 2026-12-31. O evento recorrente mudaria um mês fechado: x.' };
  it('alterar recorrente: encerra no último dia fechado e recomeça no dia seguinte, virando o ano', () => {
    expect(mensagemEventoEmMesFechado(erro, 'recorrentes', 'alterar')).toBe(
      '11/2026 já está fechado para Oben, e este evento mudaria esse mês. Para mudar daqui em diante, preencha só o fim deste evento com 31/12/2026 e crie outro com início em 01/01/2027. Para corrigir o passado, reabra o mês em Fechamento.');
  });
  it('criar e remover têm a saída de cada um', () => {
    expect(mensagemEventoEmMesFechado(erro, 'recorrentes', 'criar')).toContain('Cadastre com início a partir de 01/01/2027.');
    expect(mensagemEventoEmMesFechado(erro, 'recorrentes', 'remover')).toContain('preencha o fim com 31/12/2026; se ele já terminou antes disso, deixe como histórico.');
  });
  it('eventual não recebe a orientação do recorrente e diz qual mês reabrir, que pode ser posterior', () => {
    expect(mensagemEventoEmMesFechado(erro, 'eventuais', 'alterar')).toBe(
      '11/2026 já está fechado para Oben, e este evento mudaria esse mês. Para corrigir o passado, reabra 12/2026 em Fechamento.');
  });
  it('outro erro não é mês fechado', () => {
    expect(mensagemEventoEmMesFechado({ code: '42501', message: 'permission denied' }, 'recorrentes', 'criar')).toBeNull();
  });
});

describe('mensagemDeFechamento', () => {
  it('lê a mensagem do erro do banco (objeto, não Error) e tira o código interno', () => {
    expect(mensagemDeFechamento({ code: 'P0001', message: 'FECHAMENTO_SEM_DRE: o DRE de 02/2026 ainda não foi calculado.' }))
      .toBe('O DRE de 02/2026 ainda não foi calculado.');
    expect(mensagemDeFechamento({ code: 'P0001', message: 'FECHAMENTO_SO_REABRINDO: 03/2026 está fechado e aprovado.' }))
      .toBe('03/2026 está fechado e aprovado.');
    expect(mensagemDeFechamento({})).toBe('Erro desconhecido');
  });
});
