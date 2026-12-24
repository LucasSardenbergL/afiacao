import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query';
import { supabase } from '@/integrations/supabase/client';
import { fetchAllPages } from '@/lib/postgrest';
import {
  lerCandidatos, lerOutrasConversas, type CandidatoConversa, type OutraConversa,
} from '@/lib/whatsapp/cliente-da-conversa';

const chave = (conversaId: string) => ['whatsapp', 'candidatos', conversaId];

/** Cadastros que usam o número da conversa. Só busca com o diálogo aberto (a leitura varre o cadastro inteiro). */
export function useCandidatosDaConversa(conversaId: string, aberto: boolean) {
  return useQuery({
    queryKey: chave(conversaId),
    enabled: aberto,
    staleTime: 0, // a escolha vale pelos cadastros que a pessoa VIU: reabrir relê
    queryFn: async (): Promise<CandidatoConversa[]> => {
      // compra mais recente primeiro (a ordem do banco); cliente_id desempata para a página ser estável
      return lerCandidatos(await fetchAllPages(
        (de, ate) => supabase.rpc('get_whatsapp_conversa_candidatos', { p_conversa: conversaId })
          .order('ultima_compra', { ascending: false, nullsFirst: false })
          .order('nome', { ascending: true, nullsFirst: false })
          .order('cliente_id', { ascending: true })
          .range(de, ate),
        'get_whatsapp_conversa_candidatos/conversa',
      ));
    },
  });
}

/** Outras conversas do mesmo celular sem o mesmo cliente (o motor barra as duas). Só faz sentido com cliente escolhido. */
export function useOutrasConversasDoNumero(conversaId: string, clienteId: string | null) {
  return useQuery({
    queryKey: ['whatsapp', 'linha', conversaId, clienteId],
    enabled: clienteId !== null,
    staleTime: 0, // muda pela escolha feita na OUTRA conversa
    queryFn: async (): Promise<OutraConversa[]> => {
      return lerOutrasConversas(await fetchAllPages(
        (de, ate) => supabase.rpc('get_whatsapp_conversa_linha', { p_conversa: conversaId })
          .order('conversa_id', { ascending: true })
          .range(de, ate),
        'get_whatsapp_conversa_linha/conversa',
      ));
    },
  });
}

/** Escolhe o cliente da conversa. `esperado` é o cliente que a tela mostrava: se mudou no meio, o banco recusa. */
export function useVincularCliente(conversaId: string) {
  const qc = useQueryClient();
  return useMutation({
    retry: false,
    mutationFn: async (p: { cliente: string; esperado: string | null; vistos: string[] }) => {
      const { data, error } = await supabase.rpc('whatsapp_conversa_vincular', {
        p_conversa: conversaId,
        p_cliente: p.cliente,
        // o tipo gerado não marca parâmetro que aceita NULL; o banco aceita (conversa ainda sem cliente)
        p_cliente_esperado: p.esperado as string,
        p_candidatos_vistos: p.vistos, // cadastro que entrou depois disto: o banco recusa (WV004)
      });
      if (error) throw error;
      return data;
    },
    // também no erro: "mudou enquanto a tela estava aberta" só se resolve relendo
    onSettled: () => Promise.all([
      qc.invalidateQueries({ queryKey: ['whatsapp', 'conversations'] }),
      qc.invalidateQueries({ queryKey: chave(conversaId) }),
      qc.invalidateQueries({ queryKey: ['whatsapp', 'linha'] }),
    ]),
  });
}
