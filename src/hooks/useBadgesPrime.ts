import { useQuery } from '@tanstack/react-query';
import { supabase } from '@/integrations/supabase/client';
import { hojeSP } from '@/lib/time/sp-day';
import { badgesPrimeDaCarteira, type BadgePrime, type LinhaBadgePrime } from '@/lib/fila/badge-prime';

// Lote por `.in()`: a fila pode passar de 100 clientes, e a URL do PostgREST tem teto.
const LOTE = 150;

/**
 * Badge Prime por cliente para uma lista (fila "Quem ligar hoje"). Lê `v_prime_extrato_mensal`
 * (security_invoker; a vendedora é staff → policies `*_staff_*`) só no mês corrente SP e só `ativa`.
 * No máximo 1 linha por cliente por mês (índice único de assinatura vigente), então o `.limit` por lote
 * nunca corta. Erro de leitura = sem badge (o badge é auxiliar; a fila não depende dele).
 */
export function useBadgesPrime(clienteIds: readonly string[]) {
  const ids = [...new Set(clienteIds)].sort();
  const mes = `${hojeSP().slice(0, 7)}-01`; // competência = 1º dia do mês, fuso SP
  return useQuery({
    queryKey: ['prime-badges-carteira', mes, ids],
    enabled: ids.length > 0,
    queryFn: async (): Promise<Map<string, BadgePrime>> => {
      const linhas: LinhaBadgePrime[] = [];
      for (let i = 0; i < ids.length; i += LOTE) {
        const lote = ids.slice(i, i + LOTE);
        const { data, error } = await supabase
          .from('v_prime_extrato_mensal')
          .select('customer_user_id, status, competencia, franquia_total, dentes_restantes, dentes_excedentes, n_registros')
          .in('customer_user_id', lote)
          .eq('competencia', mes)
          .eq('status', 'ativa')
          .limit(LOTE * 2);
        if (error) throw error;
        for (const r of data ?? []) {
          if (
            r.customer_user_id == null || r.competencia == null || r.franquia_total == null ||
            r.dentes_restantes == null || r.dentes_excedentes == null || r.n_registros == null
          ) continue; // linha malformada: sem badge em vez de número inventado
          linhas.push({
            customer_user_id: r.customer_user_id,
            status: r.status ?? '',
            competencia: r.competencia,
            franquia_total: Number(r.franquia_total),
            dentes_restantes: Number(r.dentes_restantes),
            dentes_excedentes: Number(r.dentes_excedentes),
            n_registros: Number(r.n_registros),
          });
        }
      }
      return badgesPrimeDaCarteira(linhas, mes);
    },
  });
}
