// Regras puras do card de consentimento WhatsApp da 360. A fonte da verdade é o banco
// (`whatsapp_consentimento_registrar` / `_revogar`, migration 20261212090435): aqui só antecipamos o
// erro para a tela e traduzimos a SQLSTATE em frase de balcão. Nada aqui decide envio.

export type FinalidadeConsentimento = 'status_pedido' | 'ofertas';

export const FINALIDADES: { valor: FinalidadeConsentimento; rotulo: string; ajuda: string }[] = [
  {
    valor: 'status_pedido',
    rotulo: 'Status do pedido',
    ajuda: 'Avisos do pedido (ex.: faturado). Um telefone por cliente: registrar outro substitui o anterior.',
  },
  {
    valor: 'ofertas',
    rotulo: 'Ofertas',
    ajuda: 'Ofertas e campanhas. Cada telefone autoriza por si: outro comprador do cliente precisa do próprio aceite.',
  },
];

export function rotuloFinalidade(f: string): string {
  return FINALIDADES.find((x) => x.valor === f)?.rotulo ?? f;
}

export const CANAIS_CAPTURA = [
  'Ficha de cadastro assinada no balcão',
  'Aceite por escrito (e-mail/WhatsApp do cliente)',
  'Termo assinado na visita',
] as const;

/** A evidência gravada: como o cliente autorizou + a referência verificável (nº da ficha, e-mail, data). */
export function montarEvidencia(canal: string, referencia: string): string {
  return `${canal.trim()} — ${referencia.trim()}`;
}

/** Mesmo mínimo do banco (`evidencia` >= 10 após trim): a referência sozinha tem de dizer algo. */
export function referenciaSuficiente(referencia: string): boolean {
  return referencia.trim().length >= 5;
}

// Espelho da lista de DDDs da função `private.whatsapp_consentimento_chave` (só para o aviso na tela).
const DDDS = new Set([
  '11', '12', '13', '14', '15', '16', '17', '18', '19', '21', '22', '24', '27', '28',
  '31', '32', '33', '34', '35', '37', '38', '41', '42', '43', '44', '45', '46', '47', '48', '49',
  '51', '53', '54', '55', '61', '62', '63', '64', '65', '66', '67', '68', '69',
  '71', '73', '74', '75', '77', '79', '81', '82', '83', '84', '85', '86', '87', '88', '89',
  '91', '92', '93', '94', '95', '96', '97', '98', '99',
]);

/**
 * Espelho de `private.whatsapp_consentimento_chave`: número nacional exato (sem inventar a variante
 * do 9), DDI explícito só 55, DDD existente, 11 dígitos só como celular. `null` = o banco recusaria.
 */
const FORMATO_TELEFONE =
  /^(tel:)?\s*(\+\s*55|0055|0)?\s*\(?\s*0?[1-9][0-9]\s*\)?[\s.-]*(9[\s.-]?)?[0-9]{4}[\s.-]?[0-9]{4}$/;

export function chaveTelefone(entrada: string | null | undefined): string | null {
  const s = (entrada ?? '').trim();
  let d = s.replace(/\D/g, '');
  let tinhaDdi = false;
  // Formato inteiro (espelho do banco): só dígitos, ou [+55|0055|0] [(]DDD[)] [9] NNNN[-.]NNNN.
  // Ramal ('(55) 3199-8877 (204)') e DDI estrangeiro ficam fora ⇒ null. O DDD formatado nunca começa
  // com 0 (zero de tronco só ANTES do DDD): '(04) 93234-5678' ⇒ null, não o fixo (49) 3234-5678.
  if (!/^[0-9]+$/.test(s) && !FORMATO_TELEFONE.test(s.toLowerCase())) return null;
  if (s.includes('+') || d.startsWith('00')) {
    d = d.replace(/^0+/, '');
    if (!d.startsWith('55') || (d.length !== 12 && d.length !== 13)) return null;
    d = d.slice(2);
    tinhaDdi = true;
  } else if (d.startsWith('55') && (d.length === 12 || d.length === 13)) {
    d = d.slice(2);
    tinhaDdi = true;
  }
  // Zero de tronco só sem DDI: depois do 55, '+55 (01) 93234-5678' viraria (19) 3234-5678.
  if (!tinhaDdi) d = d.replace(/^0+/, '');
  if ((d.length !== 10 && d.length !== 11) || !DDDS.has(d.slice(0, 2))) return null;
  if (d.length === 11 && d[2] !== '9') return null;
  return d;
}

/** Exibe '+5537999991234' / '37999991234' como (37) 99999-1234. */
export function formatarTelefone(tel: string): string {
  const k = chaveTelefone(tel);
  if (!k) return tel;
  const ddd = k.slice(0, 2);
  const resto = k.slice(2);
  const corte = resto.length === 9 ? 5 : 4;
  return `(${ddd}) ${resto.slice(0, corte)}-${resto.slice(corte)}`;
}

/** SQLSTATE do Postgres (via PostgREST `error.code`) → frase para o atendente. */
export function mensagemDeErroConsentimento(code: string | undefined, fallback?: string): string {
  switch (code) {
    case '42501':
      return 'Sem permissão para registrar consentimento (só equipe interna).';
    case '23505':
      return 'Este telefone já tem consentimento vigente para essa finalidade em outro registro (outro cliente ou aceite pelo WhatsApp). Revogue o outro antes.';
    case '23514':
      return 'A data do aceite é anterior a uma revogação deste telefone (ou do cliente). Só um aceite novo, posterior à revogação, reativa.';
    case '22023':
      return fallback ? `Dados inválidos: ${fallback}` : 'Dados inválidos.';
    case 'P0002':
      return 'Registro não encontrado.';
    default:
      return fallback ? `Não consegui salvar: ${fallback}` : 'Não consegui salvar.';
  }
}
