import { describe, it, expect, vi } from 'vitest';
import { createRef } from 'react';
import { render, screen, fireEvent } from '@testing-library/react';
const trackMock = vi.hoisted(() => vi.fn());
vi.mock('@/lib/analytics', () => ({ track: trackMock }));

import { AIInputArea } from '../AIInputArea';

function setup(overrides: Partial<React.ComponentProps<typeof AIInputArea>> = {}) {
  const props: React.ComponentProps<typeof AIInputArea> = {
    fileInputRef: createRef<HTMLInputElement>(),
    audioInputRef: createRef<HTMLInputElement>(),
    onImageSelect: vi.fn(),
    onAudioFileSelect: vi.fn(),
    images: [],
    onRemoveImage: vi.fn(),
    text: '',
    onTextChange: vi.fn(),
    isRecording: false,
    isTranscribing: false,
    isAnalyzing: false,
    isLoading: false,
    isProcessing: false,
    recordingDuration: 0,
    onStartRecording: vi.fn(),
    onStopRecording: vi.fn(),
    onAnalyze: vi.fn(),
    onCancelAnalysis: vi.fn(),
    hasCustomerSelected: false,
    ...overrides,
  };
  render(<AIInputArea {...props} />);
  return props;
}

describe('AIInputArea', () => {
  it('rotula o botão analisar para "Identificar cliente e itens" sem cliente', () => {
    setup({ hasCustomerSelected: false });
    expect(screen.getByRole('button', { name: /Identificar cliente e itens/ })).toBeTruthy();
  });

  it('rotula o botão analisar para "Identificar itens" com cliente', () => {
    setup({ hasCustomerSelected: true });
    expect(screen.getByRole('button', { name: /^Identificar itens$/ })).toBeTruthy();
  });

  it('dispara onTextChange ao digitar', () => {
    const props = setup();
    const ta = screen.getByLabelText(/Descreva o cliente e os itens/);
    fireEvent.change(ta, { target: { value: '10 discos' } });
    expect(props.onTextChange).toHaveBeenCalledWith('10 discos');
  });

  it('dispara onAnalyze ao clicar quando há texto', () => {
    const props = setup({ text: '10 discos' });
    fireEvent.click(screen.getByRole('button', { name: /Identificar/ }));
    expect(props.onAnalyze).toHaveBeenCalledTimes(1);
  });

  it('botão de microfone inicia gravação', () => {
    const props = setup();
    fireEvent.click(screen.getByTitle('Gravar áudio'));
    expect(props.onStartRecording).toHaveBeenCalledTimes(1);
  });

  it('quando gravando, mostra duração e botão para parar', () => {
    const props = setup({ isRecording: true, recordingDuration: 65 });
    expect(screen.getByText(/Gravando\.\.\. 1:05/)).toBeTruthy();
    fireEvent.click(screen.getByTitle('Parar gravação'));
    expect(props.onStopRecording).toHaveBeenCalledTimes(1);
  });

  it('PR 3.3: com análise em voo, mostra o Cancelar e ele chama onCancelAnalysis', () => {
    const props = setup({ text: '10 discos', isAnalyzing: true, isProcessing: true });
    expect(screen.getByText('Analisando…')).toBeTruthy();
    fireEvent.click(screen.getByRole('button', { name: 'Cancelar análise' }));
    expect(props.onCancelAnalysis).toHaveBeenCalledTimes(1);
    expect(props.onAnalyze).not.toHaveBeenCalled();
  });

  it('PR 3.3: sem análise em voo, não há Cancelar', () => {
    setup({ text: '10 discos' });
    expect(screen.queryByRole('button', { name: 'Cancelar análise' })).toBeNull();
  });

  it('mostra indicador de transcrição', () => {
    setup({ isTranscribing: true });
    expect(screen.getByText('Transcrevendo áudio...')).toBeTruthy();
  });

  // PR 3.4: câmera e galeria separadas — o `capture` só na câmera.
  it('câmera e galeria são inputs separados: só a câmera tem capture, só a galeria tem multiple', () => {
    setup();
    const camera = screen.getByTestId('ia-foto-camera') as HTMLInputElement;
    const galeria = screen.getByTestId('ia-foto-galeria') as HTMLInputElement;
    expect(camera.getAttribute('capture')).toBe('environment');
    expect(camera.hasAttribute('multiple')).toBe(false);
    expect(galeria.hasAttribute('capture')).toBe(false);
    expect(galeria.hasAttribute('multiple')).toBe(true);
    expect(camera.accept).toBe('image/*');
    expect(galeria.accept).toBe('image/*');
  });

  it('botão "Tirar foto" abre a câmera e "galeria" abre a galeria', () => {
    const props = setup();
    const camera = screen.getByTestId('ia-foto-camera') as HTMLInputElement;
    const galeria = screen.getByTestId('ia-foto-galeria') as HTMLInputElement;
    expect(props.fileInputRef.current).toBe(galeria);
    const clickCamera = vi.spyOn(camera, 'click');
    const clickGaleria = vi.spyOn(galeria, 'click');
    fireEvent.click(screen.getByRole('button', { name: 'Tirar foto' }));
    expect(clickCamera).toHaveBeenCalledTimes(1);
    expect(clickGaleria).not.toHaveBeenCalled();
    fireEvent.click(screen.getByRole('button', { name: 'Escolher foto da galeria' }));
    expect(clickGaleria).toHaveBeenCalledTimes(1);
    expect(clickCamera).toHaveBeenCalledTimes(1);
  });

  it('sensor ia.foto_origem distingue câmera de galeria e repassa ao onImageSelect', () => {
    trackMock.mockClear();
    const props = setup();
    const arq = new File(['x'], 'a.jpg', { type: 'image/jpeg' });
    fireEvent.change(screen.getByTestId('ia-foto-camera'), { target: { files: [arq] } });
    expect(trackMock).toHaveBeenLastCalledWith('ia.foto_origem', { origem: 'camera' });
    fireEvent.change(screen.getByTestId('ia-foto-galeria'), { target: { files: [arq] } });
    expect(trackMock).toHaveBeenLastCalledWith('ia.foto_origem', { origem: 'galeria' });
    expect(props.onImageSelect).toHaveBeenCalledTimes(2);
  });
});

// Achado A6 (2026-12-26): os quatro botões (206px no toque) cobriam o texto digitado.
describe('AIInputArea — botões não cobrem o texto', () => {
  it('só flutuam sobre o campo com mouse em tela larga; no toque e na tela estreita ficam abaixo', () => {
    setup();
    const botoes = screen.getByTestId('ia-botoes-entrada');
    expect(botoes.querySelectorAll('button')).toHaveLength(4);
    expect(botoes.classList.contains('absolute')).toBe(false);
    expect(botoes.classList.contains('sm:absolute')).toBe(true);
    expect(botoes.classList.contains('[@media(pointer:coarse)]:static')).toBe(true);
  });

  it('o campo só reserva o canto direito quando os botões estão nele', () => {
    setup();
    const c = screen.getByRole('textbox').classList;
    expect(c.contains('sm:pr-40')).toBe(true);
    expect(c.contains('[@media(pointer:coarse)]:pr-3')).toBe(true);
    expect([...c].filter((x) => /^pr-/.test(x))).toEqual([]);
  });
});
