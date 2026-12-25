import { useEffect, useState } from 'react';
import { useMutation, useQueryClient } from '@tanstack/react-query';
import { rejeitarPedidos } from './rejeitar-pedido';
import { useAuth } from '@/contexts/AuthContext';
import { AvisoSoMaster } from '@/components/reposicao/AvisoSoMaster';
import { usePodeEscreverCompras } from '@/components/reposicao/escrita-compras';
import { Button } from '@/components/ui/button';
import { Dialog, DialogContent, DialogFooter, DialogHeader, DialogTitle } from '@/components/ui/dialog';
import { Textarea } from '@/components/ui/textarea';
import { Loader2 } from 'lucide-react';
import { toast } from 'sonner';
import { PedidoSugerido } from './types';

export function CancelarModal({
  pedido,
  open,
  onOpenChange,
  onCancelado,
}: {
  pedido: PedidoSugerido | null;
  open: boolean;
  onOpenChange: (v: boolean) => void;
  /** Chamado SÓ no cancelamento efetivo (não no fechar/desistir) — quem abriu o modal de uma
   *  superfície que mostra o pedido pode se fechar junto. Opcional: os chamadores antigos seguem iguais. */
  onCancelado?: () => void;
}) {
  const { user } = useAuth();
  const podeEscrever = usePodeEscreverCompras();
  const queryClient = useQueryClient();
  const [justificativa, setJustificativa] = useState('');

  useEffect(() => {
    if (!open) setJustificativa('');
  }, [open]);

  const cancelarMutation = useMutation({
    mutationFn: async () => {
      if (!pedido) return;
      // Mesma fronteira do Cockpit (M-02). A RPC devolve `{error}` no jsonb SEM erro de transporte
      // quando recusa (ex.: já disparado) — ler só `error` do PostgREST mostrava "Pedido cancelado"
      // sobre uma compra que seguiu (Codex P1).
      const r = await rejeitarPedidos([pedido], {
        usuario: user?.email ?? 'sistema',
        justificativa: justificativa.trim(),
        // Em falha_envio só cancela o que já foi recomprado (o helper confere no banco antes).
        via: pedido.status === 'falha_envio' ? 'falha_recomprada' : 'individual',
      });
      const motivo = r.falhas[0]?.motivo ?? r.pulados[0]?.motivo;
      if (motivo) throw new Error(motivo);
    },
    onSuccess: () => {
      toast.success('Pedido cancelado');
      queryClient.invalidateQueries({ queryKey: ['pedidos-ciclo'] });
      onOpenChange(false);
      onCancelado?.();
    },
    onError: (e: Error) => {
      toast.error(`Erro ao cancelar: ${e.message}`);
    },
  });

  return (
    <Dialog open={open} onOpenChange={onOpenChange}>
      <DialogContent>
        <DialogHeader>
          <DialogTitle>Cancelar pedido #{pedido?.id}</DialogTitle>
        </DialogHeader>
        <div className="space-y-2">
          <label className="text-sm font-medium">Justificativa <span className="text-destructive">*</span></label>
          <Textarea
            value={justificativa}
            onChange={(e) => setJustificativa(e.target.value)}
            placeholder="Explique o motivo do cancelamento..."
            rows={4}
          />
        </div>
        {!podeEscrever && <AvisoSoMaster />}
        <DialogFooter>
          <Button variant="outline" onClick={() => onOpenChange(false)}>Voltar</Button>
          <Button
            variant="destructive"
            disabled={!podeEscrever || !justificativa.trim() || cancelarMutation.isPending}
            onClick={() => cancelarMutation.mutate()}
          >
            {cancelarMutation.isPending && <Loader2 className="w-4 h-4 mr-1 animate-spin" />}
            Confirmar cancelamento
          </Button>
        </DialogFooter>
      </DialogContent>
    </Dialog>
  );
}
