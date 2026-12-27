import { useEffect, useRef } from 'react';
import { useQuery } from '@tanstack/react-query';
import { supabase } from '@/integrations/supabase/client';
import { lerFila } from '@/lib/agentePedido/tipos';

// agente_pedido_fila e agente_pedido_fila_vista ainda fora do types.ts gerado: cliente sem tipo, como em useRateioFolha.
interface ClienteRpc {
  rpc(fn: string, args?: Record<string, unknown>): PromiseLike<{ data: unknown; error: { message: string; code?: string } | null }>;
}
const db = supabase as unknown as ClienteRpc;

/** O banco recusou: quem está na tela não é (ou deixou de ser) da equipe. O que já estava em cache não pode continuar à vista. */
export class SemAcessoAFila extends Error {}

export function useFilaAgentePedido(dias = 2) {
  return useQuery({
    queryKey: ['agente_pedido_fila', dias],
    queryFn: async () => {
      const { data, error } = await db.rpc('agente_pedido_fila', { p_dias: dias });
      if (error?.code === '42501') throw new SemAcessoAFila('sem acesso à fila');
      if (error) throw new Error(error.message);
      return lerFila(data);
    },
    refetchInterval: 60_000,
    retry: (falhas, erro) => !(erro instanceof SemAcessoAFila) && falhas < 2,
  });
}

/** Sensor de uso no banco: um evento por abertura da tela. Falhar aqui não pode atrapalhar quem está lendo a fila. */
export function useRegistrarFilaVista() {
  const feito = useRef(false);
  useEffect(() => {
    if (feito.current) return;
    feito.current = true;
    void Promise.resolve(db.rpc('agente_pedido_fila_vista')).then(
      ({ error }) => { if (error) console.warn('[agente-pedido] abertura da fila não registrada:', error.code ?? 'sem código'); },
      () => console.warn('[agente-pedido] abertura da fila não registrada: sem resposta'),
    );
  }, []);
}
