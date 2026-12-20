import { describe, it, expect, vi } from 'vitest';
import { render, screen, fireEvent } from '@testing-library/react';
import { EstornoContagem, type OpcaoEstorno } from '../EstornoContagem';

function montar(opcoes: OpcaoEstorno[], extra: Partial<Parameters<typeof EstornoContagem>[0]> = {}) {
  const onEstornar = vi.fn();
  const props = {
    opcoes, carregando: false, desabilitado: false, pendente: null, bloqueadoPorOutro: false, onEstornar, onVerificarPendente: vi.fn(), ...extra,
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
    expect(onEstornar).toHaveBeenCalledWith(1, null, null);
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

  it('estorno incerto: só a resolução, sem estorno novo nem reenvio', () => {
    const onVerificarPendente = vi.fn();
    montar([{ lote: null, saldo: 2 }], { pendente: { quantidade: 1, lote: null }, onVerificarPendente });
    expect(screen.queryByRole('button', { name: /Contei a mais/ })).toBeNull();
    expect(screen.queryByRole('button', { name: /Reenviar/ })).toBeNull();
    fireEvent.click(screen.getByRole('button', { name: /Resolver estorno/ }));
    expect(onVerificarPendente).toHaveBeenCalledTimes(1);
  });

  it('estorno incerto noutro item: este não estorna (e diz por quê)', () => {
    const { onEstornar } = montar([{ lote: null, saldo: 2 }], { bloqueadoPorOutro: true });
    abrir();
    expect(screen.getByText(/estorno sem confirmação noutro item/)).toBeTruthy();
    fireEvent.click(screen.getByRole('button', { name: /^Estornar/ }));
    expect(onEstornar).not.toHaveBeenCalled();
  });

  it('a pré-seleção feita sobre o saldo provisório não sobrevive ao carregamento', () => {
    // Carregando: 5 aparecem como "sem lote". Chegam A=4 e sem lote=1: ninguém escolheu, botão desligado.
    const { rerender, props } = montar([{ lote: null, saldo: 5 }], { carregando: true });
    abrir();
    rerender(<EstornoContagem {...props} carregando={false} opcoes={[{ lote: 'A', saldo: 4 }, { lote: null, saldo: 1 }]} />);
    expect(screen.getByRole('button', { name: /^Estornar/ })).toBeDisabled();
  });

  it('um único grupo com saldo confirmado: sugerido sem precisar escolher', () => {
    const { onEstornar } = montar([{ lote: 'A', saldo: 2 }]);
    abrir();
    fireEvent.click(screen.getByRole('button', { name: 'Estornar 1' }));
    expect(onEstornar).toHaveBeenCalledWith(1, 'A', null);
  });

  it('grupo único fixado na abertura NÃO troca sozinho quando outro grupo aparece', () => {
    const { rerender, onEstornar, props } = montar([{ lote: 'A', saldo: 2 }]);
    abrir();
    fireEvent.change(screen.getByLabelText('Tirar'), { target: { value: '2' } });
    rerender(<EstornoContagem {...props} opcoes={[{ lote: 'A', saldo: 0 }, { lote: 'B', saldo: 3 }]} />);
    const botao = screen.getByRole('button', { name: /^Estornar/ });
    expect(botao).toBeDisabled();
    fireEvent.click(botao);
    expect(onEstornar).not.toHaveBeenCalled();
    expect(screen.getByText(/não tem mais saldo/)).toBeTruthy();
  });

  it('a revisão do item muda com o formulário aberto: fecha e avisa, nunca envia sobre a contagem nova', () => {
    const onEstornar = vi.fn();
    const props = { opcoes: [{ lote: 'L2', saldo: 5 }], carregando: false, desabilitado: false, pendente: null,
      bloqueadoPorOutro: false, onEstornar, onVerificarPendente: vi.fn() };
    const { rerender } = render(<EstornoContagem {...props} revisao={5} />);
    fireEvent.click(screen.getByRole('button', { name: /Contei a mais\? Estornar/ }));
    expect(screen.getByRole('button', { name: 'Estornar 1' })).toBeTruthy();
    rerender(<EstornoContagem {...props} revisao={7} />);
    // Se o formulário ainda estiver na tela (janela antes do efeito), o clique também não envia.
    const ainda = screen.queryByRole('button', { name: 'Estornar 1' });
    if (ainda) fireEvent.click(ainda);
    expect(onEstornar).not.toHaveBeenCalled();
    expect(screen.queryByRole('button', { name: 'Estornar 1' })).toBeNull();
    expect(screen.getByText(/mudou enquanto o estorno estava aberto/)).toBeTruthy();
    expect(onEstornar).not.toHaveBeenCalled();
  });

  it('envia a revisão da ABERTURA junto com o estorno', () => {
    const onEstornar = vi.fn();
    render(<EstornoContagem opcoes={[{ lote: 'L2', saldo: 5 }]} carregando={false} desabilitado={false} pendente={null}
      bloqueadoPorOutro={false} onEstornar={onEstornar} onVerificarPendente={vi.fn()} revisao={5} />);
    fireEvent.click(screen.getByRole('button', { name: /Contei a mais\? Estornar/ }));
    fireEvent.click(screen.getByRole('button', { name: 'Estornar 1' }));
    expect(onEstornar).toHaveBeenCalledWith(1, 'L2', 5);
  });

  it('hífen invisível (U+00AD) também escapa', () => {
    render(<EstornoContagem opcoes={[{ lote: 'AB', saldo: 1 }, { lote: 'A\u00ADB', saldo: 1 }]}
      carregando={false} desabilitado={false} pendente={null} bloqueadoPorOutro={false} onEstornar={vi.fn()} onVerificarPendente={vi.fn()} />);
    fireEvent.click(screen.getByRole('button', { name: /Contei a mais\? Estornar/ }));
    const rotulos = screen.getAllByRole('option').map((o) => (o as HTMLOptionElement).label);
    expect(rotulos).toContain('lote "A\\u{ad}B" (1)');
  });

  it('espaço repetido e largura zero também escapam: rótulos sempre distintos', () => {
    render(<EstornoContagem opcoes={[{ lote: 'A B', saldo: 1 }, { lote: 'A  B', saldo: 1 }, { lote: 'A\u200BB', saldo: 1 }]}
      carregando={false} desabilitado={false} pendente={null} bloqueadoPorOutro={false} onEstornar={vi.fn()} onVerificarPendente={vi.fn()} />);
    fireEvent.click(screen.getByRole('button', { name: /Contei a mais\? Estornar/ }));
    // `label` é o que o seletor nativo mostra: o navegador COLAPSA espaços repetidos.
    const rotulos = screen.getAllByRole('option').map((o) => (o as HTMLOptionElement).label);
    expect(new Set(rotulos).size).toBe(rotulos.length);
    expect(rotulos).toContain('lote "A B" (1)');
  });

  it('lote com caractere invisível aparece escapado, distinto do lote limpo', () => {
    montar([{ lote: 'A', saldo: 3 }, { lote: '\tA', saldo: 3 }]);
    abrir();
    const rotulos = Array.from(screen.getByLabelText('De').querySelectorAll('option')).map((o) => o.textContent);
    expect(rotulos).toContain('lote "A" (3)');
    expect(rotulos).toContain('lote "\\tA" (3)');
  });
});
