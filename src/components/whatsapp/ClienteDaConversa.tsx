import { useState } from 'react';
import { toast } from 'sonner';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Skeleton } from '@/components/ui/skeleton';
import {
  Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle,
} from '@/components/ui/dialog';
import { useImpersonation } from '@/contexts/ImpersonationContext';
import { track } from '@/lib/analytics';
import { mensagemDeErroVinculo, textoOutraConversa } from '@/lib/whatsapp/cliente-da-conversa';
import { useCandidatosDaConversa, useOutrasConversasDoNumero, useVincularCliente } from '@/queries/useWhatsappClienteDaConversa';

/** Faixa no topo da conversa: diz se há cliente ligado e deixa a vendedora escolher ou corrigir. */
export function ClienteDaConversa({ conversaId, clienteId, onAbrirConversa }: {
  conversaId: string; clienteId: string | null; onAbrirConversa: (id: string) => void;
}) {
  const [aberto, setAberto] = useState(false);
  const { isImpersonating } = useImpersonation();
  return (
    <div className="px-4 py-2 border-b space-y-2 text-sm">
      <div className="flex items-center justify-between gap-2">
        <span className={clienteId ? 'text-muted-foreground' : 'text-status-warning'}>
          {clienteId ? 'Conversa ligada a um cliente' : 'Sem cliente: a proposta não sai até você escolher'}
        </span>
        <Button variant="outline" size="sm" disabled={isImpersonating} onClick={() => setAberto(true)}>
          {clienteId ? 'Ver ou trocar cliente' : 'Escolher cliente'}
        </Button>
      </div>
      <AvisoOutraConversa conversaId={conversaId} clienteId={clienteId} onAbrirConversa={onAbrirConversa} />
      {aberto && <EscolhaDialog conversaId={conversaId} clienteId={clienteId} onFechar={() => setAberto(false)} />}
    </div>
  );
}

function AvisoOutraConversa({ conversaId, clienteId, onAbrirConversa }: {
  conversaId: string; clienteId: string | null; onAbrirConversa: (id: string) => void;
}) {
  const q = useOutrasConversasDoNumero(conversaId, clienteId);
  const { isImpersonating } = useImpersonation();
  if (clienteId === null) return null;
  // falha de leitura não é "está tudo certo"
  if (q.isError) {
    return (
      <div className="text-status-error" role="alert">
        Não consegui conferir se este celular tem outra conversa com outro cliente.{' '}
        <Button variant="link" size="sm" onClick={() => void q.refetch()}>Tentar de novo</Button>
      </div>
    );
  }
  return (q.data ?? []).map((o) => (
    <div key={o.conversaId} className="flex items-center justify-between gap-2 text-status-warning" role="status">
      <span>{textoOutraConversa(o.situacao, isImpersonating)}</span>
      <Button variant="outline" size="sm" onClick={() => {
        track('whatsapp.outra_conversa_aberta', { situacao: o.situacao });
        onAbrirConversa(o.conversaId);
      }}>
        Abrir a outra conversa
      </Button>
    </div>
  ));
}

function EscolhaDialog({ conversaId, clienteId, onFechar }: {
  conversaId: string; clienteId: string | null; onFechar: () => void;
}) {
  const q = useCandidatosDaConversa(conversaId, true);
  const vincular = useVincularCliente(conversaId);
  const [escolhido, setEscolhido] = useState<string | null>(null);
  // com a releitura em curso ou falha, a lista da tela pode ser a de antes: não se confirma sobre ela
  const lista = q.isSuccess && !q.isFetching ? q.data : null;
  const valido = lista?.some((c) => c.clienteId === escolhido && c.podeEscolher) ?? false;

  const confirmar = () => {
    if (!escolhido || !valido || !lista) return;
    vincular.mutate({ cliente: escolhido, esperado: clienteId, vistos: lista.map((c) => c.clienteId) }, {
      onSuccess: (r) => {
        track('whatsapp.cliente_escolhido', { troca: clienteId !== null && clienteId !== escolhido, cadastros: lista.length });
        toast.success(r === 'vinculado_com_aceite'
          ? 'Cliente ligado. O aceite de ofertas que ele mandou já vale.'
          : 'Cliente ligado à conversa.');
        onFechar();
      },
      onError: (e) => { setEscolhido(null); toast.error(mensagemDeErroVinculo(e)); },
    });
  };

  return (
    <Dialog open onOpenChange={(v) => { if (!v && !vincular.isPending) onFechar(); }}>
      <DialogContent>
        <DialogHeader>
          <DialogTitle>De qual cliente é esta conversa?</DialogTitle>
          <DialogDescription>
            Estes cadastros usam este número. Na dúvida, pergunte à pessoa antes de escolher.
          </DialogDescription>
        </DialogHeader>
        {q.isError ? (
          <div className="text-sm text-status-error" role="alert">
            Não consegui buscar os cadastros.{' '}
            <Button variant="link" size="sm" onClick={() => void q.refetch()}>Tentar de novo</Button>
          </div>
        ) : !lista ? (
          <div className="space-y-2" data-testid="carregando-cadastros"><Skeleton className="h-14" /><Skeleton className="h-14" /></div>
        ) : lista.length === 0 ? (
          <p className="text-sm text-muted-foreground">
            Nenhum cadastro tem este número. Atualize o telefone do cliente e abra esta tela de novo.
          </p>
        ) : (
          <div role="radiogroup" aria-label="Cadastros com este número" className="space-y-2 max-h-80 overflow-y-auto">
            {lista.map((c) => (
              <button
                key={c.clienteId} type="button" role="radio" aria-checked={escolhido === c.clienteId}
                disabled={!c.podeEscolher || vincular.isPending} onClick={() => setEscolhido(c.clienteId)}
                className={`w-full text-left rounded-md border p-3 disabled:opacity-60 ${escolhido === c.clienteId ? 'border-primary bg-muted' : 'hover:bg-muted'}`}
              >
                <div className="flex items-center gap-2 text-sm font-medium">
                  <span className="truncate">{c.podeEscolher ? c.nome ?? 'Cadastro sem nome' : 'Cliente de outra carteira'}</span>
                  {c.atual && <Badge variant="secondary">atual</Badge>}
                </div>
                <div className="text-xs text-muted-foreground">
                  {c.podeEscolher
                    ? [c.documento, c.ultimaCompra ? `última compra ${c.ultimaCompra}` : 'sem compra registrada'].filter(Boolean).join(' · ')
                    : 'Peça à gestão para ligar esta conversa'}
                </div>
              </button>
            ))}
          </div>
        )}
        <DialogFooter>
          <Button variant="outline" onClick={onFechar} disabled={vincular.isPending}>Cancelar</Button>
          <Button onClick={confirmar} disabled={!valido || vincular.isPending}>
            {vincular.isPending ? 'Ligando…' : 'Confirmar cliente'}
          </Button>
        </DialogFooter>
      </DialogContent>
    </Dialog>
  );
}
