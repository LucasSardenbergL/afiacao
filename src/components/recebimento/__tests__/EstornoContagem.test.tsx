import { describe, it, expect, vi } from 'vitest';
import { render, screen, fireEvent } from '@testing-library/react';
import { EstornoContagem, type OpcaoEstorno } from '../EstornoContagem';

function montar(opcoes: OpcaoEstorno[], extra: Partial<Parameters<typeof EstornoContagem>[0]> = {}) {
  const onEstornar = vi.fn();
  const props = {
    opcoes, carregando: false, desabilitado: false, pendente: null, onEstornar, onReenviarPendente: vi.fn(), ...extra,
  };
  const r = render(<EstornoContagem {...props} />);
  return { ...r, onEstornar, props };
}
const abrir = () => fireEvent.click(screen.getByRole('button', { name: /Contei a mais\? Estornar/ }));

describe('EstornoContagem (Codex review 1.2)', () => {
  it('grupo escolhido que perde o saldo NÃO cai em outro lote: pede nova escolha', () => {
    const { rerender, onEstornar, props } = montar([{ lote: 'A', saldo: 2 }, { lote: 'B', saldo: 3 }]);
    abrir();
    fireEvent.change(screen.getByLabelText('De'), { target: { value: 'lote:A' } });
    rerender(<EstornoContagem {...props} opcoes={[{ lote: 'A', saldo: 0 }, { lote: 'B', saldo: 3 }]} />);
    expect(screen.getByText(/não tem mais saldo/)).toBeTruthy();
    const botao = screen.getByRole('button', { name: /^Estornar/ });
    expect(botao).toBeDisabled();
    fireEvent.click(botao);
    expect(onEstornar).not.toHaveBeenCalled();
  });

  it('lote literal "sem" e o grupo sem lote têm chaves distintas: "sem lote" manda null', () => {
    const { onEstornar } = montar([{ lote: 'sem', saldo: 1 }, { lote: null, saldo: 2 }]);
    abrir();
    fireEvent.change(screen.getByLabelText('De'), { target: { value: 'sem' } });
    fireEvent.click(screen.getByRole('button', { name: 'Estornar 1' }));
    expect(onEstornar).toHaveBeenCalledWith(1, null);
  });

  it('com mais de um grupo, nada vem pré-escolhido', () => {
    montar([{ lote: 'A', saldo: 2 }, { lote: null, saldo: 1 }]);
    abrir();
    expect(screen.getByRole('button', { name: /^Estornar/ })).toBeDisabled();
  });

  it('saldos ainda carregando: não estorna', () => {
    montar([{ lote: null, saldo: 2 }], { carregando: true });
    abrir();
    expect(screen.getByRole('button', { name: /^Estornar/ })).toBeDisabled();
  });

  it('estorno pendente: só o reenvio do mesmo, sem estorno novo', () => {
    const onReenviarPendente = vi.fn();
    montar([{ lote: null, saldo: 2 }], { pendente: { quantidade: 1, lote: null }, onReenviarPendente });
    expect(screen.queryByRole('button', { name: /Contei a mais/ })).toBeNull();
    fireEvent.click(screen.getByRole('button', { name: /Reenviar estorno/ }));
    expect(onReenviarPendente).toHaveBeenCalledTimes(1);
  });
});
