/**
 * Aceite de divergência: a NF que o Omie mostra RECEBIDA e diferente do que o app pediu. A proposta vem da edge
 * (`aceite` na resposta) e só vale inteira: forma inesperada = sem proposta, nunca número inventado.
 */
const JUSTIFICATIVA_MIN = 15;
/** Quantos caracteres faltam (≤ 0 = basta). Por caractere, como o banco conta. */
export const faltamNaJustificativa = (texto: string) => JUSTIFICATIVA_MIN - [...texto.trim()].length;

interface LadoAceite {
  produto: number;
  quantidade: number;
  unidade: string;
  quantidadeNfe: number;
  unidadeNfe: string;
  local: number;
}
/** Na leitura incompleta, campo que o Omie não informou é `null`: nunca zero, nunca o valor do pedido. */
type LadoRecebido = { [K in keyof LadoAceite]: LadoAceite[K] | null } & { movimentouEstoque: boolean | null };
export interface ItemAceite {
  sequencia: number;
  /** `null` = não consta deste lado (nunca zero). */
  pedido: LadoAceite | null;
  recebido: LadoRecebido | null;
}
export interface PropostaAceite {
  impressao: string;
  itens: ItemAceite[];
  concluirSemDesfecho: boolean;
  /** O Omie recebeu e não informou tudo. `liberadoEm` = quando o banco passa a aceitar (`null` = não sei). */
  incompleta: { avisos: string[]; liberadoEm: string | null } | null;
}

/** NF que o Omie mostra cancelada e o master pode encerrar. O rastro diz se ela chegou a dar entrada. */
export interface PropostaEncerramento {
  liberadoEm: string | null;
  recebidaNoOmie: boolean;
  concluirEnviado: boolean;
}

const obj = (v: unknown): Record<string, unknown> | null =>
  v !== null && typeof v === 'object' && !Array.isArray(v) ? (v as Record<string, unknown>) : null;

/** ISO legível ou `null`; `undefined` = fora do contrato. */
function horario(v: unknown): string | null | undefined {
  if (v === null) return null;
  return typeof v === 'string' && Number.isFinite(Date.parse(v)) ? v : undefined;
}

export function lerPropostaEncerramento(v: unknown): PropostaEncerramento | null {
  const p = obj(v);
  const liberadoEm = p ? horario(p.liberado_em) : undefined;
  if (!p || liberadoEm === undefined || typeof p.recebida_no_omie !== 'boolean' || typeof p.concluir_enviado !== 'boolean') return null;
  return { liberadoEm, recebidaNoOmie: p.recebida_no_omie, concluirEnviado: p.concluir_enviado };
}

/** O lado do Omie na leitura incompleta: `null` é aceito, forma errada (ex.: quantidade em texto) não. */
function ladoIncompleto(o: Record<string, unknown>): LadoRecebido | null {
  const num = (k: string) => o[k] === null || typeof o[k] === 'number';
  const str = (k: string) => o[k] === null || typeof o[k] === 'string';
  if (!['nIdProduto', 'nQtdeRecebida', 'nQtdeNFe', 'codigoLocalEstoque'].every(num) || !['cUnidadeEstoque', 'cUnidadeNfe', 'cNaoGerarMovEstoque'].every(str)) return null;
  const mov = o.cNaoGerarMovEstoque;
  return {
    produto: o.nIdProduto as number | null, quantidade: o.nQtdeRecebida as number | null, unidade: o.cUnidadeEstoque as string | null,
    quantidadeNfe: o.nQtdeNFe as number | null, unidadeNfe: o.cUnidadeNfe as string | null, local: o.codigoLocalEstoque as number | null,
    movimentouEstoque: mov === 'N' ? true : mov === 'S' ? false : null,
  };
}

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
  let incompleta: PropostaAceite['incompleta'] = null;
  if (p.incompleta !== undefined) {
    const i = obj(p.incompleta);
    const liberadoEm = i ? horario(i.liberado_em) : undefined;
    if (!i || liberadoEm === undefined || !Array.isArray(i.avisos) || !i.avisos.every((a) => typeof a === 'string')) return null;
    incompleta = { avisos: i.avisos as string[], liberadoEm };
  }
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
    if (i.lido !== null && incompleta) {
      const o = obj(i.lido);
      recebido = o && ladoIncompleto(o);
      if (!recebido) return null;
    } else if (i.lido !== null) {
      const o = obj(i.lido);
      const l = o && lado(o, ['nIdProduto', 'nQtdeRecebida', 'cUnidadeEstoque', 'nQtdeNFe', 'cUnidadeNfe', 'codigoLocalEstoque']);
      if (!o || !l || (o.cNaoGerarMovEstoque !== 'S' && o.cNaoGerarMovEstoque !== 'N')) return null;
      recebido = { ...l, movimentouEstoque: o.cNaoGerarMovEstoque === 'N' };
    }
    if (!pedido && !recebido) return null;
    itens.push({ sequencia: i.nSequencia, pedido, recebido });
  }
  return { impressao: p.impressao, itens, concluirSemDesfecho: p.concluir_sem_desfecho, incompleta };
}

const un = (s: string) => s.trim().toUpperCase();
/** Ausente não é diferença provada: vai para a lista do que o Omie não informou. */
const difere = (a: number, b: number | null) => b !== null && Math.abs(a - b) > 1e-9;
const outra = (a: string, b: string | null) => b !== null && un(a) !== un(b);

/** O que muda no item, em palavras. Vazio = igual. A decisão é do banco; aqui é só para o master ler. */
export function diferencasDoItem(i: ItemAceite): string[] {
  const { pedido: p, recebido: r } = i;
  if (!r) return ['não consta no Omie'];
  const d: string[] = [];
  if (!p) d.push('não estava no pedido do app');
  if (p && difere(p.produto, r.produto)) d.push(`produto ${r.produto} em vez de ${p.produto}`);
  if (p && difere(p.quantidade, r.quantidade)) d.push('quantidade recebida');
  if (p && outra(p.unidade, r.unidade)) d.push('unidade de estoque');
  if (p && (difere(p.quantidadeNfe, r.quantidadeNfe) || outra(p.unidadeNfe, r.unidadeNfe))) {
    d.push(`na nota: ${formatarQuantidade(r.quantidadeNfe, r.unidadeNfe)} em vez de ${formatarQuantidade(p.quantidadeNfe, p.unidadeNfe)}`);
  }
  if (p && difere(p.local, r.local)) d.push(`local de estoque ${r.local} em vez de ${p.local}`);
  if (r.movimentouEstoque === false) d.push('NÃO movimentou estoque no Omie');
  const faltou = ([['o produto', r.produto], ['a quantidade recebida', r.quantidade], ['a unidade de estoque', r.unidade], ['a quantidade da nota', r.quantidadeNfe],
    ['a unidade da nota', r.unidadeNfe], ['o local de estoque', r.local], ['se movimentou estoque', r.movimentouEstoque]] as const).filter(([, v]) => v === null).map(([nome]) => nome);
  if (faltou.length > 0) d.push(`o Omie não informou ${faltou.join(', ')}`);
  return d;
}

export function formatarQuantidade(q: number | null, unidade: string | null): string {
  if (q === null) return 'não informado';
  return `${new Intl.NumberFormat('pt-BR', { maximumFractionDigits: 6 }).format(q)} ${unidade ?? '(sem unidade)'}`;
}
