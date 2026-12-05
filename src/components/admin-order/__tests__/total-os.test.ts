import { describe, expect, it } from 'vitest';
import { campoDesconto, descontoDoItem, linhaDaOs, totalDaOs } from '../total-os';

// Marcas ASCII de caixa fixa (o assert casa o MOTIVO, nunca "recusou algo").
const DESCONTO_ILEGIVEL = 'desconto ilegível';
const MAIOR_QUE_LINHA = 'desconto maior que a linha';

describe('totalDaOs — o desconto da linha que o recibo confirmou (2.2 · B2)', () => {
  it('R$ 30 com R$ 1 de desconto soma R$ 29 (Codex r2 #6: antes virava R$ 30 ao salvar o status)', () => {
    const r = totalDaOs([{ quantity: 1, desconto: 1 } as never], { 0: '30' }, 0);
    expect(r).toEqual({ ok: true, subtotal: 29, total: 29, linhas: [2900] });
  });

  it('item do legado (sem a chave desconto) vale q × u, como antes', () => {
    const r = totalDaOs([{ quantity: 2 }, { quantity: 1 }], { 0: '15', 1: '7.5' }, 10);
    expect(r).toEqual({ ok: true, subtotal: 37.5, total: 47.5, linhas: [3000, 750] });
  });

  it('chave repetida: cada linha leva o PRÓPRIO desconto (nenhum reaproveitado nem perdido)', () => {
    const itens = [{ quantity: 1, desconto: 1 }, { quantity: 1, desconto: 0 }, { quantity: 1, desconto: 2.5 }] as never[];
    const r = totalDaOs(itens, { 0: '30', 1: '30', 2: '30' }, 0);
    expect(r).toEqual({ ok: true, subtotal: 86.5, total: 86.5, linhas: [2900, 3000, 2750] });
  });

  it('arredonda POR LINHA no decimal exato, meio centavo longe do zero (não float)', () => {
    // 2,01 × 0,5 = 1,005 → 101 centavos (o double dá 1,00499… → 100); 3 × 0,1 soma 0,30 exato.
    expect(totalDaOs([{ quantity: 2.01 }], { 0: '0.5' }, 0)).toEqual({ ok: true, subtotal: 1.01, total: 1.01, linhas: [101] });
    expect(totalDaOs([{ quantity: 1 }, { quantity: 1 }, { quantity: 1 }], { 0: '0.1', 1: '0.1', 2: '0.1' }, 0))
      .toEqual({ ok: true, subtotal: 0.3, total: 0.3, linhas: [10, 10, 10] });
    // desconto que cai no meio centavo: 3 × 1,115 − 0,01 = 3,335 → 334.
    expect(totalDaOs([{ quantity: 3, desconto: 0.01 } as never], { 0: '1.115' }, 0))
      .toEqual({ ok: true, subtotal: 3.34, total: 3.34, linhas: [334] });
  });

  it('desconto maior que a linha (preço baixado no admin) é recusado com o índice', () => {
    const r = totalDaOs([{ quantity: 1 }, { quantity: 1, desconto: 5 } as never], { 0: '10', 1: '4' }, 0);
    expect(r).toEqual({ ok: false, indice: 1, motivo: MAIOR_QUE_LINHA });
  });

  it('desconto igual à linha é aceito (linha zero)', () => {
    expect(totalDaOs([{ quantity: 2, desconto: 8 } as never], { 0: '4' }, 0)).toEqual({ ok: true, subtotal: 0, total: 0, linhas: [0] });
  });

  it('desconto PRESENTE mas ilegível nunca vira 0 (ausente ≠ zero)', () => {
    for (const d of [null, '1', Number.NaN, -1, Number.POSITIVE_INFINITY, undefined]) {
      const r = totalDaOs([{ quantity: 1, desconto: d } as never], { 0: '30' }, 0);
      expect(r).toEqual({ ok: false, indice: 0, motivo: DESCONTO_ILEGIVEL });
    }
  });

  it('descontoDoItem: ausente = 0 (legado); presente válido = ele', () => {
    expect(descontoDoItem({ quantity: 1 })).toBe(0);
    expect(descontoDoItem({ desconto: 0 })).toBe(0);
    expect(descontoDoItem({ desconto: 1.5 })).toBe(1.5);
    expect(descontoDoItem({ desconto: null })).toBeNull();
  });

  it('linhaDaOs: preço vazio = 0 como sempre, e com desconto recusa', () => {
    expect(linhaDaOs({ quantity: 1 }, 0)).toEqual({ ok: true, centavos: 0 });
    expect(linhaDaOs({ quantity: 1, desconto: 1 } as never, 0)).toEqual({ ok: false, motivo: MAIOR_QUE_LINHA });
  });
});

describe('campoDesconto — a leitura do detalhe preserva o desconto (a whitelist o descartava)', () => {
  it('presente vai como está (inclusive 0 e ilegível); ausente fica ausente', () => {
    expect(campoDesconto({ desconto: 1 })).toEqual({ desconto: 1 });
    expect(campoDesconto({ desconto: 0 })).toEqual({ desconto: 0 });
    expect(campoDesconto({ desconto: null })).toEqual({ desconto: null });
    expect(campoDesconto({ unitPrice: 30 })).toEqual({});
  });

  it('ida e volta: o item lido do banco e salvo de novo mantém R$ 29', () => {
    const lido = { quantity: 1, ...campoDesconto({ quantity: 1, unitPrice: 30, desconto: 1 }) };
    expect(totalDaOs([lido], { 0: '30' }, 0)).toEqual({ ok: true, subtotal: 29, total: 29, linhas: [2900] });
  });
});

describe('totalDaOs — legado que salvava antes segue salvando (revisão adversarial do B2)', () => {
  it('quantidade em texto ("2") vale 2, como o `"2" * 30` de antes', () => {
    expect(totalDaOs([{ quantity: '2' }], { 0: '30' }, 0)).toEqual({ ok: true, subtotal: 60, total: 60, linhas: [6000] });
  });

  it('preço negativo recusa com o motivo CERTO (não "desconto maior que a linha")', () => {
    expect(totalDaOs([{ quantity: 1 }], { 0: '-5' }, 0)).toEqual({ ok: false, indice: 0, motivo: 'preço negativo' });
  });
});
