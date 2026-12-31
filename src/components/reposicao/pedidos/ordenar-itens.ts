// Ordem dos itens do pedido de compra: pareto de valor (padrão) ou alfabética.
import { quantidadeCompraCanonica } from '@/lib/reposicao/qtde-portal';

export type OrdemItens = 'valor' | 'alfabetica';

export const ORDEM_ITENS_PADRAO: OrdemItens = 'valor';

type ItemOrdenavel = {
  id: number;
  sku_descricao: string | null;
  qtde_sugerida: number | null;
  qtde_final: number | null;
  preco_unitario: number | null;
  fator_embalagem_portal?: number | null;
};

// Valor GRAVADO, de propósito, e não o que está sendo digitado: ordenar pelo valor em edição faria a
// linha pular de lugar a cada tecla, e o próximo clique cairia em outro item. Reordena ao recarregar.
// Sem preço não há valor (≠ R$ 0): null, e vai para o fim.
function valorGravado(it: ItemOrdenavel): number | null {
  if (it.preco_unitario == null) return null;
  return quantidadeCompraCanonica(it.qtde_final ?? it.qtde_sugerida, it.fator_embalagem_portal) * Number(it.preco_unitario);
}

function porDescricao(a: ItemOrdenavel, b: ItemOrdenavel): number {
  if (!a.sku_descricao || !b.sku_descricao) {
    return Number(!a.sku_descricao) - Number(!b.sku_descricao) || a.id - b.id;
  }
  return a.sku_descricao.localeCompare(b.sku_descricao, 'pt-BR', { numeric: true }) || a.id - b.id;
}

/** Devolve uma cópia ordenada; não muta a entrada (ela vem do cache da query). */
export function ordenarItens<T extends ItemOrdenavel>(itens: readonly T[], ordem: OrdemItens): T[] {
  if (ordem === 'alfabetica') return [...itens].sort(porDescricao);
  return itens
    .map((it) => ({ it, valor: valorGravado(it) }))
    .sort((a, b) => {
      if (a.valor == null || b.valor == null) {
        return Number(a.valor == null) - Number(b.valor == null) || porDescricao(a.it, b.it);
      }
      return b.valor - a.valor || porDescricao(a.it, b.it);
    })
    .map(({ it }) => it);
}
