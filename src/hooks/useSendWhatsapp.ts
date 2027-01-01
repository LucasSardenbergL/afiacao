import { useMutation, useQueryClient } from '@tanstack/react-query';
import { supabase } from '@/integrations/supabase/client';
import { toast } from 'sonner';
import { montarMensagemOtimista } from '@/lib/whatsapp/thread-cache';
import { iniciarEnvio, marcarEnvio, removerEnvio } from '@/lib/whatsapp/envio-pendente';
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
  telefone_incoerente: 'O telefone desta conversa está inconsistente. Nada foi enviado.',
};

export function useSendWhatsapp(conversationId: string | undefined) {
  const qc = useQueryClient();
  const threadKey = ['whatsapp', 'thread', conversationId] as const;
  return useMutation({
    mutationFn: async (text: string) => {
      if (!conversationId) throw new ErroEnvioWhatsapp('', true);
      const { data, error } = await supabase.functions.invoke('whatsapp-send', {
        body: { conversationId, text, chave: iniciarEnvio(conversationId, text) },
      });
      if (error) throw await erroDaEdge(error);
      // 2xx sem o ok da edge não prova nada (proxy, corpo cortado)
      if ((data as { ok?: boolean } | null)?.ok !== true) throw new ErroEnvioWhatsapp('', false);
      return data;
    },
    // Optimistic: a mensagem aparece na thread NO CLIQUE — antes ela só
    // surgia após edge (whatsapp-send → 360dialog, 1-3s+) + invalidate +
    // refetch, parecendo que o envio não funcionou (anti-padrão de chat).
    onMutate: async (text: string) => {
      if (!conversationId) return { otimistaId: null as string | null, chave: null as string | null };
      // Antes de qualquer espera: se a página morrer no meio, a chave desta intenção já está guardada.
      const chave = iniciarEnvio(conversationId, text);
      await qc.cancelQueries({ queryKey: threadKey });
      const otimista = montarMensagemOtimista(conversationId, text, new Date().toISOString());
      qc.setQueryData<WaMessage[]>(threadKey, (old) => (old ? [...old, otimista] : [otimista]));
      return { otimistaId: otimista.id as string | null, chave: chave as string | null };
    },
    // Rollback CIRÚRGICO por id (NUNCA snapshot-restore): o cache da thread é
    // alimentado por realtime — restaurar um snapshot apagaria mensagens
    // INBOUND do cliente chegadas durante o send, e com 2 envios em voo
    // ressuscitaria a otimista do envio anterior (revisão adversarial).
    onError: (e: Error, _text, ctx) => {
      if (ctx?.otimistaId) {
        qc.setQueryData<WaMessage[]>(threadKey, (old) =>
          old ? old.filter((m) => m.id !== ctx.otimistaId) : old,
        );
      }
      const erro = e instanceof ErroEnvioWhatsapp ? e : new ErroEnvioWhatsapp('', false);
      if (erro.nadaEnviado) {
        if (ctx?.chave) removerEnvio(ctx.chave);
        toast.error(MENSAGENS[erro.codigo] ?? 'Falha ao enviar. Nada foi enviado ao cliente.');
        return;
      }
      // Pode ter saído: a intenção fica guardada com a chave, e o aviso fica na conversa (EnviosSemConfirmacao).
      const incerto = erro.codigo === 'send_incerto' || erro.codigo === 'texto_em_duvida';
      if (ctx?.chave) marcarEnvio(ctx.chave, incerto ? 'incerto' : 'sem_resposta');
      toast.warning('Não sabemos se a mensagem chegou ao cliente. Veja o aviso na conversa.');
      qc.invalidateQueries({ queryKey: threadKey });
    },
    onSuccess: (data, _text, ctx) => {
      if (ctx?.chave) removerEnvio(ctx.chave);
      // A edge envia ao cliente ANTES de persistir e responde persisted:false
      // se só a persistência falhou — nesse caso NÃO invalidar (o refetch
      // apagaria a otimista e a vendedora re-enviaria → cliente recebe 2×).
      if ((data as { persisted?: boolean })?.persisted === false) {
        toast.warning('Mensagem enviada ao cliente, mas não registrada no histórico.');
        return;
      }
      // Reconciliação: o realtime já costuma trocar a otimista pela mensagem
      // real (append no cache); o invalidate é a rede pra qualquer divergência.
      qc.invalidateQueries({ queryKey: threadKey });
    },
  });
}
