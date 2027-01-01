import { useMutation, useQueryClient } from '@tanstack/react-query';
import { supabase } from '@/integrations/supabase/client';
import { toast } from 'sonner';
import { montarMensagemOtimista } from '@/lib/whatsapp/thread-cache';
import { guardarNaoEnviado, iniciarEnvio, marcarEnvio, removerEnvio } from '@/lib/whatsapp/envio-pendente';
import { useAuth } from '@/contexts/AuthContext';
import type { WaMessage } from '@/queries/useWhatsappInbox';

/** `nadaEnviado` só é true quando a edge PROVA que a mensagem não saiu; ausente ou ilegível é dúvida. */
export class ErroEnvioWhatsapp extends Error {
  constructor(readonly codigo: string, readonly nadaEnviado: boolean) {
    super(codigo);
    this.name = 'ErroEnvioWhatsapp';
  }
}

/** Lê o corpo JSON quando a edge responde não-2xx (o invoke devolve a Response em `context`). */
async function erroDaEdge(error: unknown): Promise<ErroEnvioWhatsapp> {
  const ctx = (error as { context?: { json?: () => Promise<unknown> } })?.context;
  if (typeof ctx?.json === 'function') {
    try {
      const body = (await ctx.json()) as { error?: unknown; nada_enviado?: unknown } | null;
      if (typeof body?.error === 'string') return new ErroEnvioWhatsapp(body.error, body.nada_enviado === true);
    } catch { /* corpo não-JSON */ }
  }
  return new ErroEnvioWhatsapp('', false);
}

const MENSAGENS: Record<string, string> = {
  opt_out: 'Este cliente pediu PARAR: não dá para enviar mensagem.',
  window_closed: 'Janela de 24h fechada — precisa de template (PR2).',
  parada_pendente: 'Há mensagem deste cliente ainda não processada, e pode ser um pedido de PARAR. Nada foi enviado.',
  sem_armazenamento: 'O navegador não deixou conferir ou guardar o envio, e esta tentativa não saiu. Se você já tinha enviado este texto, confira com o cliente.',
  telefone_incoerente: 'O telefone desta conversa está inconsistente. Nada foi enviado.',
};

export function useSendWhatsapp(conversationId: string | undefined) {
  const qc = useQueryClient();
  const usuarioId = useAuth().user?.id;
  const threadKey = ['whatsapp', 'thread', conversationId] as const;
  const { mutateAsync } = useMutation({
    mutationFn: async ({ text, chave }: { text: string; chave: string }) => {
      const { data, error } = await supabase.functions.invoke('whatsapp-send', {
        body: { conversationId, text, chave },
      });
      if (error) throw await erroDaEdge(error);
      // 2xx sem o ok da edge não prova nada (proxy, corpo cortado)
      if ((data as { ok?: boolean } | null)?.ok !== true) throw new ErroEnvioWhatsapp('', false);
      return data;
    },
    // Optimistic: a mensagem aparece na thread NO CLIQUE — antes ela só
    // surgia após edge (whatsapp-send → 360dialog, 1-3s+) + invalidate +
    // refetch, parecendo que o envio não funcionou (anti-padrão de chat).
    onMutate: async ({ text }) => {
      if (!conversationId) return { otimistaId: null as string | null };
      await qc.cancelQueries({ queryKey: threadKey });
      const otimista = montarMensagemOtimista(conversationId, text, new Date().toISOString());
      qc.setQueryData<WaMessage[]>(threadKey, (old) => (old ? [...old, otimista] : [otimista]));
      return { otimistaId: otimista.id as string | null };
    },
    // Rollback CIRÚRGICO por id (NUNCA snapshot-restore): o cache da thread é
    // alimentado por realtime — restaurar um snapshot apagaria mensagens
    // INBOUND do cliente chegadas durante o send, e com 2 envios em voo
    // ressuscitaria a otimista do envio anterior (revisão adversarial).
    onError: (e: Error, { chave }, ctx) => {
      if (ctx?.otimistaId) {
        qc.setQueryData<WaMessage[]>(threadKey, (old) =>
          old ? old.filter((m) => m.id !== ctx.otimistaId) : old,
        );
      }
      const erro = e instanceof ErroEnvioWhatsapp ? e : new ErroEnvioWhatsapp('', false);
      if (erro.nadaEnviado) {
        // Aqui, e não no callback do formulário: ele se perde com dois envios seguidos ou ao trocar de conversa.
        marcarEnvio(chave, 'nao_enviado');
        toast.error(MENSAGENS[erro.codigo] ?? 'Falha ao enviar. Nada foi enviado ao cliente.');
        return;
      }
      // Pode ter saído: a intenção fica guardada com a chave, e o aviso fica na conversa (EnviosSemConfirmacao).
      const incerto = erro.codigo === 'send_incerto';
      marcarEnvio(chave, incerto ? 'incerto' : 'sem_resposta');
      toast.warning('Não sabemos se a mensagem chegou ao cliente. Veja o aviso na conversa.');
      qc.invalidateQueries({ queryKey: threadKey });
    },
    onSuccess: (data, { chave }) => {
      const r = data as { persisted?: boolean; duplicado?: boolean };
      // A edge envia ANTES de persistir: sem o registro, o aviso guarda a prova de que saiu (o refetch apaga a otimista).
      if (r.persisted === false) marcarEnvio(chave, 'sem_historico');
      else removerEnvio(chave);
      if (r.persisted === false) toast.warning('Mensagem enviada ao cliente, mas não registrada no histórico.');
      else if (r.duplicado) toast.info('Esta mensagem já tinha saído. Não enviei de novo.');
      // Reconciliação: o realtime já costuma trocar a otimista pela mensagem
      // real (append no cache); o invalidate é a rede pra qualquer divergência.
      qc.invalidateQueries({ queryKey: threadKey });
    },
  });

  /**
   * A chave é escolhida aqui, uma vez só, e segue no pedido e no desfecho: se cada etapa procurasse a sua, o desfecho
   * de um envio poderia cair na chave de outro. Nunca rejeita: o resultado aparece em toast e no aviso da conversa.
   */
  const enviar = async (text: string): Promise<void> => {
    if (!conversationId || !usuarioId) {
      toast.error('Falha ao enviar. Nada foi enviado ao cliente.');
      return;
    }
    const chave = iniciarEnvio(usuarioId, conversationId, text);
    if (!chave) {
      guardarNaoEnviado(usuarioId, conversationId, text);
      toast.error(MENSAGENS.sem_armazenamento);
      return;
    }
    await mutateAsync({ text, chave }).catch(() => undefined);
  };
  return { enviar };
}
