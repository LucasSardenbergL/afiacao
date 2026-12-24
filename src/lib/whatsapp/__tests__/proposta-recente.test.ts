import { describe, expect, it } from 'vitest';
import { propostaRecente, type EnvioDeProposta } from '../proposta-recente';

const AGORA = Date.parse('2026-12-24T12:00:00Z');
const envio = (dia: string, extra: Partial<EnvioDeProposta> = {}): EnvioDeProposta => ({
  dedupe_key: 'proposta:c1:2026-12-18', status: 'sent', retry_seguro: null, created_at: `${dia}T12:00:00Z`, reservado_em: null, ...extra,
});

describe('propostaRecente — o cliente já recebeu proposta há menos de 14 dias?', () => {
  it('sem envio ⇒ null', () => expect(propostaRecente([], 'proposta:c1:2026-12-25', AGORA)).toBeNull());

  it('envio de outra data dentro dos 14 dias ⇒ devolve o mais novo', () => {
    expect(propostaRecente([envio('2026-12-12'), envio('2026-12-17')], 'proposta:c1:2026-12-25', AGORA))
      .toEqual({ em: '2026-12-17T12:00:00Z', incerta: false });
  });

  it('14 dias completos ainda contam, como na regra do motor; um segundo a mais, não', () => {
    expect(propostaRecente([envio('2026-12-10')], 'x', AGORA)).not.toBeNull();
    expect(propostaRecente([envio('2026-12-10', { created_at: '2026-12-10T11:59:59Z' })], 'x', AGORA)).toBeNull();
  });

  it('a proposta DESTA rota não é "outra": quem a trata é a dedupe do envio', () => {
    expect(propostaRecente([envio('2026-12-17')], 'proposta:c1:2026-12-18', AGORA)).toBeNull();
  });

  it('recusa provada não chegou ao cliente ⇒ não conta; resultado incerto conta, e diz que é incerto', () => {
    expect(propostaRecente([envio('2026-12-17', { status: 'failed', retry_seguro: true })], 'x', AGORA)).toBeNull();
    for (const l of [{ status: 'failed', retry_seguro: false }, { status: 'queued' }]) {
      expect(propostaRecente([envio('2026-12-17', l)], 'x', AGORA)?.incerta).toBe(true);
    }
  });

  it('retry: vale o instante da última reserva, não o da linha velha', () => {
    expect(propostaRecente([envio('2026-12-01', { reservado_em: '2026-12-20T12:00:00Z' })], 'x', AGORA)?.em).toBe('2026-12-20T12:00:00Z');
  });
});
