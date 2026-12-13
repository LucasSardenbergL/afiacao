import { describe, expect, it } from 'vitest';
import { cnpjValido, rotuloFornecedor } from './fornecedor';

// NF CC 000000077 de prod (2026-12-13): sem cnpj_emitente nem razão social; o CNPJ vem da chave.
const CNPJ = '37819337000305';
const CHAVE = '422611' + CNPJ + '550010000000771000000776';

describe('rotuloFornecedor', () => {
  it('nome vence tudo (aparado)', () => {
    expect(rotuloFornecedor({ razao_social_emitente: ' ACME ', cnpj_emitente: CNPJ, chave_acesso: CHAVE })).toBe('ACME');
  });
  it('sem nome: CNPJ gravado, formatado', () => {
    expect(rotuloFornecedor({ razao_social_emitente: null, cnpj_emitente: '11222333000181' })).toBe('CNPJ 11.222.333/0001-81');
  });
  it('sem nome nem CNPJ gravado: CNPJ da chave (posições 7–20)', () => {
    expect(rotuloFornecedor({ razao_social_emitente: null, cnpj_emitente: '', chave_acesso: CHAVE })).toBe('CNPJ 37.819.337/0003-05');
  });
  it('emitente pessoa física (000+CPF na chave) e chave inválida: null, nunca CNPJ inventado', () => {
    expect(rotuloFornecedor({ razao_social_emitente: '', cnpj_emitente: '', chave_acesso: '422611' + '00012345678909' + '550010000000771000000776' })).toBeNull();
    expect(rotuloFornecedor({ razao_social_emitente: null, chave_acesso: '123' })).toBeNull();
    expect(rotuloFornecedor({ razao_social_emitente: null })).toBeNull();
  });
  it('cnpjValido: DV errado e dígito repetido reprovam', () => {
    expect(cnpjValido(CNPJ)).toBe(true);
    expect(cnpjValido('11222333000180')).toBe(false);
    expect(cnpjValido('11111111111111')).toBe(false);
  });
});
