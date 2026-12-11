import { describe, it, expect, vi, beforeEach } from 'vitest';

const { trackMock } = vi.hoisted(() => ({ trackMock: vi.fn() }));
vi.mock('@/lib/analytics', () => ({ track: trackMock }));

import { trackLigacao } from '../telemetria';

beforeEach(() => trackMock.mockClear());

describe('trackLigacao', () => {
  it('publica telefonia.ligacao_<etapa> com as props permitidas', () => {
    trackLigacao('falhou', { direcao: 'outbound', sessao: 's1', causa: 'busy' });
    expect(trackMock).toHaveBeenCalledWith('telefonia.ligacao_falhou', {
      direcao: 'outbound', sessao: 's1', causa: 'busy',
    });
  });

  it('descarta qualquer chave fora da allowlist (telefone, nome, texto nunca vão à telemetria)', () => {
    const props = { direcao: 'outbound', sessao: 's1', phone: '37999998888', nome: 'Fulano', texto: 'oi' };
    trackLigacao('tentativa', props as unknown as Parameters<typeof trackLigacao>[1]);
    const enviado = trackMock.mock.calls[0][1] as Record<string, unknown>;
    expect(Object.keys(enviado).sort()).toEqual(['direcao', 'sessao']);
  });

  it('omite chaves opcionais ausentes e preserva duracao null (ausente != zero)', () => {
    trackLigacao('encerrada', { direcao: 'inbound', sessao: 's2', duracaoSeg: null });
    expect(trackMock).toHaveBeenCalledWith('telefonia.ligacao_encerrada', {
      direcao: 'inbound', sessao: 's2', duracaoSeg: null,
    });
  });
});
