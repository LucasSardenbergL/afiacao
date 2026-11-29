import { describe, it, expect, vi } from 'vitest';
import { reduzirImagem, dimensoesAlvo, LADO_MAXIMO, type DepsReducao } from '../reduzirImagem';

function arquivo(bytes: number, type = 'image/jpeg') {
  return new Blob([new Uint8Array(bytes)], { type });
}

function deps(largura: number, altura: number, bytesJpeg: number | null) {
  const close = vi.fn();
  const codificar = vi.fn<DepsReducao['codificar']>(async () => (bytesJpeg === null ? null : arquivo(bytesJpeg)));
  const d: DepsReducao = {
    decodificar: vi.fn(async () => ({ width: largura, height: altura, close })),
    codificar,
  };
  return { d, codificar, close };
}

describe('dimensoesAlvo', () => {
  it('reduz o lado maior para 1600 mantendo a proporção (retrato)', () => {
    expect(dimensoesAlvo(3024, 4032)).toEqual({ largura: 1200, altura: 1600 });
  });
  it('nunca amplia', () => {
    expect(dimensoesAlvo(800, 600)).toEqual({ largura: 800, altura: 600 });
  });
});

describe('reduzirImagem', () => {
  it('foto grande vira JPEG com lado maior <= 1600', async () => {
    const { d, codificar, close } = deps(4032, 3024, 400_000);
    const r = await reduzirImagem(arquivo(6_000_000), d);
    expect(r.motivo).toBe('reduzida');
    expect(r.bytesAntes).toBe(6_000_000);
    expect(r.bytesDepois).toBe(400_000);
    const [, largura, altura, qualidade] = codificar.mock.calls[0];
    expect(Math.max(largura, altura)).toBeLessThanOrEqual(LADO_MAXIMO);
    expect(largura).toBe(1600);
    expect(altura).toBe(1200);
    expect(qualidade).toBe(0.85);
    expect(close).toHaveBeenCalled();
  });

  it('decode falhou (HEIC fora do Safari): devolve a ORIGINAL', async () => {
    const original = arquivo(3_000_000, 'image/heic');
    const d: DepsReducao = {
      decodificar: vi.fn(async () => { throw new Error('não decodifica'); }),
      codificar: vi.fn(),
    };
    const r = await reduzirImagem(original, d);
    expect(r.motivo).toBe('falha_decode');
    expect(r.blob).toBe(original);
    expect(d.codificar).not.toHaveBeenCalled();
  });

  it('sem createImageBitmap no navegador (deps padrão): devolve a ORIGINAL sem quebrar', async () => {
    const original = arquivo(2_000_000);
    const r = await reduzirImagem(original);
    expect(r.motivo).toBe('falha_decode');
    expect(r.blob).toBe(original);
  });

  it('encode falhou: devolve a ORIGINAL', async () => {
    const original = arquivo(6_000_000);
    const { d } = deps(4032, 3024, null);
    const r = await reduzirImagem(original, d);
    expect(r.motivo).toBe('falha_encode');
    expect(r.blob).toBe(original);
  });

  it('JPEG maior que a original: fica a original', async () => {
    const original = arquivo(500_000);
    const { d } = deps(2000, 1000, 900_000);
    const r = await reduzirImagem(original, d);
    expect(r.motivo).toBe('sem_ganho');
    expect(r.blob).toBe(original);
  });

  it('já pequena e leve: segue intacta, sem re-encode', async () => {
    const original = arquivo(300_000);
    const { d, codificar } = deps(1200, 900, 100_000);
    const r = await reduzirImagem(original, d);
    expect(r.motivo).toBe('ja_pequena');
    expect(r.blob).toBe(original);
    expect(codificar).not.toHaveBeenCalled();
  });

  it('print PNG pesado dentro do lado máximo: re-encoda em JPEG', async () => {
    const { d, codificar } = deps(1170, 1500, 250_000);
    const r = await reduzirImagem(arquivo(3_000_000, 'image/png'), d);
    expect(r.motivo).toBe('reduzida');
    expect(codificar.mock.calls[0].slice(1, 3)).toEqual([1170, 1500]);
  });

  it('deps padrão pedem a orientação EXIF (from-image) e, sem canvas 2D, devolvem a ORIGINAL', async () => {
    const close = vi.fn();
    const cib = vi.fn(async () => ({ width: 4032, height: 3024, close }));
    vi.stubGlobal('createImageBitmap', cib);
    const ctx = vi.spyOn(HTMLCanvasElement.prototype, 'getContext').mockReturnValue(null);
    try {
      const original = arquivo(6_000_000);
      const r = await reduzirImagem(original);
      expect(cib).toHaveBeenCalledWith(original, { imageOrientation: 'from-image' });
      expect(r.motivo).toBe('falha_encode');
      expect(r.blob).toBe(original);
      expect(close).toHaveBeenCalled();
    } finally {
      ctx.mockRestore();
      vi.unstubAllGlobals();
    }
  });
});
