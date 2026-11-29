// PR 3.4 — redução da foto do pedido NO CLIENTE antes do envio à IA.
// Foto de celular (12+ MP, 3-8 MB) vira ~1600 px no lado maior em JPEG 0,85:
// menos payload no 4G e sem recusar foto boa por tamanho.
//
// Regra de ouro: a redução NUNCA perde a foto. Se o navegador não decodifica
// (HEIC fora do Safari, arquivo estranho) ou o encode falha/fica maior, devolve
// a ORIGINAL — a edge já reconhece HEIC/PNG/WebP pela assinatura de bytes.
export const LADO_MAXIMO = 1600;
export const QUALIDADE_JPEG = 0.85;
/** Abaixo disso, foto já dentro do lado máximo segue intacta (não vale re-encodar). */
export const BYTES_SEM_REENCODE = 1024 * 1024;

export type MotivoReducao = 'reduzida' | 'ja_pequena' | 'falha_decode' | 'falha_encode' | 'sem_ganho';

export interface ResultadoReducao {
  blob: Blob;
  motivo: MotivoReducao;
  bytesAntes: number;
  bytesDepois: number;
}

interface BitmapLike {
  width: number;
  height: number;
  close?: () => void;
}

export interface DepsReducao {
  decodificar: (arquivo: Blob) => Promise<BitmapLike>;
  /** Desenha o bitmap em (largura × altura) e devolve o JPEG, ou null se o encode falhou. */
  codificar: (bitmap: BitmapLike, largura: number, altura: number, qualidade: number) => Promise<Blob | null>;
}

/** Dimensões finais mantendo a proporção; nunca amplia. */
export function dimensoesAlvo(largura: number, altura: number, ladoMaximo = LADO_MAXIMO): { largura: number; altura: number } {
  const maior = Math.max(largura, altura);
  if (maior <= ladoMaximo) return { largura, altura };
  const escala = ladoMaximo / maior;
  return {
    largura: Math.max(1, Math.round(largura * escala)),
    altura: Math.max(1, Math.round(altura * escala)),
  };
}

const depsNavegador: DepsReducao = {
  decodificar: (arquivo) => {
    if (typeof createImageBitmap !== 'function') return Promise.reject(new Error('createImageBitmap indisponível'));
    // Respeita a orientação EXIF (foto "deitada" do iPhone).
    return createImageBitmap(arquivo, { imageOrientation: 'from-image' });
  },
  codificar: async (bitmap, largura, altura, qualidade) => {
    const canvas = document.createElement('canvas');
    canvas.width = largura;
    canvas.height = altura;
    const ctx = canvas.getContext('2d');
    if (!ctx) return null;
    // PNG com transparência viraria fundo preto no JPEG.
    ctx.fillStyle = '#ffffff';
    ctx.fillRect(0, 0, largura, altura);
    ctx.drawImage(bitmap as CanvasImageSource, 0, 0, largura, altura);
    return new Promise<Blob | null>((resolve) => canvas.toBlob(resolve, 'image/jpeg', qualidade));
  },
};

export async function reduzirImagem(arquivo: Blob, deps: DepsReducao = depsNavegador): Promise<ResultadoReducao> {
  const bytesAntes = arquivo.size;
  const original = (motivo: MotivoReducao): ResultadoReducao => ({ blob: arquivo, motivo, bytesAntes, bytesDepois: bytesAntes });

  let bitmap: BitmapLike;
  try {
    bitmap = await deps.decodificar(arquivo);
  } catch {
    return original('falha_decode');
  }

  try {
    const alvo = dimensoesAlvo(bitmap.width, bitmap.height);
    const precisaReduzir = alvo.largura !== bitmap.width || alvo.altura !== bitmap.height;
    if (!precisaReduzir && bytesAntes <= BYTES_SEM_REENCODE) return original('ja_pequena');

    let jpeg: Blob | null;
    try {
      jpeg = await deps.codificar(bitmap, alvo.largura, alvo.altura, QUALIDADE_JPEG);
    } catch {
      jpeg = null;
    }
    if (!jpeg || jpeg.size === 0) return original('falha_encode');
    if (jpeg.size >= bytesAntes) return original('sem_ganho');
    return { blob: jpeg, motivo: 'reduzida', bytesAntes, bytesDepois: jpeg.size };
  } finally {
    bitmap.close?.();
  }
}
