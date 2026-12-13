// src/hooks/useCallLogKpis.ts
//
// Linhas do `call_log` para os KPIs da Central (Fase 6, G5). Lê só as colunas do cálculo, na janela
// de JANELA_DIAS, paginado (o PostgREST capa em 1.000 em silêncio) com ordem estável. Passou do teto
// de páginas → `incompleto` e a tela avisa: número parcial calado seria fabricação.
import { useQuery } from '@tanstack/react-query';
import { supabase } from '@/integrations/supabase/client';
import { calcularKpis, type KpisTelefonia, type LinhaKpi } from '@/lib/call-log/kpis';

export type EscopoKpi = 'minhas' | 'time';

export const JANELA_DIAS = 7;
const PAGINA = 500;
export const MAX_PAGINAS = 20;
/** Publicação da Fase 5.4 (resultado comercial ao encerrar): antes não havia onde marcar. */
export const INICIO_RESULTADO_COMERCIAL = '2026-12-13T03:00:00.000Z';

export interface KpisLidos {
  kpis: KpisTelefonia;
  incompleto: boolean;
}

type BuscarPagina = (de: number, ate: number) => Promise<{ data: LinhaKpi[] | null; error: unknown }>;

/** Pagina até a página curta, com teto. Exportado para teste. */
export async function lerTodasAsPaginas(buscar: BuscarPagina): Promise<{ linhas: LinhaKpi[]; incompleto: boolean }> {
  const linhas: LinhaKpi[] = [];
  for (let p = 0; p < MAX_PAGINAS; p++) {
    const { data, error } = await buscar(p * PAGINA, (p + 1) * PAGINA - 1);
    if (error) throw error;
    const pagina = data ?? [];
    linhas.push(...pagina);
    if (pagina.length < PAGINA) return { linhas, incompleto: false };
  }
  return { linhas, incompleto: true };
}

export function useCallLogKpis(escopo: EscopoKpi, userId: string | undefined) {
  return useQuery({
    // Começa com 'call_log': o fim da ligação (Telefonia.tsx) invalida ['call_log'] e o número atualiza.
    queryKey: ['call_log', 'kpis', escopo, userId],
    enabled: !!userId,
    queryFn: async (): Promise<KpisLidos> => {
      const desde = new Date(Date.now() - JANELA_DIAS * 24 * 60 * 60 * 1000).toISOString();
      const { linhas, incompleto } = await lerTodasAsPaginas(async (de, ate) => {
        let q = supabase
          .from('call_log')
          .select('direction, status, duration_seconds, started_at, resultado_comercial')
          .gte('started_at', desde);
        // Lente: leitura pelo effectiveUserId (quem chama passa). 'time' = RLS de time, como a aba.
        if (escopo === 'minhas') q = q.eq('farmer_id', userId as string);
        const r = await q.order('started_at', { ascending: false }).order('id', { ascending: false }).range(de, ate);
        return { data: (r.data ?? null) as LinhaKpi[] | null, error: r.error };
      });
      return { kpis: calcularKpis(linhas, { inicioResultado: INICIO_RESULTADO_COMERCIAL }), incompleto };
    },
  });
}
