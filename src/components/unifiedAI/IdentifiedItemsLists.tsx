// Listas de produtos e serviços identificados pela IA.
// Extraídas verbatim de src/components/UnifiedAIAssistant.tsx (god-component split).
// PR 3.2: editáveis antes de ir ao carrinho — quantidade, "Trocar produto" e remover serviço.
import { useState } from 'react';
import { X, Package, Wrench, ArrowLeftRight } from 'lucide-react';
import { Button } from '@/components/ui/button';
import { Badge } from '@/components/ui/badge';
import { Input } from '@/components/ui/input';
import { type Product, type UserTool } from './types';
import { getToolName } from './helpers';
import { PrecoNascimentoIA } from './PrecoNascimentoIA';
import { SeloQuantidadeInferida } from './RelatorioIA';
import { TrocarProdutoIA } from './TrocarProdutoIA';
import { type ItemPainelProduto, type ItemPainelServico, motivoBloqueio, seloDoItem } from './correcao-painel';

/** Campo de quantidade do painel: texto cru, vazio/inválido bloqueia o item (nunca vira 1). */
function QuantidadePainel({
  item, rotulo, onEditar,
}: {
  item: ItemPainelProduto | ItemPainelServico;
  rotulo: string;
  onEditar?: (texto: string) => void;
}) {
  if (!onEditar) {
    return (
      <span className="bg-primary/10 text-primary text-xs font-medium px-2 py-1 rounded">
        Qtd: {item.quantity ?? '—'}
      </span>
    );
  }
  return (
    <div className="flex items-center gap-1">
      <span className="text-[10px] text-muted-foreground">Qtd:</span>
      <Input
        type="text"
        inputMode="numeric"
        pattern="[0-9]*"
        enterKeyHint="done"
        value={item.quantidadeTexto ?? (item.quantity === null ? '' : String(item.quantity))}
        onChange={e => onEditar(e.target.value)}
        aria-label={`Quantidade de ${rotulo}`}
        aria-invalid={item.quantity === null}
        className="h-7 w-16 text-xs text-center [@media(pointer:coarse)]:h-11"
      />
    </div>
  );
}

function AvisoBloqueio({ item }: { item: ItemPainelProduto | ItemPainelServico }) {
  const motivo = motivoBloqueio(item);
  if (!motivo) return null;
  return (
    <p className="text-xs text-status-error mt-1" role="alert" data-testid="bloqueio-item-ia">
      {motivo} para adicionar este item.
    </p>
  );
}

interface IdentifiedProductsListProps {
  items: ItemPainelProduto[];
  catalog: Product[];
  onRemove: (idx: number) => void;
  /** Preço com que o item VAI nascer no carrinho (getProductPrice) — o único que o painel exibe. */
  precoNascimentoPorId: (productId: string) => number | null;
  precoLoading?: boolean;
  /** PR 3.2: sem estes, a lista é só leitura. */
  onEditarQuantidade?: (idx: number, texto: string) => void;
  onTrocarProduto?: (idx: number, productId: string, origem: 'candidato' | 'busca' | 'conta') => void;
}

/**
 * #4413 (P0-2): a quantidade mudou e o produto existe nas duas contas — o vendedor escolhe a conta, vendo
 * o saldo e o preço com que o item nasce em cada uma. Nada é trocado sozinho.
 */
function EscolhaDeConta({
  ids, catalog, precoNascimentoPorId, precoLoading, onEscolher,
}: {
  ids: string[];
  catalog: Product[];
  precoNascimentoPorId: (productId: string) => number | null;
  precoLoading: boolean;
  onEscolher: (id: string) => void;
}) {
  const opcoes = ids.map(id => catalog.find(p => p.id === id)).filter((p): p is Product => !!p);
  return (
    <div className="mt-1.5 flex flex-wrap gap-1.5" data-testid="escolha-conta-ia">
      {opcoes.map(p => (
        <Button key={p.id} type="button" size="sm" variant="outline" className="h-auto py-1 px-2 text-xs gap-1.5"
          // Sem os dois preços à vista, a escolha não é informada (Codex r4 do PR 2).
          disabled={precoLoading}
          onClick={() => onEscolher(p.id)}
          aria-label={`Usar a conta ${p.account === 'colacor' ? 'Colacor' : 'Oben'} para ${p.descricao}`}>
          <span className="font-medium">{p.account === 'colacor' ? 'Colacor' : 'Oben'}</span>
          <span className="text-muted-foreground">
            {typeof p.estoque === 'number' ? `saldo ${p.estoque}` : 'saldo não informado'}
          </span>
          <PrecoNascimentoIA productId={p.id} precoNascimentoPorId={precoNascimentoPorId} precoLoading={precoLoading} />
        </Button>
      ))}
    </div>
  );
}

function LinhaProduto({
  item, idx, catalog, onRemove, precoNascimentoPorId, precoLoading, onEditarQuantidade, onTrocarProduto,
}: Omit<IdentifiedProductsListProps, 'items'> & { item: ItemPainelProduto; idx: number; precoLoading: boolean }) {
  const semProduto = !item.product_id;
  const [trocando, setTrocando] = useState(false);
  const prod = catalog.find(p => p.id === item.product_id);
  const rotulo = prod?.descricao || item.descricao || item.codigo;
  const aberto = trocando || (semProduto && !!onTrocarProduto);
  return (
    <div className="bg-background rounded-lg p-3 border border-border" data-testid="item-produto-ia">
      <div className="flex justify-between items-start">
        <div className="flex-1 min-w-0">
          <p className="font-medium text-sm truncate">{rotulo}</p>
          <div className="flex items-center gap-2 mt-0.5">
            {!semProduto && (
              <Badge variant="outline" className="text-[10px]">{item.account === 'colacor' ? 'Colacor' : 'Oben'}</Badge>
            )}
            <PrecoNascimentoIA
              productId={item.product_id}
              precoNascimentoPorId={precoNascimentoPorId}
              precoLoading={precoLoading}
            />
          </div>
          {item.notes && <p className="text-xs text-muted-foreground mt-1 italic">Obs: {item.notes}</p>}
        </div>
        <div className="flex items-center gap-1.5">
          <SeloQuantidadeInferida inferida={seloDoItem(item, catalog)} />
          <QuantidadePainel item={item} rotulo={rotulo}
            onEditar={onEditarQuantidade ? texto => onEditarQuantidade(idx, texto) : undefined} />
          <Button
            size="sm"
            variant="ghost"
            className="h-6 w-6 p-0 text-muted-foreground hover:text-destructive"
            onClick={() => onRemove(idx)}
            aria-label={`Remover ${rotulo}`}
          >
            <X className="w-3.5 h-3.5" />
          </Button>
        </div>
      </div>
      <AvisoBloqueio item={item} />
      {onTrocarProduto && item.contasAConferir && item.contasAConferir.length > 0 && (
        <EscolhaDeConta
          ids={item.contasAConferir}
          catalog={catalog}
          precoNascimentoPorId={precoNascimentoPorId}
          precoLoading={precoLoading}
          onEscolher={id => onTrocarProduto(idx, id, 'conta')}
        />
      )}
      {onTrocarProduto && !semProduto && (
        <Button type="button" size="sm" variant="ghost" className="h-7 px-2 mt-1 text-xs gap-1"
          onClick={() => setTrocando(v => !v)} aria-expanded={trocando}>
          <ArrowLeftRight className="w-3 h-3" /> Trocar produto
        </Button>
      )}
      {onTrocarProduto && aberto && (
        <TrocarProdutoIA
          atualId={item.product_id}
          candidatos={item.candidatos ?? []}
          catalog={catalog}
          termoInicial={item.termoBusca}
          onEscolher={(id, origem) => { onTrocarProduto(idx, id, origem); setTrocando(false); }}
          precoNascimentoPorId={precoNascimentoPorId}
          precoLoading={precoLoading}
        />
      )}
    </div>
  );
}

export function IdentifiedProductsList({
  items, catalog, onRemove, precoNascimentoPorId, precoLoading = false, onEditarQuantidade, onTrocarProduto,
}: IdentifiedProductsListProps) {
  return (
    <div className="space-y-1.5">
      <p className="text-xs font-medium text-muted-foreground flex items-center gap-1.5">
        <Package className="w-3.5 h-3.5" /> Produtos ({items.length})
      </p>
      {items.map((item, idx) => (
        <LinhaProduto
          key={item.chave ?? idx}
          item={item}
          idx={idx}
          catalog={catalog}
          onRemove={onRemove}
          precoNascimentoPorId={precoNascimentoPorId}
          precoLoading={precoLoading}
          onEditarQuantidade={onEditarQuantidade}
          onTrocarProduto={onTrocarProduto}
        />
      ))}
    </div>
  );
}

interface IdentifiedServicesListProps {
  items: ItemPainelServico[];
  userTools: UserTool[];
  /** PR 3.2: sem estes, a lista é só leitura. */
  onEditarQuantidade?: (idx: number, texto: string) => void;
  onRemove?: (idx: number) => void;
}

export function IdentifiedServicesList({ items, userTools, onEditarQuantidade, onRemove }: IdentifiedServicesListProps) {
  return (
    <div className="space-y-1.5">
      <p className="text-xs font-medium text-muted-foreground flex items-center gap-1.5">
        <Wrench className="w-3.5 h-3.5" /> Serviços de Afiação ({items.length})
      </p>
      {items.map((item, idx) => {
        const tool = userTools.find(t => t.id === item.userToolId);
        const nome = tool ? getToolName(tool) : 'Ferramenta';
        return (
          <div key={item.chave ?? idx} className="bg-background rounded-lg p-3 border border-border" data-testid="item-servico-ia">
            <div className="flex justify-between items-start">
              <div className="flex-1 min-w-0">
                <p className="font-medium text-sm">{nome}</p>
                <p className="text-xs text-muted-foreground">Serviço: {item.servico_descricao}</p>
                {item.notes && <p className="text-xs text-muted-foreground mt-1 italic">Obs: {item.notes}</p>}
              </div>
              <div className="flex items-center gap-1.5">
                <SeloQuantidadeInferida inferida={item.quantidade_inferida} />
                <QuantidadePainel item={item} rotulo={nome}
                  onEditar={onEditarQuantidade ? texto => onEditarQuantidade(idx, texto) : undefined} />
                {onRemove && (
                  <Button
                    size="sm"
                    variant="ghost"
                    className="h-6 w-6 p-0 text-muted-foreground hover:text-destructive"
                    onClick={() => onRemove(idx)}
                    aria-label={`Remover serviço ${nome}`}
                  >
                    <X className="w-3.5 h-3.5" />
                  </Button>
                )}
              </div>
            </div>
            <AvisoBloqueio item={item} />
          </div>
        );
      })}
    </div>
  );
}
