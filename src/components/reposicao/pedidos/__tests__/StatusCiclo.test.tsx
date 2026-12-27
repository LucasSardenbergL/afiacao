import { describe, it, expect } from 'vitest';
import { render, screen } from '@testing-library/react';
import { format } from 'date-fns';
import { ptBR } from 'date-fns/locale';
import { StatusCiclo } from '../StatusCiclo';
import { sayerlackForaDaLista } from '../ciclo-agenda';

// 2026-12-26 é sábado; 28, segunda.
const sp = (s: string) => `${s}:00-03:00`;
const tela = (s: string) => format(new Date(sp(s)), 'EEE HH:mm', { locale: ptBR });   // no fuso de quem roda, como a tela
const portal = (agora: string, calculo: string | null) => {
  render(<StatusCiclo agora={new Date(sp(agora))} ultimoCalculo={{ estado: 'ok', valor: calculo && sp(calculo) }} />);
  return screen.getByTestId('status-ciclo-portal').textContent;
};

describe('sayerlackForaDaLista — pela hora do cálculo', () => {
  it('cálculo na janela → fora; antes, depois ou sem cálculo → não', () => {
    expect(sayerlackForaDaLista(sp('2026-12-26T11:15'))).toBe(false);
    expect(sayerlackForaDaLista(sp('2026-12-26T13:15'))).toBe(true);
    expect(sayerlackForaDaLista(sp('2026-12-28T06:15'))).toBe(false);
    expect(sayerlackForaDaLista(null)).toBe(false);
  });
});

describe('StatusCiclo — aviso do portal', () => {
  it('domingo: diz quando ela volta ao cálculo (a rodada, não a reabertura)', () => {
    expect(portal('2026-12-27T10:00', '2026-12-27T09:15')).toBe(`Portal Sayerlack fechado até ${tela('2026-12-28T06:00')} — volta ao cálculo ${tela('2026-12-28T06:15')}`);
  });
  it('sábado 12:30, cálculo das 11:15: a sugestão ainda está na lista', () => {
    expect(portal('2026-12-26T12:30', '2026-12-26T11:15')).toMatch(/disparo novo espera$/);
  });
  it('segunda 06:05, sem cálculo novo: aberto, mas ela ainda não voltou', () => {
    expect(portal('2026-12-28T06:05', '2026-12-27T17:15')).toBe('Portal Sayerlack aberto — a Sayerlack volta no próximo cálculo');
  });
  it('segunda 06:20, já recalculado: só aberto', () => {
    expect(portal('2026-12-28T06:20', '2026-12-28T06:15')).toBe('Portal Sayerlack aberto');
  });
});
