/** Fase 4, C1: o bloqueio de autoplay do áudio remoto nunca fica calado. */
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { render, act } from '@testing-library/react';

const { toastMock } = vi.hoisted(() => ({ toastMock: { error: vi.fn(), dismiss: vi.fn() } }));
vi.mock('sonner', () => ({ toast: toastMock }));

import { RemoteAudioGlobal } from '../RemoteAudioGlobal';

const stream = { id: 's1' } as unknown as MediaStream;

beforeEach(() => vi.clearAllMocks());
afterEach(() => vi.restoreAllMocks()); // só spies de prototype aqui; o mock do sonner é hoisted

describe('RemoteAudioGlobal', () => {
  it('navegador bloqueia o play → toast com ação "Ativar áudio" que tenta de novo', async () => {
    const play = vi.spyOn(HTMLMediaElement.prototype, 'play').mockRejectedValue(new DOMException('x', 'NotAllowedError'));
    await act(async () => { render(<RemoteAudioGlobal stream={stream} />); });
    expect(toastMock.error).toHaveBeenCalledWith('O navegador bloqueou o áudio da ligação.', expect.objectContaining({
      action: expect.objectContaining({ label: 'Ativar áudio' }),
    }));
    const { action } = toastMock.error.mock.calls[0][1] as { action: { onClick: () => void } };
    await act(async () => { action.onClick(); });
    expect(play).toHaveBeenCalledTimes(2);
  });

  it('controle: play ok → sem toast; stream some → toast velho é dispensado só se avisou', async () => {
    vi.spyOn(HTMLMediaElement.prototype, 'play').mockResolvedValue(undefined);
    let r!: ReturnType<typeof render>;
    await act(async () => { r = render(<RemoteAudioGlobal stream={stream} />); });
    expect(toastMock.error).not.toHaveBeenCalled();
    await act(async () => { r.rerender(<RemoteAudioGlobal stream={null} />); });
    expect(toastMock.dismiss).not.toHaveBeenCalled();
  });

  it('bloqueado e depois a ligação acaba → o toast persistente é dispensado', async () => {
    vi.spyOn(HTMLMediaElement.prototype, 'play').mockRejectedValue(new DOMException('x', 'NotAllowedError'));
    let r!: ReturnType<typeof render>;
    await act(async () => { r = render(<RemoteAudioGlobal stream={stream} />); });
    await act(async () => { r.rerender(<RemoteAudioGlobal stream={null} />); });
    expect(toastMock.dismiss).toHaveBeenCalledWith('audio-remoto-bloqueado');
  });
});
