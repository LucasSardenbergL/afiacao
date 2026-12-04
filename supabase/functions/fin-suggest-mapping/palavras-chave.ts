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
  | 'receitas_financeiras' | 'cmv'
  | 'impostos' | 'das' | 'ded_icms' | 'ded_iss' | 'ded_pis' | 'ded_cofins' | 'irpj' | 'csll';

export type Regime = 'simples' | 'presumido';

/** Tributo: a linha depende do regime da empresa-ALVO; sem regime conhecido (`_default`), só o legado. */
type LinhaTributo = { presumido: LinhaPalavraChave; simples: LinhaPalavraChave; semRegime: LinhaPalavraChave };
const tributo = (presumido: LinhaPalavraChave, simples: LinhaPalavraChave): LinhaTributo =>
  ({ presumido, simples, semRegime: 'impostos' });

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

export const PALAVRAS_CHAVE: ReadonlyArray<readonly [RegExp, LinhaPalavraChave | LinhaTributo]> = [
  [regra(['honor', 'advog', 'contador', 'consultor'], []), 'despesas_administrativas'],
  [regra(['aluguel', 'condom[íi]nio'], ['iptu']), 'despesas_administrativas'],
  [regra(['sal[áa]rio', 'folha', 'encargo'], ['inss', 'fgts']), 'despesas_administrativas'],
  [regra(['marketing', 'propaganda', 'publicidade', 'google ads', 'facebook', 'meta ads'], []), 'despesas_comerciais'],
  [regra(['frete', 'transporte', 'combust[íi]vel', 'ped[áa]gio'], []), 'despesas_comerciais'],
  [regra(['juros', 'tarifa banc[áa]ria'], ['iof']), 'despesas_financeiras'],
  [regra(['rendimento'], []), 'receitas_financeiras'],
  // Tributos, por regime (2º parecer Codex do #4299). `impostos` é o legado que o motor normaliza
  // pelo regime: no Simples vira DAS, no Presumido vira ICMS — então ISS/PIS/… no Presumido e ICMS
  // no Simples precisam da linha específica. A guia unificada vem PRIMEIRO: "DAS (ICMS incluso)" é DAS.
  // DAS só em MAIÚSCULAS: "das" minúsculo é a preposição ("Custo das mercadorias").
  [new RegExp(`${ANTES}DAS${DEPOIS}`, 'u'), tributo('das', 'das')],
  [regra(['simples nacional'], []), tributo('das', 'das')],
  [regra([], ['icms']), tributo('ded_icms', 'ded_icms')],
  [regra([], ['iss', 'issqn']), tributo('ded_iss', 'impostos')],
  [regra([], ['pis']), tributo('ded_pis', 'impostos')],
  [regra([], ['cofins']), tributo('ded_cofins', 'impostos')],
  [regra([], ['irpj']), tributo('irpj', 'impostos')],
  [regra([], ['csll']), tributo('csll', 'impostos')],
  [regra(['mercador', 'insumo', 'mat[ée]ria.prima'], ['cmv']), 'cmv'],
];

/** 1ª regra que casa, na ordem acima; nenhuma ⇒ null. `regime` undefined ⇒ tributo vira o legado `impostos`. */
export function sugerirPorPalavraChave(
  nome: string,
  regime?: Regime,
): { linha: LinhaPalavraChave; regra: RegExp } | null {
  // NFC: acento DECOMPOSTO ("a" + U+0301) não casaria `[áa]` nem a fronteira por letra.
  const n = nome.normalize('NFC');
  for (const [rx, alvo] of PALAVRAS_CHAVE) {
    if (!rx.test(n)) continue;
    const linha = typeof alvo === 'string' ? alvo : alvo[regime ?? 'semRegime'];
    return { linha, regra: rx };
  }
  return null;
}
