import { describe, it, expect } from 'vitest';
import {
  proximaRodadaMotor, rodadaNaoRegistrada, portalSayerlackFechado, reaberturaPortal, HORARIOS_MOTOR_SP,
} from '../ciclo-agenda';
import { portalSayerlackFechado as fechadoDaEdge } from '../../../../../supabase/functions/disparar-pedidos-aprovados/janela-portal';

// 2026-12-21 é segunda-feira. SP = UTC−3.
const sp = (iso: string) => new Date(`${iso}-03:00`);

describe('proximaRodadaMotor — agenda do cron do motor (SP)', () => {
  it('antes da primeira do dia → 06:15; entre rodadas → a seguinte; depois da última → 06:15 de amanhã', () => {
    expect(proximaRodadaMotor(sp('2026-12-21T05:00:00')).toISOString()).toBe(sp('2026-12-21T06:15:00').toISOString());
    expect(proximaRodadaMotor(sp('2026-12-21T07:15:00')).toISOString()).toBe(sp('2026-12-21T09:15:00').toISOString());
    expect(proximaRodadaMotor(sp('2026-12-21T12:00:00')).toISOString()).toBe(sp('2026-12-21T13:15:00').toISOString());
    expect(proximaRodadaMotor(sp('2026-12-21T17:16:00')).toISOString()).toBe(sp('2026-12-22T06:15:00').toISOString());
  });

  it('agenda = cron de prod (15 9 UTC + 15 10,12,14,16,18,20 UTC)', () => {
    const utc = [9, 10, 12, 14, 16, 18, 20].map((h) => [h - 3, 15]);
    expect(HORARIOS_MOTOR_SP).toEqual(utc);
  });
});

describe('rodadaNaoRegistrada — agenda conferida contra o carimbo do motor', () => {
  it('rodada das 09:15 carimbada às 09:15:49 → em dia', () => {
    expect(rodadaNaoRegistrada(sp('2026-12-21T10:00:00'), sp('2026-12-21T09:15:49').toISOString())).toBeNull();
  });

  it('caso real 21/12: último carimbo 07:15, às 10:00 a das 09:15 não registrou', () => {
    const r = rodadaNaoRegistrada(sp('2026-12-21T10:00:00'), sp('2026-12-21T07:15:04').toISOString());
    expect(r?.toISOString()).toBe(sp('2026-12-21T09:15:00').toISOString());
  });

  it('dentro da folga (09:20) ainda não cobra a das 09:15', () => {
    expect(rodadaNaoRegistrada(sp('2026-12-21T09:20:00'), sp('2026-12-21T07:15:04').toISOString())).toBeNull();
  });

  it('cálculo manual depois da rodada prevista também conta como registro', () => {
    expect(rodadaNaoRegistrada(sp('2026-12-21T10:00:00'), sp('2026-12-21T09:40:00').toISOString())).toBeNull();
  });

  it('madrugada: a referência é a 17:15 de ontem', () => {
    expect(rodadaNaoRegistrada(sp('2026-12-22T03:00:00'), sp('2026-12-21T17:15:04').toISOString())).toBeNull();
    expect(rodadaNaoRegistrada(sp('2026-12-22T03:00:00'), sp('2026-12-21T15:15:04').toISOString())?.toISOString())
      .toBe(sp('2026-12-21T17:15:00').toISOString());
  });

  it('sem nenhum cálculo registrado (ausente ≠ em dia) → a última prevista não registrou', () => {
    expect(rodadaNaoRegistrada(sp('2026-12-21T10:00:00'), null)).not.toBeNull();
    expect(rodadaNaoRegistrada(sp('2026-12-21T10:00:00'), 'lixo')).not.toBeNull();
  });
});

describe('portalSayerlackFechado — cópia da regra da edge', () => {
  it('é IGUAL à da edge hora a hora numa semana inteira (sáb 12h → seg 6h)', () => {
    const inicio = sp('2026-12-19T00:30:00').getTime(); // sábado
    for (let h = 0; h < 24 * 8; h++) {
      const t = new Date(inicio + h * 3600_000);
      expect(portalSayerlackFechado(t), t.toISOString()).toBe(fechadoDaEdge(t));
    }
  });

  it('reabertura: domingo → segunda 06:00; aberto → null', () => {
    expect(reaberturaPortal(sp('2026-12-20T15:00:00'))?.toISOString()).toBe(sp('2026-12-21T06:00:00').toISOString());
    expect(reaberturaPortal(sp('2026-12-19T13:00:00'))?.toISOString()).toBe(sp('2026-12-21T06:00:00').toISOString());
    expect(reaberturaPortal(sp('2026-12-21T05:00:00'))?.toISOString()).toBe(sp('2026-12-21T06:00:00').toISOString());
    expect(reaberturaPortal(sp('2026-12-21T10:00:00'))).toBeNull();
  });
});
