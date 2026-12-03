// /credito/alerta/abrir/:lote — destino do push "título vencido há mais de 60 dias" (alerta Omie, opção A).
// Ao montar, grava a ABERTURA no ledger (sensor: emitido → aberto → desfecho) em nome de quem clicou — o
// servidor recusa quem não é destinatário daquele lote. Na lente "Ver como" não grava (inspeção não conta).
// Mostra os clientes do lote; o pedido segue no Omie: o aviso é para segurar o faturamento até regularizar.
import { useEffect, useState } from 'react';
import { Link, useParams } from 'react-router-dom';
import { AlertTriangle, ShieldAlert } from 'lucide-react';
import { Card, CardContent } from '@/components/ui/card';
import { PageSkeleton } from '@/components/ui/page-skeleton';
import { EmptyState } from '@/components/EmptyState';
import { useImpersonation } from '@/contexts/ImpersonationContext';
import { track } from '@/lib/analytics';
import { brl } from '@/lib/credito/fila';
import type { ClienteAlerta } from '@/lib/credito/alertaOmie';
import { abrirAlertaOmie } from '@/lib/credito/useAlertaOmie';

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

type Estado =
  | { tipo: 'carregando' }
  | { tipo: 'ok'; clientes: ClienteAlerta[] }
  | { tipo: 'erro' }
  | { tipo: 'lente' }
  | { tipo: 'invalido' };

export default function CreditoAlertaAbrir() {
  const { lote } = useParams<{ lote: string }>();
  const { isImpersonating } = useImpersonation();
  const valido = !!lote && UUID.test(lote);
  const [estado, setEstado] = useState<Estado>(
    !valido ? { tipo: 'invalido' } : isImpersonating ? { tipo: 'lente' } : { tipo: 'carregando' },
  );

  useEffect(() => {
    if (!valido || isImpersonating || !lote) return;
    let vivo = true;
    abrirAlertaOmie(lote).then(
      (clientes) => {
        track('credito.alerta_omie_aberto', { clientes: clientes.length });
        if (vivo) setEstado({ tipo: 'ok', clientes });
      },
      () => { if (vivo) setEstado({ tipo: 'erro' }); },
    );
    return () => { vivo = false; };
    // Uma vez por montagem: a abertura é gravada uma vez por lote.
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, []);

  if (estado.tipo === 'carregando') return <PageSkeleton variant="list" />;

  return (
    <div className="mx-auto max-w-3xl space-y-4 p-4">
      <div>
        <h1 className="font-display text-2xl">Crédito: título vencido há mais de 60 dias</h1>
        <p className="text-sm text-muted-foreground">
          Estes clientes têm pedido aberto no Omie e título vencido há mais de 60 dias. O sistema não bloqueia o
          pedido: segure o faturamento até o cliente regularizar, ou fale com o financeiro.
        </p>
      </div>
      {estado.tipo === 'invalido' && (
        <EmptyState tone="operational" icon={AlertTriangle} title="Link inválido" description="Abra o aviso pela notificação." />
      )}
      {estado.tipo === 'lente' && (
        <Card><CardContent className="p-4 text-sm text-muted-foreground">
          Na lente “Ver como” a abertura não é registrada nem a lista é carregada.
        </CardContent></Card>
      )}
      {estado.tipo === 'erro' && (
        <Card><CardContent className="p-4 text-sm text-status-error">
          Não consegui abrir este aviso. Ele pode ser de outra pessoa ou já não existir.
        </CardContent></Card>
      )}
      {estado.tipo === 'ok' && (estado.clientes.length === 0
        ? <EmptyState tone="operational" icon={ShieldAlert} title="Nada pendente" description="Os pedidos deste aviso já saíram da lista." />
        : estado.clientes.map((c) => (
          <Card key={c.grupo_user_id}>
            <CardContent className="space-y-1 p-4">
              <div className="flex flex-wrap items-center justify-between gap-2">
                <Link to={`/admin/customers/${c.grupo_user_id}/360`} className="font-medium underline-offset-4 hover:underline">
                  {c.nome ?? 'Cliente'}
                </Link>
                {c.episodio_aberto === false && <span className="text-xs text-status-success">regularizado</span>}
              </div>
              {c.atual === false && (
                <p className="text-xs text-muted-foreground">
                  Valores do dia do aviso: a carteira deste cliente mudou de vendedor depois.
                </p>
              )}
              <div className="grid grid-cols-2 gap-x-4 text-sm sm:grid-cols-3">
                <div><span className="text-muted-foreground">Pedidos abertos</span> {c.pvs ?? '—'}</div>
                <div><span className="text-muted-foreground">Em pedidos</span> {brl(c.valor_brl)}</div>
                <div><span className="text-muted-foreground">Vencido</span> {brl(c.vencido_brl)}</div>
              </div>
            </CardContent>
          </Card>
        )))}
    </div>
  );
}
