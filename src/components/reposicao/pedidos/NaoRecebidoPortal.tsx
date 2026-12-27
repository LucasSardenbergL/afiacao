// "A fábrica não recebeu": saída do pedido com resultado incerto no portal quando ele NÃO está lá. Quem decide é o banco
// (`reposicao_portal_nao_recebeu`: só master, sem protocolo nem PO, 15 min depois da última gravação do robô).
import { useState } from 'react';
import { useMutation } from '@tanstack/react-query';
import { Ban, Loader2 } from 'lucide-react';
import { toast } from 'sonner';
import { supabase } from '@/integrations/supabase/client';
import { Button } from '@/components/ui/button';
import { Label } from '@/components/ui/label';
import { Textarea } from '@/components/ui/textarea';
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from '@/components/ui/dialog';
import { track } from '@/lib/analytics';

const MIN_JUSTIFICATIVA = 10;

/** Só `status: 'ok'` é cancelado. Recusa do banco e resposta sem contrato viram erro na tela. */
function exigirOk(data: unknown): void {
  const d = data && typeof data === 'object' ? (data as { status?: unknown; error?: unknown }) : {};
  if (d.status === 'ok') return;
  throw new Error(typeof d.error === 'string' ? d.error : 'resposta sem confirmação: reabra o pedido e confira');
}

export function NaoRecebidoPortal({ pedidoId, estadoVisto, onCancelado }: { pedidoId: number; estadoVisto: string; onCancelado: () => void }) {
  const [open, setOpen] = useState(false);
  const [texto, setTexto] = useState('');
  const mutation = useMutation({
    mutationFn: async () => {
      const { data, error } = await supabase.rpc('reposicao_portal_nao_recebeu', {
        p_pedido_id: pedidoId,
        p_estado_visto: estadoVisto,
        p_justificativa: texto.trim(),
      });
      if (error) throw error;
      exigirOk(data);
    },
    onSuccess: () => {
      track('reposicao.portal_nao_recebeu', { pedido_id: pedidoId });
      toast.success(`Pedido #${pedidoId} cancelado. Ele não segura mais a compra do item.`);
      setOpen(false);
      setTexto('');
      onCancelado();
    },
    onError: (e: Error) => toast.error(`Pedido não cancelado: ${e.message}`),
  });

  return (
    <>
      <Button variant="outline" onClick={() => setOpen(true)}>
        <Ban className="w-4 h-4 mr-1" />
        A fábrica não recebeu
      </Button>
      <Dialog
        open={open}
        onOpenChange={(o) => {
          if (mutation.isPending) return;
          setOpen(o);
          if (!o) setTexto('');
        }}
      >
        <DialogContent>
          <DialogHeader>
            <DialogTitle>A fábrica não recebeu o pedido #{pedidoId}?</DialogTitle>
            <DialogDescription>
              Procure o pedido no portal Sayerlack antes de confirmar. Se ele estiver lá, a compra virá em dobro.
              Confirmar cancela este pedido e libera o item para compra nova. Não dá para desfazer.
            </DialogDescription>
          </DialogHeader>
          <div className="space-y-2">
            <Label htmlFor="nao-recebido-justificativa">Como você conferiu</Label>
            <Textarea
              id="nao-recebido-justificativa"
              placeholder="Ex.: olhei a lista de pedidos do portal de hoje e ele não aparece"
              value={texto}
              onChange={(e) => setTexto(e.target.value)}
            />
          </div>
          <DialogFooter>
            <Button variant="outline" onClick={() => setOpen(false)} disabled={mutation.isPending}>Voltar</Button>
            <Button
              variant="destructive"
              onClick={() => mutation.mutate()}
              disabled={mutation.isPending || texto.trim().length < MIN_JUSTIFICATIVA}
            >
              {mutation.isPending && <Loader2 className="w-4 h-4 mr-1 animate-spin" />}
              Cancelar o pedido
            </Button>
          </DialogFooter>
        </DialogContent>
      </Dialog>
    </>
  );
}
