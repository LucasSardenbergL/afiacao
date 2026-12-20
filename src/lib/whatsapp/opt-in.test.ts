import { describe, it, expect } from 'vitest';
import { decisaoMarketing, nextOptInStatus } from './opt-in';

describe('nextOptInStatus', () => {
  it('primeira resposta (unknown) → opt_in (consentimento)', () => {
    expect(nextOptInStatus('unknown', 'oi, quanto custa?', 'text')).toBe('opt_in');
  });
  it('PARAR → opt_out, mesmo se estava opt_in', () => {
    expect(nextOptInStatus('opt_in', 'PARAR', 'text')).toBe('opt_out');
    expect(nextOptInStatus('unknown', 'parar', 'text')).toBe('opt_out');
  });
  it('opt_out é sticky (mensagem comum não reverte)', () => {
    expect(nextOptInStatus('opt_out', 'oi de novo', 'text')).toBe('opt_out');
    expect(nextOptInStatus('opt_out', 'quero voltar a comprar', 'text')).toBe('opt_out');
  });
  it('só o próprio cliente sai do opt_out, mandando VOLTAR', () => {
    expect(nextOptInStatus('opt_out', 'VOLTAR', 'text')).toBe('opt_in');
    expect(nextOptInStatus('opt_out', ' voltar ', 'text')).toBe('opt_in');
    // aceite é a mensagem EXATA: pergunta/pontuação não sai do opt_out
    expect(nextOptInStatus('opt_out', 'VOLTAR?', 'text')).toBe('opt_out');
  });
  it('VOLTAR fora do opt_out não muda nada; PARAR segue precedendo', () => {
    expect(nextOptInStatus('opt_in', 'voltar', 'text')).toBe('opt_in');
    expect(nextOptInStatus('opt_out', 'PARAR', 'text')).toBe('opt_out');
  });
  it('opt_in continua opt_in', () => {
    expect(nextOptInStatus('opt_in', 'mais uma pergunta', 'text')).toBe('opt_in');
  });
  it('inbound sem texto (áudio/imagem) ainda é engajamento → opt_in se unknown', () => {
    expect(nextOptInStatus('unknown', null, 'audio')).toBe('opt_in');
    expect(nextOptInStatus('unknown', null, 'image')).toBe('opt_in');
  });
  it('evento de SISTEMA (body null) não é manifestação do cliente → segue unknown (P0-3 Codex)', () => {
    expect(nextOptInStatus('unknown', null, 'system')).toBe('unknown');
    expect(nextOptInStatus('', null, 'system')).toBe('unknown');
    // e não rebaixa quem já consentiu, nem tira do opt_out
    expect(nextOptInStatus('opt_in', null, 'system')).toBe('opt_in');
    expect(nextOptInStatus('opt_out', null, 'system')).toBe('opt_out');
  });
  it('status vazio tratado como unknown', () => {
    expect(nextOptInStatus('', 'oi', 'text')).toBe('opt_in');
  });
});

describe('decisaoMarketing (aceite EXPLÍCITO de ofertas)', () => {
  it('OFERTAS em texto grava — e a 1ª mensagem já pode ser ela', () => {
    expect(decisaoMarketing('unknown', 'OFERTAS', 'text')).toBe('gravar');
    expect(decisaoMarketing('opt_in', ' ofertas ', 'text')).toBe('gravar');
  });
  it('pontuação/emoji muda o sentido: NÃO é aceite (Codex r4 P0-3)', () => {
    expect(decisaoMarketing('opt_in', 'OFERTAS?', 'text')).toBe('manter');
    expect(decisaoMarketing('opt_in', 'OFERTAS 👎', 'text')).toBe('manter');
    expect(decisaoMarketing('opt_in', 'ofertas!', 'text')).toBe('manter');
  });
  it('responder ao atendimento NÃO é aceite de ofertas', () => {
    expect(decisaoMarketing('unknown', 'qual é o número do pedido?', 'text')).toBe('manter');
    expect(decisaoMarketing('opt_in', 'quero ofertas de verniz', 'text')).toBe('manter');
    expect(decisaoMarketing('unknown', null, 'audio')).toBe('manter');
    expect(decisaoMarketing('unknown', null, 'system')).toBe('manter');
  });
  it('PARAR zera; em opt_out o OFERTAS não vale (só VOLTAR sai, e VOLTAR não revive ofertas)', () => {
    expect(decisaoMarketing('opt_in', 'PARAR', 'text')).toBe('zerar');
    expect(decisaoMarketing('opt_out', 'OFERTAS', 'text')).toBe('manter');
    expect(decisaoMarketing('opt_out', 'VOLTAR', 'text')).toBe('manter');
  });
});
