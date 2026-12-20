import { supabase } from '@/integrations/supabase/client';

/** Saldo de UM lote de UM item, somado dos eventos de contagem (1.2). */
export interface LoteConferido {
  nfe_recebimento_item_id: string;
  numero_lote: string;
  /** Soma das quantidades dos eventos com este lote (estornos incluídos). */
  saldo: number;
  data_fabricacao: string | null;
  /** A MENOR validade informada para o lote (a mais conservadora). */
  data_validade: string | null;
  /** > 1 = o mesmo lote foi contado com validades diferentes (a tela avisa). */
  validades_distintas: number;
}

/** Capa silenciosa do PostgREST: devolver 1.000 linhas é sinal de corte, não de fim (CLAUDE.md). */
const CAPA_POSTGREST = 1000;

interface RespostaSolta {
  data: unknown;
  error: { message: string; code?: string } | null;
}
interface ClienteSolto {
  from(tabela: string): { select(colunas: string): { eq(coluna: string, valor: string): PromiseLike<RespostaSolta> } };
}

function inteiro(v: unknown, campo: string): number {
  const n = typeof v === 'number' ? v : typeof v === 'string' && v.trim() !== '' ? Number(v) : NaN;
  if (!Number.isInteger(n)) throw new Error(`lotes da conferência: ${campo} ausente ou não inteiro`);
  return n;
}
function textoOuNulo(v: unknown, campo: string): string | null {
  if (v === null) return null;
  if (typeof v !== 'string') throw new Error(`lotes da conferência: ${campo} malformado`);
  return v;
}

/**
 * Lotes contados de UMA NF-e, agregados no BANCO (view `nfe_conferencia_lotes`, security_invoker: a RLS
 * por armazém dos eventos vale aqui). Desde o 1.2 o lote viaja no evento de contagem; a tabela antiga
 * `nfe_lotes_escaneados` não recebe mais escrita do app. Agregar no banco evita somar linha a linha no
 * aparelho (uma NF passa fácil de 1.000 eventos — a capa do PostgREST cortaria calada).
 * A view nasce na migration do 1.2 e ainda não está no `types.ts`: a resposta é conferida aqui.
 */
export async function listarLotesDaConferencia(nfeId: string): Promise<LoteConferido[]> {
  const { data, error } = await (supabase as unknown as ClienteSolto)
    .from('nfe_conferencia_lotes')
    .select('nfe_recebimento_item_id, lote, saldo, data_fabricacao, data_validade, validades_distintas')
    .eq('nfe_recebimento_id', nfeId);
  if (error) throw error;
  if (!Array.isArray(data)) throw new Error('lotes da conferência: resposta não é lista');
  if (data.length >= CAPA_POSTGREST) throw new Error(`lotes da conferência: ${data.length} linhas — possível corte do PostgREST`);
  return data.map((bruto) => {
    const l = bruto as Record<string, unknown>;
    if (typeof l.nfe_recebimento_item_id !== 'string' || typeof l.lote !== 'string' || l.lote === '') {
      throw new Error('lotes da conferência: item ou lote ausente');
    }
    return {
      nfe_recebimento_item_id: l.nfe_recebimento_item_id,
      numero_lote: l.lote,
      saldo: inteiro(l.saldo, 'saldo'),
      data_fabricacao: textoOuNulo(l.data_fabricacao, 'data_fabricacao'),
      data_validade: textoOuNulo(l.data_validade, 'data_validade'),
      validades_distintas: inteiro(l.validades_distintas, 'validades_distintas'),
    };
  });
}
