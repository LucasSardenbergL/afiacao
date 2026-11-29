import type { Product } from '@/hooks/unifiedOrder/types';

/**
 * "Repetir pedido": decide, item a item do jsonb `sales_orders.items`, como o
 * pedido antigo vira carrinho novo no wizard:
 * - produto comum no catálogo → entra DIRETO (quantidade do pedido antigo,
 *   PREÇO ATUAL do cliente — decisão do founder 2026-06-09, nunca o preço velho);
 * - base tintométrica → FILA DE TINTA (o TintColorSelectDialog abre um a um,
 *   pré-buscado com a cor daquela compra — humano confirma preço/embalagem);
 * - fora do catálogo → listado pro aviso (nada some em silêncio);
 * - quantidade ilegível (ausente, ≤ 0, não-número) → listada e FORA do carrinho: ausente ≠ número,
 *   e "1" seria quantidade inventada (revisão final /sales P2-4). Fracionária legível (0,5) é mantida.
 *
 * Função pura (testada) — a busca do pedido e a aplicação ficam no wizard.
 */

interface ItemDireto {
  product: Product;
  quantidade: number;
}

export interface ItemTinta {
  product: Product;
  /** Cor do pedido antigo (pré-busca do dialog); null = base vendida sem cor gravada. */
  nomeCor: string | null;
  quantidade: number;
}

export interface PlanoReplicacao {
  diretos: ItemDireto[];
  tintas: ItemTinta[];
  /** Descrições dos itens que não puderam entrar (fora do catálogo carregado). */
  foraDoCatalogo: string[];
  /** Descrições dos itens do catálogo sem quantidade legível — não entram (nunca viram 1). */
  quantidadeIlegivel: string[];
}

interface ItemJson {
  descricao?: unknown;
  quantidade?: unknown;
  omie_codigo_produto?: unknown;
  tint_nome_cor?: unknown;
}

export function montarPlanoReplicacao(items: unknown, catalogo: Product[]): PlanoReplicacao {
  const plano: PlanoReplicacao = { diretos: [], tintas: [], foraDoCatalogo: [], quantidadeIlegivel: [] };
  if (!Array.isArray(items)) return plano;

  const porCodigo = new Map<number, Product>();
  for (const p of catalogo) porCodigo.set(p.omie_codigo_produto, p);

  for (const raw of items as ItemJson[]) {
    if (!raw || typeof raw !== 'object') continue;
    const codigo = typeof raw.omie_codigo_produto === 'number' ? raw.omie_codigo_produto : null;
    const descricao =
      typeof raw.descricao === 'string' && raw.descricao.trim() ? raw.descricao : 'Item sem descrição';
    const qtd =
      typeof raw.quantidade === 'number' && Number.isFinite(raw.quantidade) && raw.quantidade > 0
        ? raw.quantidade
        : null;

    const product = codigo != null ? porCodigo.get(codigo) : undefined;
    if (!product) {
      plano.foraDoCatalogo.push(descricao);
      continue;
    }
    if (qtd === null) {
      plano.quantidadeIlegivel.push(descricao);
      continue;
    }

    if (product.is_tintometric && product.tint_type === 'base') {
      const nomeCor =
        typeof raw.tint_nome_cor === 'string' && raw.tint_nome_cor.trim() ? raw.tint_nome_cor.trim() : null;
      plano.tintas.push({ product, nomeCor, quantidade: qtd });
    } else {
      plano.diretos.push({ product, quantidade: qtd });
    }
  }

  return plano;
}

export interface ResumoReplicacao {
  /** sucesso: algo entrou; aviso: nada entrou mas há item que ficou de fora; info: pedido sem itens. */
  tipo: 'sucesso' | 'aviso' | 'info';
  titulo: string;
  descricao: string | undefined;
}

/** Texto do toast do "Repetir pedido": conta TUDO o que ficou de fora, com o motivo. */
export function resumoDaReplicacao(plano: PlanoReplicacao, pv: string): ResumoReplicacao {
  const rotulo = `Pedido${pv ? ` ${pv}` : ''}`;
  const partes = [
    plano.diretos.length > 0 ? `${plano.diretos.length} no carrinho` : null,
    plano.tintas.length > 0 ? `${plano.tintas.length} de tinta pra confirmar a cor` : null,
    plano.foraDoCatalogo.length > 0 ? `${plano.foraDoCatalogo.length} fora do catálogo` : null,
    plano.quantidadeIlegivel.length > 0 ? `${plano.quantidadeIlegivel.length} sem quantidade legível` : null,
  ].filter((p): p is string => p !== null);
  if (partes.length === 0) return { tipo: 'info', titulo: `${rotulo} sem itens replicáveis.`, descricao: undefined };
  const detalhes = [
    plano.foraDoCatalogo.length > 0 ? `Fora do catálogo: ${plano.foraDoCatalogo.join('; ')}` : null,
    plano.quantidadeIlegivel.length > 0
      ? `Sem quantidade legível (não entrou): ${plano.quantidadeIlegivel.join('; ')}`
      : null,
  ].filter((p): p is string => p !== null);
  const entrouAlgo = plano.diretos.length > 0 || plano.tintas.length > 0;
  return {
    tipo: entrouAlgo ? 'sucesso' : 'aviso',
    titulo: `${rotulo} replicado: ${partes.join(' · ')}`,
    descricao: detalhes.length > 0 ? detalhes.join(' — ') : undefined,
  };
}
