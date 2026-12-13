import { useMemo } from 'react';
import { useQuery } from '@tanstack/react-query';
import { useAuth } from '@/contexts/AuthContext';
import { useImpersonation } from '@/contexts/ImpersonationContext';
import { useDisplayAccess } from '@/hooks/useDisplayAccess';
import { fetchCarteiraClientes, resolveModoEscopo } from '@/lib/carteira/escopo-clientes';
import { discaveisDaCarteira, type Discavel } from './comandos-ligar';

const VAZIO: Discavel[] = [];

/**
 * E4 (Fase 5): a carteira de quem está logado (ou do alvo da lente) para o Cmd-K da Central.
 *
 * Mesma query (e queryKey) da tela de clientes (`useClientesScope`): o cache é dividido, a leitura é
 * paginada e lança em página falha (sem carteira parcial). Só no modo CARTEIRA: gestor/master fora
 * da lente veriam a base inteira (~7 mil) e a paleta viraria lista telefônica. Para eles não há
 * comando, de propósito.
 */
export function useCarteiraParaDiscar(): { discaveis: Discavel[]; nomePorId: ReadonlyMap<string, string> } {
  const { user, isStaff } = useAuth();
  const { isImpersonating, effectiveUserId } = useImpersonation();
  const { displayIsMaster, displayIsGestorComercial, displayIsSalesOnly, displayLoading } = useDisplayAccess();
  const modo = resolveModoEscopo({ displayIsMaster, displayIsGestorComercial, displayIsSalesOnly });
  const baseId = isImpersonating ? effectiveUserId : (user?.id ?? null);

  const q = useQuery({
    queryKey: ['admin-clientes-carteira', baseId, isImpersonating],
    enabled: isStaff && !displayLoading && !!user && modo === 'carteira' && !!baseId,
    staleTime: 60_000,
    queryFn: () => fetchCarteiraClientes({ isImpersonating, effectiveUserId, baseId }),
  });

  return useMemo(() => {
    const customers = q.data?.customers;
    if (!customers) return { discaveis: VAZIO, nomePorId: new Map<string, string>() };
    return {
      discaveis: discaveisDaCarteira(customers),
      nomePorId: new Map(customers.map((c) => [c.user_id, c.name] as [string, string])),
    };
  }, [q.data]);
}
