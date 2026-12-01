// Preço exibido no painel do assistente de IA para um item de produto.
//
// MONEY-PATH: o painel mostra o preço com que o item VAI nascer no carrinho — o mesmo
// `getProductPrice` (= precoPartida, para o cliente SELECIONADO) que o handleUnifiedAIResult usa,
// recebido por `precoNascimentoPorId`. Até 2026-09-30 o painel exibia o `unit_price` da edge com o
// selo "Preço cliente", e com o cliente já selecionado esse número era o eco da TABELA: a tela dizia
// "preço do cliente" sobre um número que não era, e o carrinho o gravava. A edge não manda mais
// preço (a IA não precifica).
//
// Ausente ≠ número: enquanto o preço de partida não firmou (tier/config carregando) ou se o produto
// está fora do catálogo carregado, NÃO exibe número nenhum — nem a tabela, que seria fabricar o
// "preço provável" que o carrinho talvez não use.
//
// Preço que o guard de envio RECUSA (`isInvalidProductPrice`: ≤0, NaN, ±Infinity) é "Sob consulta",
// nunca "R$ 0,00/un" — mesmo rótulo da busca de produto (B4, `rotuloPrecoProduto`). Prod 01/12: o SKU
// colacor PRD04216 (DISCO DE LIXA ML GREEN 125MM P120) tem tabela 0 no Omie (o sync grava
// `valor_unitario || 0`, 431 ativos colacor + 244 oben assim), e cliente sem praticado ≤180d via
// "R$ 0,00/un". O item ainda NASCE no carrinho como na lista (o vendedor digita o preço); o envio
// segue barrado pelo guard (BarraEnvioPedido/submitOrder/submitQuote) até haver preço > 0.
import { fmt } from './helpers';
import { isInvalidProductPrice } from '@/services/orderSubmission/priceGuard';

interface PrecoNascimentoIAProps {
  productId: string | null | undefined;
  precoNascimentoPorId: (productId: string) => number | null;
  precoLoading?: boolean;
}

export function PrecoNascimentoIA({ productId, precoNascimentoPorId, precoLoading = false }: PrecoNascimentoIAProps) {
  if (precoLoading) {
    return <span className="text-[10px] text-muted-foreground">calculando preço…</span>;
  }
  const preco = productId ? precoNascimentoPorId(productId) : null;
  if (preco === null) return null;
  if (isInvalidProductPrice(preco)) {
    return <span className="text-[10px] text-status-warning">Sob consulta</span>;
  }
  return <span className="text-[10px] text-muted-foreground">{fmt(preco)}/un</span>;
}
