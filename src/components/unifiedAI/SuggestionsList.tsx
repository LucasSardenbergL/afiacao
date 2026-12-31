// Lista de sugestões da IA. Todo PRODUTO lido passa por aqui, inclusive o certo (#4413 PR 3): o
// vendedor confirma um a um. O texto pede conferência; não diz que a busca falhou.
// Extraída verbatim de src/components/UnifiedAIAssistant.tsx (god-component split).
import { Package, Wrench, Lightbulb, Plus, Pencil } from 'lucide-react';
import { Button } from '@/components/ui/button';
import { Badge } from '@/components/ui/badge';
import { type AISuggestion, type Product, type UserTool } from './types';
import { getToolName } from './helpers';
import { PrecoNascimentoIA } from './PrecoNascimentoIA';
import { SeloQuantidadeInferida } from './RelatorioIA';
import { quantidadeEcoaProduto } from './correcao-painel';

interface SuggestionsListProps {
  suggestions: AISuggestion[];
  catalog: Product[];
  userTools: UserTool[];
  hasCustomerSelected: boolean;
  onAccept: (suggestion: AISuggestion) => void;
  /** PR 3.2: leva a sugestão de produto à lista editável (quantidade/produto) em vez de adicionar já. */
  onRevisar?: (suggestion: AISuggestion) => void;
  /** Preço com que o item VAI nascer no carrinho (getProductPrice) — o único que o painel exibe. */
  precoNascimentoPorId: (productId: string) => number | null;
  /** Preço de partida não firme: sem número e com o ADD bloqueado (mesmo gate da lista). */
  precoLoading?: boolean;
}

export function SuggestionsList({
  suggestions,
  catalog,
  userTools,
  hasCustomerSelected,
  onAccept,
  onRevisar,
  precoNascimentoPorId,
  precoLoading = false,
}: SuggestionsListProps) {
  return (
    <div className="space-y-2 pt-2 border-t border-border">
      <p className="text-xs font-medium text-status-warning flex items-center gap-1.5">
        <Lightbulb className="w-3.5 h-3.5" /> Sugestões ({suggestions.length})
      </p>
      <p className="text-xs text-muted-foreground">
        Confira produto e quantidade antes de adicionar. Se houver mais de uma opção, escolha a certa.
      </p>
      {suggestions.map((sug, idx) => {
        const prod = sug.type === 'product' && sug.product_id ? catalog.find(p => p.id === sug.product_id) : null;
        const tool = sug.type === 'service' && sug.userToolId ? userTools.find(t => t.id === sug.userToolId) : null;
        return (
          <div key={idx} className="bg-status-warning-bg rounded-lg p-3 border border-status-warning/30">
            <div className="flex justify-between items-start gap-2">
              <div className="flex-1 min-w-0">
                <div className="flex items-center gap-1.5">
                  {sug.type === 'product' ? (
                    <Package className="w-3.5 h-3.5 text-status-warning flex-shrink-0" />
                  ) : (
                    <Wrench className="w-3.5 h-3.5 text-status-warning flex-shrink-0" />
                  )}
                  <p className="font-medium text-sm truncate">
                    {prod?.descricao || (tool ? getToolName(tool) : sug.descricao)}
                  </p>
                </div>
                <p className="text-xs text-status-warning mt-1 italic">
                  💡 {sug.reason}
                </p>
                {sug.notes && <p className="text-xs text-muted-foreground mt-0.5 italic">Obs: {sug.notes}</p>}
                {sug.type === 'product' && prod && (
                  <div className="flex items-center gap-2 mt-1">
                    {/* A conta é a do PRODUTO do catálogo, a mesma em que o item nasce (revisão do Codex, P0):
                        pela `sug.account` ausente, o selo dizia "Oben" e o item entrava na Colacor. */}
                    <Badge variant="outline" className="text-[10px]">{prod.account === 'colacor' ? 'Colacor' : 'Oben'}</Badge>
                    <PrecoNascimentoIA
                      productId={sug.product_id}
                      precoNascimentoPorId={precoNascimentoPorId}
                      precoLoading={precoLoading}
                    />
                    {sug.quantity != null && (
                      <span className="text-xs text-muted-foreground">Qtd {sug.quantity}</span>
                    )}
                    {/* O selo confere o produto que o cartão MOSTRA (catálogo atual), não só o da análise — Codex r4 do PR 3. */}
                    {sug.quantity != null && <SeloQuantidadeInferida inferida={sug.quantidade_inferida || quantidadeEcoaProduto(sug.quantity, prod)} />}
                  </div>
                )}
                {sug.type === 'service' && sug.servico_descricao && (
                  <p className="text-xs text-muted-foreground mt-0.5">Serviço: {sug.servico_descricao}</p>
                )}
                {/* A quantidade do serviço aparece ANTES do aceite, como a do produto (revisão do Codex, P0). */}
                {sug.type === 'service' && (
                  <div className="flex items-center gap-2 mt-1">
                    <span className="text-xs text-muted-foreground">Qtd {sug.quantity ?? 1}</span>
                    <SeloQuantidadeInferida inferida={sug.quantity == null || sug.quantidade_inferida !== false} />
                  </div>
                )}
              </div>
              <div className="flex flex-col gap-1 flex-shrink-0">
              {onRevisar && sug.type === 'product' && (
                <Button
                  size="sm"
                  variant="ghost"
                  className="text-xs"
                  onClick={() => onRevisar(sug)}
                  aria-label={`${prod ? 'Revisar' : 'Escolher produto para'} ${prod?.descricao || sug.descricao}`}
                >
                  <Pencil className="w-3 h-3 mr-1" />
                  {prod ? 'Revisar' : 'Escolher produto'}
                </Button>
              )}
              {/* #4413 (P0-4): sugestão de produto SEM SKU do catálogo não tem "Adicionar" — o vendedor escolhe
                  o produto pela busca ("Escolher produto"); nada entra adivinhado pelo texto. */}
              {hasCustomerSelected && !(sug.type === 'product' && !prod) && (
                <Button
                  size="sm"
                  variant="outline"
                  className="flex-shrink-0 text-xs border-status-warning/40 hover:bg-status-warning/10"
                  onClick={() => onAccept(sug)}
                  // Mesmo gate do ADD da lista: nascer antes do preço de partida firmar não é determinístico.
                  disabled={precoLoading}
                  title={precoLoading ? 'Aguardando o preço de partida do cliente…' : undefined}
                >
                  <Plus className="w-3 h-3 mr-1" />
                  Adicionar
                </Button>
              )}
              </div>
            </div>
          </div>
        );
      })}
    </div>
  );
}
