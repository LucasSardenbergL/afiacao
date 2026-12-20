/** Fase 4, E5: ramal offline visível, com a próxima tentativa e o "Reconectar". */
import { describe, it, expect, vi } from 'vitest';
import { render, screen, fireEvent } from '@testing-library/react';
import { RamalIndicator } from '../RamalIndicator';

describe('RamalIndicator', () => {
  it('offline: mostra a re-tentativa e o botão chama onReconectar', () => {
    const onReconectar = vi.fn();
    render(<RamalIndicator ramal={{ status: 'offline', proximaTentativaEm: Date.now() + 8_000 }} onReconectar={onReconectar} />);
    expect(screen.getByText('Ramal offline')).toBeTruthy();
    expect(screen.getByText(/nova tentativa em 8s/)).toBeTruthy();
    fireEvent.click(screen.getByRole('button', { name: /Reconectar/ }));
    expect(onReconectar).toHaveBeenCalledTimes(1);
  });

  it('offline: avisa que ligações para o ramal não tocam neste navegador (F2)', () => {
    render(<RamalIndicator ramal={{ status: 'offline', proximaTentativaEm: null }} onReconectar={vi.fn()} />);
    expect(screen.getByText('· ligações para o ramal não tocam aqui')).toBeTruthy();
  });

  it('controle: online não mostra o aviso de ligações que não tocam', () => {
    render(<RamalIndicator ramal={{ status: 'online', proximaTentativaEm: null }} onReconectar={vi.fn()} />);
    expect(screen.queryByText('· ligações para o ramal não tocam aqui')).toBeNull();
  });

  it('controle: online não oferece "Reconectar"', () => {
    render(<RamalIndicator ramal={{ status: 'online', proximaTentativaEm: null }} onReconectar={vi.fn()} />);
    expect(screen.getByText('Ramal online')).toBeTruthy();
    expect(screen.queryByRole('button', { name: /Reconectar/ })).toBeNull();
  });

  it('lente: botão desabilitado', () => {
    render(<RamalIndicator ramal={{ status: 'offline', proximaTentativaEm: null }} onReconectar={vi.fn()} bloqueado />);
    expect((screen.getByRole('button', { name: /Reconectar/ }) as HTMLButtonElement).disabled).toBe(true);
  });
});
