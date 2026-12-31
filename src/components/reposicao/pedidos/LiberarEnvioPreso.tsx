import { useMutation } from '@tanstack/react-query';
import { supabase } from '@/integrations/supabase/client';
import { mensagemDoErroEdge } from '@/lib/invoke-function';
import { track } from '@/lib/analytics';
import { Button } from '@/components/ui/button';
import { toast } from 'sonner';
import { Loader2, Unlock } from 'lucide-react';
import { MINUTOS_ENVIO_PRESO } from './shared';

/**
 * Pedido parado em "Enviando…": o cron do watchdog libera sozinho em minutos; este botão é a saída se ele falhar.
 * Chama o MESMO watchdog da edge, com prazo maior. O corte é o relógio do servidor, e o pedido vai para conferência
 * (`indeterminado_requer_conciliacao`), nunca de volta para a fila: ninguém sabe se a fábrica recebeu.
 */
export function LiberarEnvioPreso({ pedidoId, onLiberado }: { pedidoId: number; onLiberado: () => void }) {
  const mutation = useMutation({
    mutationFn: async () => {
      const { data, error } = await supabase.functions.invoke('enviar-pedido-portal-sayerlack', {
        body: { watchdog: true, minutos: MINUTOS_ENVIO_PRESO },
      });
      if (error) throw new Error((await mensagemDoErroEdge(error)) ?? 'sem resposta do servidor');
      if (data?.erro) throw new Error(String(data.erro));
      // A varredura é de todos os presos: quem diz se ESTE saiu é a linha dele.
      const { data: linha, error: erroLeitura } = await supabase
        .from('pedido_compra_sugerido')
        .select('status_envio_portal')
        .eq('id', pedidoId)
        .single();
      if (erroLeitura) throw new Error('não consegui reler o pedido. Reabra e confira');
      return linha.status_envio_portal;
    },
    onSuccess: (estado) => {
      if (estado === 'enviando_portal') {
        toast.warning(`Pedido #${pedidoId} continua em envio: o robô mexeu nele há menos de ${MINUTOS_ENVIO_PRESO} minutos. Tente mais tarde.`);
        return;
      }
      track('reposicao.portal_envio_preso_liberado', { pedido_id: pedidoId, estado });
      if (estado === 'indeterminado_requer_conciliacao') {
        toast.success(`Pedido #${pedidoId} liberado para conferência. Veja no portal se a fábrica recebeu antes de decidir.`);
      } else {
        toast.info(`O envio do pedido #${pedidoId} terminou enquanto isso. Reabra para ver o resultado.`);
      }
      onLiberado();
    },
    onError: (e: Error) => toast.error(`Pedido não liberado: ${e.message}`),
  });

  return (
    <Button variant="outline" onClick={() => mutation.mutate()} disabled={mutation.isPending}>
      {mutation.isPending ? <Loader2 className="w-4 h-4 mr-1 animate-spin" /> : <Unlock className="w-4 h-4 mr-1" />}
      Liberar para conferência
    </Button>
  );
}
