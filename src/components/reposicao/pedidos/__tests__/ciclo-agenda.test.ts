import { describe, it, expect } from 'vitest';
import {
  proximaRodadaMotor, rodadaNaoRegistrada, portalSayerlackFechado, reaberturaPortal, HORARIOS_MOTOR_SP,
} from '../ciclo-agenda';
import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';

/** Corpo de `portalSayerlackFechado` (assinatura → `}` de coluna 0), com aspas normalizadas. Lido como TEXTO: importar
 *  a edge daqui conta como import não-resolvido no gate de fronteiras (fronteiras.gate.test.ts). */
function corpo(arquivo: string): string {
  const src = readFileSync(resolve(process.cwd(), arquivo), 'utf8');
  const i = src.indexOf('export function portalSayerlackFechado(');
  if (i < 0) throw new Error(`portalSayerlackFechado ausente em ${arquivo}`);
  const fim = src.indexOf('\n}', i);
  return src.slice(i, fim + 2).replace(/"/g, "'").replace(/\/\/.*$/gm, '').replace(/\s+/g, ' ').trim();
}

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
  it('o corpo é IGUAL ao da edge (disparar-pedidos-aprovados/janela-portal.ts)', () => {
    expect(corpo('src/components/reposicao/pedidos/ciclo-agenda.ts').replace('FMT_PORTAL', 'FMT'))
      .toBe(corpo('supabase/functions/disparar-pedidos-aprovados/janela-portal.ts'));
  });

  it('hora a hora numa semana: fechado de sáb 12h até seg 6h (SP), aberto no resto', () => {
    const inicio = sp('2026-12-19T00:30:00').getTime(); // sábado 00:30
    for (let h = 0; h < 24 * 8; h++) {
      const t = new Date(inicio + h * 3600_000);
      const spT = new Date(t.getTime() - 3 * 3600_000);
      const dia = spT.getUTCDay(); const hora = spT.getUTCHours();
      const esperado = dia === 0 || (dia === 6 && hora >= 12) || (dia === 1 && hora < 6);
      expect(portalSayerlackFechado(t), t.toISOString()).toBe(esperado);
    }
  });

  it('reabertura: domingo → segunda 06:00; aberto → null', () => {
    expect(reaberturaPortal(sp('2026-12-20T15:00:00'))?.toISOString()).toBe(sp('2026-12-21T06:00:00').toISOString());
    expect(reaberturaPortal(sp('2026-12-19T13:00:00'))?.toISOString()).toBe(sp('2026-12-21T06:00:00').toISOString());
    expect(reaberturaPortal(sp('2026-12-21T05:00:00'))?.toISOString()).toBe(sp('2026-12-21T06:00:00').toISOString());
    expect(reaberturaPortal(sp('2026-12-21T10:00:00'))).toBeNull();
  });
});
