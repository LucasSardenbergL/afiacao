import { describe, it, expect } from 'vitest';
import { buildOmieCustomer, mapeamentoObenUnico } from '../build-omie-customer';

const UID = 'user-123';

describe('buildOmieCustomer', () => {
  it('monta OmieCustomer completo com profile + mapeamento omie', () => {
    const r = buildOmieCustomer(
      UID,
      { razao_social: 'ACME LTDA', name: 'Acme', document: '12345678000199' },
      { omie_codigo_cliente: 555, omie_codigo_vendedor: 42 },
    );
    expect(r).toEqual({
      codigo_cliente: 555,
      razao_social: 'ACME LTDA',
      nome_fantasia: 'Acme',
      cnpj_cpf: '12345678000199',
      codigo_vendedor: 42,
      local_user_id: UID,
    });
  });

  it('sem mapeamento omie → codigo_cliente=0 e vendedor null (cliente local)', () => {
    const r = buildOmieCustomer(
      UID,
      { razao_social: 'ACME LTDA', name: 'Acme', document: '123' },
      null,
    );
    expect(r?.codigo_cliente).toBe(0);
    expect(r?.codigo_vendedor).toBeNull();
    expect(r?.local_user_id).toBe(UID);
  });

  it('sem profile → null (não dá pra identificar)', () => {
    expect(buildOmieCustomer(UID, null, { omie_codigo_cliente: 555, omie_codigo_vendedor: 42 })).toBeNull();
  });

  it('razao_social ausente → cai pro name', () => {
    const r = buildOmieCustomer(UID, { razao_social: null, name: 'Acme', document: '123' }, null);
    expect(r?.razao_social).toBe('Acme');
  });

  it('document ausente → cnpj_cpf string vazia (tipo exige string)', () => {
    const r = buildOmieCustomer(UID, { razao_social: 'ACME', name: 'Acme', document: null }, null);
    expect(r?.cnpj_cpf).toBe('');
  });
});

describe('mapeamentoObenUnico (deep link /sales/new?customer=)', () => {
  it('uma linha válida → código e vendedor Oben', () => {
    expect(mapeamentoObenUnico([{ omie_codigo_cliente: 8689670999, omie_codigo_vendedor: 8689670842 }]))
      .toEqual({ omie_codigo_cliente: 8689670999, omie_codigo_vendedor: 8689670842 });
  });
  it('vendedor ausente/inválido → null só no vendedor', () => {
    expect(mapeamentoObenUnico([{ omie_codigo_cliente: 123, omie_codigo_vendedor: null }]))
      .toEqual({ omie_codigo_cliente: 123, omie_codigo_vendedor: null });
  });
  it('0 linhas, 2+ linhas (ambíguo), null ou código inválido → null (fail-closed: codigo_cliente=0)', () => {
    expect(mapeamentoObenUnico([])).toBeNull();
    expect(mapeamentoObenUnico(null)).toBeNull();
    expect(mapeamentoObenUnico([
      { omie_codigo_cliente: 1, omie_codigo_vendedor: null },
      { omie_codigo_cliente: 2, omie_codigo_vendedor: null },
    ])).toBeNull();
    expect(mapeamentoObenUnico([{ omie_codigo_cliente: 0, omie_codigo_vendedor: null }])).toBeNull();
    expect(mapeamentoObenUnico([{ omie_codigo_cliente: '123', omie_codigo_vendedor: null }])).toBeNull();
  });
  it('com o mapeamento, buildOmieCustomer sai com o código real (não 0)', () => {
    const m = mapeamentoObenUnico([{ omie_codigo_cliente: 777, omie_codigo_vendedor: 12 }]);
    const c = buildOmieCustomer('u1', { razao_social: 'X LTDA', name: 'X', document: '1' }, m);
    expect(c?.codigo_cliente).toBe(777);
    expect(c?.codigo_vendedor).toBe(12);
  });
});
