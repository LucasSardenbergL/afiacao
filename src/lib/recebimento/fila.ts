/**
 * Fila de recebimento — a ÚNICA definição de "o que está pendente" (spec 2026-12-13, Fase 0 · 0.3).
 *
 * Antes havia três: o card contava `pendente+em_conferencia`, o chip de empresa somava
 * `divergencia` e a aba NF-es listava também as falhas de efetivação — o mesmo painel dizia três
 * números diferentes para a mesma pergunta. Agora card, chip e aba derivam desta classificação:
 *
 *   pendentes + divergências + falhas = abertas = chip = aba NF-es + aba Em Conferência
 */

export type ClasseFila = 'pendente' | 'divergencia' | 'falha_efetivacao' | 'concluida' | 'descartada';

const CLASSE_DO_STATUS: Readonly<Record<string, ClasseFila>> = {
  pendente: 'pendente',
  em_conferencia: 'pendente',
  divergencia: 'divergencia',
  falha_efetivacao: 'falha_efetivacao',
  efetivacao_parcial: 'falha_efetivacao',
  efetivado: 'concluida',
  // Conferida ainda NÃO está no Omie: é trabalho aberto (aguardando efetivação). Uma recusa da
  // efetivação não muda o status — se `conferido` contasse como concluída, a NF sumia da fila (Codex P1.1).
  conferido: 'falha_efetivacao',
  descartado: 'descartada',
};

const CLASSES_ABERTAS: ReadonlySet<ClasseFila> = new Set(['pendente', 'divergencia', 'falha_efetivacao']);

/** Classe do status. Desconhecido → `null`: nunca cai calado numa classe (nem some da conta). */
/** A classe pede ação (está na fila aberta)? */
export const classeAberta = (classe: ClasseFila | null): boolean => classe !== null && CLASSES_ABERTAS.has(classe);

export function classificarFila(status: string): ClasseFila | null {
  return Object.prototype.hasOwnProperty.call(CLASSE_DO_STATUS, status) ? CLASSE_DO_STATUS[status] : null;
}

const statusOnde = (pred: (status: string, classe: ClasseFila) => boolean): string[] =>
  Object.entries(CLASSE_DO_STATUS)
    .filter(([s, c]) => pred(s, c))
    .map(([s]) => s);

/** Tudo que ainda pede ação (a fila aberta). */
export const STATUS_ABERTOS: readonly string[] = statusOnde((_, c) => CLASSES_ABERTAS.has(c));
/** A conferência em andamento tem aba própria; o resto da fila aberta fica na aba NF-es. */
export const STATUS_ABA_CONFERENCIA: readonly string[] = ['em_conferencia'];
export const STATUS_ABA_NFES: readonly string[] = STATUS_ABERTOS.filter((s) => !STATUS_ABA_CONFERENCIA.includes(s));
export const STATUS_ABA_HISTORICO: readonly string[] = statusOnde((_, c) => c === 'concluida');

/** Teto de linhas da leitura da fila: o PostgREST corta em 1.000 SEM avisar. */
export const TETO_FILA = 1000;

export type LinhaFila = { status: string; data_emissao: string | null; valor_total: number | null };

export type ResumoFila = {
  /** pendente + em_conferencia */
  pendentes: number;
  divergencias: number;
  /** Conferidas e ainda NÃO lançadas no Omie: conferido (recusada/não enviada) + falha_efetivacao + efetivacao_parcial */
  falhas: number;
  /** pendentes + divergencias + falhas */
  abertas: number;
  /** Status fora do vocabulário: contado à parte para o painel não esconder linha. */
  naoClassificadas: number;
  /** Soma do valor das abertas; NF-e sem valor NÃO vira R$ 0 somado — fica em `nfsSemValor`. */
  valor: { total: number; nfsSemValor: number };
  /** Dias desde a emissão (P50/P90) das abertas; `null` quando nenhuma tem data — ausência, não 0. */
  idade: { p50: number; p90: number; semData: number } | null;
  /** Página cheia no teto: as contagens e a soma são PISO, não o total. */
  truncado: boolean;
};

const DIA_MS = 86_400_000;

/** Dias inteiros entre a data (parte AAAA-MM-DD) e `hoje`; `null` se a data não parseia. */
export function diasDesde(data: string, hoje: string): number | null {
  const d = Date.parse(`${data.slice(0, 10)}T00:00:00Z`);
  const h = Date.parse(`${hoje.slice(0, 10)}T00:00:00Z`);
  if (!Number.isFinite(d) || !Number.isFinite(h)) return null;
  return Math.max(0, Math.round((h - d) / DIA_MS));
}

/** Percentil por posto mais próximo sobre valores JÁ ordenados (não vazio). */
const percentil = (ordenados: number[], p: number): number =>
  ordenados[Math.max(0, Math.ceil(p * ordenados.length) - 1)];

/** `hoje` = data de negócio em São Paulo (AAAA-MM-DD), ex.: `hojeSP()`. */
export function resumirFila(linhas: readonly LinhaFila[], hoje: string, teto = TETO_FILA): ResumoFila {
  let pendentes = 0;
  let divergencias = 0;
  let falhas = 0;
  let naoClassificadas = 0;
  let total = 0;
  let nfsSemValor = 0;
  let semData = 0;
  const idades: number[] = [];

  for (const l of linhas) {
    const classe = classificarFila(l.status);
    if (classe === null) {
      naoClassificadas += 1;
      continue;
    }
    if (!CLASSES_ABERTAS.has(classe)) continue;
    if (classe === 'pendente') pendentes += 1;
    else if (classe === 'divergencia') divergencias += 1;
    else falhas += 1;

    if (l.valor_total == null || !Number.isFinite(Number(l.valor_total))) nfsSemValor += 1;
    else total += Number(l.valor_total);

    const dias = l.data_emissao ? diasDesde(l.data_emissao, hoje) : null;
    if (dias === null) semData += 1;
    else idades.push(dias);
  }

  idades.sort((a, b) => a - b);
  return {
    pendentes,
    divergencias,
    falhas,
    abertas: pendentes + divergencias + falhas,
    naoClassificadas,
    valor: { total, nfsSemValor },
    idade: idades.length === 0 ? null : { p50: percentil(idades, 0.5), p90: percentil(idades, 0.9), semData },
    truncado: linhas.length >= teto,
  };
}

/** Chip de empresa: fila aberta por armazém (a MESMA conta dos cards). */
export function contarAbertasPorArmazem(
  linhas: ReadonlyArray<{ warehouse_id: string; status: string }>,
): Record<string, number> {
  const contas: Record<string, number> = {};
  for (const l of linhas) {
    const classe = classificarFila(l.status);
    if (classe !== null && CLASSES_ABERTAS.has(classe)) contas[l.warehouse_id] = (contas[l.warehouse_id] ?? 0) + 1;
  }
  return contas;
}
