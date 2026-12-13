// src/hooks/useCallLogKpis.ts
//
// Linhas do `call_log` para os KPIs da Central (Fase 6, G5). Lê só as colunas do cálculo, na janela
// de JANELA_DIAS, pelo `fetchAllPages` (o PostgREST capa em 1.000 em silêncio; página perdida
// rejeita, então erro vira estado de erro na tela, nunca número parcial).
import { useQuery } from '@tanstack/react-query';
import { supabase } from '@/integrations/supabase/client';
import { fetchAllPages } from '@/lib/postgrest';
import { calcularKpis, type KpisTelefonia, type LinhaKpi } from '@/lib/call-log/kpis';

export type EscopoKpi = 'minhas' | 'time';

export const JANELA_DIAS = 7;
/** Publicação da Fase 5.4 (resultado comercial ao encerrar): antes não havia onde marcar. */
const INICIO_RESULTADO_COMERCIAL = '2026-12-13T03:00:00.000Z';

export function useCallLogKpis(escopo: EscopoKpi, userId: string | undefined) {
  return useQuery({
    // Começa com 'call_log': o fim da ligação (Telefonia.tsx) invalida ['call_log'] e o número atualiza.
    queryKey: ['call_log', 'kpis', escopo, userId],
    enabled: !!userId,
    queryFn: async (): Promise<KpisTelefonia> => {
      const desde = new Date(Date.now() - JANELA_DIAS * 24 * 60 * 60 * 1000).toISOString();
      const linhas = await fetchAllPages<LinhaKpi>((de, ate) => {
        let q = supabase
          .from('call_log')
          .select('direction, status, duration_seconds, started_at, resultado_comercial')
          .gte('started_at', desde);
        // `userId` vem da página (o id do alvo sob a lente: leitura). 'time' = RLS de time, como a aba.
        if (escopo === 'minhas') q = q.eq('farmer_id', userId as string);
        return q.order('started_at', { ascending: false }).order('id', { ascending: false }).range(de, ate);
      }, 'call_log/kpis-telefonia');
      return calcularKpis(linhas, { inicioResultado: INICIO_RESULTADO_COMERCIAL });
    },
  });
}
