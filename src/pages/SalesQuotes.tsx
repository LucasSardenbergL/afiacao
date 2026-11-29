import { useState } from 'react';
import { useNavigate } from 'react-router-dom';
import { useQuery, useMutation, useQueryClient } from '@tanstack/react-query';
import { excluirOrcamento } from '@/components/salesOrders/excluir-orcamento';
import { supabase } from '@/integrations/supabase/client';
import type { Tables } from '@/integrations/supabase/types';
import { itensPedidoDoJson, type ItemPedidoJson } from '@/lib/pedido/itens-json';
import { useAuth } from '@/contexts/AuthContext';
import { Card, CardContent } from '@/components/ui/card';
import { Button } from '@/components/ui/button';
import { Badge } from '@/components/ui/badge';
import { Skeleton } from '@/components/ui/skeleton';
import {
  AlertDialog, AlertDialogAction, AlertDialogCancel, AlertDialogContent,
  AlertDialogDescription, AlertDialogFooter, AlertDialogHeader, AlertDialogTitle, AlertDialogTrigger,
} from '@/components/ui/alert-dialog';
import { Loader2, Trash2, Send, FileText, ChevronLeft, AlertCircle } from 'lucide-react';
import { toast } from 'sonner';
import { parseBloqueioAtp, mensagemRecusasAtp } from '@/services/orderSubmission/atp';
import { format } from 'date-fns';
import { ptBR } from 'date-fns/locale';
import { findInvalidPricedOmieItems, invalidOmieItemPriceMessage } from '@/services/orderSubmission/priceGuard';
import { cn } from '@/lib/utils';
import { mensagemDeErro } from '@/lib/erro-mensagem';
import { mensagemDoErroEdge } from '@/lib/invoke-function';
import { formatPrecoOuAusente } from '@/lib/format';
import { ehFalhaDePagina, fetchAllPages } from '@/lib/postgrest';
import { mensagemDoErroDaLista } from '@/components/salesOrders/feed';
import { invalidarCachesDoPedido } from '@/components/salesOrderEdit/envioEdicao';

// `fmt` era `(v: number) => v.toLocaleString(...)` — sem guard. Com `valor_unitario` podendo
// ser null (o Omie nem sempre informa preço), isso lançava TypeError no RENDER da lista, e o
// ErrorBoundary global levava a página de orçamentos inteira junto. Ausente agora vira "—".

/** O orçamento como a tela o usa: as colunas do select, com `items` já lido pela borda. */
type Orcamento = Omit<
  Pick<Tables<'sales_orders'>, 'id' | 'customer_user_id' | 'account' | 'items' | 'total' | 'notes' | 'created_at' | 'status'>,
  'items'
> & { items: ItemPedidoJson[]; itensIlegiveis?: true };

/**
 * Item fora da forma degrada SÓ aquele orçamento (revisão final /sales P1): antes `itensPedidoDoJson`
 * lançava no `queryFn`, a query inteira falhava e a tela dizia "Nenhum orçamento encontrado" — o
 * vendedor recriava e duplicava. O ilegível fica na tela, marcado, e não converte.
 */
function orcamentoDaLinha(q: Omit<Orcamento, 'items' | 'itensIlegiveis'> & { items: Tables<'sales_orders'>['items'] }): Orcamento {
  try {
    return { ...q, items: itensPedidoDoJson(q.items, `sales_orders ${q.id}`) };
  } catch {
    return { ...q, items: [], itensIlegiveis: true };
  }
}

const SalesQuotes = () => {
  const { user } = useAuth();
  const navigate = useNavigate();
  const queryClient = useQueryClient();
  // Ids em voo (P2-2): com UM id, o `finally` da conversão de A reabilitava B ainda em voo.
  const [converting, setConverting] = useState<ReadonlySet<string>>(() => new Set());
  const marcarConvertendo = (id: string, emVoo: boolean) =>
    setConverting((prev) => {
      const prox = new Set(prev);
      if (emVoo) prox.add(id);
      else prox.delete(id);
      return prox;
    });
  // Orçamento destacado por ter item de produto a preço ≤ 0 (guard money-path da conversão).
  const [invalidQuoteId, setInvalidQuoteId] = useState<string | null>(null);

  const { data: quotes, isLoading, isError, error: erroLeitura, refetch, isFetching } = useQuery({
    queryKey: ['sales-quotes'],
    queryFn: async () => {
      // Colunas explícitas (PR0.0-bis): omie_payload/omie_response foram fechados à leitura
      // de `authenticated` — um `.select('*')` daria 42501 (o * inteiro cai). Esta tela não
      // usa payload, então basta enumerar o que consome.
      // Paginado (P2-5): o PostgREST capa em 1.000 linhas em silêncio; `id` desempata a ordem.
      const linhas = await fetchAllPages(
        (de, ate) =>
          supabase
            .from('sales_orders')
            .select('id, customer_user_id, account, items, total, notes, created_at, status')
            .eq('status', 'orcamento')
            .is('deleted_at', null)
            .order('created_at', { ascending: false })
            .order('id', { ascending: false })
            .range(de, ate),
        'sales_orders/orcamentos',
      );
      // Os itens são lidos AQUI, uma vez, por orçamento: o ilegível degrada só o próprio card.
      return linhas.map(orcamentoDaLinha);
    },
    enabled: !!user,
  });

  // Fetch customer names from profiles
  const customerIds = [...new Set((quotes || []).map(q => q.customer_user_id))];
  const { data: profiles } = useQuery({
    queryKey: ['quote-profiles', customerIds],
    queryFn: async () => {
      if (customerIds.length === 0) return [];
      const { data } = await supabase.from('profiles').select('user_id, name').in('user_id', customerIds);
      return data || [];
    },
    enabled: customerIds.length > 0,
  });

  const getCustomerName = (userId: string) => {
    const profile = profiles?.find(p => p.user_id === userId);
    return profile?.name || userId.slice(0, 8);
  };

  const deleteMutation = useMutation({
    mutationFn: (id: string) => excluirOrcamento(id),
    onSuccess: () => {
      queryClient.invalidateQueries({ queryKey: ['sales-quotes'] });
      toast.success('Orçamento excluído');
    },
    onError: (e: Error) => toast.error('Erro ao excluir: ' + e.message),
  });

  const convertToOrder = async (quote: Orcamento) => {
    // ── Guard money-path (4ª via) ──
    // A conversão orçamento→pedido NÃO passa por submitOrder/submitQuote — vai direto ao
    // edge omie-vendas-sync (criar_pedido). Um orçamento com produto a preço ≤ 0 (criado
    // antes do guard, ou por qualquer outra via) viraria um PV COBRADO no Omie. Bloqueia
    // ANTES do update de status e da chamada ao edge (fail-closed). O edge também rejeita
    // (defense-in-depth). Orçamento só tem produto (afiação tem fluxo próprio), então
    // preço ≤ 0 / NaN / Infinity é sempre erro — mesmo predicado do guard do carrinho.
    if (quote.itensIlegiveis) return; // o botão já fica desabilitado; nunca converter itens que não lemos
    const quoteItems = quote.items;
    const invalidPriced = findInvalidPricedOmieItems(quoteItems);
    if (invalidPriced.length > 0) {
      setInvalidQuoteId(quote.id);
      toast.error(invalidOmieItemPriceMessage(invalidPriced));
      return;
    }
    setInvalidQuoteId(null);
    marcarConvertendo(quote.id, true);
    try {
      // ── Identidade Omie: derivada na FRONTEIRA (edge criar_pedido), P0-B ──
      // O edge prova a identidade AUTORITATIVA do documento do pedido (customer_document) por-conta —
      // prova positiva imune ao espelho parcial (oben = 0 linhas, que fail-closava TODA conversão oben) e
      // ao fallback customer_user_id. Passamos só sales_order_id + account + items; o fail-closed vive no
      // edge. Await (não fire-and-forget) p/ saber o desfecho e NÃO deixar status órfão numa falha.
      const account = quote.account || 'oben';
      const items = quote.items.map((i) => ({
        omie_codigo_produto: i.omie_codigo_produto,
        quantidade: i.quantidade,
        valor_unitario: i.valor_unitario,
        descricao: i.descricao,
        ...(i.tint_cor_id ? {
          tint_cor_id: i.tint_cor_id,
          tint_nome_cor: i.tint_nome_cor,
          // Fase 3: o gate da fronteira revalida a fonte declarada no orçamento
          ...(i.tint_formula_id ? { tint_formula_id: i.tint_formula_id } : {}),
          ...(i.tint_price_source ? {
            tint_price_source: i.tint_price_source,
            tint_discount_pct: i.tint_discount_pct ?? 0,
            ...(i.tint_preco_sem_desconto != null ? { tint_preco_sem_desconto: i.tint_preco_sem_desconto } : {}),
          } : {}),
        } : {}),
      }));

      toast.info('Enviando pedido para o Omie...');
      const { data: omieData, error: omieError } = await supabase.functions.invoke('omie-vendas-sync', {
        // atp_capaz: esta via entende blocked:'atp' (gate ATP fase 2 na fronteira)
        body: { action: 'criar_pedido', account, sales_order_id: quote.id, items, observacao: quote.notes, atp_capaz: true },
      });
      if (omieError) {
        // Inclui o fail-closed da derivação (identidade não provada). Orçamento intacto p/ retry.
        // O texto da edge vem no CORPO: o `omieError.message` é o genérico "non-2xx" e escondia o
        // OMIE_ESCRITA_INDETERMINADA ("o Omie PODE ter gravado") — lido como "não foi" (M-33 p3).
        const doServidor = await mensagemDoErroEdge(omieError);
        if (doServidor?.includes('[pedido_alterado]')) {
          // Claim conferido (edge v1.53): este orçamento foi salvo em outra aba/por outra pessoa depois
          // que esta lista o leu — converter mandaria ao Omie os itens VELHOS. Recarrega a lista para a
          // próxima conversão já sair com os itens que estão no banco.
          queryClient.invalidateQueries({ queryKey: ['sales-quotes'] });
          void invalidarCachesDoPedido(queryClient, quote.id);
          toast.error('Conversão recusada: o orçamento mudou', {
            description: 'Ele foi alterado depois que esta tela o abriu. A lista foi recarregada — confira os itens e o status (outra tela pode já tê-lo enviado) e converta de novo se ainda for orçamento. Esta tentativa NÃO enviou nada ao Omie.',
            duration: 12000,
          });
          return;
        }
        toast.error('Não foi possível confirmar o envio ao Omie: ' + (doServidor ?? omieError.message ?? 'erro desconhecido'));
        return;
      }
      if ((omieData as { blocked?: string } | null)?.blocked === 'credito') {
        toast.warning('Conversão bloqueada por crédito', {
          description: 'Um gestor pode aprovar uma exceção para este pedido; depois é só reconverter.',
        });
        return;
      }
      if ((omieData as { blocked?: string } | null)?.blocked === 'tint_preco') {
        // Gate tint Fase 3: o preço da tinta no orçamento ficou obsoleto (ou a
        // fórmula mudou/morreu) desde que ele foi salvo. Orçamento intacto.
        const bloqueios = (omieData as { bloqueios?: Array<{ cor_id?: string; detalhe?: string }> }).bloqueios;
        const cores = [...new Set((bloqueios ?? []).map(b => b.cor_id).filter(Boolean))].join(', ');
        setInvalidQuoteId(quote.id);
        toast.error('Conversão bloqueada: preço de tinta desatualizado', {
          description:
            `${cores ? `Cor ${cores}: ` : ''}o preço/fórmula mudou desde que o orçamento foi salvo. ` +
            'Refaça o item de tinta num pedido novo (o balcão recalcula) ou atualize o orçamento.',
          duration: 12000,
        });
        return;
      }
      const bloqueioAtp = parseBloqueioAtp(omieData);
      if (bloqueioAtp) {
        // Gate ATP fase 2: sem saldo disponível para reservar — o PV NÃO foi criado
        // e o orçamento fica intacto. O backorder explícito vive no balcão (pedido
        // novo pelo UnifiedOrder); aqui a ação é ajustar quantidades ou ir pra lá.
        toast.error('Conversão bloqueada: sem estoque disponível (ATP)', {
          description: bloqueioAtp.tipo === 'verificacao_indisponivel'
            ? 'Não foi possível verificar a disponibilidade agora. Tente de novo; se persistir, envie pelo balcão (backorder explícito).'
            : `${mensagemRecusasAtp(bloqueioAtp.recusas)} Ajuste as quantidades do orçamento ou envie pelo balcão como backorder explícito.`,
          duration: 12000,
        });
        return;
      }
      const blockedDesconhecido = (omieData as { success?: boolean; blocked?: string } | null);
      if (blockedDesconhecido?.success === false || blockedDesconhecido?.blocked) {
        // Fail-closed p/ gate FUTURO do edge que esta versão não conhece: tratar como
        // sucesso diria "convertido" sem PV no Omie (lição Codex 2026-08-06).
        toast.error('Conversão recusada pelo servidor', {
          description: `O envio foi bloqueado (${blockedDesconhecido.blocked ?? 'sem detalhe'}) e o PV não foi criado. Atualize a página — pode haver uma versão nova do app.`,
        });
        return;
      }

      // Sucesso: a edge já gravou 'enviado' + o pedido Omie na linha (e o trigger deriva o kpi no
      // envio) — ela sai da lista de orçamentos, que filtra 'orcamento', sem regravar nada. Regravar
      // 'rascunho' aqui tirava a venda do universo canônico (rascunho ∈ STATUS_NAO_VENDA).
      queryClient.invalidateQueries({ queryKey: ['sales-quotes'] });
      // P2-1: o pedido agora existe na lista /sales, no total e no detalhe — sem isto, 60 s velhos.
      void invalidarCachesDoPedido(queryClient, quote.id);
      toast.success('Orçamento convertido em pedido!');
    } catch (e) {
      const message = mensagemDeErro(e) ?? 'Erro sem mensagem — tente de novo ou avise a equipe.';
      toast.error('Erro ao converter: ' + message);
    } finally {
      marcarConvertendo(quote.id, false);
    }
  };

  return (
    <div className="max-w-4xl mx-auto space-y-4 pb-20">
      <div className="flex items-center gap-3">
        <button onClick={() => navigate(-1)} className="flex items-center gap-1 text-sm text-muted-foreground hover:text-foreground">
          <ChevronLeft className="w-4 h-4" />
        </button>
        <div>
          <h1 className="text-lg font-semibold">Orçamentos</h1>
          <p className="text-xs text-muted-foreground">Gerencie seus orçamentos salvos</p>
        </div>
      </div>

      {isLoading ? (
        <div className="space-y-3">
          {[1, 2, 3].map(i => <Skeleton key={i} className="h-24 w-full" />)}
        </div>
      ) : isError ? (
        <Card>
          <CardContent className="py-12 text-center">
            <AlertCircle className="w-10 h-10 mx-auto text-status-error mb-3" />
            <p className="font-medium">Não foi possível carregar os orçamentos</p>
            <p className="text-sm text-muted-foreground mt-1">
              {mensagemDoErroDaLista(
                // o fetchAllPages embrulha o erro do PostgREST; a CAUSA (code 42501, 5xx…) decide o texto
                ehFalhaDePagina(erroLeitura) ? erroLeitura.cause : erroLeitura,
                typeof navigator === 'undefined' || navigator.onLine !== false,
              )}
            </p>
            <Button variant="outline" className="mt-4" onClick={() => void refetch()} disabled={isFetching}>
              {isFetching && <Loader2 className="w-3.5 h-3.5 animate-spin mr-1.5" />}
              Tentar de novo
            </Button>
          </CardContent>
        </Card>
      ) : !quotes?.length ? (
        <Card>
          <CardContent className="py-12 text-center">
            <FileText className="w-10 h-10 mx-auto text-muted-foreground mb-3" />
            <p className="text-muted-foreground">Nenhum orçamento encontrado</p>
            <Button variant="outline" className="mt-4" onClick={() => navigate('/sales/new')}>
              Criar novo pedido/orçamento
            </Button>
          </CardContent>
        </Card>
      ) : (
        <div className="space-y-3">
          {quotes.map(q => {
            const items = q.items;
            const itemCount = items.length;
            return (
              <Card key={q.id} className={cn(invalidQuoteId === q.id && 'border-status-error ring-1 ring-status-error')}>
                <CardContent className="py-4">
                  <div className="flex items-start justify-between gap-3">
                    <div className="min-w-0 flex-1">
                      <div className="flex items-center gap-2 mb-1">
                        <span className="font-medium text-sm truncate">{getCustomerName(q.customer_user_id)}</span>
                        <Badge variant="outline" className="text-[10px] shrink-0">
                          {q.account === 'colacor' ? 'Colacor' : 'Oben'}
                        </Badge>
                      </div>
                      <p className="text-xs text-muted-foreground">
                        {format(new Date(q.created_at), "dd/MM/yyyy 'às' HH:mm", { locale: ptBR })}
                        {!q.itensIlegiveis && <>{' · '}{itemCount} {itemCount === 1 ? 'item' : 'itens'}</>}
                      </p>
                      {q.itensIlegiveis && (
                        <p className="mt-1 text-xs text-status-error flex items-center gap-1">
                          <AlertCircle className="w-3 h-3 shrink-0" />
                          Não foi possível ler os itens deste orçamento — ele não pode ser enviado. Avise o suporte.
                        </p>
                      )}
                      <div className="mt-1 text-xs text-muted-foreground space-y-0.5">
                        {items.slice(0, 3).map((item, idx) => (
                          <div key={idx} className="truncate">
                            {item.quantidade}x {item.descricao} – {formatPrecoOuAusente(item.valor_unitario)}
                          </div>
                        ))}
                        {items.length > 3 && <div className="text-muted-foreground/60">+{items.length - 3} mais...</div>}
                      </div>
                      <p className="text-sm font-semibold mt-2">{formatPrecoOuAusente(q.total)}</p>
                      {invalidQuoteId === q.id && (
                        <p className="mt-2 text-xs text-status-error flex items-center gap-1">
                          <AlertCircle className="w-3 h-3 shrink-0" />
                          Item com preço R$ 0 ou inválido — edite o orçamento antes de enviar.
                        </p>
                      )}
                    </div>
                    <div className="flex flex-col gap-2 shrink-0">
                      <Button
                        size="sm"
                        className="gap-1.5"
                        onClick={() => convertToOrder(q)}
                        disabled={converting.has(q.id) || !!q.itensIlegiveis || deleteMutation.isPending}
                      >
                        {converting.has(q.id) ? <Loader2 className="w-3.5 h-3.5 animate-spin" /> : <Send className="w-3.5 h-3.5" />}
                        Enviar Pedido
                      </Button>
                      <AlertDialog>
                        <AlertDialogTrigger asChild>
                          <Button
                            size="sm"
                            variant="destructive"
                            className="gap-1.5"
                            disabled={converting.has(q.id) || deleteMutation.isPending}
                          >
                            {deleteMutation.isPending ? <Loader2 className="w-3.5 h-3.5 animate-spin" /> : <Trash2 className="w-3.5 h-3.5" />}
                            Excluir
                          </Button>
                        </AlertDialogTrigger>
                        <AlertDialogContent>
                          <AlertDialogHeader>
                            <AlertDialogTitle>Excluir orçamento?</AlertDialogTitle>
                            <AlertDialogDescription>
                              Esta ação irá excluir o orçamento permanentemente. Não é possível desfazer.
                            </AlertDialogDescription>
                          </AlertDialogHeader>
                          <AlertDialogFooter>
                            <AlertDialogCancel>Cancelar</AlertDialogCancel>
                            <AlertDialogAction onClick={() => deleteMutation.mutate(q.id)}>Excluir</AlertDialogAction>
                          </AlertDialogFooter>
                        </AlertDialogContent>
                      </AlertDialog>
                    </div>
                  </div>
                </CardContent>
              </Card>
            );
          })}
        </div>
      )}
    </div>
  );
};

export default SalesQuotes;
