/**
 * Regras da aba Estoque e do KPI "Ruptura" do /admin/estoque/picking (spec 2026-12-13, A6/A7).
 *
 * Omie é o DONO do saldo (`inventory_position`, lido pela porta operacional sem custo); o app só lê.
 *
 * "Ruptura" = posição de SKU ATIVO (`omie_products.ativo === true`) com saldo CONHECIDO ≤ 0. O card
 * antigo ("SKUs Críticos") contava `saldo <= 0` cru: na conta `vendas` (psql-ro, 2026-12-13) eram
 * 138 = 102 ativos + 33 inativos + 3 sem cadastro. Saldo NULL não é zero (ausente ≠ zero): fica de
 * FORA da ruptura e é contado à parte como "desconhecido". Sem cadastro (product_id NULL) não prova
 * que o SKU está ativo → também não entra.
 *
 * O motor de reposição tem ponto de pedido/cobertura só para a Oben e só em superfícies internas
 * (`_reposicao_ruptura_saldo_oben`, `sku_parametros`) — não há leitura por-SKU exposta a staff nas
 * duas empresas sem migration, por isso a regra é a de saldo (decisão do plano, PR 0.3).
 */
import { ilikeOr, isSearchablePostgrestTerm } from '@/lib/postgrest';

export type SituacaoPosicao = 'ruptura' | 'negativo' | 'desconhecido' | 'inativo' | 'sem-cadastro' | 'ok';

export interface PosicaoParaClassificar {
  saldo: number | null;
  /** `omie_products.ativo`; `null`/ausente quando a posição não tem cadastro ligado. */
  ativo: boolean | null | undefined;
  temCadastro: boolean;
}

/**
 * Situação de UMA posição. Ordem importa: sem cadastro e inativo vêm antes do saldo (não há
 * ruptura de SKU que não se vende); saldo NULL é "desconhecido" — nunca vira 0.
 */
export function classificarPosicao(p: PosicaoParaClassificar): SituacaoPosicao {
  if (!p.temCadastro) return 'sem-cadastro';
  if (p.ativo !== true) return 'inativo';
  if (p.saldo === null || !Number.isFinite(p.saldo)) return 'desconhecido';
  if (p.saldo < 0) return 'negativo';
  if (p.saldo === 0) return 'ruptura';
  return 'ok';
}

/** Negativo também é ruptura (não há o que separar); o rótulo separado só ajuda a achar o erro de lançamento. */
export function ehRuptura(s: SituacaoPosicao): boolean {
  return s === 'ruptura' || s === 'negativo';
}

/* ─── Filtros da aba Estoque ─── */

export const FILTROS_ESTOQUE = ['todos', 'ruptura', 'zerado', 'negativo', 'desconhecido', 'inativo'] as const;
export type FiltroEstoque = (typeof FILTROS_ESTOQUE)[number];

export const ROTULO_FILTRO: Record<FiltroEstoque, string> = {
  todos: 'Todos',
  ruptura: 'Ruptura (ativos ≤ 0)',
  zerado: 'Zerado',
  negativo: 'Negativo',
  desconhecido: 'Saldo desconhecido',
  inativo: 'Inativo',
};

/** A URL não prova a união literal: valor desconhecido cai em "todos". */
export function lerFiltroEstoque(raw: string | null | undefined): FiltroEstoque {
  return (FILTROS_ESTOQUE as readonly string[]).includes(raw ?? '') ? (raw as FiltroEstoque) : 'todos';
}

/**
 * Descrição DECLARATIVA da consulta — o componente só a aplica ao builder do supabase. Pura para
 * ser testada sem mock de PostgREST.
 *
 * - `produtoInner`: embed `omie_products!inner` (exigido quando o filtro/busca é sobre o cadastro;
 *   sem ele a posição sem cadastro some da lista "todos", por isso só liga quando precisa).
 * - `buscaOr`: predicado do `.or()` no recurso embutido, montado pelo helper (nunca `.or()` cru).
 */
export interface ConsultaEstoque {
  produtoInner: boolean;
  saldo: { op: 'eq'; valor: 0 } | { op: 'lt'; valor: 0 } | { op: 'lte'; valor: 0 } | { op: 'is-null' } | null;
  ativo: boolean | null;
  buscaOr: string | null;
}

export function consultaEstoque(filtro: FiltroEstoque, busca: string): ConsultaEstoque {
  const termo = busca.trim();
  const buscaOr = isSearchablePostgrestTerm(termo) ? ilikeOr(['codigo', 'descricao'], termo) : null;
  let saldo: ConsultaEstoque['saldo'] = null;
  let ativo: boolean | null = null;
  switch (filtro) {
    case 'ruptura':
      saldo = { op: 'lte', valor: 0 };
      ativo = true;
      break;
    case 'zerado':
      saldo = { op: 'eq', valor: 0 };
      break;
    case 'negativo':
      saldo = { op: 'lt', valor: 0 };
      break;
    case 'desconhecido':
      saldo = { op: 'is-null' };
      break;
    case 'inativo':
      ativo = false;
      break;
    case 'todos':
      break;
  }
  return { produtoInner: buscaOr !== null || ativo !== null, saldo, ativo, buscaOr };
}

/* ─── Card "Ruptura" ─── */

export interface ContagemRuptura {
  ruptura: number | null;
  desconhecido: number | null;
}

/**
 * Contagem do PostgREST (`count: 'exact', head: true`) → número ou `null`. `null` NUNCA vira 0:
 * contagem que não veio é ausência de dado, e um "0 em ruptura" fabricado tem a cara de "estoque sadio".
 */
export function contagemOuNull(count: number | null | undefined): number | null {
  return typeof count === 'number' && Number.isFinite(count) ? count : null;
}

/* ─── Idade do sync ─── */

/** "há 5 min", "há 3 h", "há 12 d" — ou `null` sem data válida (nunca "há 0 min" inventado). */
export function idadeDoSync(syncedAt: string | null | undefined, agoraMs: number): string | null {
  if (!syncedAt) return null;
  const t = Date.parse(syncedAt);
  if (!Number.isFinite(t)) return null;
  const min = Math.max(0, Math.floor((agoraMs - t) / 60_000));
  if (min < 60) return `há ${min} min`;
  const h = Math.floor(min / 60);
  if (h < 48) return `há ${h} h`;
  return `há ${Math.floor(h / 24)} d`;
}
