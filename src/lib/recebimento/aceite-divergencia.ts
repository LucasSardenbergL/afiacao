/**
 * Aceite de divergência: a NF que o Omie mostra RECEBIDA e diferente do que o app pediu. A proposta vem da edge
 * (`aceite` na resposta) e só vale inteira: forma inesperada = sem proposta, nunca número inventado.
 */
export const JUSTIFICATIVA_MIN = 15;

interface LadoAceite {
  produto: number;
  quantidade: number;
  unidade: string;
  quantidadeNfe: number;
  unidadeNfe: string;
  local: number;
}
export interface ItemAceite {
  sequencia: number;
  /** `null` = não consta deste lado (nunca zero). */
  pedido: LadoAceite | null;
  recebido: (LadoAceite & { movimentouEstoque: boolean }) | null;
}
export interface PropostaAceite {
  impressao: string;
  itens: ItemAceite[];
  concluirSemDesfecho: boolean;
}

const obj = (v: unknown): Record<string, unknown> | null =>
  v !== null && typeof v === 'object' && !Array.isArray(v) ? (v as Record<string, unknown>) : null;

function lado(o: Record<string, unknown>, c: [string, string, string, string, string, string]): LadoAceite | null {
  const [produto, quantidade, unidade, quantidadeNfe, unidadeNfe, local] = c.map((k) => o[k]);
  if (typeof produto !== 'number' || typeof quantidade !== 'number' || typeof unidade !== 'string' ||
      typeof quantidadeNfe !== 'number' || typeof unidadeNfe !== 'string' || typeof local !== 'number') return null;
  return { produto, quantidade, unidade, quantidadeNfe, unidadeNfe, local };
}

export function lerPropostaAceite(v: unknown): PropostaAceite | null {
  const p = obj(v);
  if (!p || typeof p.impressao !== 'string' || !/^[0-9a-f]{64}$/.test(p.impressao) ||
      typeof p.concluir_sem_desfecho !== 'boolean' || !Array.isArray(p.itens) || p.itens.length === 0) return null;
  const itens: ItemAceite[] = [];
  for (const bruto of p.itens) {
    const i = obj(bruto);
    if (!i || typeof i.nSequencia !== 'number') return null;
    let pedido: ItemAceite['pedido'] = null;
    let recebido: ItemAceite['recebido'] = null;
    if (i.pedido !== null) {
      const o = obj(i.pedido);
      pedido = o && lado(o, ['nIdProduto', 'nQtdeRecebida', 'unidade_estoque', 'quantidade_nfe', 'unidade_nfe', 'codigo_local_estoque']);
      if (!pedido) return null;
    }
    if (i.lido !== null) {
      const o = obj(i.lido);
      const l = o && lado(o, ['nIdProduto', 'nQtdeRecebida', 'cUnidadeEstoque', 'nQtdeNFe', 'cUnidadeNfe', 'codigoLocalEstoque']);
      if (!o || !l || (o.cNaoGerarMovEstoque !== 'S' && o.cNaoGerarMovEstoque !== 'N')) return null;
      recebido = { ...l, movimentouEstoque: o.cNaoGerarMovEstoque === 'N' };
    }
    if (!pedido && !recebido) return null;
    itens.push({ sequencia: i.nSequencia, pedido, recebido });
  }
  return { impressao: p.impressao, itens, concluirSemDesfecho: p.concluir_sem_desfecho };
}

const un = (s: string) => s.trim().toUpperCase();
const difere = (a: number, b: number) => Math.abs(a - b) > 1e-9;

/** O que muda no item, em palavras. Vazio = igual. A decisão é do banco; aqui é só para o master ler. */
export function diferencasDoItem(i: ItemAceite): string[] {
  const { pedido: p, recebido: r } = i;
  if (!r) return ['não consta no Omie'];
  const d: string[] = [];
  if (!p) d.push('não estava no pedido do app');
  if (p && p.produto !== r.produto) d.push(`produto ${r.produto} em vez de ${p.produto}`);
  if (p && difere(p.quantidade, r.quantidade)) d.push('quantidade recebida');
  if (p && un(p.unidade) !== un(r.unidade)) d.push('unidade de estoque');
  if (p && (difere(p.quantidadeNfe, r.quantidadeNfe) || un(p.unidadeNfe) !== un(r.unidadeNfe))) {
    d.push(`na nota: ${formatarQuantidade(r.quantidadeNfe, r.unidadeNfe)} em vez de ${formatarQuantidade(p.quantidadeNfe, p.unidadeNfe)}`);
  }
  if (p && p.local !== r.local) d.push(`local de estoque ${r.local} em vez de ${p.local}`);
  if (!r.movimentouEstoque) d.push('NÃO movimentou estoque no Omie');
  return d;
}

export function formatarQuantidade(q: number, unidade: string): string {
  return `${new Intl.NumberFormat('pt-BR', { maximumFractionDigits: 6 }).format(q)} ${unidade}`;
}
