import { describe, expect, it } from 'vitest';
import {
  campoDesconto, descontoDoItem, descontosConferemComRecibo, itensDaTrocaDePreco, linhaDaOs, planoDoSave, precoInicial, precoMudou,
  reciboPertenceAOs, totalDaOs, totalLegado,
} from '../total-os';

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

const L = (codigo: string | null, quantidade: number, desconto: number, descricao: string | null = null) => ({ codigo, descricao, quantidade, desconto });

describe('fronteira do B2 — o desconto só vale em OS de recibo (Codex r1, P0)', () => {
  it('totalLegado é o cálculo de ANTES, idêntico (float, quantity || 1, sem desconto)', () => {
    // 2 × R$ 1,005: o legado grava 2,01 (float), a régua exata daria 2,02 — o legado não muda.
    expect(totalLegado([{ quantity: 1 }, { quantity: 1 }], { 0: '1.005', 1: '1.005' }, 0)).toEqual({ subtotal: 2.01, total: 2.01 });
    // desconto injetado no item é ignorado; "0" em texto segue zero.
    expect(totalLegado([{ quantity: 1, desconto: 30 } as never], { 0: '30' }, 5)).toEqual({ subtotal: 30, total: 35 });
    expect(totalLegado([{ quantity: '0' } as never], { 0: '30' }, 0)).toEqual({ subtotal: 0, total: 0 });
  });

  it('planoDoSave SEM recibo: o de antes, mesmo com desconto injetado no item', () => {
    const p = planoDoSave({
      itens: [{ quantity: 1, category: 'Serra', desconto: 30 } as never], precos: { 0: '30' }, precosIniciais: { 0: '30' },
      taxaEntrega: 0, linhasDoRecibo: null, sincronizar: false,
    });
    expect(p).toMatchObject({ ok: true, somenteStatus: false, subtotal: 30, total: 30 });
  });

  it('planoDoSave de recibo: só o status mudou → grava SÓ o status (valor confirmado intocado)', () => {
    const p = planoDoSave({
      itens: [{ quantity: 1, category: 'Serra', omie_codigo_servico: 501, desconto: 1 } as never, { quantity: 1, category: 'Faca', omie_codigo_servico: 700, desconto: 0 } as never],
      precos: { 0: '30', 1: '0' }, precosIniciais: { 0: '30', 1: '0' }, taxaEntrega: 0,
      linhasDoRecibo: [L('501', 1, 1), L('700', 1, 0)], sincronizar: true,
    });
    expect(p).toEqual({ ok: true, somenteStatus: true });
  });

  it('planoDoSave de recibo: preço mudou → régua da linha com o desconto', () => {
    const p = planoDoSave({
      itens: [{ quantity: 1, category: 'Serra', omie_codigo_servico: 501, desconto: 1 } as never],
      precos: { 0: '31' }, precosIniciais: { 0: '30' }, taxaEntrega: 0, linhasDoRecibo: [L('501', 1, 1)], sincronizar: true,
    });
    expect(p).toMatchObject({ ok: true, somenteStatus: false, subtotal: 30, total: 30 });
  });

  it('planoDoSave de recibo: desconto que não confere com o recibo recusa', () => {
    const p = planoDoSave({
      itens: [{ quantity: 1, category: 'Serra', omie_codigo_servico: 501, desconto: 25 } as never],
      precos: { 0: '30' }, precosIniciais: { 0: '30' }, taxaEntrega: 0, linhasDoRecibo: [L('501', 1, 1)], sincronizar: true,
    });
    expect(p).toEqual({ ok: false, motivo: 'os descontos do pedido não conferem com o recibo — reabra o pedido' });
  });

  it('descontosConferemComRecibo: multiconjunto por serviço, quantidade e desconto (sem o unitário)', () => {
    const it = (d: number, extra = {}) => ({ quantity: 1, category: 'Serra', omie_codigo_servico: 501, desconto: d, ...extra });
    expect(descontosConferemComRecibo([it(1), it(2)], [L('501', 1, 2), L('501', 1, 1)])).toBe(true);
    expect(descontosConferemComRecibo([it(1), it(1)], [L('501', 1, 1), L('501', 1, 2)])).toBe(false);
    expect(descontosConferemComRecibo([{ quantity: 1, category: ' Faca ', desconto: 0.5 }], [L(null, 1, 0.5, 'Faca')])).toBe(true);
    expect(descontosConferemComRecibo([it(1, { quantity: 2 })], [L('501', 1, 1)])).toBe(false);
    expect(descontosConferemComRecibo([{ quantity: 1, category: 'Serra', omie_codigo_servico: 501, desconto: null }], [L('501', 1, 0)])).toBe(false);
  });

  it('precoInicial: em OS de recibo o zero congelado fica "0" (o autofill não o precifica); no legado, vazio', () => {
    expect(precoInicial(0, true)).toBe('0');
    expect(precoInicial(undefined, true)).toBe('');
    expect(precoInicial(0, false)).toBe('');
    expect(precoInicial(30, false)).toBe('30');
  });

  it('desconto acima do bruto por MEIO centavo é recusado (comparação exata, antes do arredondamento)', () => {
    expect(totalDaOs([{ quantity: 1, desconto: 10 } as never], { 0: '9.996' }, 0)).toEqual({ ok: false, indice: 0, motivo: 'desconto maior que a linha' });
    expect(totalDaOs([{ quantity: 1, desconto: 9.996 } as never], { 0: '9.996' }, 0)).toEqual({ ok: true, subtotal: 0, total: 0, linhas: [0] });
  });
});

describe('Codex r2 do B2 — o save de OS de recibo', () => {
  const itens = [
    { quantity: 1, category: 'Serra', omie_codigo_servico: 501, desconto: 1 },
    { quantity: 1, category: 'Faca', omie_codigo_servico: 700, desconto: 0 },
  ] as never[];
  const linhas = [L('501', 1, 1), L('700', 1, 0)];
  const plano = (precos: Record<number, string>, precosIniciais: Record<number, string>, sincronizar = true) =>
    planoDoSave({ itens, precos, precosIniciais, taxaEntrega: 0, linhasDoRecibo: linhas, sincronizar });

  it('#1: "30" e "30.00" são o MESMO preço — só o status (comparação numérica, não textual)', () => {
    expect(plano({ 0: '30.00', 1: '' }, { 0: '30', 1: '' })).toEqual({ ok: true, somenteStatus: true });
    expect(precoMudou({ 0: '30.00' }, { 0: '30' }, 1)).toBe(false);
    expect(precoMudou({ 0: '31' }, { 0: '30' }, 1)).toBe(true);
    expect(precoMudou({ 0: '0' }, { 0: '' }, 1)).toBe(true);
  });

  it('#3: preço mudou numa linha e outra está a orçar → recusa (vazio nunca vira 0)', () => {
    expect(plano({ 0: '40', 1: '' }, { 0: '30', 1: '' }))
      .toEqual({ ok: false, motivo: 'item 2 (Faca): sem preço — digite o preço de todos os itens' });
    expect(plano({ 0: '40', 1: '15' }, { 0: '30', 1: '' })).toMatchObject({ ok: true, somenteStatus: false, total: 54 });
  });

  it('#2: preço mudou e "Salvar Apenas Localmente" → recusa (app e Omie ficariam diferentes); status local vale', () => {
    expect(plano({ 0: '40', 1: '15' }, { 0: '30', 1: '15' }, false))
      .toEqual({ ok: false, motivo: 'em OS de recibo o preço só muda com "Salvar e sincronizar" (o Omie e o app ficariam diferentes)' });
    expect(plano({ 0: '30', 1: '15' }, { 0: '30', 1: '15' }, false)).toEqual({ ok: true, somenteStatus: true });
  });

  it('#5: código em TEXTO confere como código (a mesma chave da edge), nunca como avulso', () => {
    expect(descontosConferemComRecibo([{ quantity: 1, category: 'Serra', omie_codigo_servico: '501', desconto: 1 }], [L('501', 1, 1)])).toBe(true);
    expect(descontosConferemComRecibo([{ quantity: 1, category: 'Serra', omie_codigo_servico: '501', desconto: 0 }], [L(null, 1, 0, 'Serra')])).toBe(false);
  });

  it('#4: o recibo tem de ser desta conta, deste pedido e desta OS do Omie', () => {
    const ok = { account: 'afiacao', os_order_id: 'o1', erp_id: 777 };
    expect(reciboPertenceAOs(ok, 'o1', 777)).toBe(true);
    expect(reciboPertenceAOs({ ...ok, erp_id: '777' }, 'o1', '777')).toBe(true);
    expect(reciboPertenceAOs({ ...ok, os_order_id: 'o2' }, 'o1', 777)).toBe(false);
    expect(reciboPertenceAOs({ ...ok, erp_id: 778 }, 'o1', 777)).toBe(false);
    expect(reciboPertenceAOs({ ...ok, account: 'oben' }, 'o1', 777)).toBe(false);
    expect(reciboPertenceAOs({ ...ok, erp_id: null }, 'o1', 777)).toBe(false);
    expect(reciboPertenceAOs(null, 'o1', 777)).toBe(false);
  });
});

describe('itensDaTrocaDePreco — itens crus com só o unitário novo (2.2 · B4-pré)', () => {
  it('mantém o item cru como o banco tem e troca SÓ o unitPrice (o enriquecimento da tela não vai)', () => {
    const crus = [{ category: 'faca', quantity: 2, omie_codigo_servico: 502, unitPrice: 15, desconto: 1, extra: 'x' }];
    const tela = [{ category: 'faca', quantity: 2, unitPrice: 20, photos: [], toolSpecs: { a: 'b' } }];
    expect(itensDaTrocaDePreco(crus, tela)).toEqual([
      { category: 'faca', quantity: 2, omie_codigo_servico: 502, unitPrice: 20, desconto: 1, extra: 'x' },
    ]);
  });
  it('tamanho diferente, lista vazia ou item cru que não é objeto = null (nunca troca às cegas)', () => {
    expect(itensDaTrocaDePreco([{ a: 1 }], [{ unitPrice: 1 }, { unitPrice: 2 }])).toBeNull();
    expect(itensDaTrocaDePreco([], [])).toBeNull();
    expect(itensDaTrocaDePreco([null], [{ unitPrice: 1 }])).toBeNull();
    expect(itensDaTrocaDePreco([[1]], [{ unitPrice: 1 }])).toBeNull();
  });
});
