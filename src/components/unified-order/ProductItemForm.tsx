import { useState, useMemo } from 'react';
import { Input } from '@/components/ui/input';
import { EmptyState } from '@/components/EmptyState';
import { QuantidadeInput } from '@/components/unified-order/QuantidadeInput';
import { estadoListaProdutos } from '@/hooks/unifiedOrder/estado-lista-produtos';
import { Button } from '@/components/ui/button';
import { Badge } from '@/components/ui/badge';
import { Card, CardContent, CardHeader, CardTitle } from '@/components/ui/card';
import { Search, Plus, Loader2, Package, FileText, SearchX, CloudOff } from 'lucide-react';
import { keyDeSku, type CurrentSpec } from '@/lib/knowledge-base/spec-link';
import { FichaTecnicaSheet } from '@/components/unified-order/FichaTecnicaSheet';
import { usePrecoCockpit, type ItemCockpitInput } from '@/hooks/usePrecoCockpit';
import { FAIXA_UI } from '@/lib/preco/faixa-ui';
import { estadoDeLeitura, naoConsegui, desatualizado } from '@/lib/leitura/estado-de-leitura';
import { AvisoLeituraFalhou } from '@/components/leitura/AvisoLeituraFalhou';
import { VendaAssistidaSelo } from '@/components/unified-order/VendaAssistidaSelo';
import type { OpcaoResolvida } from '@/lib/venda-assistida/resolver-opcao';
import { cn } from '@/lib/utils';
import type { Product, ProductCartItem } from '@/hooks/useUnifiedOrder';
import { fmt } from '@/hooks/useUnifiedOrder';
import { rotuloPrecoProduto, seloEstoque } from '@/components/unified-order/exibicao-produto';
import { format } from 'date-fns';

interface ProductItemFormProps {
  title: string;
  products: Product[];
  prices: Record<number, number>;
  loading: boolean;
  productSearch: string;
  onSearchChange: (v: string) => void;
  productItems: ProductCartItem[];
  onAddProduct: (p: Product, qty?: number) => void;
  customerPurchaseHistory?: Record<string, string>;
  /** True enquanto os preços do contrato do cliente ainda estão carregando
   *  (logo após selecionar o cliente). Mostra que os valores exibidos são de
   *  tabela e ainda vão atualizar — evita a percepção de "travado". */
  customerPricesLoading?: boolean;
  /** Mapa de fichas técnicas por keyDeSku(account, cod). Só vínculos confirmados+aprovados. */
  specsByKey?: Map<string, CurrentSpec>;
  /** Mostra "Ver ficha" só p/ staff (a view RLS já é staff; isto evita o affordance p/ não-staff). */
  canSeeFicha?: boolean;
  /** Mapa de opções de venda assistida por keyDeSku(account, cod) — selo "preparado". */
  selosByKey?: Map<string, OpcaoResolvida>;
  /** Mostra o selo "preparado" só p/ staff (vendedor-only; nada pro cliente). */
  canSeeVendaAssistida?: boolean;
  /** Cliente selecionado — o cockpit resolve o piso do TIER server-side por ele. */
  customerUserId?: string | null;
  /** Preço de NASCIMENTO (= getProductPrice do wizard): último≤180d > tabela×mult(tier) >
   *  tabela. A lista exibe e avalia o MESMO preço que o carrinho vai nascer (sem divergir). */
  getPrecoNascimento?: (p: Product) => number;
  /** Tier/mult ainda carregando → o preço de partida não é FIRME: o ADD fica desabilitado
   *  (evita nascer item tier C sem o mult, não-determinístico). */
  precoLoading?: boolean;
  /** C6 (rodada 2): o catálogo da conta não carregou — a lista vazia NÃO é "nenhum produto". */
  catalogoFalhou?: boolean;
  onTentarDeNovo?: () => void;
}

export function ProductItemForm({
  title, products, prices, loading, productSearch, onSearchChange,
  productItems, onAddProduct, customerPurchaseHistory = {},
  customerPricesLoading = false, specsByKey, canSeeFicha = false,
  selosByKey, canSeeVendaAssistida = false, customerUserId = null,
  getPrecoNascimento, precoLoading = false,
  catalogoFalhou = false, onTentarDeNovo,
}: ProductItemFormProps) {
  const estadoLista = estadoListaProdutos({
    catalogo: loading ? 'carregando' : catalogoFalhou ? 'falhou' : 'ok',
    quantidade: products.length,
    termo: productSearch,
  });
  const [quantities, setQuantities] = useState<Record<string, number>>({});
  const [fichaAberta, setFichaAberta] = useState<string | null>(null);

  // Cockpit de preço por linha (batch). Enquanto os preços do contrato carregam,
  // não consulta (o preço exibido ainda vai mudar). Saúde sobre o preço aplicado.
  const cockpitInputs = useMemo<ItemCockpitInput[]>(() => {
    if (customerPricesLoading || precoLoading) return [];
    // #6: produto tintométrico NÃO recebe faixa na lista — a faixa real (custo
    // base+corantes) depende da cor escolhida e aparece na linha do carrinho.
    // O custo da base aqui enganaria. Filtra fora os tintométricos.
    return products
      .filter(p => !p.is_tintometric)
      .map(p => ({
        empresa: p.account ?? '',
        codigo: p.omie_codigo_produto,
        // Avalia o preço que o item VAI nascer (getProductPrice) — a faixa da lista casa
        // com a do carrinho. Fallback p/ o preço-cliente/tabela se a função não veio.
        preco: getPrecoNascimento ? getPrecoNascimento(p) : (prices[p.omie_codigo_produto] || p.valor_unitario),
        customer_user_id: customerUserId,
      }))
      .filter(i => i.preco > 0 && Number.isFinite(i.codigo) && i.empresa !== '');
  }, [products, prices, customerPricesLoading, precoLoading, customerUserId, getPrecoNascimento]);
  const cockpit = usePrecoCockpit(cockpitInputs);
  const cockpitList = cockpit.data;
  // Mesma classe do carrinho: a faixa some quando a RPC falha e o PREÇO segue exibido, o que
  // afirma "margem OK" sobre o preço que o item vai NASCER. Enquanto os preços do contrato
  // carregam, `cockpitInputs` é [] ⇒ query 'desabilitada' ⇒ sem aviso (transitório, não é falha).
  const estadoCockpit = estadoDeLeitura(cockpit);
  const avisoCockpit = desatualizado(cockpit, cockpitList !== undefined)
    ?? (naoConsegui(estadoCockpit) ? estadoCockpit : null);
  // produtos da busca são únicos por código (e tint é filtrado fora) → Map por código.
  const cockpitByCode = useMemo(
    () => new Map((cockpitList ?? []).map(l => [l.codigo, l])),
    [cockpitList],
  );

  const getQty = (id: string) => quantities[id] ?? 1;
  const setQty = (id: string, v: number) => setQuantities(prev => ({ ...prev, [id]: Math.max(1, v) }));
  const titleMinusculo = title.charAt(0).toLowerCase() + title.slice(1);

  const formatDate = (dateStr: string) => {
    try {
      if (/^\d{2}\/\d{2}\/\d{4}$/.test(dateStr)) return dateStr;
      return format(new Date(dateStr), 'dd/MM/yyyy');
    } catch {
      return '';
    }
  };

  return (
    <Card>
      <CardHeader className="pb-2">
        <CardTitle className="text-sm flex items-center gap-2">
          <Package className="w-4 h-4" /> {title}
        </CardTitle>
      </CardHeader>
      <CardContent>
        <div className="relative mb-3">
          <Search className="absolute left-3 top-1/2 -translate-y-1/2 w-4 h-4 text-muted-foreground" />
          <Input type="search" data-atalho="busca-produto" aria-label={`Buscar em ${title}`} placeholder="Buscar produto..." value={productSearch} onChange={e => onSearchChange(e.target.value)} className="pl-9 h-9" />
        </div>
        {(customerPricesLoading || precoLoading) && (
          <div className="flex items-center gap-1.5 mb-2 text-[11px] text-muted-foreground" role="status">
            <Loader2 className="w-3 h-3 animate-spin" /> Carregando preços do contrato…
          </div>
        )}
        {avisoCockpit && (
          <AvisoLeituraFalhou
            oque="a margem dos produtos da lista"
            estado={avisoCockpit}
            testId="aviso-cockpit-lista"
          />
        )}
        {estadoLista === 'carregando' ? (
          <div role="status" className="flex items-center justify-center gap-1.5 py-4 text-xs text-muted-foreground">
            <Loader2 className="w-4 h-4 animate-spin" aria-hidden /> Carregando produtos…
          </div>
        ) : estadoLista === 'falhou' ? (
          <EmptyState
            tone="operational"
            icon={CloudOff}
            title="Não consegui carregar os produtos"
            description={`A lista de ${titleMinusculo} não chegou — não é que o produto não exista. Confira a conexão e tente de novo.`}
            actionLabel={onTentarDeNovo ? 'Tentar de novo' : undefined}
            onAction={onTentarDeNovo}
            className="py-6"
          />
        ) : estadoLista === 'sem_resultado' ? (
          <EmptyState
            tone="operational"
            icon={SearchX}
            title="Nenhum produto encontrado"
            description={productSearch.trim() ? `Nada em ${titleMinusculo} para “${productSearch.trim()}”. Tente o código ou outra palavra.` : 'A busca só tem espaços — digite o código ou parte da descrição.'}
            className="py-6"
          />
        ) : estadoLista === 'catalogo_vazio' ? (
          <EmptyState tone="operational" icon={Package} title="Nenhum produto neste catálogo" description="Ainda não há produto ativo cadastrado nesta conta." className="py-6" />
        ) : (
          // C3 (rodada 2): sem `max-h` + `overflow-y-auto` — rolagem dentro da página prendia o dedo.
          <div className="space-y-1">
            {products.map(product => {
              const isInCart = productItems.some(c => c.product.id === product.id);
              const customerPrice = prices[product.omie_codigo_produto];
              const lastOrderDate = customerPurchaseHistory[product.codigo] || customerPurchaseHistory[`pid:${product.id}`] || customerPurchaseHistory[`omie:${product.omie_codigo_produto}`] || '';
              const qty = getQty(product.id);
              const ficha = canSeeFicha
                ? specsByKey?.get(keyDeSku(product.account, product.omie_codigo_produto))
                : undefined;
              const health = cockpitByCode?.get(product.omie_codigo_produto);
              const selo = canSeeVendaAssistida
                ? selosByKey?.get(keyDeSku(product.account, product.omie_codigo_produto))
                : undefined;
              return (
                <div
                  key={product.id}
                  className={cn(
                    'rounded-lg border p-2 hover:bg-muted/20 transition-colors',
                    isInCart && 'bg-accent/20 border-accent'
                  )}
                >
                  <div className="flex items-start justify-between gap-2">
                    <div className="flex-1 min-w-0">
                      <p className="text-xs font-medium break-words sm:truncate">{product.descricao}</p>
                      <div className="flex items-center gap-1 mt-0.5 flex-wrap">
                        <span className="text-[10px] text-muted-foreground font-mono">{product.codigo}</span>
                        {!product.ativo && <Badge variant="destructive" className="text-[9px] px-1 py-0">Inativo</Badge>}
                        {product.is_tintometric && (
                          <Badge variant="outline" className="text-[9px] px-1 py-0 border-primary/40 text-primary">🎨 Tintométrico</Badge>
                        )}
                        {customerPrice && customerPrice !== product.valor_unitario && (
                          <Badge variant="secondary" className="text-[9px] px-1 py-0">Preço cliente</Badge>
                        )}
                        {lastOrderDate && (
                          <span className="text-[9px] text-status-success">
                            {formatDate(lastOrderDate)}
                          </span>
                        )}
                        {health && health.faixa !== 'neutro' && FAIXA_UI[health.faixa] && (
                          <Badge
                            variant="outline"
                            className={cn('text-[9px] px-1 py-0', FAIXA_UI[health.faixa].cls)}
                            title={health.cmc != null ? 'Markup bruto sobre o custo (CMC) — não inclui imposto/comissão/frete/prazo' : undefined}
                          >
                            {FAIXA_UI[health.faixa].label}
                            {health.cmc != null && health.markup_perc != null && (
                              <span className="ml-1 font-mono">
                                {Math.round(health.markup_perc)}%{health.folga_reais != null ? ` · ${fmt(health.folga_reais)}` : ''}
                              </span>
                            )}
                          </Badge>
                        )}
                      </div>
                    </div>
                    <div className="text-right shrink-0">
                      <p className="text-xs font-semibold">{rotuloPrecoProduto(getPrecoNascimento ? getPrecoNascimento(product) : (customerPrice || product.valor_unitario))}</p>
                      {(() => {
                        const est = seloEstoque(product.estoque);
                        return (
                          <Badge
                            variant={est.tom === 'zerado' ? 'destructive' : 'outline'}
                            className={cn('text-[9px] mt-0.5', est.tom === 'ausente' && 'text-muted-foreground')}
                          >
                            {est.texto}
                          </Badge>
                        );
                      })()}
                    </div>
                  </div>
                  <div className="flex items-center gap-2 mt-1.5">
                    <div className="flex items-center gap-1">
                      <span className="text-[10px] text-muted-foreground">Qtd:</span>
                      <QuantidadeInput
                        value={qty}
                        aria-label={`Quantidade de ${product.descricao}`}
                        onCommit={v => setQty(product.id, v)}
                        className="h-7 w-16 text-xs text-center [@media(pointer:coarse)]:h-11"
                      />
                    </div>
                    {ficha && (
                      <Button
                        type="button"
                        variant="ghost"
                        size="sm"
                        className="h-7 px-2 text-xs gap-1 text-primary shrink-0"
                        onClick={() => setFichaAberta(product.id)}
                      >
                        <FileText className="w-3 h-3" /> Ficha
                      </Button>
                    )}
                    <Button
                      size="sm"
                      variant={isInCart ? 'secondary' : 'default'}
                      className="h-7 text-xs flex-1"
                      disabled={!product.ativo || precoLoading}
                      title={precoLoading ? 'Aguardando o preço de partida do cliente…' : undefined}
                      onClick={() => {
                        // Inativo no Omie era só badge — continuava adicionável
                        // e o pedido iria com item desativado (retroativo Codex).
                        // precoLoading: o mult do tier ainda não chegou → nascer agora seria
                        // não-determinístico (Codex P1). Espera o preço ficar firme.
                        if (!product.ativo || precoLoading) return;
                        onAddProduct(product, qty);
                        setQty(product.id, 1);
                      }}
                    >
                      <Plus className="w-3.5 h-3.5 mr-1" />
                      {isInCart ? 'Adicionar +' : 'Adicionar'}
                    </Button>
                  </div>
                  {selo && <VendaAssistidaSelo option={selo} />}
                  {ficha && (
                    <FichaTecnicaSheet
                      spec={ficha}
                      open={fichaAberta === product.id}
                      onOpenChange={(o) => setFichaAberta(o ? product.id : null)}
                    />
                  )}
                </div>
              );
            })}
          </div>
        )}
      </CardContent>
    </Card>
  );
}