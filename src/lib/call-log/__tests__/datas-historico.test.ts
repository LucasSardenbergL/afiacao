import { describe, it, expect } from 'vitest';
import { rotuloDoDia, rotuloDaHora, agruparPorDia } from '../datas-historico';

// Datas LOCAIS (construtor numérico) para o teste valer em qualquer fuso do runner.
const agora = new Date(2026, 11, 12, 15, 0, 0); // sáb 12/12/2026 15:00

describe('rotuloDoDia (D10)', () => {
  it('Hoje / Ontem / dia da semana no ano corrente / com ano fora dele', () => {
    expect(rotuloDoDia(new Date(2026, 11, 12, 0, 5), agora)).toBe('Hoje');
    expect(rotuloDoDia(new Date(2026, 11, 11, 23, 59), agora)).toBe('Ontem');
    expect(rotuloDoDia(new Date(2026, 11, 7, 10, 0), agora)).toBe('segunda-feira, 7 de dezembro');
    expect(rotuloDoDia(new Date(2025, 11, 7, 10, 0), agora)).toBe('7 de dezembro de 2025');
  });
});

describe('rotuloDaHora (D10)', () => {
  it('hoje é relativa em pt-BR', () => {
    expect(rotuloDaHora(new Date(2026, 11, 12, 14, 55), agora)).toBe('há 5 minutos');
    expect(rotuloDaHora(new Date(2026, 11, 12, 12, 30), agora)).toBe('há 2 horas');
  });

  it('menos de 1 minuto → "agora há pouco"', () => {
    expect(rotuloDaHora(new Date(2026, 11, 12, 14, 59, 30), agora)).toBe('agora há pouco');
  });

  it('outro dia → HH:mm (o dia está no separador)', () => {
    expect(rotuloDaHora(new Date(2026, 11, 11, 9, 7), agora)).toBe('09:07');
  });

  it('futuro (relógio do aparelho atrasado) nunca vira "em 3 minutos"', () => {
    expect(rotuloDaHora(new Date(2026, 11, 12, 15, 3), agora)).toBe('15:03');
  });
});

describe('agruparPorDia', () => {
  it('agrupa preservando a ordem recebida (started_at desc)', () => {
    const linhas = [
      { id: 'a', started_at: new Date(2026, 11, 12, 14, 0).toISOString() },
      { id: 'b', started_at: new Date(2026, 11, 12, 9, 0).toISOString() },
      { id: 'c', started_at: new Date(2026, 11, 11, 20, 0).toISOString() },
      { id: 'd', started_at: new Date(2026, 11, 7, 8, 0).toISOString() },
    ];
    const g = agruparPorDia(linhas, agora);
    expect(g.map((x) => x.rotulo)).toEqual(['Hoje', 'Ontem', 'segunda-feira, 7 de dezembro']);
    expect(g.map((x) => x.linhas.map((l) => l.id))).toEqual([['a', 'b'], ['c'], ['d']]);
  });

  it('lista vazia → nenhum grupo', () => {
    expect(agruparPorDia([], agora)).toEqual([]);
  });
});
