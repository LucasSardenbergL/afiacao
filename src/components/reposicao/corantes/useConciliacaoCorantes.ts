import { useQuery } from '@tanstack/react-query';
import { supabase } from '@/integrations/supabase/client';
import { lerPaginado, paraAgregados, paraPares } from '@/lib/reposicao/corantes-conciliacao';

interface RespostaSolta {
  data: unknown;
  error: { message: string; code?: string } | null;
}
interface ConsultaSolta {
  order(coluna: string, opcoes: { ascending: boolean }): ConsultaSolta;
  range(de: number, ate: number): PromiseLike<RespostaSolta>;
}
/** As RPCs do sensor (migration 20261205140000) ainda não estão no `types.ts` gerado: cliente solto, resposta conferida. */
interface ClienteSolto {
  rpc(fn: string, args: Record<string, unknown>): ConsultaSolta;
}

/**
 * Uma RPC de conjunto, inteira: página a página (o PostgREST corta em 1.000 linhas, inclusive no .rpc) e na ordem
 * estável que decide o "mais recente" — contado_em, depois contagem_id (e o WP, dentro da contagem).
 */
function chamar(fn: string, args: Record<string, unknown>, ordem: string[]): Promise<unknown[]> {
  return lerPaginado(async (de, ate) => {
    let consulta = (supabase as unknown as ClienteSolto).rpc(fn, args);
    for (const coluna of ordem) consulta = consulta.order(coluna, { ascending: true });
    const { data, error } = await consulta.range(de, ate);
    if (error) throw new Error(`${fn}: ${error.message}`);
    if (data == null) throw new Error(`${fn}: data=null sem error`);
    return data;
  }, fn);
}

/**
 * Sensor contado × estimado dos WP (OBEN), calculado no banco no instante da leitura (o par se reavalia sozinho
 * quando a cobertura chega ou entra uma contagem offline). As funções são SECURITY DEFINER com gate de staff.
 * Erro de leitura LANÇA: a seção mostra o aviso, nunca "coerente" nem desvio 0.
 */
export function useConciliacaoCorantes() {
  const query = useQuery({
    queryKey: ['reposicao', 'corantes', 'conciliacao'],
    queryFn: async () => {
      const args = { p_empresa: 'OBEN', p_agora: new Date().toISOString() };
      const [pares, agregados] = await Promise.all([
        chamar('tint_contagem_conciliacao_em', args, ['contado_em', 'contagem_id', 'tint_corante_id']),
        chamar('tint_contagem_conciliacao_agregado_em', args, ['contado_em', 'contagem_id']),
      ]);
      return { pares: paraPares(pares), agregados: paraAgregados(agregados) };
    },
  });
  return { dados: query.data, query };
}
