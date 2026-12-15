import { describe, it, expect } from 'vitest';
import { categoriaDoFlag, contaDoArmazem, decidirUnidade } from './politica-lote';

describe('categoriaDoFlag — ausente nunca vira "sem lote"', () => {
  it('S/N explícitos (com caixa e espaço tolerados)', () => {
    expect(categoriaDoFlag('S')).toBe('controla_lote');
    expect(categoriaDoFlag(' n ')).toBe('sem_lote');
  });
  it('ausente, vazio, outro valor ou outro tipo → desconhecida', () => {
    for (const v of [undefined, null, '', 'X', 1, true]) expect(categoriaDoFlag(v)).toBe('desconhecida');
  });
});

describe('contaDoArmazem', () => {
  it('OB → oben; CC (Colacor SC, sem cache) e desconhecido → null', () => {
    expect(contaDoArmazem('ob')).toBe('oben');
    expect(contaDoArmazem('CC')).toBeNull();
    expect(contaDoArmazem(null)).toBeNull();
  });
});

describe('decidirUnidade — lote opcional por categoria (1.5)', () => {
  const vazio = { lote: '', validade: '' };
  it('controla lote: sem lote ou sem validade → marca lote_obrigatorio', () => {
    expect(decidirUnidade('controla_lote', vazio)).toStrictEqual({ ok: false, motivo: 'lote_obrigatorio' });
    expect(decidirUnidade('controla_lote', { lote: 'L1', validade: '' })).toStrictEqual({ ok: false, motivo: 'lote_obrigatorio' });
    expect(decidirUnidade('controla_lote', { lote: 'L1', validade: '2027-01-01' })).toStrictEqual({ ok: true, gravarLote: true });
  });
  it('sem lote e desconhecida: confirma sem lote, sem gravar linha', () => {
    expect(decidirUnidade('sem_lote', vazio)).toStrictEqual({ ok: true, gravarLote: false });
    expect(decidirUnidade('desconhecida', { lote: '  ', validade: '' })).toStrictEqual({ ok: true, gravarLote: false });
  });
  it('lote opcional informado é gravado, mesmo sem validade', () => {
    expect(decidirUnidade('sem_lote', { lote: 'L9', validade: '' })).toStrictEqual({ ok: true, gravarLote: true });
  });
  it('validade sem lote → marca validade_sem_lote', () => {
    expect(decidirUnidade('sem_lote', { lote: '', validade: '2027-01-01' })).toStrictEqual({ ok: false, motivo: 'validade_sem_lote' });
  });
});
