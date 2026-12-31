import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query';
import { format } from 'date-fns';
import { Check, Copy, MessageSquareWarning } from 'lucide-react';
import { toast } from 'sonner';
import { Button } from '@/components/ui/button';
import { Card, CardContent, CardHeader, CardTitle } from '@/components/ui/card';
import { AvisoLeituraFalhou } from '@/components/leitura/AvisoLeituraFalhou';
import { useAuth } from '@/contexts/AuthContext';
import { estadoDeLeitura, naoConsegui } from '@/lib/leitura/estado-de-leitura';
import { track } from '@/lib/analytics';
import { logger } from '@/lib/logger';
import { EMPRESA, formatBRL } from './shared';
import {
  lerPedidosSemAviso,
  marcarFornecedorAvisado,
  mensagemParaFornecedor,
  type PedidoSemAviso,
} from './avisar-fornecedor';

async function copiarMensagem(p: PedidoSemAviso) {
  try {
    await navigator.clipboard.writeText(mensagemParaFornecedor(p));
    track('reposicao.fornecedor_aviso_copiar', { pedido_id: p.id });
    toast.success('Mensagem copiada. Depois de enviar, clique em "Já avisei".');
  } catch {
    toast.error('Não consegui copiar a mensagem. Tente de novo.');
  }
}

/** Pedidos que já existem no Omie e que o fornecedor ainda não recebeu. Some quando não há nenhum. */
export function AvisarFornecedorCard({ podeEscrever }: { podeEscrever: boolean }) {
  const { user } = useAuth();
  const queryClient = useQueryClient();
  // Sob o prefixo 'pedidos-ciclo': aprovar/disparar e o Realtime de pedido já recarregam este card.
  const { data: pedidos, status, fetchStatus } = useQuery({
    queryKey: ['pedidos-ciclo', 'sem-aviso', EMPRESA],
    queryFn: () => lerPedidosSemAviso(EMPRESA),
  });
  const marcar = useMutation({
    mutationFn: (id: number) => marcarFornecedorAvisado(id, user?.email ?? 'sistema'),
    onSuccess: (_r, id) => {
      track('reposicao.fornecedor_aviso_marcar', { pedido_id: id });
      toast.success('Aviso ao fornecedor registrado');
    },
    onError: (e: Error) => {
      logger.error('Erro ao registrar aviso ao fornecedor', { error: e });
      toast.error(`Aviso não registrado: ${e.message}`);
    },
    onSettled: () => queryClient.invalidateQueries({ queryKey: ['pedidos-ciclo', 'sem-aviso'] }),
  });

  const leitura = estadoDeLeitura({ status, fetchStatus });
  if (naoConsegui(leitura) && !pedidos) {
    return <AvisoLeituraFalhou oque="os pedidos que o fornecedor ainda não recebeu" estado={leitura} />;
  }
  if (!pedidos || pedidos.length === 0) return null;

  return (
    <Card className="border-status-warning/40" data-testid="avisar-fornecedor">
      <CardHeader className="pb-3">
        <CardTitle className="text-base flex items-center gap-2">
          <MessageSquareWarning className="w-4 h-4 text-status-warning" />
          Fornecedor ainda não avisado ({pedidos.length})
        </CardTitle>
        <p className="text-sm text-muted-foreground">
          O pedido já está no Omie, mas não há registro de envio ao fornecedor. Copie a mensagem, envie e registre.
        </p>
      </CardHeader>
      <CardContent className="divide-y">
        {pedidos.map((p) => (
          <div key={p.id} className="flex flex-wrap items-center justify-between gap-2 py-2 first:pt-0 last:pb-0">
            <div className="min-w-0">
              <div className="font-medium">{p.fornecedor_nome ?? 'Fornecedor sem nome'}</div>
              <div className="text-xs text-muted-foreground tabular-nums">
                {[
                  p.omie_pedido_compra_numero && `PO ${p.omie_pedido_compra_numero}`,
                  p.valor_total == null ? 'sem valor' : formatBRL(p.valor_total),
                  p.condicao_pagamento_descricao,
                  p.aprovado_em && `aprovado em ${format(new Date(p.aprovado_em), 'dd/MM HH:mm')}`,
                ].filter(Boolean).join(' · ')}
              </div>
            </div>
            <div className="flex gap-1">
              <Button size="sm" variant="outline" onClick={() => void copiarMensagem(p)}>
                <Copy className="w-4 h-4 mr-1" />Copiar mensagem
              </Button>
              {podeEscrever && (
                <Button size="sm" onClick={() => marcar.mutate(p.id)} disabled={marcar.isPending}>
                  <Check className="w-4 h-4 mr-1" />Já avisei
                </Button>
              )}
            </div>
          </div>
        ))}
      </CardContent>
    </Card>
  );
}
