/**
 * Lista do recebimento (spec 2026-12-13, Fase 0 · PR 0.4): ordem, paginação, busca, idade e
 * próxima ação — regras puras, testadas fora da tela.
 */
import { ilikeOr, isSearchablePostgrestTerm } from '@/lib/postgrest';
import { classeAberta, classificarFila, diasDesde } from './fila';

/** Linhas por página do `.range()`: bem abaixo do teto silencioso de 1.000 do PostgREST. */
export const TAMANHO_PAGINA = 50;

export type OrdemLista = 'antigas' | 'recentes';

/**
 * Histórico (só concluídas) e lista sem filtro: as mais RECENTES primeiro — em ASC a NF-e de
 * hoje ficava no fim, e com o teto do PostgREST podia nem aparecer. Fila: as mais ANTIGAS
 * primeiro, porque a mais velha é a primeira a tratar.
 */
export function ordemPadrao(statusFilter: readonly string[] | undefined): OrdemLista {
  if (!statusFilter || statusFilter.length === 0) return 'recentes';
  return statusFilter.every((s) => classificarFila(s) === 'concluida') ? 'recentes' : 'antigas';
}

/** Índice da próxima página para o `useInfiniteQuery`; `undefined` = acabou. */
export function paginaSeguinte(linhasDaUltima: number, paginasCarregadas: number): number | undefined {
  return linhasDaUltima >= TAMANHO_PAGINA ? paginasCarregadas : undefined;
}

const PROXIMA_ACAO: Readonly<Record<string, string>> = {
  pendente: 'Conferir',
  em_conferencia: 'Terminar conferência',
  divergencia: 'Resolver divergência',
  conferido: 'Efetivar',
  falha_efetivacao: 'Reprocessar efetivação',
  efetivacao_parcial: 'Reprocessar efetivação',
};

/** O que fazer com a NF-e; `null` quando não há o que fazer (fechada, descartada, desconhecida). */
export function proximaAcao(status: string): string | null {
  return Object.prototype.hasOwnProperty.call(PROXIMA_ACAO, status) ? PROXIMA_ACAO[status] : null;
}

/** Dias na fila desde a emissão. `null` sem data (ausência, nunca 0) ou fora da fila aberta. */
export function idadeNaFila(status: string, dataEmissao: string | null, hoje: string): number | null {
  if (!classeAberta(classificarFila(status)) || !dataEmissao) return null;
  return diasDesde(dataEmissao, hoje);
}

const COLUNAS_BUSCA = ['numero_nfe', 'razao_social_emitente', 'chave_acesso', 'cnpj_emitente'];

/**
 * Predicado do `.or()` para a busca, ou `null` = sem filtro. Chave/CNPJ colados com pontuação
 * ou espaço viram só dígitos (é assim que estão gravados). Passa pelo `ilikeOr`, que sanitiza:
 * input nunca entra cru no `.or()` (docs/agent/database.md).
 */
export function filtroDeBusca(termo: string): string | null {
  const t = termo.trim();
  const normalizado = /^[\d\s./-]+$/.test(t) ? t.replace(/\D/g, '') : t;
  return isSearchablePostgrestTerm(normalizado) ? ilikeOr(COLUNAS_BUSCA, normalizado) : null;
}

/** DD/MM/AAAA a partir dos próprios dígitos: `new Date('2026-12-10')` é meia-noite UTC = dia 09 em SP. */
export function formatarDataEmissao(data: string | null): string {
  const m = data?.match(/^(\d{4})-(\d{2})-(\d{2})/);
  return m ? `${m[3]}/${m[2]}/${m[1]}` : '—';
}

/** Marca durável que a edge põe NO INÍCIO do motivo quando o Omie já mostrou a NF recebida (omie-nfe-recebimento). */
const MARCA_RECEBIDA_VISTA = '[o Omie já mostrou esta NF recebida]';
/**
 * Prefixos RESERVADOS dos avisos de segurança da efetivação (Recebimento 1.5-C2b-i §6, P2.6): a família de
 * retomada ("NÃO receba manualmente no Omie…"), a leitura regressiva, o encerramento pelo dono e a leitura do
 * histórico que falhou. Cortar esses textos escondia a instrução que evita a 2ª entrada de estoque.
 */
const PREFIXOS_AVISO = [
  'concluir_recebimento:', 'alterar_recebimento:', 'alterar_etapa:', 'leitura_regressiva:', 'retomada_encerrada:', 'ler_ledger:',
] as const;

/** O motivo (sem a marca de recebida vista) é um aviso de prefixo reservado? Então a tela o mostra INTEIRO. */
export function motivoEhAvisoReservado(motivo: string | null | undefined): boolean {
  if (!motivo) return false;
  const t = motivo.startsWith(MARCA_RECEBIDA_VISTA) ? motivo.slice(MARCA_RECEBIDA_VISTA.length).trimStart() : motivo;
  return PREFIXOS_AVISO.some((p) => t.startsWith(p));
}
