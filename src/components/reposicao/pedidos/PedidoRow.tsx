import { memo } from 'react';
import { Button } from '@/components/ui/button';
import { Checkbox } from '@/components/ui/checkbox';
import { TableCell, TableRow } from '@/components/ui/table';
import { ChevronDown, ChevronRight, Eye, Loader2, Search, XCircle, Zap } from 'lucide-react';
import { format } from 'date-fns';
import { PedidoSugerido } from './types';
import { formatBRL, ehGateMinimoFaturamento } from './shared';
import { StatusComMotivo, SplitInfo, PortalBadge } from './badges';
import { OverrideMinimoButton } from './OverrideMinimoButton';
import { podeCancelarPeloHumano } from './rejeitar-pedido';
import { ItensPreviewLinha } from './ItensPreviewLinha';
import { RecebeEmCalendario } from './RecebeEmCalendario';
import { AvisoRecomprado, AvisoSemDesfecho } from './AvisoRecomprado';
import { semDesfecho, type Recompra } from './falha-recomprada';
import { motivoNaoMarcavel } from './aprovar-lote';

// memo (plano v4, lote 10 — C8): abrir a prévia de itens de UMA linha, ou o histórico, re-renderizava
// todas as linhas. Os callbacks recebem o pedido para a página passar a MESMA função a todas as linhas.
export const PedidoRow = memo(function PedidoRow({
  p,
  onVerDetalhes,
  onCancelar,
  onVerPortal,
  onDisparar,
  onDispararIgnorandoMinimo,
  onConferir,
  disparando,
  somenteLeitura = false,
  expandido = false,
  onAlternarItens,
  colunas = 7,
  cicloDeHoje,
  recompra,
  marcado = false,
  onMarcar,
}: {
  p: PedidoSugerido;
  onVerDetalhes: (p: PedidoSugerido) => void;
  onCancelar: (p: PedidoSugerido) => void;
  onVerPortal: (p: PedidoSugerido) => void;
  onDisparar: (p: PedidoSugerido) => void;
  // Override do gate de mínimo de faturamento. A página só passa este callback p/
  // gestor/master (isMaster||isGestorComercial) — quando ausente, o botão "Disparar
  // mesmo assim" nem aparece (não-gestor cai no "Re-disparar" normal, que re-bate no gate).
  onDispararIgnorandoMinimo?: (p: PedidoSugerido) => void;
  /** Recomprado com disparo sem desfecho: consulta o Omie, nunca envia. */
  onConferir?: (p: PedidoSugerido) => void;
  disparando: boolean;
  /** Quem não escreve em compras (não-master) vê a linha sem Aprovar/Disparar/Cancelar — o servidor recusaria. */
  somenteLeitura?: boolean;
  /** Prévia dos itens aberta na própria linha (só-leitura). Sem `onAlternarItens`, não há chevron. */
  expandido?: boolean;
  onAlternarItens?: (id: number) => void;
  /** Nº de colunas da tabela, para a linha da prévia ocupar a largura toda. */
  colunas?: number;
  /** `yyyy-MM-dd` do ciclo exibido: pedido de ciclo anterior ganha a marca "do ciclo de dd/MM". */
  cicloDeHoje?: string;
  /** Falha cujos itens já estão em pedido mais novo: a linha avisa e oferece Cancelar no lugar de disparar. */
  recompra?: Recompra;
  /** Seleção para aprovar em lote. Sem `onMarcar`, não há caixa. */
  marcado?: boolean;
  onMarcar?: (p: PedidoSugerido) => void;
}) {
  const verDetalhes = () => onVerDetalhes(p);
  const podeAprovar = !somenteLeitura && (p.status === 'pendente_aprovacao' || p.status === 'bloqueado_guardrail');
  const podeCancelar = !somenteLeitura && (podeCancelarPeloHumano(p.status) || (!!recompra && !p.disparo_claim_em));
  // Pedido preso ESPECIFICAMENTE pelo gate de mínimo de faturamento + caller pode overridar
  // → oferece "Disparar mesmo assim" NO LUGAR do "Re-disparar" (que só re-bateria no gate).
  const mostrarOverride = !somenteLeitura && !recompra && ehGateMinimoFaturamento(p) && !!onDispararIgnorandoMinimo;
  // Re-disparo: a edge disparar-pedidos-aprovados aceita pedido em falha_envio via
  // pedido_id (index.ts:1005). Sem isso, falha_envio só tinha "Detalhes" — não havia
  // como re-disparar pela UI (precisava flip de status no banco). Suprimido quando o
  // override está disponível (senão 2 botões de disparo confusos na mesma linha).
  const podeReDisparar = p.status === 'falha_envio' && !mostrarOverride && !recompra;
  // Recusa DEFINITIVA do portal (#3169): disparar de novo repete a recusa ou reenvia itens que o
  // ciclo seguinte já recomprou. Saída = Cancelar (aqui) ou "Forçar reenvio" no drawer (admin).
  const recusaDefinitiva = p.status_envio_portal === 'erro_nao_retentavel';
  const podeDisparar = !somenteLeitura && !recusaDefinitiva && (p.status === 'aprovado_aguardando_disparo' || podeReDisparar);
  // Disparo sem desfecho: não cancela (o banco recusa); a edge só consulta o Omie. Recomprado também não reenvia.
  const podeConferir = !somenteLeitura && !!onConferir && semDesfecho(p) && !p.portal_protocolo;
  // Guard de concorrência: enquanto o envio ao portal está em voo (após "aprovar e
  // disparar" ou um disparo manual), trava o botão pra não abrir uma 2ª sessão no
  // Browserless e gerar PO duplicado no fornecedor.
  const enviandoPortal = p.status_envio_portal === 'enviando_portal';

  const showAprovacao = p.status === 'aprovado_aguardando_disparo' || p.status === 'disparado';

  return (
    <>
    <TableRow className={p.status === 'bloqueado_guardrail' ? 'bg-destructive/5' : ''}>
      <TableCell>
        <div className="flex flex-wrap items-center gap-1">
          {onMarcar && podeAprovar && (
            <span className="mr-2 inline-flex" title={motivoNaoMarcavel(p.status) ?? 'Marcar para aprovar em lote'}>
              <Checkbox
                checked={marcado}
                disabled={motivoNaoMarcavel(p.status) !== null}
                onCheckedChange={() => onMarcar(p)}
                aria-label={`Marcar pedido ${p.id} de ${p.fornecedor_nome}`}
              />
            </span>
          )}
          {onAlternarItens && (
            <Button
              size="icon"
              variant="ghost"
              className="h-6 w-6 -ml-1"
              onClick={() => onAlternarItens(p.id)}
              aria-expanded={expandido}
              aria-label={expandido ? 'Esconder itens' : 'Ver itens'}
              title={expandido ? 'Esconder itens' : 'Ver itens sem abrir os detalhes'}
            >
              {expandido ? <ChevronDown className="w-4 h-4" /> : <ChevronRight className="w-4 h-4" />}
            </Button>
          )}
          <StatusComMotivo pedido={p} />
          <SplitInfo pedido={p} />
        </div>
      </TableCell>
      <TableCell>
        <div className="font-medium">{p.fornecedor_nome}</div>
        <div className="text-xs text-muted-foreground">{p.grupo_codigo ?? '—'}</div>
        {cicloDeHoje && p.data_ciclo && p.data_ciclo < cicloDeHoje && (
          <div className="text-xs text-status-warning">
            do ciclo de {format(new Date(p.data_ciclo + 'T12:00:00'), 'dd/MM')}
          </div>
        )}
        <RecebeEmCalendario pedido={p} />
      </TableCell>
      <TableCell className="text-right tabular-nums">{p.num_skus}</TableCell>
      <TableCell className="text-right tabular-nums font-medium">{formatBRL(p.valor_total)}</TableCell>
      <TableCell>
        <PortalBadge pedido={p} onClick={() => onVerPortal(p)} />
      </TableCell>
      <TableCell className="text-xs">
        {showAprovacao && p.aprovado_em ? (
          <div className="font-medium tabular-nums">{format(new Date(p.aprovado_em), 'dd/MM HH:mm')}</div>
        ) : (
          <span className="text-muted-foreground">—</span>
        )}
      </TableCell>
      <TableCell>
        <div className="flex justify-end gap-1">
          <Button size="sm" variant="ghost" onClick={verDetalhes}>
            <Eye className="w-4 h-4 mr-1" />Detalhes
          </Button>
          {podeAprovar && (
            <Button size="sm" variant="default" onClick={verDetalhes}>Aprovar</Button>
          )}
          {recompra && <AvisoRecomprado recompra={recompra} disparoPendente={!!p.disparo_claim_em} />}
          {!recompra && semDesfecho(p) && <AvisoSemDesfecho comProtocolo={!!p.portal_protocolo} />}
          {podeConferir && (
            <Button size="sm" variant="outline" onClick={() => onConferir?.(p)} disabled={disparando || enviandoPortal}>
              {disparando ? <Loader2 className="w-4 h-4 mr-1 animate-spin" /> : <Search className="w-4 h-4 mr-1" />}Conferir no Omie
            </Button>
          )}
          {podeDisparar && (
            <Button size="sm" variant={podeReDisparar ? 'outline' : 'default'} onClick={() => onDisparar(p)} disabled={disparando || enviandoPortal}>
              {(disparando || enviandoPortal) ? <Loader2 className="w-4 h-4 mr-1 animate-spin" /> : <Zap className="w-4 h-4 mr-1" />}
              {enviandoPortal ? 'Enviando…' : (podeReDisparar ? 'Re-disparar' : 'Disparar')}
            </Button>
          )}
          {mostrarOverride && (
            <OverrideMinimoButton
              fornecedorNome={p.fornecedor_nome}
              valorTotal={p.valor_total}
              onConfirm={() => onDispararIgnorandoMinimo?.(p)}
              disabled={disparando || enviandoPortal}
            />
          )}
          {podeCancelar && (
            <Button size="sm" variant="outline" onClick={() => onCancelar(p)} aria-label="Cancelar pedido" title="Cancelar pedido">
              <XCircle className="w-4 h-4" />
            </Button>
          )}
          {/* O link antigo "Omie" abria a home do Omie, não o PO — clique sem valor. Fica o número. */}
          {p.status === 'disparado' && p.omie_pedido_compra_numero && (
            <span className="self-center text-xs text-muted-foreground tabular-nums whitespace-nowrap" title="Nº do pedido de compra no Omie">
              PO {p.omie_pedido_compra_numero}
            </span>
          )}
        </div>
      </TableCell>
    </TableRow>
    {expandido && <ItensPreviewLinha pedidoId={p.id} colunas={colunas} onAbrirDetalhes={verDetalhes} />}
    </>
  );
});
