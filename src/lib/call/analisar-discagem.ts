/**
 * E2 (Fase 5): o discador disca EXATAMENTE o que a vendedora vê.
 *
 * Antes, o campo aceitava qualquer coisa e o `normalizeBrPhone` apagava em silêncio o que não fosse
 * dígito (`*`, `#`, letras). O botão habilitava com `length >= 10`, então 12 dígitos ou `011…`
 * discavam lixo. Aqui toda transformação vira AVISO visível, e o que não dá para discar vira
 * `invalido` com o motivo. Puro: o DialPad só mostra e decide habilitar.
 */
export type EstadoDiscagem = 'vazio' | 'incompleto' | 'valido' | 'invalido';

export interface AnaliseDiscagem {
  estado: EstadoDiscagem;
  /** 10 ou 11 dígitos (DDD + número), só com `valido`. */
  numero: string | null;
  motivo: string | null;
  /** Transformações aplicadas (ex.: "DDD 37 aplicado"). A tela mostra todas. */
  avisos: string[];
}

export const DDD_PADRAO = '37';

/** Separadores visuais aceitos; `+` só no início. Qualquer outro caractere é recusado e nomeado. */
const SEPARADOR = /[\s().-]/;

function resultado(estado: EstadoDiscagem, extra: Partial<AnaliseDiscagem> = {}): AnaliseDiscagem {
  return { estado, numero: null, motivo: null, avisos: [], ...extra };
}

export function analisarDiscagem(entrada: string): AnaliseDiscagem {
  const texto = entrada.trim();
  if (!texto) return resultado('vazio');

  let digitos = '';
  for (let i = 0; i < texto.length; i++) {
    const c = texto[i];
    if (c >= '0' && c <= '9') digitos += c;
    else if (c === '+' && i === 0) continue;
    else if (!SEPARADOR.test(c)) return resultado('invalido', { motivo: `Caractere não aceito: ${c}` });
  }

  const avisos: string[] = [];
  if ((digitos.length === 12 || digitos.length === 13) && digitos.startsWith('55')) {
    digitos = digitos.slice(2);
    avisos.push('+55 removido');
  } else if ((digitos.length === 11 || digitos.length === 12) && digitos.startsWith('0')) {
    digitos = digitos.slice(1);
    avisos.push('0 inicial removido');
  }

  if (digitos.length < 8) return resultado('incompleto', { avisos });
  if (digitos.length > 11) return resultado('invalido', { motivo: 'Dígitos a mais', avisos });
  if (digitos.length === 8 || digitos.length === 9) {
    digitos = DDD_PADRAO + digitos;
    avisos.push(`DDD ${DDD_PADRAO} aplicado`);
  }

  const ddd = digitos.slice(0, 2);
  if (ddd[0] === '0' || ddd[1] === '0') return resultado('invalido', { motivo: 'DDD inválido', avisos });
  const primeiro = digitos[2];
  if (digitos.length === 11 && primeiro !== '9') {
    return resultado('invalido', { motivo: 'Celular precisa começar com 9 depois do DDD', avisos });
  }
  if (digitos.length === 10 && !['2', '3', '4', '5'].includes(primeiro)) {
    return resultado('invalido', { motivo: 'Fixo começa com 2, 3, 4 ou 5; celular precisa do 9', avisos });
  }

  return resultado('valido', { numero: digitos, avisos });
}
