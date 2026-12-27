// Painel de resultado da análise da IA (cliente, produtos, serviços, sugestões, avisos).
// Extraído verbatim de src/components/UnifiedAIAssistant.tsx (god-component split).
import { Sparkles, X, Check } from 'lucide-react';
import { Button } from '@/components/ui/button';
import {
  type AISuggestion,
  type AICustomerMatch,
  type AIDescartado,
  type Product,
  type RelatorioAdicaoIA,
  type UserTool,
} from './types';
import { IdentifiedCustomerCard } from './IdentifiedCustomerCard';
import { IdentifiedProductsList, IdentifiedServicesList } from './IdentifiedItemsLists';
import { SuggestionsList } from './SuggestionsList';
import { DescartadosIALista, RelatorioAdicaoLista } from './RelatorioIA';
import { limparMensagemIA } from './helpers';
import { type ItemPainelProduto, type ItemPainelServico, motivoBloqueio } from './correcao-painel';

interface AIResultPanelProps {
  aiMessage: string;
  aiFallbackActive: boolean;
  onClear: () => void;
  onAnalyze: () => void;
  isAnalyzing: boolean;
  identifiedCustomer: AICustomerMatch | null;
  hasCustomerSelected: boolean;
  onConfirmCustomer: () => void;
  identifiedProducts: ItemPainelProduto[];
  catalog: Product[];
  onRemoveProduct: (idx: number) => void;
  identifiedServices: ItemPainelServico[];
  /** PR 3.2: correção antes de adicionar. Obrigatórios: sem eles o painel volta a ser só leitura. */
  onEditarQuantidadeProduto: (idx: number, texto: string) => void;
  onEditarQuantidadeServico: (idx: number, texto: string) => void;
  onTrocarProduto: (idx: number, productId: string, origem: 'candidato' | 'busca' | 'conta') => void;
  onRemoveService: (idx: number) => void;
  onRevisarSugestao: (suggestion: AISuggestion) => void;
  userTools: UserTool[];
  isLoading: boolean;
  onConfirmItems: () => void;
  suggestions: AISuggestion[];
  onAcceptSuggestion: (suggestion: AISuggestion) => void;
  /** Preço com que o item VAI nascer no carrinho (getProductPrice) — o único que o painel exibe. */
  precoNascimentoPorId: (productId: string) => number | null;
  /** Preço de partida não firme: sem número e ADD de PRODUTO bloqueado (mesmo gate da lista). */
  precoLoading?: boolean;
  /** PR 3.1: o que a edge descartou da análise, com o motivo. */
  descartadosIA?: AIDescartado[];
  /** PR 3.1: o desfecho, por item, da última adição ao carrinho. */
  relatorio?: RelatorioAdicaoIA | null;
}

export function AIResultPanel({
  aiMessage,
  aiFallbackActive,
  onClear,
  onAnalyze,
  isAnalyzing,
  identifiedCustomer,
  hasCustomerSelected,
  onConfirmCustomer,
  identifiedProducts,
  catalog,
  onRemoveProduct,
  identifiedServices,
  onEditarQuantidadeProduto,
  onEditarQuantidadeServico,
  onTrocarProduto,
  onRemoveService,
  onRevisarSugestao,
  userTools,
  isLoading,
  onConfirmItems,
  suggestions,
  onAcceptSuggestion,
  precoNascimentoPorId,
  precoLoading = false,
  descartadosIA = [],
  relatorio = null,
}: AIResultPanelProps) {
  // Ausente ≠ 1: com um item sem quantidade (ou sem produto) o botão não adiciona nada.
  const bloqueados = identifiedProducts.filter(p => motivoBloqueio(p)).length
    + identifiedServices.filter(s => motivoBloqueio(s)).length;
  const aguardandoPreco = precoLoading && identifiedProducts.length > 0;
  return (
    <div className="bg-primary/5 border border-primary/20 rounded-lg p-4 space-y-3">
      <div className="flex items-start justify-between gap-2">
        <div className="flex items-center gap-2 text-primary">
          <Sparkles className="w-4 h-4" />
          <span className="text-sm font-medium">Resultado da IA</span>
        </div>
        <button onClick={onClear} className="p-1 text-muted-foreground hover:text-foreground">
          <X className="w-4 h-4" />
        </button>
      </div>

      <p className="text-sm text-foreground whitespace-pre-line">{limparMensagemIA(aiMessage)}</p>

      {relatorio && <RelatorioAdicaoLista relatorio={relatorio} />}

      {/* Retry button when AI fallback is active */}
      {aiFallbackActive && (
        <Button variant="outline" size="sm" onClick={onAnalyze} disabled={isAnalyzing} className="gap-2">
          <Sparkles className="w-3.5 h-3.5" />
          Tentar novamente
        </Button>
      )}

      {/* Customer identified */}
      {identifiedCustomer && !hasCustomerSelected && (
        <IdentifiedCustomerCard customer={identifiedCustomer} onConfirm={onConfirmCustomer} />
      )}

      {/* Products */}
      {identifiedProducts.length > 0 && (
        <IdentifiedProductsList
          items={identifiedProducts}
          catalog={catalog}
          onRemove={onRemoveProduct}
          precoNascimentoPorId={precoNascimentoPorId}
          precoLoading={precoLoading}
          onEditarQuantidade={onEditarQuantidadeProduto}
          onTrocarProduto={onTrocarProduto}
        />
      )}

      {/* Services */}
      {identifiedServices.length > 0 && (
        <IdentifiedServicesList
          items={identifiedServices}
          userTools={userTools}
          onEditarQuantidade={onEditarQuantidadeServico}
          onRemove={onRemoveService}
        />
      )}

      {(identifiedProducts.length > 0 || identifiedServices.length > 0) && hasCustomerSelected && (
        <Button
          onClick={onConfirmItems}
          className="w-full"
          // Produto não nasce antes do preço de partida firmar (mesmo gate do ADD da lista); serviço
          // não depende dele.
          disabled={isLoading || aguardandoPreco || bloqueados > 0}
          title={
            aguardandoPreco ? 'Aguardando o preço de partida do cliente…'
              : bloqueados > 0 ? `${bloqueados} item(ns) sem quantidade ou produto` : undefined
          }
        >
          <Check className="w-4 h-4 mr-2" />
          Adicionar {identifiedProducts.length + identifiedServices.length} item(ns) ao Pedido
        </Button>
      )}

      {(identifiedProducts.length > 0 || identifiedServices.length > 0) && !hasCustomerSelected && !identifiedCustomer && (
        <p className="text-xs text-status-warning bg-status-warning-bg p-2 rounded">
          ⚠️ Selecione o cliente primeiro para adicionar os itens ao pedido.
        </p>
      )}

      {(identifiedProducts.length > 0 || identifiedServices.length > 0) && !hasCustomerSelected && identifiedCustomer && (
        <p className="text-xs text-status-warning bg-status-warning-bg p-2 rounded">
          ⚠️ Clique em "Selecionar" no cliente acima para depois adicionar os itens.
        </p>
      )}

      <DescartadosIALista itens={descartadosIA} />

      {/* Suggestions */}
      {suggestions.length > 0 && (
        <SuggestionsList
          suggestions={suggestions}
          catalog={catalog}
          userTools={userTools}
          hasCustomerSelected={hasCustomerSelected}
          onAccept={onAcceptSuggestion}
          onRevisar={onRevisarSugestao}
          precoNascimentoPorId={precoNascimentoPorId}
          precoLoading={precoLoading}
        />
      )}
    </div>
  );
}
