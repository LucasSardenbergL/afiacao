import { describe, it, expect, vi, beforeEach } from 'vitest';

const { trackMock, toastErro } = vi.hoisted(() => ({ trackMock: vi.fn(), toastErro: vi.fn() }));
vi.mock('@/lib/analytics', () => ({ track: trackMock }));
vi.mock('sonner', () => ({ toast: { error: toastErro } }));

import { avisarFalhaRegistro, AVISO_HISTORICO_FALHOU, _resetAvisoFalha } from '../aviso-falha';

beforeEach(() => { trackMock.mockClear(); toastErro.mockClear(); _resetAvisoFalha(); });

describe('avisarFalhaRegistro', () => {
  it('falha → toast pt-BR + track com etapa e código', () => {
    avisarFalhaRegistro({ ok: false, etapa: 'inicio', codigo: '42501' });
    expect(toastErro).toHaveBeenCalledWith(AVISO_HISTORICO_FALHOU);
    expect(trackMock).toHaveBeenCalledWith('telefonia.historico_falhou', { etapa: 'inicio', codigo: '42501' });
  });

  it('sucesso ou retorno ausente (mock) → silêncio', () => {
    avisarFalhaRegistro({ ok: true });
    avisarFalhaRegistro(undefined);
    expect(toastErro).not.toHaveBeenCalled();
    expect(trackMock).not.toHaveBeenCalled();
  });

  it('várias falhas seguidas → 1 toast, mas track de cada uma', () => {
    avisarFalhaRegistro({ ok: false, etapa: 'inicio', codigo: 'a' });
    avisarFalhaRegistro({ ok: false, etapa: 'fechar', codigo: 'b' });
    expect(toastErro).toHaveBeenCalledTimes(1);
    expect(trackMock).toHaveBeenCalledTimes(2);
  });
});
