import { useQuery } from '@tanstack/react-query';
import { supabase } from '@/integrations/supabase/client';
import { fetchAllPagesComMensagem } from '@/lib/postgrest';
import { paraAgregados, paraPares } from '@/lib/reposicao/corantes-conciliacao';

interface RespostaSolta {
  data: unknown[] | null;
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
const rpcSolta = (fn: string, args: Record<string, unknown>) => (supabase as unknown as ClienteSolto).rpc(fn, args);

/**
 * Sensor contado × estimado dos WP (OBEN), calculado no banco no instante da leitura (o par se reavalia sozinho
 * quando a cobertura chega ou entra uma contagem offline). As funções são SECURITY DEFINER com gate de staff.
 * Lido INTEIRO, página a página (o PostgREST corta em 1.000 linhas, inclusive no .rpc), na ordem estável que decide o
 * "mais recente": contado_em, depois contagem_id (e o WP, dentro da contagem).
 * Erro de leitura LANÇA: a seção mostra o aviso, nunca "coerente" nem desvio 0.
 */
export function useConciliacaoCorantes() {
  const query = useQuery({
    queryKey: ['reposicao', 'corantes', 'conciliacao'],
    queryFn: async () => {
      const args = { p_empresa: 'OBEN', p_agora: new Date().toISOString() };
      const [pares, agregados] = await Promise.all([
        fetchAllPagesComMensagem(
          (de, ate) =>
            rpcSolta('tint_contagem_conciliacao_em', args)
              .order('contado_em', { ascending: true })
              .order('contagem_id', { ascending: true })
              .order('tint_corante_id', { ascending: true })
              .range(de, ate),
          'reposicao/corantes/conciliacao-pares',
          'tint_contagem_conciliacao_em',
        ),
        fetchAllPagesComMensagem(
          (de, ate) =>
            rpcSolta('tint_contagem_conciliacao_agregado_em', args)
              .order('contado_em', { ascending: true })
              .order('contagem_id', { ascending: true })
              .range(de, ate),
          'reposicao/corantes/conciliacao-agregado',
          'tint_contagem_conciliacao_agregado_em',
        ),
      ]);
      return { pares: paraPares(pares), agregados: paraAgregados(agregados) };
    },
  });
  return { dados: query.data, query };
}
