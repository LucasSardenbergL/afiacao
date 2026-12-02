// "Trocar produto" no painel da IA (PR 3.2): candidatos do grupo ambíguo + busca no catálogo da tela.
// Nunca adivinha: só troca quando o vendedor clica num produto. O preço exibido é o de nascimento
// (`precoNascimentoPorId`), a mesma fonte do carrinho.
import { useState } from 'react';
import { Input } from '@/components/ui/input';
import { Button } from '@/components/ui/button';
import { type Product } from './types';
import { buscarNoCatalogo } from './correcao-painel';
import { PrecoNascimentoIA } from './PrecoNascimentoIA';

interface TrocarProdutoIAProps {
  atualId: string;
  candidatos: string[];
  catalog: Product[];
  termoInicial?: string;
  onEscolher: (productId: string, origem: 'candidato' | 'busca') => void;
  precoNascimentoPorId: (productId: string) => number | null;
  precoLoading?: boolean;
  /** A conta está a confirmar (quantidade editada com par nas duas empresas): a ATUAL também é opção. */
  incluirAtual?: boolean;
}

function OpcaoProduto({
  prod, onClick, precoNascimentoPorId, precoLoading,
}: {
  prod: Product;
  onClick: () => void;
  precoNascimentoPorId: (productId: string) => number | null;
  precoLoading: boolean;
}) {
  return (
    <li className="flex items-center justify-between gap-2 py-1">
      <div className="min-w-0">
        <p className="text-xs font-medium truncate">{prod.descricao}</p>
        <div className="flex items-center gap-2">
          <span className="text-[10px] text-muted-foreground">{prod.codigo} · {prod.account === 'colacor' ? 'Colacor' : 'Oben'}</span>
          <PrecoNascimentoIA productId={prod.id} precoNascimentoPorId={precoNascimentoPorId} precoLoading={precoLoading} />
        </div>
      </div>
      <Button type="button" size="sm" variant="outline" className="h-7 text-xs shrink-0" onClick={onClick}
        aria-label={`Escolher ${prod.descricao}`}>
        Escolher
      </Button>
    </li>
  );
}

export function TrocarProdutoIA({
  atualId, candidatos, catalog, termoInicial = '', onEscolher, precoNascimentoPorId, precoLoading = false,
  incluirAtual = false,
}: TrocarProdutoIAProps) {
  const [termo, setTermo] = useState(termoInicial);
  // Confirmar a empresa ATUAL é uma escolha válida (revisão do Codex, r3): sem ela, o único botão era a outra.
  const opcoesCandidatas = candidatos
    .filter(id => incluirAtual || id !== atualId)
    .map(id => catalog.find(p => p.id === id))
    .filter((p): p is Product => !!p);
  const resultados = buscarNoCatalogo(catalog, termo).filter(p => p.id !== atualId);

  return (
    <div className="mt-2 space-y-2 border-t border-border pt-2" data-testid="trocar-produto-ia">
      {opcoesCandidatas.length > 0 && (
        <div>
          <p className="text-[10px] font-medium text-muted-foreground">Candidatos da análise</p>
          <ul>
            {opcoesCandidatas.map(p => (
              <OpcaoProduto key={p.id} prod={p} onClick={() => onEscolher(p.id, 'candidato')}
                precoNascimentoPorId={precoNascimentoPorId} precoLoading={precoLoading} />
            ))}
          </ul>
        </div>
      )}
      <Input
        type="search"
        value={termo}
        onChange={e => setTermo(e.target.value)}
        placeholder="Buscar no catálogo (código ou descrição)"
        aria-label="Buscar produto no catálogo"
        className="h-8 text-xs"
      />
      {termo.trim().length >= 2 && resultados.length === 0 && (
        <p className="text-[10px] text-muted-foreground">Nenhum produto do catálogo carregado casa com a busca.</p>
      )}
      {resultados.length > 0 && (
        <ul>
          {resultados.map(p => (
            <OpcaoProduto key={p.id} prod={p} onClick={() => onEscolher(p.id, 'busca')}
              precoNascimentoPorId={precoNascimentoPorId} precoLoading={precoLoading} />
          ))}
        </ul>
      )}
    </div>
  );
}
