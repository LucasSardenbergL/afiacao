import { useQuery } from '@tanstack/react-query';
import { supabase } from '@/integrations/supabase/client';
import { useImpersonation } from '@/contexts/ImpersonationContext';
import { paraPrimeExtrato } from '@/lib/prime/borda';
import type { PrimeExtratoMensal } from '@/types/prime';

/**
 * Prime Colacor — extrato do CLIENTE (/prime). Spec 2026-07-09 §7 (PR-3).
 *
 * Leitura de exibição → `effectiveUserId` (lente "Ver como"); a RLS de `prime_assinaturas`/
 * `prime_beneficio_uso` (herdada pela view `security_invoker`) é quem garante que o cliente só
 * enxerga o seu — o `.eq` aqui escolhe O QUE mostrar, não é a barreira.
 *
 * Teto de 60 meses: a 1ª assinatura possível é de 2026-12, então o teto só morde em 2031. Linha que
 * a borda recusa (vocabulário/coluna NULL inesperada) LANÇA — a tela mostra "não consegui ler",
 * nunca um extrato parcial com cara de completo.
 */
const MESES_TETO_EXTRATO = 60;

export function usePrimeExtratoCliente() {
  const { effectiveUserId } = useImpersonation();
  return useQuery({
    // Raiz 'prime' de propósito: as mutações do admin invalidam ['prime', ...].
    queryKey: ['prime', 'extrato-cliente', effectiveUserId ?? ''],
    enabled: Boolean(effectiveUserId),
    queryFn: async (): Promise<PrimeExtratoMensal[]> => {
      if (!effectiveUserId) return []; // `enabled` já barra; estreita o tipo
      const { data, error } = await supabase
        .from('v_prime_extrato_mensal')
        .select(
          'assinatura_id, customer_user_id, status, competencia, mensalidade_contratada, monetizado_total, dentes_usados, dentes_bonus, franquia_total, dentes_restantes, dentes_excedentes, usos_operacionais, n_registros',
        )
        .eq('customer_user_id', effectiveUserId)
        .order('competencia', { ascending: false })
        .order('assinatura_id', { ascending: true })
        .limit(MESES_TETO_EXTRATO);
      if (error) throw error;
      return (data ?? []).map(paraPrimeExtrato);
    },
  });
}
