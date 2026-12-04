import type { ItemTinta } from '@/lib/pedido/replicar-pedido';

// Tipos do Assistente de Pedido IA.
// Extraídos verbatim de src/components/UnifiedAIAssistant.tsx (god-component split).
// As interfaces públicas (AIProduct/AIService/AISuggestion/AICustomerMatch/AIOrderResult)
// são re-exportadas pelo arquivo principal para preservar os imports existentes.

// Sem `unit_price` em AIProduct/AISuggestion: a IA NÃO precifica. O item nasce no carrinho pelo
// mesmo `getProductPrice` da lista (src/hooks/unifiedOrder/nascimento-item.ts) e a edge
// `analyze-unified-order` não manda preço (fronteira `montarRespostaAnalise`). Tirar do TIPO faz o
// compilador recusar quem voltar a ler um preço da IA.
export interface AIProduct {
  product_id: string;
  codigo: string;
  descricao: string;
  quantity: number;
  /** PR 3.1: a quantidade NÃO foi dita pelo vendedor (a IA assumiu). Ausente = inferida (fail-closed). */
  quantidade_inferida?: boolean;
  account: 'oben' | 'colacor';
  notes?: string;
}

export interface AIService {
  userToolId: string;
  omie_codigo_servico: number;
  servico_descricao: string;
  quantity: number;
  quantidade_inferida?: boolean;
  notes?: string;
}

export interface AISuggestion {
  type: 'product' | 'service';
  product_id?: string;
  codigo?: string;
  descricao: string;
  quantity?: number;
  quantidade_inferida?: boolean;
  account?: string;
  reason: string;
  /** Alternativas do MESMO item (#4413 PR 3): a edge dá o mesmo `grupo` aos candidatos de um ambíguo.
   *  Ausente (edge antiga) = o front cai no `reason`. */
  grupo?: string;
  /** A observação da linha ("etiqueta azul"): distingue dois pedidos do mesmo SKU. */
  notes?: string;
  userToolId?: string;
  omie_codigo_servico?: number;
  servico_descricao?: string;
}

export interface AICustomerMatch {
  nome_fantasia: string;
  razao_social: string;
  cnpj_cpf: string;
  cidade?: string;
  codigo_cliente: number;
  confidence: 'high' | 'medium' | 'low';
  user_id?: string | null;
}

/** O que a edge recebeu da IA e não devolveu como item — sai com o motivo (PR 3.1). */
export interface AIDescartado {
  descricao: string;
  motivo: string;
}

/**
 * Desfecho de cada item ao adicionar (PR 3.1). `adicionado` e `somado` ENTRARAM no carrinho; `cor`
 * espera a cor na janela do fluxo tintométrico; `descartado` não entrou, e o motivo diz por quê.
 */
export type DesfechoItemIA = 'adicionado' | 'somado' | 'cor' | 'descartado';

export interface ItemRelatorioIA {
  tipo: 'produto' | 'servico';
  descricao: string;
  desfecho: DesfechoItemIA;
  quantidade: number;
  quantidadeInferida: boolean;
  motivo?: string;
}

export interface RelatorioAdicaoIA {
  itens: ItemRelatorioIA[];
  /** Bases tintométricas: o caller as põe na fila de cor (uma janela por vez). */
  tintas: ItemTinta[];
}

export interface AIOrderResult {
  products: AIProduct[];
  services: AIService[];
  suggestions?: AISuggestion[];
  customer?: AICustomerMatch | null;
}

export interface Product {
  id: string;
  codigo: string;
  descricao: string;
  valor_unitario: number;
  /** `null` = saldo não informado (ausente ≠ zero). Já chegava null do banco; o tipo mentia. */
  estoque: number | null;
  account?: string;
}

export interface UserTool {
  id: string;
  tool_category_id: string;
  generated_name: string | null;
  custom_name: string | null;
  quantity: number | null;
  tool_categories?: { name: string } | null;
}

export interface ImageAttachment {
  preview: string;
  base64: string;
  /** PR 3.4 — só para o sensor (`ia_analise_pedida`); não vai para a edge. */
  origem?: 'camera' | 'galeria';
  reduzida?: boolean;
}

export interface UnifiedAIAssistantProps {
  products: Product[];
  userTools: UserTool[];
  /** Devolve o desfecho de CADA item: o anúncio conta o que entrou, não o que foi pedido (PR 3.1). */
  onItemsIdentified: (result: AIOrderResult) => RelatorioAdicaoIA;
  /** Seleciona o cliente que a IA achou. Devolve (ou resolve com) o TOKEN da seleção que abriu — é por
   *  ele que o resultado da análise passa a valer para esse cliente (#4413, P0-8). */
  onCustomerIdentified?: (customer: AICustomerMatch) => void | number | Promise<void | number>;
  /** Token da seleção de cliente da tela (`useCustomerSelection.tokenDaSelecao`). Muda no INÍCIO de toda
   *  troca — inclusive quando o `customerUserId` fica `null` dos dois lados (#4413, P0-8). OBRIGATÓRIO:
   *  sem ele, os itens de A podiam ir ao pedido de B durante a pré-seleção. */
  tokenDaSelecao: () => number;
  /** Os catálogos das DUAS contas carregaram (`estadoCatalogo* === 'ok'`). Enquanto não, a linha com a
   *  quantidade editada fica bloqueada: sem a outra conta não há como conferir o par (#4413, Codex r2 do
   *  PR 2). OBRIGATÓRIO: opcional, um caller que o esquecesse liberaria a edição em silêncio. */
  catalogosCompletos: boolean;
  customerUserId?: string | null;
  hasCustomerSelected?: boolean;
  isLoading?: boolean;
  /** Preço com que o item VAI nascer no carrinho (= getProductPrice da lista), pelo id do catálogo.
   *  É o único preço que o painel exibe; null = fora do catálogo carregado (não exibe número).
   *  OBRIGATÓRIO: opcional, um caller que o esquecesse deixaria o painel sem preço em silêncio. */
  precoNascimentoPorId: (productId: string) => number | null;
  /** Preço de partida ainda não firme (tier/config carregando): o painel não exibe número e o ADD
   *  fica bloqueado — o MESMO gate do ADD da lista (`precoLoading` do ProductItemForm). */
  precoLoading?: boolean;
  /** Sensor do funil do Novo Pedido (ledger, PR 9.1). Opcional: o assistente funciona sem ele. */
  aoSensor?: (
    evento: 'novo_pedido.ia_analise_pedida' | 'novo_pedido.ia_itens_adicionados' | 'novo_pedido.ia_itens_descartados',
    props: { [chave: string]: string | number | boolean | null },
  ) => void;
}
