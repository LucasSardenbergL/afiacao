import type { OmieCustomer } from '@/hooks/unifiedOrder/types';

export interface ProfileIdentity {
  razao_social: string | null;
  name: string | null;
  document: string | null;
}

export interface OmieMapping {
  omie_codigo_cliente: number;
  omie_codigo_vendedor: number | null;
}

/**
 * Monta um OmieCustomer a partir da identidade (profiles) + mapeamento (omie_clientes),
 * ambos buscados por user_id. Puro (sem I/O). Retorna null se não há identidade mínima
 * (sem profile não dá pra pré-selecionar). codigo_cliente=0 = cliente local/não-sincronizado,
 * caso que o fluxo manual de pedido já trata.
 */
export function buildOmieCustomer(
  userId: string,
  profile: ProfileIdentity | null,
  omie: OmieMapping | null,
): OmieCustomer | null {
  if (!profile) return null;
  const nome = profile.razao_social || profile.name || '';
  return {
    codigo_cliente: omie?.omie_codigo_cliente ?? 0,
    razao_social: nome,
    nome_fantasia: profile.name || nome,
    cnpj_cpf: profile.document ?? '',
    codigo_vendedor: omie?.omie_codigo_vendedor ?? null,
    local_user_id: userId,
  };
}

/** Linha de `omie_customer_account_map_fresco` (account='oben') lida por user_id. */
export interface LinhaMapaOben {
  omie_codigo_cliente: unknown;
  omie_codigo_vendedor: unknown;
}

const codigoOmieValido = (v: unknown): v is number => typeof v === 'number' && Number.isSafeInteger(v) && v > 0;

/**
 * Código Oben do cliente pré-selecionado por user_id (deep link `/sales/new?customer=`). Só resolve com
 * EXATAMENTE uma linha de código válido — 0 ou 2+ linhas (ambíguo) → null, e o pedido segue com
 * codigo_cliente=0, que o preflight do submit bloqueia (fail-closed, comportamento anterior). A proof
 * fresca é a mesma que a busca de cliente usa no sentido código→user (UNIQUE(código,account)).
 */
export function mapeamentoObenUnico(linhas: readonly LinhaMapaOben[] | null | undefined): OmieMapping | null {
  if (!linhas || linhas.length !== 1) return null;
  const [l] = linhas;
  if (!codigoOmieValido(l.omie_codigo_cliente)) return null;
  return {
    omie_codigo_cliente: l.omie_codigo_cliente,
    omie_codigo_vendedor: codigoOmieValido(l.omie_codigo_vendedor) ? l.omie_codigo_vendedor : null,
  };
}
