import { describe, it, expect, vi } from 'vitest';
import { render, screen, within } from '@testing-library/react';

/**
 * O combinado do dia mora na home do master (Visão do CEO) e abre "Pedem você" — antes da prioridade.
 * Motivo (2026-11-29): no /meu-dia ele teve 0 uso em 9 dias, porque o master entra pela `/`.
 */
vi.mock('../ceo/CeoPlacar', () => ({ CeoPlacar: () => <div data-testid="placar" /> }));
vi.mock('../PriorityCard', () => ({ PriorityCard: () => <div data-testid="prioridade" /> }));
vi.mock('../GestorExcecoes', () => ({ GestorExcecoes: () => <div data-testid="excecoes" /> }));
vi.mock('../CrescimentoComparavelCard', () => ({ CrescimentoComparavelCard: () => <div data-testid="crescimento" /> }));
vi.mock('../DeltasStrip', () => ({ DeltasStrip: () => <div data-testid="deltas" /> }));
vi.mock('../CockpitGrid', () => ({ CockpitGrid: () => <div data-testid="cockpit" /> }));
vi.mock('../CombinadoDoDiaCard', () => ({ CombinadoDoDiaCard: () => <div data-testid="combinado" /> }));

import { CeoVisao } from '../ceo/CeoVisao';

describe('CeoVisao — combinado do dia na home do master', () => {
  it('renderiza o combinado como PRIMEIRO item de "Pedem você"', () => {
    render(<CeoVisao winner={null} />);
    const secao = screen.getByRole('region', { name: 'Pedem você' });
    const filhos = within(secao).getAllByTestId(/^(combinado|prioridade|excecoes)$/);
    expect(filhos.map((f) => f.dataset.testid)).toEqual(['combinado', 'prioridade', 'excecoes']);
  });

  it('o combinado não vai para "Crescimento" nem "Operação"', () => {
    render(<CeoVisao winner={null} />);
    expect(within(screen.getByRole('region', { name: 'Crescimento' })).queryByTestId('combinado')).toBeNull();
    expect(screen.getAllByTestId('combinado')).toHaveLength(1);
  });
});
