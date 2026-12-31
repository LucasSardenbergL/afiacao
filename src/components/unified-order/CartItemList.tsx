import { EmptyState } from '@/components/EmptyState';
import { Button } from '@/components/ui/button';
import { Badge } from '@/components/ui/badge';
import { Card, CardContent, CardHeader, CardTitle } from '@/components/ui/card';
import { Separator } from '@/components/ui/separator';
import {
  ShoppingCart, Plus, Minus, Trash2, Building2, Scissors,
} from 'lucide-react';
import { useMemo } from 'react';
import { DELIVERY_OPTIONS, TIME_SLOTS, DeliveryOption } from '@/types';
import type { ProductCartItem, ServiceCartItem } from '@/hooks/useUnifiedOrder';
import { fmt, getToolName } from '@/hooks/useUnifiedOrder';
import { usePrecoCockpit, chaveCockpit, type ItemCockpitInput, type LinhaCockpit } from '@/hooks/usePrecoCockpit';
import { FAIXA_UI } from '@/lib/preco/faixa-ui';
import { useDefasagemCliente, type ItemDefasagemInput, type LinhaDefasagem } from '@/hooks/useDefasagemCliente';
import { cn } from '@/lib/utils';
import { useFeatureFlag } from '@/hooks/useFeatureFlag';
import { useReguaPreco } from '@/hooks/useReguaPreco';
import { useCustoPrazoRegua } from '@/hooks/useCustoPrazoRegua';
import { ReguaPrecoSinal } from '@/components/regua-preco/ReguaPrecoSinal';
import type { ReguaCartItem } from '@/lib/regua-preco/regua-preco-ui';
import { useReguaPrecoLog } from '@/hooks/useReguaPrecoLog';
import { isInvalidProductPrice } from '@/services/orderSubmission/priceGuard';
import { estadoDeLeitura, naoConsegui, desatualizado } from '@/lib/leitura/estado-de-leitura';
import { AvisoLeituraFalhou } from '@/components/leitura/AvisoLeituraFalhou';
import { PriceInput } from './PriceInput';
import { QuantidadeInput } from './QuantidadeInput';
import { rotuloTotal } from './rotulo-total';
import { DescontoCoresPedido } from './DescontoCoresPedido';
import { fmtPct } from './fmt-pct';

interface CartItemListProps {
  cart: { length: number };
  obenProductItems: ProductCartItem[];
  colacorProductItems: ProductCartItem[];
  serviceItems: ServiceCartItem[];
  obenSubtotal: number;
  colacorProdSubtotal: number;
  serviceSubtotal: number;
  totalEstimated: number;
  deliveryOption: DeliveryOption;
  selectedTimeSlot: string;
  onUpdateQuantity: (idx: number, delta: number) => void;
  onUpdateProductPrice: (idx: number, price: number) => void;
  /** Fase 2B: desconto % de uma linha COM COR (regrava a decisão coerente para o gate). */
  onUpdateTintDiscount?: (idx: number, descontoPct: number) => void;
  /** Fase 2B: o mesmo desconto em todas as cores do pedido (tudo-ou-nada). */
  onAplicarDescontoCores?: (descontoPct: number) => { aplicadas: number } | null;
  onRemoveFromCart: (idx: number) => void;
  getServicePrice: (item: ServiceCartItem) => number | null;
  getCartIndex: (item: ProductCartItem | ServiceCartItem) => number;
  customerUserId: string | null;
  customerName: string | null;
  condicaoPrazoOben?: string | null; // F2: código da condição de pagamento Oben selecionada (custo do prazo)
}

export function CartItemList({
  cart, obenProductItems, colacorProductItems, serviceItems,
  obenSubtotal, colacorProdSubtotal, serviceSubtotal, totalEstimated,
  deliveryOption, selectedTimeSlot,
  onUpdateQuantity, onUpdateProductPrice, onUpdateTintDiscount, onAplicarDescontoCores, onRemoveFromCart,
  getServicePrice, getCartIndex,
  customerUserId, customerName, condicaoPrazoOben,
}: CartItemListProps) {
  // B4 (Codex P2): serviço sem preço (null/≤0) é A ORÇAR já no carrinho — o rodapé não pode dizer "Total".
  const servicosAOrcar = serviceItems.filter(i => { const p = getServicePrice(i); return p === null || !(p > 0); }).length;
  // #6 (B): faixa do cockpit na linha do carrinho — aqui o tint_formula_id existe,
  // então a linha tinta recebe o custo REAL (base+corantes); item normal usa o preço
  // negociado. Chave composta (tint repete codigo por cor).
  const cockpitItens = useMemo<ItemCockpitInput[]>(() =>
    [...obenProductItems, ...colacorProductItems]
      .map(it => ({
        empresa: it.product.account ?? '',
        codigo: it.product.omie_codigo_produto,
        preco: it.unit_price,
        tint_formula_id: it.tint_formula_id ?? null,
        customer_user_id: customerUserId, // tier resolvido server-side por este cliente
      }))
      .filter(i => i.preco > 0 && Number.isFinite(i.codigo) && i.empresa !== ''),
    [obenProductItems, colacorProductItems, customerUserId],
  );
  const cockpit = usePrecoCockpit(cockpitItens);
  const cockpitList = cockpit.data;
  // A régua de margem (faixa, markup %, folga em R$) SOME quando `get_preco_cockpit` falha —
  // e O PREÇO FICA na tela. Sem falar, a ausência afirma "margem OK" exatamente onde o preço é
  // decidido (money-path §"A leitura que falha e vira silêncio afirmativo"; 508 pedidos/30d em
  // `sales_orders`). `desatualizado` cobre o dado velho em mãos (refetch que falha, precedência
  // sem-rede > erro); `naoConsegui` cobre o 1º fetch que não voltou — inclusive o QUARTO ESTADO,
  // o offline (`pending`+`paused`), em que `isLoading` é FALSE e `error` é null. Carrinho sem
  // produto deixa a query `enabled:false` ⇒ 'desabilitada' ⇒ sem aviso (a pergunta não foi feita).
  const estadoCockpit = estadoDeLeitura(cockpit);
  const avisoCockpit = desatualizado(cockpit, cockpitList !== undefined)
    ?? (naoConsegui(estadoCockpit) ? estadoCockpit : null);
  const cockpitByKey = useMemo(() => {
    const m = new Map<string, LinhaCockpit>();
    cockpitItens.forEach((inp, i) => {
      const l = cockpitList?.[i];
      if (l) m.set(chaveCockpit(inp.empresa, inp.codigo, inp.tint_formula_id), l);
    });
    return m;
  }, [cockpitItens, cockpitList]);

  // Defasagem por cliente (Fase 2b): alta de custo desde a última compra DESTE cliente
  // que o preço não acompanhou → badge de repasse na linha. 1 batch por carrinho.
  // Só dispara com cliente selecionado (o hook gateia por customerUserId).
  const defasagemItens = useMemo<ItemDefasagemInput[]>(() =>
    [...obenProductItems, ...colacorProductItems]
      .map(it => ({
        empresa: it.product.account ?? '',
        codigo: it.product.omie_codigo_produto,
        preco: it.unit_price,
        qty: it.quantity,
        tint_formula_id: it.tint_formula_id ?? null,
      }))
      .filter(i => i.preco > 0 && Number.isFinite(i.codigo) && i.empresa !== ''),
    [obenProductItems, colacorProductItems],
  );
  const { defasagemByKey } = useDefasagemCliente(defasagemItens, customerUserId);

  // Régua de Preço (v1 só Oben): sinal de mercado/piso-MC por linha. A Régua é a
  // autoridade do vermelho de margem — quando abaixoPiso, o badge do cockpit recua a neutro.
  const [reguaFlag] = useFeatureFlag('regua_preco_carrinho');
  const reguaItens = useMemo<ReguaCartItem[]>(() =>
    obenProductItems
      // Tinta tem custo formula-aware (base + corantes); a RPC da Régua só conhece o
      // product.id da BASE → piso de MC subestimado (Codex P1). v1 exclui tinta — o
      // cockpit, que é formula-aware, segue cobrindo. Incluir quando a RPC somar corantes.
      .filter((it) => !it.tint_formula_id)
      .map((it) => ({
        chave: chaveCockpit(it.product.account ?? '', it.product.omie_codigo_produto, it.tint_formula_id),
        productId: it.product.id,
        qty: it.quantity,
        precoAtual: it.unit_price,
      })),
    [obenProductItems],
  );
  // F2: custo do prazo concedido (condição Oben selecionada) → levanta o piso da régua.
  // Só Oben (a régua já é Oben-only). Degrada honesto sem condição/taxa. Trocar a parcela recalcula.
  const prazoRegua = useCustoPrazoRegua('oben', condicaoPrazoOben ?? null);
  const { reguaByKey } = useReguaPreco(reguaItens, customerUserId, reguaFlag, prazoRegua);
  const { marcarExibido, marcarAplicado } = useReguaPrecoLog();

  const renderProductGroup = (items: ProductCartItem[], label: string, icon: React.ReactNode) => (
    <div>
      <p className="text-[10px] font-semibold uppercase tracking-wider text-muted-foreground mb-1.5">
        {icon}{label}
      </p>
      {items.map(item => {
        const cartIdx = getCartIndex(item);
        const chave = chaveCockpit(item.product.account ?? '', item.product.omie_codigo_produto, item.tint_formula_id);
        const health = cockpitByKey.get(chave);
        const defas: LinhaDefasagem | undefined = defasagemByKey.get(chave);
        const mostraDefasagem = defas?.status_defasagem === 'defasado' || defas?.status_defasagem === 'revisar';
        const regua = reguaByKey.get(chave);
        const reguaVermelho = regua?.sinal === 'piso'; // Régua = autoridade do vermelho de margem
        // Só suprime o vermelho FORTE do cockpit quando a Régua tem piso CONFIÁVEL (com
        // botão). Piso por CMC proxy (precoReferencia null) NÃO esconde o cockpit (Codex P1/P2).
        const cockpitSuprimido = reguaVermelho && regua?.precoReferencia != null && health?.faixa === 'vermelho';
        const invalidPrice = isInvalidProductPrice(item.unit_price);
        return (
          <div key={`${item.product.id}-${item.tint_formula_id || 'base'}`} className="space-y-1.5 mb-2">
            <div className="flex items-start justify-between gap-1.5">
              <div className="flex-1">
                <p className="text-xs font-medium leading-tight">{item.product.descricao}</p>
                {item.tint_cor_id && (
                  <div className="flex items-center gap-1 mt-0.5">
                    <Badge variant="outline" className="text-[9px] px-1 py-0 border-primary/40 text-primary">
                      🎨 {item.tint_cor_id} — {item.tint_nome_cor}
                    </Badge>
                  </div>
                )}
                {((health && health.faixa !== 'neutro' && FAIXA_UI[health.faixa]) || regua || mostraDefasagem) && (
                  <div className="mt-0.5 flex items-center gap-1 flex-wrap">
                    {health && health.faixa !== 'neutro' && FAIXA_UI[health.faixa] && (
                      <Badge
                        variant="outline"
                        className={cn('text-[9px] px-1 py-0', cockpitSuprimido ? 'text-muted-foreground border-border' : FAIXA_UI[health.faixa].cls)}
                        title={health.cmc != null ? 'Markup bruto sobre o custo (CMC) — não inclui imposto/comissão/frete/prazo' : undefined}
                      >
                        {cockpitSuprimido ? '' : FAIXA_UI[health.faixa].label}
                        {health.cmc != null && health.markup_perc != null && (
                          <span className={cn('font-mono', !cockpitSuprimido && 'ml-1')}>
                            {Math.round(health.markup_perc)}%{health.folga_reais != null ? ` · ${fmt(health.folga_reais)}` : ''}
                          </span>
                        )}
                      </Badge>
                    )}
                    {mostraDefasagem && defas && (
                      defas.status_defasagem === 'defasado' ? (
                        <Badge
                          variant="outline"
                          className="text-[9px] px-1 py-0 text-status-warning"
                          title="Custo subiu desde a última compra deste cliente e o preço não acompanhou — preço de equilíbrio preserva o markup anterior"
                        >
                          {defas.alta_custo_perc != null ? `custo +${Math.round(defas.alta_custo_perc)}%` : 'custo subiu'}
                          {defas.p_req != null && <span className="font-mono ml-1">· repassar p/ {fmt(defas.p_req)}</span>}
                        </Badge>
                      ) : (
                        <Badge
                          variant="outline"
                          className="text-[9px] px-1 py-0 text-muted-foreground border-border"
                          title="Âncora incerta (custo/quantidade) — revisar antes de repassar"
                        >
                          revisar
                        </Badge>
                      )
                    )}
                    {regua && (
                      <ReguaPrecoSinal
                        result={regua}
                        precoAtual={item.unit_price}
                        contexto={{ produto: item.product.descricao, cliente: customerName, qty: item.quantity }}
                        onExibido={(r) => marcarExibido(chave, {
                          account: 'oben', customerUserId: customerUserId!, productId: item.product.id,
                          quantity: item.quantity, precoAtual: item.unit_price,
                          prazoDias: prazoRegua.prazoDias, result: r,
                        })}
                        onAplicar={(preco) => { onUpdateProductPrice(cartIdx, preco); marcarAplicado(chave, customerUserId!, preco); }}
                      />
                    )}
                  </div>
                )}
              </div>
              <button
                type="button"
                onClick={() => onRemoveFromCart(cartIdx)}
                aria-label={`Remover ${item.product.descricao}${item.tint_cor_id ? ` (cor ${item.tint_cor_id})` : ''}`}
                // C7 (rodada 2): ≥44px no toque (antes 14px de ícone + 24px de padding = 38px).
                className="group shrink-0 -m-1.5 p-1.5 inline-flex items-center justify-center rounded-md focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-ring [@media(pointer:coarse)]:h-11 [@media(pointer:coarse)]:w-11 [@media(pointer:coarse)]:p-0 [@media(pointer:coarse)]:-m-2.5"
              >
                <Trash2 className="w-3.5 h-3.5 text-muted-foreground group-hover:text-destructive" aria-hidden />
              </button>
            </div>
            {/* Toque: os botões de 44px tomam a linha; preço e total descem para a de baixo, senão o
                preço encolhe até sumir e o total sai do cartão. */}
            <div data-testid="linha-preco" className="flex items-center gap-2 [@media(pointer:coarse)]:flex-wrap">
              <div className="flex items-center gap-0.5">
                <Button size="sm" variant="outline" className="h-6 w-6 p-0 [@media(pointer:coarse)]:h-11 [@media(pointer:coarse)]:w-11" onClick={() => onUpdateQuantity(cartIdx, -1)} aria-label={`Diminuir quantidade de ${item.product.descricao}`}>
                  <Minus className="w-3 h-3" aria-hidden />
                </Button>
                <QuantidadeInput
                  value={item.quantity}
                  aria-label={`Quantidade de ${item.product.descricao}${item.tint_cor_id ? ` (cor ${item.tint_cor_id})` : ''}`}
                  onCommit={qtd => onUpdateQuantity(cartIdx, qtd - item.quantity)}
                  className="h-6 w-12 text-xs text-center p-0 [@media(pointer:coarse)]:h-11 [@media(pointer:coarse)]:w-14"
                />
                <Button size="sm" variant="outline" className="h-6 w-6 p-0 [@media(pointer:coarse)]:h-11 [@media(pointer:coarse)]:w-11" onClick={() => onUpdateQuantity(cartIdx, 1)} aria-label={`Aumentar quantidade de ${item.product.descricao}`}>
                  <Plus className="w-3 h-3" aria-hidden />
                </Button>
              </div>
              <div className="flex items-center gap-0.5 flex-1 [@media(pointer:coarse)]:basis-[11rem]">
                <span className="text-[10px] text-muted-foreground">R$</span>
                <PriceInput value={item.unit_price} invalid={invalidPrice} onValueChange={(preco) => onUpdateProductPrice(cartIdx, preco)} confirmarAoSair={!!item.tint_cor_id} aria-label={item.tint_cor_id ? `Preço da cor ${item.tint_cor_id}` : undefined} className={cn('h-6 text-xs [@media(pointer:coarse)]:h-11 [@media(pointer:coarse)]:min-w-[5.5rem]', invalidPrice && 'border-status-error focus-visible:ring-status-error')} />
                {item.tint_cor_id && onUpdateTintDiscount && (
                  <>
                    <PriceInput
                      value={item.tint_discount_pct ?? 0}
                      formatar={fmtPct}
                      confirmarAoSair
                      onValueChange={(pct) => onUpdateTintDiscount(cartIdx, pct)}
                      aria-label={`Desconto da cor ${item.tint_cor_id} (%)`}
                      className="h-6 w-14 text-xs text-right [@media(pointer:coarse)]:h-11 [@media(pointer:coarse)]:w-16 [@media(pointer:coarse)]:px-2"
                    />
                    <span className="text-[10px] text-muted-foreground">%</span>
                  </>
                )}
              </div>
              <span className="text-xs font-semibold shrink-0">{fmt(item.quantity * item.unit_price)}</span>
            </div>
            {item.tint_cor_id && (item.tint_discount_pct ?? 0) > 0 && item.tint_preco_sem_desconto != null && (
              <p className="text-[10px] text-muted-foreground">
                {fmtPct(item.tint_discount_pct ?? 0)}% de desconto sobre {fmt(item.tint_preco_sem_desconto)}
              </p>
            )}
          </div>
        );
      })}
    </div>
  );

  return (
    // C3 (rodada 2): sem rolagem própria — `max-h-[50vh]` + `overflow-y-auto` prendia o dedo dentro
    // do carrinho no celular. A página rola; o total e o Enviar ficam na barra fixa (BarraEnvioPedido).
    <Card>
      <CardHeader className="pb-2">
        <CardTitle className="text-sm flex items-center gap-2">
          <ShoppingCart className="w-4 h-4" />
          Carrinho
          {cart.length > 0 && <Badge variant="secondary" className="text-[10px] px-1.5 py-0">{cart.length}</Badge>}
        </CardTitle>
      </CardHeader>
      <CardContent>
        {cart.length === 0 ? (
          <EmptyState
            tone="operational"
            icon={ShoppingCart}
            title="Carrinho vazio"
            description={customerName
              ? 'Adicione itens pelas abas ou pelo assistente.'
              : 'Escolha o cliente para ver preços e adicionar itens.'}
            className="py-6"
          />
        ) : (
          <div className="space-y-3">
            {avisoCockpit && (
              <AvisoLeituraFalhou
                oque="a margem dos itens do carrinho"
                estado={avisoCockpit}
                testId="aviso-cockpit-carrinho"
                className="mb-0"
              />
            )}
            {obenProductItems.length > 0 && renderProductGroup(obenProductItems, 'Oben', <Building2 className="w-3 h-3 inline mr-1" />)}
            {onAplicarDescontoCores && obenProductItems.filter((i) => i.tint_cor_id).length >= 2 && (
              <DescontoCoresPedido
                nCores={obenProductItems.filter((i) => i.tint_cor_id).length}
                onAplicar={onAplicarDescontoCores}
              />
            )}

            {colacorProductItems.length > 0 && (
              <>
                {obenProductItems.length > 0 && <Separator className="my-2" />}
                {renderProductGroup(colacorProductItems, 'Colacor Produtos', <Building2 className="w-3 h-3 inline mr-1" />)}
              </>
            )}

            {serviceItems.length > 0 && (
              <div>
                {(obenProductItems.length > 0 || colacorProductItems.length > 0) && <Separator className="my-2" />}
                <p className="text-[10px] font-semibold uppercase tracking-wider text-muted-foreground mb-1.5">
                  <Scissors className="w-3 h-3 inline mr-1" />Afiação
                </p>
                {serviceItems.map(item => {
                  const price = getServicePrice(item);
                  return (
                    <div key={item.userTool.id} className="mb-1.5">
                      <div className="flex items-center justify-between">
                        <div className="flex-1 min-w-0">
                          <p className="text-xs font-medium truncate">{getToolName(item.userTool)}</p>
                          <p className="text-[10px] text-muted-foreground truncate">
                            {item.quantity}x {item.servico?.descricao || 'Selecione serviço'}
                          </p>
                          {item.notes && <p className="text-[10px] text-muted-foreground italic truncate">Obs: {item.notes}</p>}
                        </div>
                        {price !== null && price > 0 ? (
                          <span className="text-xs font-semibold shrink-0">{fmt(price * item.quantity)}</span>
                        ) : (
                          <span className="text-[10px] text-muted-foreground italic shrink-0">A orçar</span>
                        )}
                      </div>
                    </div>
                  );
                })}
                <div className="mt-1.5 pt-1.5 border-t border-dashed">
                  <p className="text-[10px] text-muted-foreground">
                    📦 {DELIVERY_OPTIONS[deliveryOption].label}
                    {deliveryOption !== 'balcao' && selectedTimeSlot && (
                      <> • {TIME_SLOTS.find(s => s.id === selectedTimeSlot)?.label}</>
                    )}
                  </p>
                </div>
              </div>
            )}

            <Separator />

            {obenProductItems.length > 0 && (
              <div className="flex justify-between text-xs">
                <span className="text-muted-foreground">Oben</span>
                <span className="font-medium">{fmt(obenSubtotal)}</span>
              </div>
            )}
            {colacorProductItems.length > 0 && (
              <div className="flex justify-between text-xs">
                <span className="text-muted-foreground">Colacor Prod.</span>
                <span className="font-medium">{fmt(colacorProdSubtotal)}</span>
              </div>
            )}
            {serviceItems.length > 0 && (
              <div className="flex justify-between text-xs">
                <span className="text-muted-foreground">Afiação</span>
                <span className="font-medium">{serviceSubtotal > 0 ? fmt(serviceSubtotal) : 'A orçar'}</span>
              </div>
            )}
            <div className="flex justify-between items-center">
              <span className="text-sm font-bold">{rotuloTotal(totalEstimated, servicosAOrcar).rotulo}</span>
              <span className="text-sm font-bold">{rotuloTotal(totalEstimated, servicosAOrcar).valor}</span>
            </div>

            <div className="flex flex-wrap gap-1">
              {obenProductItems.length > 0 && <Badge variant="outline" className="text-[9px]"><Building2 className="w-2.5 h-2.5 mr-0.5" />Oben</Badge>}
              {colacorProductItems.length > 0 && <Badge variant="outline" className="text-[9px]"><Building2 className="w-2.5 h-2.5 mr-0.5" />Colacor</Badge>}
              {serviceItems.length > 0 && <Badge variant="outline" className="text-[9px]"><Scissors className="w-2.5 h-2.5 mr-0.5" />Afiação</Badge>}
            </div>
          </div>
        )}
      </CardContent>
    </Card>
  );
}
