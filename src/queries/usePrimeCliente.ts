import { useQuery } from '@tanstack/react-query';
import { supabase } from '@/integrations/supabase/client';
import { useImpersonation } from '@/contexts/ImpersonationContext';
import { paraPrimeContratoCliente, paraPrimeExtrato } from '@/lib/prime/borda';
import { resumirExtratoCliente, type ResumoExtratoCliente } from '@/lib/prime/extrato-cliente';

/**
 * Prime Colacor — extrato do CLIENTE (/prime). Spec 2026-07-09 §7 (PR-3).
 *
 * Leitura de exibição → `effectiveUserId` (lente "Ver como"); a RLS de `prime_assinaturas`/
 * `prime_beneficio_uso` (herdada pela view `security_invoker`) é quem garante que o cliente só
 * enxerga o seu — o `.eq` aqui escolhe O QUE mostrar, não é a barreira.
 *
 * Duas leituras: os meses (view) e os contratos (para saber qual é o vigente e se há um que ainda não
 * começou — a view não gera mês antes de `data_inicio`). Linha que a borda recusa, ou `data` nulo sem
 * erro, LANÇA — a tela mostra "não consegui ler", nunca um extrato parcial ou o convite de "não é
 * assinante" no lugar de uma leitura que não aconteceu.
 */
const TETO_LINHAS = 60;

export interface ExtratoClienteLido {
  /** `null` = nenhum contrato: o cliente não é (nem foi) assinante. */
  resumo: ResumoExtratoCliente | null;
  /** Há meses mais antigos que o teto não trouxe — a tela avisa, não finge que o histórico acabou. */
  truncado: boolean;
}

export function usePrimeExtratoCliente() {
  const { effectiveUserId } = useImpersonation();
  return useQuery({
    // Sob ['prime','extrato'] de propósito: toda mutação do admin que mexe no extrato invalida esse prefixo.
    queryKey: ['prime', 'extrato', 'cliente', effectiveUserId ?? ''],
    enabled: Boolean(effectiveUserId),
    queryFn: async (): Promise<ExtratoClienteLido> => {
      if (!effectiveUserId) throw new Error('extrato Prime: sem titular'); // `enabled` já barra
      const [meses, assinaturas] = await Promise.all([
        supabase
          .from('v_prime_extrato_mensal')
          .select(
            'assinatura_id, customer_user_id, status, competencia, mensalidade_contratada, monetizado_total, dentes_usados, dentes_bonus, franquia_total, dentes_restantes, dentes_excedentes, usos_operacionais, n_registros',
          )
          .eq('customer_user_id', effectiveUserId)
          .order('competencia', { ascending: false })
          .order('assinatura_id', { ascending: true })
          .limit(TETO_LINHAS + 1),
        supabase
          .from('prime_assinaturas')
          .select('id, status, data_inicio, data_fim, suspensa_em')
          .eq('customer_user_id', effectiveUserId)
          .order('data_inicio', { ascending: false })
          .limit(100),
      ]);
      if (meses.error) throw meses.error;
      if (assinaturas.error) throw assinaturas.error;
      if (!Array.isArray(meses.data) || !Array.isArray(assinaturas.data)) {
        throw new Error('extrato Prime: resposta sem dados');
      }
      const truncado = meses.data.length > TETO_LINHAS;
      // Resumir AQUI (e não no render): a discordância entre as duas leituras lança e vira erro da query.
      const resumo = resumirExtratoCliente(
        meses.data.slice(0, TETO_LINHAS).map(paraPrimeExtrato),
        assinaturas.data.map(paraPrimeContratoCliente),
      );
      return { resumo, truncado };
    },
  });
}
