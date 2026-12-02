import { describe, expect, it } from 'vitest';
import { hashDaImportadaDoRecibo, semReciboComImportadaViva } from '../semGemeoDoApp';

describe('folha: o PV sai uma vez, pela importada (leva 11)', () => {
  const app101 = { id: 'app-101', account: 'oben', omie_pedido_id: 101, hash_payload: null };
  const imp101 = { id: 'imp-101', account: 'oben', omie_pedido_id: 101, hash_payload: 'omie_oben_101' };
  const app103 = { id: 'app-103', account: 'oben', omie_pedido_id: 103, hash_payload: null };
  const rascunho = { id: 'rasc', account: 'oben', omie_pedido_id: null, hash_payload: null };

  it('hash canônico só para linha do app com pid e conta', () => {
    expect(hashDaImportadaDoRecibo(app101)).toBe('omie_oben_101');
    expect(hashDaImportadaDoRecibo(imp101)).toBeNull();
    expect(hashDaImportadaDoRecibo(rascunho)).toBeNull();
    expect(hashDaImportadaDoRecibo({ account: '', omie_pedido_id: 1, hash_payload: null })).toBeNull();
  });

  it('tira o recibo do app quando o PV tem importada viva — mesmo fora das linhas da folha (cancelada/outro dia)', () => {
    // a importada NÃO está entre as linhas (filtrada por status ou dia), mas está viva no banco
    expect(semReciboComImportadaViva([app101, app103], new Set(['omie_oben_101'])).map((l) => l.id)).toEqual(['app-103']);
  });

  it('mantém o recibo quando a importada não existe viva, e nunca tira a própria importada nem o rascunho', () => {
    expect(semReciboComImportadaViva([app101, imp101, rascunho], new Set()).map((l) => l.id)).toEqual(['app-101', 'imp-101', 'rasc']);
    expect(semReciboComImportadaViva([imp101, rascunho], new Set(['omie_oben_101'])).map((l) => l.id)).toEqual(['imp-101', 'rasc']);
  });
});
