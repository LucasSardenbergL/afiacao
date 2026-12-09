import { describe, it, expect } from 'vitest';
import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';

import { passoDoEnvelope } from '../checkout-envelope';

// 2.2 · B8 (P1, revisão integrada Fable): o conflito do envelope não pode levar a um 2º PV.
describe('passoDoEnvelope', () => {
  it('pelo recibo, o conflito reusa o envelope (o servidor decide); fora dele, barra como sempre', () => {
    expect(passoDoEnvelope('conflict', true)).toBe('reusar_em_conflito');
    expect(passoDoEnvelope('conflict', false)).toBe('barrar');
  });
  it('novo e reenvio não dependem do recibo', () => {
    for (const via of [true, false]) {
      expect(passoDoEnvelope('new', via)).toBe('novo');
      expect(passoDoEnvelope('reuse', via)).toBe('reusar');
    }
  });
});

// O hook é grande demais para renderizar com o envio inteiro — prova pela fiação no texto (precedente:
// useUnifiedOrder.followups4271.test.ts).
describe('fiação no useUnifiedOrder', () => {
  const hook = readFileSync(resolve(__dirname, '../../../hooks/useUnifiedOrder.ts'), 'utf8');
  const ini = hook.indexOf('const submitOrder = useCallback(');
  const corpo = hook.slice(ini, hook.indexOf('await submitOrderService({', ini) + 3000);

  it('o passo vem do gate do recibo E do modo staff (autoatendimento fica no legado)', () => {
    expect(corpo).toContain("const passo = passoDoEnvelope(decision, reciboPorContaNoFront() && !isCustomerMode);");
  });
  it('só o passo `barrar` sai antes do envio; o conflito pelo recibo passa pela trava de preço e reusa o envelope', () => {
    expect(corpo).toContain("if (passo === 'barrar') {");
    expect(corpo).not.toContain("if (decision === 'conflict') {");
    expect(corpo).toContain("if (decision === 'new' || emConflito) {");
    const novo = corpo.indexOf("if (decision === 'new') {\n        // CONGELA");
    expect(novo).toBeGreaterThan(-1);
    expect(corpo.slice(novo)).toContain('checkoutEnvRef.current = { ...doCliente, fingerprint, committed: true } as CheckoutEnvelope;');
  });
  it('o service recebe a marca do conflito (é ele quem barra o legado)', () => {
    expect(corpo).toContain('envelopeEmConflito: emConflito,');
  });
  it('barrado pelo service (legado), o envelope volta ao carrinho comprometido — o 2º clique não vira `reuse`', () => {
    const i = hook.indexOf("if (emConflito && doCliente && result.errors.some(e => e.step === 'conflito_envelope')) {");
    expect(i).toBeGreaterThan(-1);
    const ramo = hook.slice(i, hook.indexOf('\n        }\n', i));
    expect(ramo).toContain('checkoutEnvRef.current = doCliente;');
    expect(ramo).toContain('persistCheckoutEnv(doCliente);');
    expect(i).toBeLessThan(hook.indexOf('if (tentativa) sensor?.envioDesfecho(tentativa, result, contasComItens, checkoutId);'));
  });
});
