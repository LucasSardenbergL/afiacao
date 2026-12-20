// "Resolver" na linha vermelha "Cancelado no portal, mas com pedido de compra no Omie" (P0 da revisão 2026-12-19).
// Só master vê (o banco revalida). Resolver NÃO cancela nada no Omie nem no portal: registra que o alerta foi tratado
// — o fornecedor reabriu, o PC segue vivo, ou ele já foi cancelado no Omie — e tira a linha da tela.
import { useState } from 'react';
import { useQueryClient } from '@tanstack/react-query';
import { toast } from 'sonner';
import { Loader2 } from 'lucide-react';
import { supabase } from '@/integrations/supabase/client';
import { useAuth } from '@/contexts/AuthContext';
import { track } from '@/lib/analytics';
import { Button } from '@/components/ui/button';
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from '@/components/ui/dialog';
import { Textarea } from '@/components/ui/textarea';
import { CHAVE_PAINEL_PORTAL } from './importar-portal';
import { interpretarResolucaoIncidente, justificativaValida, type ResultadoResolucao } from './resolver-incidente-cancelado';

interface Props {
  pedidoId: number;
  incidenteId: number | null;
  protocolo: string;
  omieNumero: string | null;
}

export function ResolverIncidenteCancelado({ pedidoId, incidenteId, protocolo, omieNumero }: Props) {
  // Escrita: identidade REAL (useAuth), nunca a da lente "Ver como".
  const { isMaster } = useAuth();
  const queryClient = useQueryClient();
  const [aberto, setAberto] = useState(false);
  const [justificativa, setJustificativa] = useState('');
  const [enviando, setEnviando] = useState(false);
  const [resultado, setResultado] = useState<ResultadoResolucao | null>(null);

  if (!isMaster || incidenteId == null) return null;

  const resolver = async () => {
    setEnviando(true);
    setResultado(null);
    let r: ResultadoResolucao;
    try {
      const { data, error } = await supabase.rpc('sayerlack_resolver_incidente_cancelado_com_po', {
        p_incidente_id: incidenteId,
        p_justificativa: justificativa.trim(),
      });
      r = interpretarResolucaoIncidente(data, error);
    } catch {
      r = interpretarResolucaoIncidente(null, { message: 'sem resposta do servidor' });
    }
    setEnviando(false);
    setResultado(r);
    track('reposicao.resolver_cancelado_com_po', { pedido_id: pedidoId, desfecho: r.desfecho });
    if (r.desfecho === 'resolvido' || r.desfecho === 'ja_resolvido') {
      void queryClient.invalidateQueries({ queryKey: [...CHAVE_PAINEL_PORTAL] });
      toast.success(r.mensagem);
      setAberto(false);
      setJustificativa('');
    }
  };

  return (
    <>
      <Button variant="outline" size="sm" onClick={() => { setResultado(null); setAberto(true); }}>
        Resolver
      </Button>
      <Dialog open={aberto} onOpenChange={(v) => { if (!enviando) setAberto(v); }}>
        <DialogContent>
          <DialogHeader>
            <DialogTitle>Resolver alerta do pedido #{pedidoId}</DialogTitle>
            <DialogDescription>
              O portal mostra o protocolo {protocolo} cancelado
              {omieNumero ? `, mas o pedido de compra ${omieNumero} segue no Omie` : ', mas há pedido de compra no Omie'}.
              Resolver só registra que o alerta foi tratado e tira a linha da tela — não cancela nada no Omie nem no
              portal. Se a mercadoria não vai chegar, cancele o pedido de compra no Omie antes.
            </DialogDescription>
          </DialogHeader>
          <Textarea
            value={justificativa}
            onChange={(e) => setJustificativa(e.target.value)}
            placeholder="O que aconteceu: fornecedor reabriu, PC já cancelado no Omie, mercadoria vai chegar… (mín. 10 caracteres)"
            maxLength={1000}
            disabled={enviando}
          />
          {resultado && resultado.desfecho !== 'resolvido' && resultado.desfecho !== 'ja_resolvido' && (
            <p className={resultado.desfecho === 'recusado' ? 'text-sm text-status-warning' : 'text-sm text-status-error'}>
              {resultado.mensagem}
            </p>
          )}
          <DialogFooter>
            <Button variant="ghost" onClick={() => setAberto(false)} disabled={enviando}>Voltar</Button>
            <Button onClick={resolver} disabled={!justificativaValida(justificativa) || enviando}>
              {enviando && <Loader2 className="mr-2 h-4 w-4 animate-spin" />}
              Resolver alerta
            </Button>
          </DialogFooter>
        </DialogContent>
      </Dialog>
    </>
  );
}
