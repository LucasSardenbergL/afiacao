import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query';
import { supabase } from '@/integrations/supabase/client';
import { lerCandidatos, type CandidatoConversa } from '@/lib/whatsapp/cliente-da-conversa';

const chave = (conversaId: string) => ['whatsapp', 'candidatos', conversaId];

/** Cadastros que usam o número da conversa. Só busca com o diálogo aberto (a leitura varre o cadastro inteiro). */
export function useCandidatosDaConversa(conversaId: string, aberto: boolean) {
  return useQuery({
    queryKey: chave(conversaId),
    enabled: aberto,
    staleTime: 0, // a escolha vale pelos cadastros que a pessoa VIU: reabrir relê
    queryFn: async (): Promise<CandidatoConversa[]> => {
      const { data, error } = await supabase.rpc('get_whatsapp_conversa_candidatos', { p_conversa: conversaId });
      if (error) throw new Error(error.message);
      return lerCandidatos(data);
    },
  });
}

/** Escolhe o cliente da conversa. `esperado` é o cliente que a tela mostrava: se mudou no meio, o banco recusa. */
export function useVincularCliente(conversaId: string) {
  const qc = useQueryClient();
  return useMutation({
    retry: false,
    mutationFn: async (p: { cliente: string; esperado: string | null }) => {
      const { data, error } = await supabase.rpc('whatsapp_conversa_vincular', {
        p_conversa: conversaId,
        p_cliente: p.cliente,
        // o tipo gerado não marca parâmetro que aceita NULL; o banco aceita (conversa ainda sem cliente)
        p_cliente_esperado: p.esperado as string,
      });
      if (error) throw error;
      return data;
    },
    // também no erro: "mudou enquanto a tela estava aberta" só se resolve relendo
    onSettled: () => Promise.all([
      qc.invalidateQueries({ queryKey: ['whatsapp', 'conversations'] }),
      qc.invalidateQueries({ queryKey: chave(conversaId) }),
    ]),
  });
}
