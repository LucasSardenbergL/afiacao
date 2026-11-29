import { useQuery } from '@tanstack/react-query';
import { supabase } from '@/integrations/supabase/client';
import { lerRateioFolhaAno, type RateioFolhaMes } from '@/lib/financeiro/rateio-folha';

// Rateio gerencial da folha (item 8 da DRE) — RPC `fin_rateio_folha_ano` (db/2026-11-29-fin-rateio-folha.sql),
// ainda fora do types.ts gerado: cliente sem tipo, como em useFinanceiroConferenciaSaldo.ts. Devolve UM jsonb
// (12 meses), sem capa de 1000 linhas. Master-only na fronteira (SECURITY DEFINER): o chamador gateia por isMaster.
interface ClienteRpc {
  rpc(fn: string, args: Record<string, unknown>): PromiseLike<{ data: unknown; error: { message: string; code?: string } | null }>;
}
const db = supabase as unknown as ClienteRpc;

async function carregarAno(ano: number): Promise<RateioFolhaMes[]> {
  const { data, error } = await db.rpc('fin_rateio_folha_ano', { p_ano: ano });
  // Falha LANÇA: a tela mostra erro e o PE fica sem o rateio — nunca uma linha de R$ 0.
  if (error) throw new Error(`Falha ao carregar o rateio da folha de ${ano}: ${error.message}`);
  return lerRateioFolhaAno(data);
}

/** Rateio dos anos pedidos (meses em ordem). `enabled=false` para quem não é master. */
export function useRateioFolha(anos: number[], enabled = true) {
  const unicos = [...new Set(anos)].sort((a, b) => a - b);
  return useQuery({
    queryKey: ['rateio_folha', unicos.join(',')],
    enabled: enabled && unicos.length > 0,
    staleTime: 5 * 60_000,
    queryFn: async () => (await Promise.all(unicos.map(carregarAno))).flat(),
  });
}
