// Sensor contado × estimado (giro de corante Fase 2, PR 4) — borda tipada das RPCs
// `tint_contagem_conciliacao_em` / `tint_contagem_conciliacao_agregado_em` e textos da aba "Corantes".
// O cálculo inteiro vive no banco (migration 20261205140000); aqui só se valida o vocabulário e se formata.
// Ausente ≠ zero: par sem desvio (primeira contagem, não medido, desconhecido) mostra o motivo, nunca "0 L".
// Spec: docs/superpowers/specs/2026-12-05-giro-corante-fase2-design.md §9.

const ESTADOS_PAR = ['primeira_contagem', 'desconhecido', 'nao_medido', 'coerente', 'exige_conciliacao'] as const;
export type EstadoPar = (typeof ESTADOS_PAR)[number];
const LADOS = ['deriva_negativa', 'deriva_positiva'] as const;
export type LadoDeriva = (typeof LADOS)[number];
const VEREDITOS = ['passa', 'reprova', 'nao_medido'] as const;
export type Veredito = (typeof VEREDITOS)[number];
const MOTIVOS_AGREGADO = [
  'wp_exige_conciliacao',
  'wp_declarado_nao_medido',
  'poucos_wp_com_retirada',
  'razao_na_faixa',
  'razao_fora_da_faixa',
] as const;
type MotivoAgregado = (typeof MOTIVOS_AGREGADO)[number];

export interface ParConciliacao {
  contagemId: string;
  contadoEm: string;
  tintCoranteId: string;
  wpCodigo: string;
  contagemAnteriorEm: string | null;
  estado: EstadoPar;
  lado: LadoDeriva | null;
  motivos: string[];
  desvioMl: number | null;
  toleranciaMl: number | null;
  retiradaMl: number | null;
  dosadoMl: number | null;
  lacunaHoras: number | null;
}

export interface AgregadoConciliacao {
  contagemId: string;
  contadoEm: string;
  veredito: Veredito;
  motivo: MotivoAgregado;
  wpExigeConciliacao: number;
  declaradosNaoMedidos: string[];
  wpComRetirada: number;
  razao: number | null;
}

type Linha = Record<string, unknown>;

function lista(data: unknown, origem: string): Linha[] {
  if (!Array.isArray(data)) throw new Error(`${origem}: resposta não é lista`);
  return data as Linha[];
}

/** Tamanho da página: o teto silencioso do PostgREST (vale para .rpc). */
export const PAGINA_RPC = 1000;
const MAX_PAGINAS = 50;

/**
 * Lê uma RPC de conjunto página a página (`buscar(de, ate)`, inclusivo, com ordem estável no chamador) até a página
 * vir menor que a cheia. 1.000 linhas são sinal de corte, nunca de fim (CLAUDE.md); passar de 50 páginas LANÇA em vez
 * de devolver uma lista que parece completa.
 */
export async function lerPaginado(buscar: (de: number, ate: number) => PromiseLike<unknown>, origem: string): Promise<unknown[]> {
  const tudo: unknown[] = [];
  for (let pagina = 0; pagina < MAX_PAGINAS; pagina++) {
    const de = pagina * PAGINA_RPC;
    const linhas = lista(await buscar(de, de + PAGINA_RPC - 1), origem);
    tudo.push(...linhas);
    if (linhas.length < PAGINA_RPC) return tudo;
  }
  throw new Error(`${origem}: mais de ${MAX_PAGINAS * PAGINA_RPC} linhas — leitura interrompida`);
}

function texto(v: unknown, campo: string, origem: string): string {
  if (typeof v !== 'string' || v.length === 0) throw new Error(`${origem}: ${campo} ausente`);
  return v;
}

function textoOuNulo(v: unknown, campo: string, origem: string): string | null {
  return v === null || v === undefined ? null : texto(v, campo, origem);
}

/** numeric do Postgres chega como number (ou string, se grande). null passa; lixo LANÇA (nunca vira 0). */
function numeroOuNulo(v: unknown, campo: string, origem: string): number | null {
  if (v === null || v === undefined) return null;
  const n = typeof v === 'number' ? v : typeof v === 'string' && v.trim() !== '' ? Number(v) : NaN;
  if (!Number.isFinite(n)) throw new Error(`${origem}: ${campo} não numérico`);
  return n;
}

function numero(v: unknown, campo: string, origem: string): number {
  const n = numeroOuNulo(v, campo, origem);
  if (n === null) throw new Error(`${origem}: ${campo} ausente`);
  return n;
}

function doVocab<T extends string>(vocab: readonly T[], v: unknown, campo: string, origem: string): T {
  if (!(vocab as readonly unknown[]).includes(v)) throw new Error(`${origem}: ${campo} desconhecido (${String(v)})`);
  return v as T;
}

function textos(v: unknown, campo: string, origem: string): string[] {
  if (!Array.isArray(v) || v.some((x) => typeof x !== 'string')) throw new Error(`${origem}: ${campo} não é lista de texto`);
  return v as string[];
}

const ORIGEM_PARES = 'tint_contagem_conciliacao_em';
const ORIGEM_AGREGADO = 'tint_contagem_conciliacao_agregado_em';

/** Pares do banco com TODO vocabulário provado. Par medido sem desvio/tolerância numéricos LANÇA. */
export function paraPares(data: unknown): ParConciliacao[] {
  return lista(data, ORIGEM_PARES).map((l) => {
    const estado = doVocab(ESTADOS_PAR, l.estado, 'estado', ORIGEM_PARES);
    const par: ParConciliacao = {
      contagemId: texto(l.contagem_id, 'contagem_id', ORIGEM_PARES),
      contadoEm: texto(l.contado_em, 'contado_em', ORIGEM_PARES),
      tintCoranteId: texto(l.tint_corante_id, 'tint_corante_id', ORIGEM_PARES),
      wpCodigo: texto(l.wp_codigo, 'wp_codigo', ORIGEM_PARES),
      contagemAnteriorEm: textoOuNulo(l.contagem_anterior_em, 'contagem_anterior_em', ORIGEM_PARES),
      estado,
      lado: l.lado === null || l.lado === undefined ? null : doVocab(LADOS, l.lado, 'lado', ORIGEM_PARES),
      motivos: textos(l.motivos, 'motivos', ORIGEM_PARES),
      desvioMl: numeroOuNulo(l.desvio_ml, 'desvio_ml', ORIGEM_PARES),
      toleranciaMl: numeroOuNulo(l.tolerancia_ml, 'tolerancia_ml', ORIGEM_PARES),
      retiradaMl: numeroOuNulo(l.retirada_implicita_ml, 'retirada_implicita_ml', ORIGEM_PARES),
      dosadoMl: numeroOuNulo(l.dosado_ml, 'dosado_ml', ORIGEM_PARES),
      lacunaHoras: numeroOuNulo(l.lacuna_horas, 'lacuna_horas', ORIGEM_PARES),
    };
    const medido = estado === 'coerente' || estado === 'exige_conciliacao';
    if (medido && (par.desvioMl === null || par.toleranciaMl === null)) {
      throw new Error(`${ORIGEM_PARES}: par ${estado} sem desvio ou tolerância (${par.wpCodigo})`);
    }
    if ((estado === 'exige_conciliacao') !== (par.lado !== null)) {
      throw new Error(`${ORIGEM_PARES}: lado incoerente com o estado ${estado} (${par.wpCodigo})`);
    }
    return par;
  });
}

/** De qual veredito cada motivo é a razão (a precedência do §9). Motivo de outro veredito é resposta incoerente. */
const VEREDITO_DO_MOTIVO: Record<MotivoAgregado, Veredito> = {
  wp_exige_conciliacao: 'reprova',
  wp_declarado_nao_medido: 'nao_medido',
  poucos_wp_com_retirada: 'nao_medido',
  razao_na_faixa: 'passa',
  razao_fora_da_faixa: 'reprova',
};

/** Agregados com vocabulário E coerência provados: "passa" sem razão, ou motivo de outro veredito, LANÇA. */
export function paraAgregados(data: unknown): AgregadoConciliacao[] {
  return lista(data, ORIGEM_AGREGADO).map((l) => {
    const a: AgregadoConciliacao = {
      contagemId: texto(l.contagem_id, 'contagem_id', ORIGEM_AGREGADO),
      contadoEm: texto(l.contado_em, 'contado_em', ORIGEM_AGREGADO),
      veredito: doVocab(VEREDITOS, l.veredito, 'veredito', ORIGEM_AGREGADO),
      motivo: doVocab(MOTIVOS_AGREGADO, l.motivo, 'motivo', ORIGEM_AGREGADO),
      wpExigeConciliacao: numero(l.wp_exige_conciliacao, 'wp_exige_conciliacao', ORIGEM_AGREGADO),
      declaradosNaoMedidos: textos(l.declarados_nao_medidos, 'declarados_nao_medidos', ORIGEM_AGREGADO),
      wpComRetirada: numero(l.wp_com_retirada, 'wp_com_retirada', ORIGEM_AGREGADO),
      razao: numeroOuNulo(l.razao, 'razao', ORIGEM_AGREGADO),
    };
    const incoerente =
      VEREDITO_DO_MOTIVO[a.motivo] !== a.veredito ||
      ((a.motivo === 'razao_na_faixa' || a.motivo === 'razao_fora_da_faixa') && a.razao === null) ||
      (a.motivo === 'wp_exige_conciliacao' && a.wpExigeConciliacao <= 0) ||
      (a.motivo === 'wp_declarado_nao_medido' && a.declaradosNaoMedidos.length === 0);
    if (incoerente) {
      throw new Error(`${ORIGEM_AGREGADO}: veredito ${a.veredito} incoerente com o motivo ${a.motivo} (${a.contagemId})`);
    }
    return a;
  });
}

// "Mais recente" é decidido pelo BANCO: a leitura vem ordenada por (contado_em, contagem_id), com microssegundos
// (o Date do JS os perde e empataria contagens distintas). Aqui vale a ÚLTIMA linha na ordem recebida.

/** O par mais recente de cada WP: a última linha dele na ordem do banco. */
export function ultimoParPorWp(pares: ParConciliacao[]): Map<string, ParConciliacao> {
  const m = new Map<string, ParConciliacao>();
  for (const p of pares) m.set(p.tintCoranteId, p);
  return m;
}

/** O veredito da contagem mais recente (a última linha na ordem do banco); `null` se não há contagem. */
export function ultimoAgregado(agregados: AgregadoConciliacao[]): AgregadoConciliacao | null {
  return agregados.length === 0 ? null : agregados[agregados.length - 1];
}

const ROTULO_ESTADO: Record<EstadoPar, string> = {
  primeira_contagem: 'Primeira contagem (sem par)',
  desconhecido: 'Desconhecido',
  nao_medido: 'Não medido',
  coerente: 'Coerente',
  exige_conciliacao: 'Pede conciliação',
};
export const rotuloEstado = (e: EstadoPar) => ROTULO_ESTADO[e];

const ROTULO_LADO: Record<LadoDeriva, string> = {
  deriva_negativa: 'contado menor que o estimado (perda, venda externa, recarga derramada?)',
  deriva_positiva: 'contado maior que o estimado (NF fora do app, erro de contagem?)',
};
export const rotuloLado = (l: LadoDeriva) => ROTULO_LADO[l];

const ROTULO_MOTIVO_PAR: Record<string, string> = {
  primeira_contagem: 'o desvio aparece na próxima contagem deste WP',
  cobertura_incompleta: 'a máquina não enviou as dosagens de todo o intervalo; reavalia quando chegarem',
  nf_unidade_desconhecida: 'NF de WP sem litros no período',
  nf_recebida_diverge: 'NF de WP com recebimento divergente no período',
  livro_inconsistente: 'livro de entradas inconsistente',
  canister_sem_leitura: 'leitura de canister faltando numa das contagens',
  dose_sem_corante: 'a máquina dosou um corante sem vínculo no período; pode ser deste WP',
  contagens_mesmo_instante: 'duas contagens no mesmo instante; confira qual vale',
  antes_do_livro: 'a contagem anterior é de antes do livro de entradas (01/10)',
  entrada_negativa: 'o livro de entradas mudou a classificação de uma NF entre as contagens',
  sem_origem: 'nenhuma máquina cadastrada para medir o dosado',
};

/** Por que o par não tem desvio, em linguagem do balcão; motivos desconhecidos passam crus. */
export function porqueSemDesvio(p: ParConciliacao): string {
  return p.motivos
    .filter((m) => m !== 'deriva_negativa' && m !== 'deriva_positiva')
    .map((m) => ROTULO_MOTIVO_PAR[m] ?? m)
    .join('; ');
}

/** ml → "1,25 L" com sinal explícito no desvio; `null` → "—" (nunca "0 L"). */
export function fmtLitros(ml: number | null, comSinal = false): string {
  if (ml === null) return '—';
  const l = (ml / 1000).toLocaleString('pt-BR', { minimumFractionDigits: 2, maximumFractionDigits: 2 });
  return `${comSinal && ml > 0 ? '+' : ''}${l} L`;
}

/** Texto do aviso agregado da última contagem. */
export function textoAgregado(a: AgregadoConciliacao): string {
  switch (a.motivo) {
    case 'wp_exige_conciliacao':
      return `${a.wpExigeConciliacao} WP ${a.wpExigeConciliacao === 1 ? 'pede' : 'pedem'} conciliação: o contado não fecha com o estimado.`;
    case 'wp_declarado_nao_medido':
      return `Ainda sem par medido em: ${a.declaradosNaoMedidos.join(', ')}.`;
    case 'poucos_wp_com_retirada':
      return `Só ${a.wpComRetirada} WP com retirada ≥ 0,5 L entre as contagens (precisa de 5).`;
    case 'razao_na_faixa':
    case 'razao_fora_da_faixa':
      return `Dosado ÷ retirado = ${a.razao === null ? '—' : a.razao.toLocaleString('pt-BR', { maximumFractionDigits: 2 })} (faixa 0,90 a 1,10).`;
  }
}

const ROTULO_VEREDITO: Record<Veredito, string> = { passa: 'Passa', reprova: 'Reprova', nao_medido: 'Não medido' };
export const rotuloVeredito = (v: Veredito) => ROTULO_VEREDITO[v];
