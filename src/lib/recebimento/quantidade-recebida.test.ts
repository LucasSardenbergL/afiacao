import { describe, it, expect } from 'vitest';
import { interpretarQuantidade, descreverQuantidade, TETO_POR_TOQUE } from './quantidade-recebida';

const base = { texto: '1', porEmbalagem: false, unidadesPorEmbalagemTexto: '' };

describe('interpretarQuantidade — "recebi N"', () => {
  it('por item: N unidades, sem embalagem', () => {
    expect(interpretarQuantidade({ ...base, texto: ' 7 ' })).toEqual({ ok: true, quantidade: 7, embalagens: null, unidadesPorEmbalagem: null });
  });

  it('por embalagem: N × M (o M lido no rótulo)', () => {
    expect(interpretarQuantidade({ texto: '3', porEmbalagem: true, unidadesPorEmbalagemTexto: '12' }))
      .toEqual({ ok: true, quantidade: 36, embalagens: 3, unidadesPorEmbalagem: 12 });
  });

  it.each(['', '0', '-1', '1,5', '1.5', 'abc', '2e3'])('recusa "%s" (só inteiro > 0)', (texto) => {
    expect(interpretarQuantidade({ ...base, texto }).ok).toBe(false);
  });

  it('embalagem sem M recusa — nunca vira 1 por embalagem calado', () => {
    const r = interpretarQuantidade({ texto: '3', porEmbalagem: true, unidadesPorEmbalagemTexto: '' });
    expect(r).toEqual({ ok: false, motivo: expect.stringContaining('cada embalagem') });
  });

  it('acima do teto por toque recusa (item e embalagem)', () => {
    expect(interpretarQuantidade({ ...base, texto: String(TETO_POR_TOQUE + 1) }).ok).toBe(false);
    expect(interpretarQuantidade({ texto: '1000', porEmbalagem: true, unidadesPorEmbalagemTexto: '1000' }).ok).toBe(false);
  });

  it('descreve a quantidade com a embalagem', () => {
    const r = interpretarQuantidade({ texto: '3', porEmbalagem: true, unidadesPorEmbalagemTexto: '12' });
    if (!r.ok) throw new Error('esperava ok');
    expect(descreverQuantidade(r)).toBe('36 unidades (3 × 12)');
    const u = interpretarQuantidade(base);
    if (!u.ok) throw new Error('esperava ok');
    expect(descreverQuantidade(u)).toBe('1 unidade');
  });
});
