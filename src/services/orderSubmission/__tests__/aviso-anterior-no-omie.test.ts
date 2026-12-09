import { describe, it, expect } from 'vitest';
import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';

import { avisoDoAnteriorNoOmie, PASSO_ANTERIOR_NO_OMIE } from '../recibo/fluxo';

// 2.2 · B9/B10: "este cliente já tem pedido no Omie" fica FIXO na tela. O B9 só tinha o ramo da abertura e sem teste
// (P3 da revisão do B8/B9); a recusa de uma conta com tentativa anterior no Omie (`ja_enviado_diverge`, `no_erp`)
// saía num toast comum que sumia sozinho.
describe('avisoDoAnteriorNoOmie', () => {
  it('sem o passo, nada a mostrar', () => {
    expect(avisoDoAnteriorNoOmie([{ step: 'recibo_oben', message: 'x' }])).toBeNull();
  });
  it('junta as mensagens do passo, sem repetir, e ignora os outros passos', () => {
    expect(avisoDoAnteriorNoOmie([
      { step: 'recibo_oben', message: 'PV Oben já está no Omie' },
      { step: PASSO_ANTERIOR_NO_OMIE, message: 'PV Oben já está no Omie' },
      { step: PASSO_ANTERIOR_NO_OMIE, message: 'PV Oben já está no Omie' },
      { step: PASSO_ANTERIOR_NO_OMIE, message: 'PV Colacor já está no Omie' },
    ])).toBe('PV Oben já está no Omie | PV Colacor já está no Omie');
  });
  it('o passo é o mesmo da abertura (submitOrder) e não desconfirma conta', async () => {
    expect(PASSO_ANTERIOR_NO_OMIE).toBe('recibo_anterior_no_omie');
    const { contasConfirmadasDoEnvio } = await import('../contasConfirmadas');
    expect(contasConfirmadasDoEnvio([{ step: PASSO_ANTERIOR_NO_OMIE }])).toEqual({ oben: true, colacor: true, afiacao: true });
  });
});

// O hook é grande demais para renderizar com o envio inteiro — prova pela fiação no texto (precedente:
// checkout-envelope.conflito-recibo.test.ts). A sabotagem de cada asserção está em
// docs/historico/recibo-por-conta-pr-b10.md.
describe('fiação do aviso fixo no useUnifiedOrder', () => {
  const hook = readFileSync(resolve(__dirname, '../../../hooks/useUnifiedOrder.ts'), 'utf8');
  const ini = hook.indexOf('if (tentativa) sensor?.envioDesfecho(tentativa, result, contasComItens, checkoutId);');
  const fim = hook.indexOf('} catch (error) {', ini);
  const corpo = hook.slice(ini, fim);

  it('o aviso vem do helper sobre TODOS os erros (não só do primeiro)', () => {
    expect(ini).toBeGreaterThan(-1);
    expect(corpo).toContain('const avisoAnterior = avisoDoAnteriorNoOmie(result.errors);');
    expect(corpo).not.toContain("result.errors[0]?.step === 'recibo_anterior_no_omie'");
  });
  it('o toast é FIXO: id próprio, sem prazo, com botão de fechar', () => {
    const i = corpo.indexOf('const mostrarAvisoAnterior = (texto: string) => {');
    expect(i).toBeGreaterThan(-1);
    const fn = corpo.slice(i, corpo.indexOf('\n        };\n', i));
    expect(fn).toContain("toast.error('Este cliente já tem pedido no Omie — confira antes de enviar', {");
    expect(fn).toContain('id: TOAST_ANTERIOR_NO_OMIE,');
    expect(fn).toContain('duration: Infinity,');
    expect(fn).toContain('closeButton: true,');
  });
  it('no sucesso parcial (outra conta saiu), o aviso também aparece fixo e não se repete no "criado com avisos"', () => {
    const sucesso = corpo.slice(corpo.indexOf('if (result.success && result.lastOrderData) {'), corpo.indexOf('} else if (avisoAnterior !== null) {'));
    expect(sucesso).toContain('if (avisoAnterior !== null) mostrarAvisoAnterior(avisoAnterior);');
    expect(sucesso).toContain('e.step !== PASSO_ANTERIOR_NO_OMIE && (avisoAnterior === null || !avisoAnterior.includes(e.message)) &&');
  });
  it('no erro, o aviso vem fixo ANTES do erro genérico, e os outros erros não se perdem', () => {
    const i = corpo.indexOf('} else if (avisoAnterior !== null) {');
    expect(i).toBeGreaterThan(-1);
    expect(i).toBeLessThan(corpo.lastIndexOf("toast.error('Erro ao criar pedido', {\n            description: result.errors[0]?.message"));
    const ramo = corpo.slice(i, corpo.indexOf('} else {', i));
    expect(ramo).toContain('mostrarAvisoAnterior(avisoAnterior);');
    expect(ramo).toContain('const outros = result.errors.filter(e => e.step !== PASSO_ANTERIOR_NO_OMIE && !avisoAnterior.includes(e.message));');
    expect(ramo).toContain("if (outros.length > 0) {\n            toast.error('Erro ao criar pedido', { description: outros.map(e => e.message).join(' | ') });");
  });
  it('o pedido que sai fecha o aviso velho — mas só quando não traz aviso novo (dismiss + mesmo id apagaria o novo, A3)', () => {
    const sucesso = corpo.slice(corpo.indexOf('if (result.success && result.lastOrderData) {'));
    expect(sucesso).toContain('if (avisoAnterior === null) toast.dismiss(TOAST_ANTERIOR_NO_OMIE);');
    expect(sucesso).not.toMatch(/\n\s*toast\.dismiss\(TOAST_ANTERIOR_NO_OMIE\);/);
  });
  it('B10: o visto é gravado pela tela, no ramo de sucesso, DEPOIS do resumo e dos avisos', () => {
    const sucesso = corpo.slice(corpo.indexOf('if (result.success && result.lastOrderData) {'), corpo.indexOf('} else if (avisoAnterior !== null) {'));
    const i = sucesso.indexOf('gravarVistosDepoisDeMostrar(supabase, result.recibosParaVisto);');
    expect(i).toBeGreaterThan(sucesso.indexOf('setOrderSuccessOpen(true);'));
    expect(i).toBeGreaterThan(sucesso.indexOf('if (avisoAnterior !== null) mostrarAvisoAnterior(avisoAnterior);'));
    expect(corpo.split('gravarVistosDepoisDeMostrar(').length - 1).toBe(1);
  });
});
