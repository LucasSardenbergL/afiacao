import { Fragment, useState } from 'react';
import { Link } from 'react-router-dom';
import { toast } from 'sonner';
import { ChevronDown, ChevronRight, Copy, ExternalLink } from 'lucide-react';
import { Button } from '@/components/ui/button';
import { Table, TableBody, TableCell, TableHead, TableHeader, TableRow } from '@/components/ui/table';
import { track } from '@/lib/analytics';
import { formatBRL } from './shared';
import { idadeCurta, linkDoPedido, type PainelPortal } from './importar-portal';
import { ResolverIncidenteCancelado } from './ResolverIncidenteCancelado';

type Linha = PainelPortal['canceladoComPo'][number];

const quando = (iso: string | null) =>
  iso ? new Date(iso).toLocaleString('pt-BR', { day: '2-digit', month: '2-digit', hour: '2-digit', minute: '2-digit' }) : '—';

async function copiarPc(numero: string) {
  try {
    await navigator.clipboard.writeText(numero);
    toast.success(`Pedido de compra ${numero} copiado`);
    track('reposicao.portal_cancelado_copiar_pc', {});
  } catch {
    toast.error('Não consegui copiar — selecione o número na linha');
  }
}

/**
 * "Cancelado no portal, mas com pedido de compra no Omie" como tabela compacta (revisão Codex 2026-12-19): a
 * explicação, que antes se repetia em vermelho em cada linha, fica UMA vez em cima; o detalhe de cada linha abre na
 * própria linha. Ações: copiar o número do pedido de compra (para achar no Omie), conferir o pedido no app e resolver
 * o alerta (#4691 — `ResolverIncidenteCancelado`, intacto).
 */
export function CanceladosComPcTabela({ linhas, agora }: { linhas: Linha[]; agora: Date }) {
  const [abertas, setAbertas] = useState<ReadonlySet<number>>(() => new Set());
  const alternar = (id: number) =>
    setAbertas((s) => { const n = new Set(s); if (n.has(id)) n.delete(id); else n.add(id); return n; });

  return (
    <div className="rounded-md border">
      <Table>
        <TableHeader>
          <TableRow>
            <TableHead className="w-8"><span className="sr-only">Detalhe</span></TableHead>
            <TableHead>Protocolo</TableHead>
            <TableHead>Pedido de compra</TableHead>
            <TableHead className="text-right">Valor</TableHead>
            <TableHead>No Omie</TableHead>
            <TableHead className="text-right">Idade</TableHead>
            <TableHead className="text-right">Ações</TableHead>
          </TableRow>
        </TableHeader>
        <TableBody>
          {linhas.map((p) => {
            const aberta = abertas.has(p.pedidoId);
            return (
              <Fragment key={p.pedidoId}>
                <TableRow data-testid="cancelado-com-pc-linha">
                  <TableCell className="py-1">
                    <Button
                      size="icon" variant="ghost" className="h-7 w-7"
                      aria-expanded={aberta}
                      aria-label={`${aberta ? 'Esconder' : 'Ver'} detalhe do pedido ${p.protocolo}`}
                      onClick={() => alternar(p.pedidoId)}
                    >
                      {aberta ? <ChevronDown className="h-3.5 w-3.5" aria-hidden /> : <ChevronRight className="h-3.5 w-3.5" aria-hidden />}
                    </Button>
                  </TableCell>
                  <TableCell className="py-1 font-medium tabular-nums">{p.protocolo}</TableCell>
                  <TableCell className="py-1 tabular-nums">{p.omieNumero ?? '—'}</TableCell>
                  {/* Sem valor da RPC → "—", nunca R$ 0,00. */}
                  <TableCell className="py-1 text-right tabular-nums">{p.valorTotal != null ? formatBRL(p.valorTotal) : '—'}</TableCell>
                  <TableCell className="py-1 text-xs">
                    {p.incidenteId != null ? (
                      <span className="text-status-warning" title="O alerta fecha sozinho quando o pedido de compra aparece encerrado na publicação do Omie.">
                        Encerramento não visto
                      </span>
                    ) : (
                      <span className="text-muted-foreground">Sem alerta aberto</span>
                    )}
                  </TableCell>
                  <TableCell className="py-1 text-right tabular-nums text-xs" title={`Visto cancelado em ${quando(p.situacaoEm)}`}>
                    {idadeCurta(p.situacaoEm, agora)}
                  </TableCell>
                  <TableCell className="py-1">
                    <div className="flex justify-end gap-1">
                      <Button
                        size="sm" variant="ghost" disabled={!p.omieNumero}
                        aria-label={p.omieNumero ? `Copiar pedido de compra ${p.omieNumero}` : 'Sem pedido de compra para copiar'}
                        onClick={() => p.omieNumero && void copiarPc(p.omieNumero)}
                      >
                        <Copy className="h-3.5 w-3.5 mr-1" aria-hidden />Copiar
                      </Button>
                      <Button asChild size="sm" variant="ghost">
                        <Link to={linkDoPedido(p.pedidoId)} aria-label={`Conferir o pedido #${p.pedidoId}`}>
                          <ExternalLink className="h-3.5 w-3.5 mr-1" aria-hidden />Conferir
                        </Link>
                      </Button>
                      {/* key com o incidente: se a releitura trocar o incidente aberto, o diálogo e a justificativa
                          são descartados — nunca se resolve uma ocorrência diferente da que motivou o texto (Codex, P2). */}
                      <ResolverIncidenteCancelado
                        key={`${p.pedidoId}:${p.incidenteId ?? 'sem'}`}
                        pedidoId={p.pedidoId}
                        incidenteId={p.incidenteId}
                        protocolo={p.protocolo}
                        omieNumero={p.omieNumero}
                      />
                    </div>
                  </TableCell>
                </TableRow>
                {aberta && (
                  <TableRow className="bg-muted/30 hover:bg-muted/30">
                    <TableCell />
                    <TableCell colSpan={6} className="py-2 text-xs text-muted-foreground">
                      {/* situacao_em é quando a VARREDURA leu o cancelamento, não quando a Sayerlack cancelou. */}
                      Pedido <Link className="underline" to={linkDoPedido(p.pedidoId)}>#{p.pedidoId}</Link> · visto cancelado no
                      portal em {quando(p.situacaoEm)} (leitura da varredura, não a hora do cancelamento)
                      {p.omieNumero ? ` · pedido de compra ${p.omieNumero}` : ''}
                      {p.incidenteId != null ? ` · alerta #${p.incidenteId} aberto` : ' · sem alerta aberto (nada a resolver aqui)'}.
                    </TableCell>
                  </TableRow>
                )}
              </Fragment>
            );
          })}
        </TableBody>
      </Table>
    </div>
  );
}
