import { Inbox, TriangleAlert } from 'lucide-react';
import { Button } from '@/components/ui/button';
import { EmptyState } from '@/components/EmptyState';
import { PageSkeleton } from '@/components/ui/page-skeleton';
import { AvisosDaFila, FaixaSombra, ForaDaFila } from '@/components/agentePedido/AvisosDaFila';
import { EntradaCartao } from '@/components/agentePedido/EntradaCartao';
import { SemAcessoAFila, useFilaAgentePedido, useRegistrarFilaVista } from '@/hooks/agentePedido/useFilaAgentePedido';
import { useUrlState } from '@/hooks/useUrlState';
import { FILTROS, passaNoFiltro, type FiltroFila } from '@/lib/agentePedido/rotulos';

/** Fila do agente de pedido em modo sombra. SOMENTE LEITURA: nenhuma ação desta tela pode levar ao Omie (F1.8). */
export default function PedidosWhatsapp() {
  const [url, setUrl] = useUrlState({ filtro: 'todos' });
  const filtro: FiltroFila = FILTROS.find((f) => f.valor === url.filtro)?.valor ?? 'todos';
  const { data, error, isPending, isError, refetch, isFetching } = useFilaAgentePedido();
  const semAcesso = error instanceof SemAcessoAFila;
  const fila = semAcesso ? undefined : data;
  useRegistrarFilaVista();

  if (isPending) return <PageSkeleton variant="list" />;
  const cortada = !!fila && fila.total > fila.entradas.length;
  const visiveis = fila?.entradas.filter((e) => passaNoFiltro(e, filtro)) ?? [];

  return (
    <div className="mx-auto max-w-5xl space-y-4 pb-24">
      <h1 className="font-display text-2xl">Pedidos do WhatsApp</h1>
      <FaixaSombra />
      {isError && (
        <div role="alert" className="flex flex-wrap items-center gap-3 rounded-md border border-border px-3 py-2">
          <TriangleAlert className="h-4 w-4 shrink-0 text-status-error" aria-hidden />
          <p className="text-sm">
            {semAcesso
              ? 'Seu acesso não permite ver esta fila.'
              : fila
                ? 'Não consegui atualizar. O que está abaixo pode estar velho.'
                : 'Fila indisponível agora. Isto não quer dizer que não há pedidos.'}
          </p>
          <Button variant="outline" size="sm" disabled={isFetching} onClick={() => void refetch()}>Tentar de novo</Button>
        </div>
      )}
      {fila && (
        <>
          <AvisosDaFila fila={fila} />
          <div role="group" aria-label="Filtrar a fila" className="flex flex-wrap gap-2">
            {FILTROS.map((f) => (
              <Button key={f.valor} size="sm" variant={f.valor === filtro ? 'default' : 'outline'} aria-pressed={f.valor === filtro}
                onClick={() => setUrl({ filtro: f.valor })}>
                {f.rotulo} ({fila.entradas.filter((e) => passaNoFiltro(e, f.valor)).length}{cortada && '+'})
              </Button>
            ))}
          </div>
          {visiveis.length === 0 && isError ? null : visiveis.length === 0 ? (
            <EmptyState
              tone="operational"
              icon={Inbox}
              title={cortada ? `Nada neste filtro entre as ${fila.entradas.length} mostradas` : fila.entradas.length > 0 ? 'Nada neste filtro' : 'Nenhuma mensagem na fila'}
              description={fila.config.ativo ? 'As mensagens dos últimos dois dias aparecem aqui.' : 'O agente está desligado.'}
            />
          ) : (
            <div className="space-y-3">{visiveis.map((e) => <EntradaCartao key={e.id} entrada={e} />)}</div>
          )}
          <ForaDaFila fila={fila} />
        </>
      )}
    </div>
  );
}
