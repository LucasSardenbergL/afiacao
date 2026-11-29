import { describe, it, expect } from 'vitest';
import { getPeriod, algumSemPayload, COMPANY_LABELS, COMPANY_COLORS } from '../types';

describe('getPeriod', () => {
  // Instantes ABSOLUTOS (Z); o período é o do relógio de SÃO PAULO (UTC−3), em qualquer fuso do processo.
  it('antes do meio-dia de SP → manha; meio-dia de SP ou depois → tarde', () => {
    expect(getPeriod('2026-01-15T11:00:00.000-03:00')).toBe('manha');
    expect(getPeriod('2026-01-15T11:59:00.000-03:00')).toBe('manha');
    expect(getPeriod('2026-01-15T12:01:00.000-03:00')).toBe('tarde');
    expect(getPeriod('2026-01-15T18:30:00.000-03:00')).toBe('tarde');
  });

  it('P2-A: 22:30 de SP (01:30Z do dia seguinte) é "tarde" — o relógio do navegador em UTC dizia "manha"', () => {
    expect(getPeriod('2026-11-29T01:30:00.000Z')).toBe('tarde');
  });

  it('P2-A: 09:00 de SP (12:01Z) é "manha" — o relógio do navegador em UTC dizia "tarde"', () => {
    expect(getPeriod('2026-11-29T12:01:00.000Z')).toBe('manha');
  });

  it('data-pura do sync (meia-noite UTC) → manha pelo relógio UTC, não "tarde" fabricada pelo fuso', () => {
    // 00:00Z é 21:00 de SP do dia anterior — o relógio de SP fabricaria "tarde".
    expect(getPeriod('2026-06-10T00:00:00.000Z')).toBe('manha');
  });

  it('data-pura do sync de meio-dia UTC (12:00Z) → manha: sem hora real, não há "tarde" a decidir', () => {
    expect(getPeriod('2026-06-10T12:00:00.000Z')).toBe('manha');
  });
});

describe('algumSemPayload', () => {
  it('P2-B: um pedido marcado basta; nenhum marcado → false', () => {
    expect(algumSemPayload([{}, { payloadIndisponivel: true }])).toBe(true);
    expect(algumSemPayload([{}, {}])).toBe(false);
    expect(algumSemPayload([])).toBe(false);
  });
});

describe('constantes de empresa', () => {
  it('rótulos e cores cobrem as 3 empresas', () => {
    expect(COMPANY_LABELS).toEqual({ oben: 'Oben', colacor: 'Colacor', afiacao: 'Afiação' });
    expect(Object.keys(COMPANY_COLORS)).toEqual(['oben', 'colacor', 'afiacao']);
  });
});
