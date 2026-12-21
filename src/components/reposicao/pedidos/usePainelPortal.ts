import { useQuery } from '@tanstack/react-query';
import { supabase } from '@/integrations/supabase/client';
import { CHAVE_PAINEL_PORTAL, normalizarPainel, type PainelPortal } from './importar-portal';

/**
 * Leitura do painel do portal Sayerlack (RPC `sayerlack_painel_portal` v2). Uma query só, compartilhada pelo card e
 * pelos contadores do cabeçalho (o React Query deduplica pela chave). Sob o prefixo `pedidos-ciclo` de propósito
 * (6.7): o realtime e toda ação de Gerir pedidos invalidam esse prefixo.
 */
export function usePainelPortal() {
  return useQuery({
    queryKey: CHAVE_PAINEL_PORTAL,
    queryFn: async (): Promise<PainelPortal> => {
      const { data: bruto, error: e } = await supabase.rpc('sayerlack_painel_portal');
      if (e) throw e;
      return normalizarPainel(bruto);
    },
  });
}
