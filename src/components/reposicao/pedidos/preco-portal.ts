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

/** O motivo só existe em item de pedido do portal: é ele que diz se a busca se aplica. */
export function temItemParaBuscar(itens: readonly ItemPreco[]): boolean {
  return itens.some((i) => i.preco_unitario == null && !!i.preco_portal_motivo);
}

const RECUSAS: Record<string, string> = {
  run_ativo: 'Já há uma leitura do portal em andamento. Aguarde alguns minutos.',
  envio_em_curso: 'Há um pedido sendo enviado ao portal agora. Tente de novo quando ele terminar.',
};

export type ResultadoBusca = { comPreco: number; semPreco: number };

export function lerRespostaBusca(data: unknown): ResultadoBusca {
  const r = (data ?? {}) as {
    ok?: boolean; motivo?: string; erro?: string | null; aplicado?: { com_preco?: number; sem_preco?: number } | null;
  };
  // Leitura que falhou ainda leva o motivo a cada item: a tela mostra o resultado, não um erro genérico.
  if (r.aplicado && typeof r.aplicado.com_preco === 'number' && typeof r.aplicado.sem_preco === 'number') {
    return { comPreco: r.aplicado.com_preco, semPreco: r.aplicado.sem_preco };
  }
  throw new Error((r.motivo && RECUSAS[r.motivo]) || r.motivo || r.erro || 'A busca no portal não rodou.');
}

export async function buscarPrecoNoPortal(): Promise<ResultadoBusca> {
  const { data, error } = await supabase.functions.invoke('sayerlack-captura-precos', { body: { modo: 'sem_preco' } });
  if (error) throw error;
  return lerRespostaBusca(data);
}
