import { describe, it, expect } from 'vitest';
import { render, screen } from '@testing-library/react';
import { format } from 'date-fns';
import { ptBR } from 'date-fns/locale';
import { StatusCiclo } from '../StatusCiclo';
import { comprasPausadas } from '../ciclo-agenda';

// 2026-12-26 é sábado; 28, segunda.
const sp = (s: string) => `${s}:00-03:00`;
const tela = (s: string) => format(new Date(sp(s)), 'EEE HH:mm', { locale: ptBR });   // no fuso de quem roda, como a tela
const portal = (agora: string, calculo: string | null) => {
  render(<StatusCiclo agora={new Date(sp(agora))} ultimoCalculo={{ estado: 'ok', valor: calculo && sp(calculo) }} />);
  return screen.getByTestId('status-ciclo-portal').textContent;
};

describe('comprasPausadas — pela hora do cálculo', () => {
  it('cálculo na janela → pausadas; antes, depois ou sem cálculo → não', () => {
    expect(comprasPausadas(sp('2026-12-26T11:15'))).toBe(false);
    expect(comprasPausadas(sp('2026-12-26T13:15'))).toBe(true);
    expect(comprasPausadas(sp('2026-12-28T06:15'))).toBe(false);
    expect(comprasPausadas(null)).toBe(false);
  });
});

describe('StatusCiclo — aviso da pausa do fim de semana', () => {
  it('domingo: diz quando as compras voltam ao cálculo (a rodada, não a reabertura)', () => {
    expect(portal('2026-12-27T10:00', '2026-12-27T09:15')).toBe(`Compras pausadas no fim de semana — novo cálculo ${tela('2026-12-28T06:15')}`);
  });
  it('sábado de manhã: só a Sayerlack, com ou sem cálculo novo', () => {
    const texto = 'Sábado: só a Sayerlack, até 12h — os outros fornecedores voltam na segunda';
    expect(portal('2026-12-26T10:00', '2026-12-26T09:15')).toBe(texto);
  });
  it('segunda, com o último cálculo ainda de sábado de manhã: os outros não voltaram', () => {
    expect(portal('2026-12-28T06:05', '2026-12-26T11:15')).toBe('Compras voltam no próximo cálculo');
  });
  it('sexta à noite: nada pausado', () => {
    expect(portal('2026-12-25T23:59', '2026-12-25T17:15')).toBe('Portal Sayerlack aberto');
  });
  it('sábado 12:30, cálculo das 11:15: as sugestões ainda estão na lista', () => {
    expect(portal('2026-12-26T12:30', '2026-12-26T11:15')).toBe(`Portal Sayerlack fechado até ${tela('2026-12-28T06:00')} — sem sugestão nova`);
  });
  it('segunda 06:05, sem cálculo novo: aberto, mas as sugestões ainda não voltaram', () => {
    expect(portal('2026-12-28T06:05', '2026-12-27T17:15')).toBe('Compras voltam no próximo cálculo');
  });
  it('segunda 06:20, já recalculado: só aberto', () => {
    expect(portal('2026-12-28T06:20', '2026-12-28T06:15')).toBe('Portal Sayerlack aberto');
  });
});
