import { describe, it, expect, vi } from 'vitest';
import { render, screen, fireEvent } from '@testing-library/react';
import { DialPad } from '../DialPad';

// Fase 5 (plano 2026-12-13): E2 (disca o que vê), E4 (Enter disca), E3 (teclado da ligação = DTMF).
function digitar(valor: string) {
  const input = screen.getByPlaceholderText('número');
  fireEvent.change(input, { target: { value: valor } });
  return input;
}
const ligar = () => screen.getByRole('button', { name: /^ligar/i });

describe('DialPad — E2 discagem honesta', () => {
  it('12 dígitos: botão desabilitado e o motivo aparece (antes discava lixo)', () => {
    render(<DialPad onCall={vi.fn()} />);
    digitar('37 99999-12345');
    expect(ligar()).toBeDisabled();
    expect(screen.getByText('Dígitos a mais')).toBeInTheDocument();
  });

  it('caractere estranho é nomeado, não apagado em silêncio', () => {
    render(<DialPad onCall={vi.fn()} />);
    digitar('37 3221-44a5');
    expect(ligar()).toBeDisabled();
    expect(screen.getByText('Caractere não aceito: a')).toBeInTheDocument();
  });

  it('sem DDD: avisa o DDD aplicado e liga para o número completo', () => {
    const onCall = vi.fn();
    render(<DialPad onCall={onCall} />);
    digitar('99999-1234');
    expect(screen.getByText('DDD 37 aplicado')).toBeInTheDocument();
    fireEvent.click(ligar());
    expect(onCall).toHaveBeenCalledWith('37999991234', { forceRecord: true });
  });

  it('antes da ligação * e # ficam desabilitados (não existem num telefone)', () => {
    render(<DialPad onCall={vi.fn()} />);
    expect(screen.getByRole('button', { name: '*' })).toBeDisabled();
    expect(screen.getByRole('button', { name: '#' })).toBeDisabled();
    expect(screen.getByRole('button', { name: '5' })).toBeEnabled();
  });
});

describe('DialPad — E4 Enter disca', () => {
  it('Enter no campo com número válido disca', () => {
    const onCall = vi.fn();
    render(<DialPad onCall={onCall} />);
    const input = digitar('(37) 99999-8888');
    fireEvent.keyDown(input, { key: 'Enter' });
    expect(onCall).toHaveBeenCalledWith('37999998888', { forceRecord: true });
  });

  it('Enter com número inválido não disca', () => {
    const onCall = vi.fn();
    render(<DialPad onCall={onCall} />);
    const input = digitar('37 89999-1234');
    fireEvent.keyDown(input, { key: 'Enter' });
    expect(onCall).not.toHaveBeenCalled();
  });

  it('Enter com ligação em andamento não disca', () => {
    const onCall = vi.fn();
    render(<DialPad onCall={onCall} busy />);
    const input = digitar('(37) 99999-8888');
    fireEvent.keyDown(input, { key: 'Enter' });
    expect(onCall).not.toHaveBeenCalled();
  });
});

describe('DialPad — E3 teclado da ligação', () => {
  it('em ligação, cada tecla manda o tom e NÃO mexe no número', () => {
    const onDtmf = vi.fn(() => true);
    render(<DialPad onCall={vi.fn()} busy emChamada onDtmf={onDtmf} initialPhone="37999998888" />);
    fireEvent.click(screen.getByRole('button', { name: '2' }));
    fireEvent.click(screen.getByRole('button', { name: '#' }));
    expect(onDtmf.mock.calls).toEqual([['2'], ['#']]);
    expect(screen.getByPlaceholderText('número')).toHaveValue('37999998888');
    expect(screen.getByLabelText('Tons enviados')).toHaveTextContent('2#');
  });

  it('tom recusado não entra no eco', () => {
    const onDtmf = vi.fn(() => false);
    render(<DialPad onCall={vi.fn()} busy emChamada onDtmf={onDtmf} />);
    fireEvent.click(screen.getByRole('button', { name: '3' }));
    expect(onDtmf).toHaveBeenCalledWith('3');
    expect(screen.queryByLabelText('Tons enviados')).toBeNull();
  });

  it('controle: fora da ligação a tecla edita o número e não manda tom', () => {
    const onDtmf = vi.fn(() => true);
    render(<DialPad onCall={vi.fn()} onDtmf={onDtmf} />);
    fireEvent.click(screen.getByRole('button', { name: '7' }));
    expect(onDtmf).not.toHaveBeenCalled();
    expect(screen.getByPlaceholderText('número')).toHaveValue('7');
  });
});

describe('DialPad — E4 prévia', () => {
  it('chama a prévia só com número válido, com o número normalizado', () => {
    const renderPrevia = vi.fn((n: string) => <span>previa:{n}</span>);
    render(<DialPad onCall={vi.fn()} renderPrevia={renderPrevia} />);
    digitar('37 8999');
    expect(screen.queryByText(/previa:/)).toBeNull();
    digitar('(37) 99999-1234');
    expect(screen.getByText('previa:37999991234')).toBeInTheDocument();
  });

  it('em ligação a prévia sai (o teclado é da URA)', () => {
    render(<DialPad onCall={vi.fn()} busy emChamada onDtmf={() => true} initialPhone="37999991234"
      renderPrevia={(n) => <span>previa:{n}</span>} />);
    expect(screen.queryByText(/previa:/)).toBeNull();
  });
});
