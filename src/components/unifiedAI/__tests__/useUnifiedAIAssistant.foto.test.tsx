// PR 3.4 do Novo Pedido (foto do assistente de IA): reduz antes de recusar, nunca perde a foto
// em silêncio, e falha da análise não sai como toast de sucesso.
import { describe, it, expect, vi, beforeEach } from 'vitest';
import { renderHook, act } from '@testing-library/react';

const toastMock = vi.hoisted(() => ({ success: vi.fn(), warning: vi.fn(), error: vi.fn(), info: vi.fn() }));
vi.mock('sonner', () => ({ toast: toastMock }));
const invokeMock = vi.hoisted(() => vi.fn());
vi.mock('@/lib/invoke-function', () => ({ invokeFunction: invokeMock }));
const trackMock = vi.hoisted(() => vi.fn());
vi.mock('@/lib/analytics', () => ({ track: trackMock }));
const reduzirMock = vi.hoisted(() => vi.fn());
vi.mock('../reduzirImagem', () => ({ reduzirImagem: reduzirMock }));

import { useUnifiedAIAssistant } from '../useUnifiedAIAssistant';
import type { UnifiedAIAssistantProps } from '../types';

const MB = 1024 * 1024;

const aoSensor = vi.fn();
function montar() {
  const props: UnifiedAIAssistantProps = {
    products: [], userTools: [], onItemsIdentified: vi.fn(() => ({ itens: [], tintas: [] })), hasCustomerSelected: true,
    tokenDaSelecao: () => 0, catalogosCompletos: true, precoNascimentoPorId: () => 10, aoSensor,
  };
  return renderHook(() => useUnifiedAIAssistant(props)).result;
}

function evento(files: File[], camera = false) {
  const input = document.createElement('input');
  if (camera) input.setAttribute('capture', 'environment');
  Object.defineProperty(input, 'files', { value: files, configurable: true });
  return { target: input, currentTarget: input } as unknown as React.ChangeEvent<HTMLInputElement>;
}

function foto(bytes: number, nome = 'pedido.jpg') {
  return new File([new Uint8Array(bytes)], nome, { type: 'image/jpeg' });
}

beforeEach(() => {
  vi.clearAllMocks();
  URL.createObjectURL = vi.fn(() => 'blob:preview');
});

describe('useUnifiedAIAssistant — foto (PR 3.4)', () => {
  it('foto de 8 MB é REDUZIDA e entra (antes era recusada sem redimensionar)', async () => {
    reduzirMock.mockResolvedValue({ blob: new Blob([new Uint8Array(400_000)], { type: 'image/jpeg' }), motivo: 'reduzida', bytesAntes: 8 * MB, bytesDepois: 400_000 });
    const result = montar();
    await act(async () => { await result.current.handleImageSelect(evento([foto(8 * MB)])); });
    expect(result.current.images).toHaveLength(1);
    // O que vai para a edge é a REDUZIDA (400 kB → base64 de 4/3), não a original de 8 MB.
    expect(result.current.images[0].base64.length).toBe(Math.ceil(400_000 / 3) * 4);
    expect(toastMock.error).not.toHaveBeenCalled();
    expect(trackMock).toHaveBeenCalledWith('ia.foto_reducao', { motivo: 'reduzida', bytes_antes: 8 * MB, bytes_depois: 400_000 });
  });

  it('decode falhou: a ORIGINAL segue para a análise (não descarta)', async () => {
    const original = foto(2 * MB, 'foto.heic');
    reduzirMock.mockResolvedValue({ blob: original, motivo: 'falha_decode', bytesAntes: 2 * MB, bytesDepois: 2 * MB });
    const result = montar();
    await act(async () => { await result.current.handleImageSelect(evento([original])); });
    expect(result.current.images).toHaveLength(1);
    expect(toastMock.error).not.toHaveBeenCalled();
  });

  it('acima de 5 MB mesmo após tentar reduzir: recusa COM aviso (nunca em silêncio)', async () => {
    const original = foto(7 * MB);
    reduzirMock.mockResolvedValue({ blob: original, motivo: 'falha_decode', bytesAntes: 7 * MB, bytesDepois: 7 * MB });
    const result = montar();
    await act(async () => { await result.current.handleImageSelect(evento([original])); });
    expect(result.current.images).toHaveLength(0);
    expect(toastMock.error).toHaveBeenCalledWith('"pedido.jpg" muito grande (máx 5MB)', expect.anything());
  });

  it('teto de 5 fotos vale dentro do MESMO lote', async () => {
    reduzirMock.mockImplementation(async (f: File) => ({ blob: f, motivo: 'ja_pequena', bytesAntes: f.size, bytesDepois: f.size }));
    const result = montar();
    await act(async () => { await result.current.handleImageSelect(evento(Array.from({ length: 7 }, () => foto(1000)))); });
    expect(result.current.images).toHaveLength(5);
    expect(toastMock.error).toHaveBeenCalledWith('Máximo de 5 fotos');
  });

  it('falha da análise sai como ERRO, não como sucesso', async () => {
    invokeMock.mockRejectedValue(new Error('Edge Function returned a non-2xx status code'));
    const result = montar();
    act(() => result.current.setText('2 discos'));
    await act(async () => { await result.current.analyze(); });
    expect(toastMock.success).not.toHaveBeenCalled();
    expect(toastMock.error).toHaveBeenCalledWith('Análise indisponível', expect.anything());
  });

  it('ledger ia_analise_pedida conta fotos da câmera e reduzidas', async () => {
    invokeMock.mockResolvedValue({ products: [], services: [], suggestions: [], message: 'ok' });
    reduzirMock.mockResolvedValueOnce({ blob: new Blob([new Uint8Array(10)]), motivo: 'reduzida', bytesAntes: 6 * MB, bytesDepois: 10 });
    reduzirMock.mockResolvedValueOnce({ blob: new Blob([new Uint8Array(10)]), motivo: 'falha_decode', bytesAntes: 10, bytesDepois: 10 });
    const result = montar();
    await act(async () => { await result.current.handleImageSelect(evento([foto(6 * MB)], true)); });
    await act(async () => { await result.current.handleImageSelect(evento([foto(10)])); });
    await act(async () => { await result.current.analyze(); });
    expect(aoSensor).toHaveBeenCalledWith('novo_pedido.ia_analise_pedida', expect.objectContaining({
      imagens: 2, imagens_camera: 1, imagens_reduzidas: 1,
    }));
  });
});
