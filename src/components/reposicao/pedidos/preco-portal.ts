// Preço buscado no portal da Sayerlack para item de pedido que nasceu sem preço (migration 20261226233000).
import { supabase } from '@/integrations/supabase/client';
import type { PedidoItem } from './types';

type ItemPreco = Pick<
  PedidoItem,
  'preco_unitario' | 'preco_portal_unitario' | 'preco_portal_lido_em' | 'preco_portal_condicao' | 'preco_portal_motivo'
>;

export type NotaPreco = { tipo: 'origem' | 'motivo'; texto: string };

/** O que a tela diz sob o preço: de onde ele veio, ou por que falta. null = nada a dizer. */
export function notaPrecoPortal(item: ItemPreco): NotaPreco | null {
  if (item.preco_unitario == null) {
    return item.preco_portal_motivo ? { tipo: 'motivo', texto: `Sem preço: ${item.preco_portal_motivo}` } : null;
  }
  if (item.preco_portal_unitario == null || Number(item.preco_portal_unitario) !== Number(item.preco_unitario)) return null;
  const dia = item.preco_portal_lido_em
    ? new Date(item.preco_portal_lido_em).toLocaleDateString('pt-BR', { day: '2-digit', month: '2-digit', timeZone: 'America/Sao_Paulo' })
    : null;
  return {
    tipo: 'origem',
    texto: ['Portal', dia, item.preco_portal_condicao].filter(Boolean).join(' · '),
  };
}

/** Vale pelo pedido e pelo preço ausente, não pelo motivo: se a gravação do motivo falhar, o botão continua lá. */
export function temItemParaBuscar(
  pedido: { empresa: string; fornecedor_nome: string | null } | null,
  itens: readonly Pick<ItemPreco, 'preco_unitario'>[],
): boolean {
  if (!pedido || pedido.empresa !== 'OBEN' || !/sayerlack/i.test(pedido.fornecedor_nome ?? '')) return false;
  return itens.some((i) => i.preco_unitario == null);
}

/** Itens que a pessoa viu sem preço (e não digitou um) e que ganharam preço depois: ela ainda não conferiu o valor. */
export function precosQueChegaram(
  vistos: readonly { id: number; preco_unitario: number | null }[],
  digitados: Readonly<Record<number, number>>,
  atuais: readonly { id: number; preco_unitario: number | null }[],
): number[] {
  const agora = new Map(atuais.map((a) => [a.id, a.preco_unitario]));
  return vistos.filter((v) => v.preco_unitario == null && digitados[v.id] === undefined && agora.get(v.id) != null).map((v) => v.id);
}

export async function lerPrecosDoPedido(pedidoId: number): Promise<{ id: number; preco_unitario: number | null }[]> {
  const { data, error } = await supabase.from('pedido_compra_item').select('id, preco_unitario').eq('pedido_id', pedidoId).order('id');
  if (error) throw error;
  return data ?? [];
}

const RECUSAS: Record<string, string> = {
  run_ativo: 'Já há uma leitura do portal em andamento. Aguarde alguns minutos.',
  envio_em_curso: 'Há um pedido sendo enviado ao portal agora. Tente de novo quando ele terminar.',
  portal_fechado: 'O portal da Sayerlack fica fora do ar de sábado 12h a segunda 6h. Nada foi tentado: busque de novo depois disso.',
};

export type ResultadoBusca = { comPreco: number; semPreco: number; leituraFalhou: boolean };

export function lerRespostaBusca(data: unknown): ResultadoBusca {
  const r = (data ?? {}) as {
    ok?: boolean; motivo?: string; erro?: string | null; aplicado?: { com_preco?: number; sem_preco?: number } | null;
  };
  // Leitura que falhou ainda leva o motivo a cada item: a tela mostra as contagens E diz que a leitura falhou.
  if (r.aplicado && typeof r.aplicado.com_preco === 'number' && typeof r.aplicado.sem_preco === 'number') {
    return { comPreco: r.aplicado.com_preco, semPreco: r.aplicado.sem_preco, leituraFalhou: r.ok === false };
  }
  throw new Error((r.motivo && RECUSAS[r.motivo]) || r.motivo || r.erro || 'A busca no portal não rodou.');
}

export async function buscarPrecoNoPortal(pedidoId: number): Promise<ResultadoBusca> {
  const { data, error } = await supabase.functions.invoke('sayerlack-captura-precos', {
    body: { modo: 'sem_preco', pedido_id: pedidoId },
  });
  if (error) throw error;
  return lerRespostaBusca(data);
}
