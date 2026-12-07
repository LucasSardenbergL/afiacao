/**
 * Leituras e escritas da tela de contagem/recarga dos WP (Giro de corante, Fase 2, PR 3).
 *
 * As tabelas e RPCs nascem na migration do PR 2 (`20261205110000_tint_estoque_wp_estimador.sql`) e ainda não
 * estão no `types.ts` gerado: o acesso passa por um cliente de forma solta, e TODA resposta é conferida aqui
 * (forma errada LANÇA — nunca vira lista vazia ou 0 ml).
 *
 * As escritas recebem o `cliente` como 2º argumento: no flush da fila offline ele é o cliente do DONO do
 * item (`offline-cliente-do-dono.ts`), nunca o singleton.
 */
import { supabase } from '@/integrations/supabase/client';
import {
  ACCOUNT_WP,
  EMPRESA_WP,
  type ACaminhoWp,
  type ContagemPayload,
  type ConversaoCanister,
  type Maquina,
  type ModoCanister,
  type RecargaPayload,
  type WpCatalogo,
} from '@/lib/tint/contagem-wp';

type Cliente = typeof supabase;

interface RespostaSolta {
  data: unknown;
  error: { message: string; code?: string } | null;
}

interface ConsultaSolta extends PromiseLike<RespostaSolta> {
  eq(coluna: string, valor: string): ConsultaSolta;
}

/** O pedaço do supabase-js que esta tela usa, sem o tipo gerado (objetos novos do PR 2). */
interface ClienteSolto {
  rpc(fn: string, args: Record<string, unknown>): PromiseLike<RespostaSolta>;
  from(tabela: string): { select(colunas: string): ConsultaSolta };
}

const solto = (c: Cliente) => c as unknown as ClienteSolto;

/** Capa silenciosa do PostgREST: devolver 1.000 linhas é sinal de corte, não de fim (CLAUDE.md). */
const CAPA_POSTGREST = 1000;

function lista(data: unknown, origem: string): Record<string, unknown>[] {
  if (!Array.isArray(data)) throw new Error(`${origem}: resposta não é lista`);
  if (data.length >= CAPA_POSTGREST) throw new Error(`${origem}: ${data.length} linhas — possível corte do PostgREST`);
  return data as Record<string, unknown>[];
}

function texto(v: unknown, campo: string, origem: string): string {
  if (typeof v !== 'string' || v.length === 0) throw new Error(`${origem}: ${campo} ausente`);
  return v;
}

/** numeric do Postgres chega como number (ou string, se grande). Ausente LANÇA: nunca vira 0. */
function numero(v: unknown, campo: string, origem: string): number {
  const n = typeof v === 'number' ? v : typeof v === 'string' && v.trim() !== '' ? Number(v) : NaN;
  if (!Number.isFinite(n)) throw new Error(`${origem}: ${campo} ausente ou não numérico`);
  return n;
}

function numeroOuNulo(v: unknown, campo: string, origem: string): number | null {
  return v === null || v === undefined ? null : numero(v, campo, origem);
}

// ── Leituras ──────────────────────────────────────────────────────────────────────────────────────────

/**
 * Os WP do depósito (um por corante; o catálogo devolve uma linha por embalagem), com a capacidade do canister de
 * cada um (`tint_corantes.capacidade_canister_ml`, o teto da leitura em ml). WP do catálogo sem linha em
 * `tint_corantes` LANÇA: nunca vira "sem teto" calado.
 */
export async function lerCatalogoWp(cliente: Cliente = supabase): Promise<WpCatalogo[]> {
  const origem = 'tint_estoque_wp_catalogo';
  const origemCap = 'tint_corantes';
  const [cat, cap] = await Promise.all([
    solto(cliente).rpc(origem, { p_empresa: EMPRESA_WP }),
    solto(cliente).from(origemCap).select('id, capacidade_canister_ml').eq('account', ACCOUNT_WP),
  ]);
  if (cat.error) throw cat.error;
  if (cap.error) throw cap.error;
  const capacidades = new Map<string, number | null>();
  for (const l of lista(cap.data, origemCap)) {
    capacidades.set(texto(l.id, 'id', origemCap), numeroOuNulo(l.capacidade_canister_ml, 'capacidade_canister_ml', origemCap));
  }
  const porId = new Map<string, WpCatalogo>();
  for (const l of lista(cat.data, origem)) {
    const id = texto(l.tint_corante_id, 'tint_corante_id', origem);
    if (porId.has(id)) continue;
    if (!capacidades.has(id)) throw new Error(`${origemCap}: corante ${id} do catálogo WP ausente`);
    porId.set(id, {
      tint_corante_id: id,
      wp_codigo: texto(l.wp_codigo, 'wp_codigo', origem),
      capacidade_canister_ml: capacidades.get(id) ?? null,
    });
  }
  return [...porId.values()].sort((a, b) => a.wp_codigo.localeCompare(b.wp_codigo));
}

/** Máquinas ativas no depósito no instante `agora` (janela `ativa_desde` .. `desativada_em`). */
export async function lerMaquinasAtivas(agora: Date, cliente: Cliente = supabase): Promise<Maquina[]> {
  const origem = 'tint_estoque_origem';
  const { data, error } = await solto(cliente)
    .from(origem)
    .select('account, store_code, ativa_desde, desativada_em')
    .eq('empresa', EMPRESA_WP);
  if (error) throw error;
  const t = agora.getTime();
  return lista(data, origem)
    .filter((l) => {
      const desde = Date.parse(texto(l.ativa_desde, 'ativa_desde', origem));
      const ate = l.desativada_em == null ? Infinity : Date.parse(texto(l.desativada_em, 'desativada_em', origem));
      return desde <= t && ate > t;
    })
    .map((l) => ({ account: texto(l.account, 'account', origem), store_code: texto(l.store_code, 'store_code', origem) }))
    .sort((a, b) => a.store_code.localeCompare(b.store_code));
}

const MODOS_CANISTER: readonly ModoCanister[] = ['altura', 'ml_maquina'];

/** O modo da calibração; desconhecido LANÇA (nunca vira 'altura' por omissão). */
function modoCanister(v: unknown, origem: string): ModoCanister {
  const m = MODOS_CANISTER.find((x) => x === v);
  if (!m) throw new Error(`${origem}: modo de calibração desconhecido (${String(v)})`);
  return m;
}

/**
 * Calibrações dos canisters: 'ml_maquina' (lê o ml da tela da máquina, sem marcações) ou 'altura' (tabela
 * altura → ml, com as marcações).
 */
export async function lerConversoes(cliente: Cliente = supabase): Promise<ConversaoCanister[]> {
  const origem = 'tint_canister_conversao';
  const { data, error } = await solto(cliente)
    .from(origem)
    .select('id, modo, account, store_code, tint_corante_id, versao, vigente_desde, tint_canister_conversao_ponto(altura_mm, ml)')
    .eq('account', ACCOUNT_WP);
  if (error) throw error;
  return lista(data, origem).map((l) => {
    const pontosCrus = l.tint_canister_conversao_ponto;
    if (!Array.isArray(pontosCrus)) throw new Error(`${origem}: marcações ausentes`);
    return {
      id: numero(l.id, 'id', origem),
      modo: modoCanister(l.modo, origem),
      account: texto(l.account, 'account', origem),
      store_code: texto(l.store_code, 'store_code', origem),
      tint_corante_id: l.tint_corante_id == null ? null : texto(l.tint_corante_id, 'tint_corante_id', origem),
      versao: numero(l.versao, 'versao', origem),
      vigente_desde: texto(l.vigente_desde, 'vigente_desde', origem),
      pontos: (pontosCrus as Record<string, unknown>[]).map((p) => ({
        altura_mm: numero(p.altura_mm, 'altura_mm', origem),
        ml: numero(p.ml, 'ml', origem),
      })),
    };
  });
}

/** a caminho e vencido por WP (ml) no instante `agora`, do livro de entradas WP (DEFINER, gate de staff). */
export async function lerACaminho(agora: Date, cliente: Cliente = supabase): Promise<Map<string, ACaminhoWp>> {
  const origem = 'tint_entrada_wp_em';
  const { data, error } = await solto(cliente).rpc(origem, { p_empresa: EMPRESA_WP, p_agora: agora.toISOString() });
  if (error) throw error;
  const m = new Map<string, ACaminhoWp>();
  for (const l of lista(data, origem)) {
    m.set(texto(l.tint_corante_id, 'tint_corante_id', origem), {
      aCaminhoMl: numero(l.a_caminho_ml, 'a_caminho_ml', origem),
      vencidoMl: numero(l.vencido_ml, 'vencido_ml', origem),
    });
  }
  return m;
}

export interface EstimadoWp {
  tint_corante_id: string;
  wp_codigo: string;
  estado: string;
  motivos: string[];
  contado_em: string | null;
  total_ml: number | null;
  total_util_ml: number | null;
  lacrado_ml: number | null;
  sobra_ml: number | null;
  canister_ml: number | null;
  a_caminho_ml: number | null;
}

/** O estimado de cada WP AGORA — só é lido DEPOIS de salvar (não ancorar a leitura de quem conta). */
export async function lerEstimado(agora: Date, cliente: Cliente = supabase): Promise<EstimadoWp[]> {
  const origem = 'tint_estoque_wp_estimado_em';
  const { data, error } = await solto(cliente).rpc(origem, { p_empresa: EMPRESA_WP, p_agora: agora.toISOString() });
  if (error) throw error;
  return lista(data, origem).map((l) => ({
    tint_corante_id: texto(l.tint_corante_id, 'tint_corante_id', origem),
    wp_codigo: texto(l.wp_codigo, 'wp_codigo', origem),
    estado: texto(l.estado, 'estado', origem),
    motivos: Array.isArray(l.motivos) ? l.motivos.filter((x): x is string => typeof x === 'string') : [],
    contado_em: typeof l.contado_em === 'string' ? l.contado_em : null,
    total_ml: numeroOuNulo(l.total_ml, 'total_ml', origem),
    total_util_ml: numeroOuNulo(l.total_util_ml, 'total_util_ml', origem),
    lacrado_ml: numeroOuNulo(l.lacrado_ml, 'lacrado_ml', origem),
    sobra_ml: numeroOuNulo(l.sobra_ml, 'sobra_ml', origem),
    canister_ml: numeroOuNulo(l.canister_ml, 'canister_ml', origem),
    a_caminho_ml: numeroOuNulo(l.a_caminho_ml, 'a_caminho_ml', origem),
  }));
}

// ── Escritas (idempotentes pelo client_uuid do payload) ───────────────────────────────────────────────

export interface ResultadoContagem {
  contagem_id: string;
  client_uuid: string;
  itens: number;
}

export interface ResultadoRecarga {
  recarga_id: string;
  client_uuid: string;
}

/**
 * Envia o payload EXATAMENTE como veio (o md5 da RPC é sobre o jsonb: reenvio com o mesmo conteúdo devolve o
 * mesmo resultado). Erro da RPC é LANÇADO cru — quem chama decide fila (rede) ou mensagem (SQLSTATE).
 */
export async function registrarContagem(payload: ContagemPayload, cliente: Cliente = supabase): Promise<ResultadoContagem> {
  const origem = 'tint_contagem_registrar';
  const { data, error } = await solto(cliente).rpc(origem, { p_payload: payload });
  if (error) throw error;
  if (!data || typeof data !== 'object') throw new Error(`${origem}: resposta vazia sem erro`);
  const r = data as Record<string, unknown>;
  const resultado = {
    contagem_id: texto(r.contagem_id, 'contagem_id', origem),
    client_uuid: texto(r.client_uuid, 'client_uuid', origem),
    itens: numero(r.itens, 'itens', origem),
  };
  if (resultado.client_uuid !== payload.client_uuid) throw new Error(`${origem}: resposta de outro client_uuid`);
  return resultado;
}

export async function registrarRecarga(payload: RecargaPayload, cliente: Cliente = supabase): Promise<ResultadoRecarga> {
  const origem = 'tint_recarga_registrar';
  const { data, error } = await solto(cliente).rpc(origem, { p_payload: payload });
  if (error) throw error;
  if (!data || typeof data !== 'object') throw new Error(`${origem}: resposta vazia sem erro`);
  const r = data as Record<string, unknown>;
  const resultado = {
    recarga_id: texto(r.recarga_id, 'recarga_id', origem),
    client_uuid: texto(r.client_uuid, 'client_uuid', origem),
  };
  if (resultado.client_uuid !== payload.client_uuid) throw new Error(`${origem}: resposta de outro client_uuid`);
  return resultado;
}
