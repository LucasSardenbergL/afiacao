// Sugestão por palavra-chave (v1.4): confiança SEMPRE baixa, só aceite individual.
//
// Até a v1.3 a regex casava em QUALQUER posição: `iss` dentro de "Comissões" mandava comissão de
// venda para `impostos` (parecer Codex do #4299). Agora cada termo exige limite de palavra à
// ESQUERDA (radical: "honor" pega "Honorários", não "desonorado") e as siglas exigem limite dos
// DOIS lados ("ISS", não "Comissões"; "PIS", não "pisos"). O limite é por letra/dígito Unicode —
// `\b` do JS é só ASCII e trataria "ã"/"ç" como fronteira.
//
// "Aplicação" saiu de receitas_financeiras: "Entrada de Aplicação" é resgate (principal volta, não é
// resultado). Rendimento continua pegando "Rendimento de aplicação".

export type LinhaPalavraChave =
  | 'despesas_administrativas' | 'despesas_comerciais' | 'despesas_financeiras'
  | 'receitas_financeiras' | 'impostos' | 'ded_icms' | 'cmv';

const ANTES = '(?<![\\p{L}\\p{N}])';
const DEPOIS = '(?![\\p{L}\\p{N}])';

/** `radicais` casam como prefixo de palavra; `siglas` só como palavra inteira. */
function regra(radicais: string[], siglas: string[]): RegExp {
  const partes = [
    ...radicais.map((r) => `${ANTES}(?:${r})`),
    ...siglas.map((s) => `${ANTES}(?:${s})${DEPOIS}`),
  ];
  return new RegExp(partes.join('|'), 'iu');
}

export const PALAVRAS_CHAVE: ReadonlyArray<readonly [RegExp, LinhaPalavraChave]> = [
  [regra(['honor', 'advog', 'contador', 'consultor'], []), 'despesas_administrativas'],
  [regra(['aluguel', 'condom[íi]nio'], ['iptu']), 'despesas_administrativas'],
  [regra(['sal[áa]rio', 'folha', 'encargo'], ['inss', 'fgts']), 'despesas_administrativas'],
  [regra(['marketing', 'propaganda', 'publicidade', 'google ads', 'facebook', 'meta ads'], []), 'despesas_comerciais'],
  [regra(['frete', 'transporte', 'combust[íi]vel', 'ped[áa]gio'], []), 'despesas_comerciais'],
  [regra(['juros', 'tarifa banc[áa]ria'], ['iof']), 'despesas_financeiras'],
  [regra(['rendimento'], []), 'receitas_financeiras'],
  // ICMS é `ded_icms` nos DOIS regimes: no Simples, `impostos` vira DAS no motor, e ICMS fora da guia
  // (ST/DIFAL) não é DAS. Vem ANTES de `impostos` ("PIS/COFINS/ICMS" cai aqui — confiança baixa).
  [regra([], ['icms']), 'ded_icms'],
  [regra(['simples nacional'], ['pis', 'cofins', 'iss', 'issqn', 'irpj', 'csll']), 'impostos'],
  [regra(['mercador', 'insumo', 'mat[ée]ria.prima'], ['cmv']), 'cmv'],
];

/** 1ª regra que casa, na ordem acima; nenhuma ⇒ null. */
export function sugerirPorPalavraChave(nome: string): { linha: LinhaPalavraChave; regra: RegExp } | null {
  // NFC: acento DECOMPOSTO ("a" + U+0301) não casaria `[áa]` nem a fronteira por letra.
  const n = nome.normalize('NFC');
  for (const [rx, linha] of PALAVRAS_CHAVE) if (rx.test(n)) return { linha, regra: rx };
  return null;
}
