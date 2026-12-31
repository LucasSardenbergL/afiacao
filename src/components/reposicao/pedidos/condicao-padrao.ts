/**
 * Condição de pagamento padrão do fornecedor: a escolhida aqui vale para os PRÓXIMOS pedidos sugeridos
 * (gatilho na criação do pedido, migration 20261227200000).
 */
import { exigirEscritaCompras } from '@/components/reposicao/escrita-compras';
import { supabase } from '@/integrations/supabase/client';
import type { CondicaoPagamento } from './types';

export const ehSayerlack = (fornecedor: string | null | undefined) => /sayerlack/i.test(fornecedor ?? '');

/** Na Sayerlack a condição real vem do portal; o banco ignora um padrão cadastrado para ela. */
export const aceitaCondicaoPadrao = (fornecedor: string | null | undefined) => !!fornecedor && !ehSayerlack(fornecedor);

const ORIGEM: Record<string, string> = {
  default_a_vista: 'não confirmada',
  padrao_fornecedor: 'padrão do fornecedor',
  manual_humano: 'escolhida neste pedido',
  portal_sayerlack: 'lida no portal',
};
export const rotuloOrigemCondicao = (origem: string) => ORIGEM[origem] ?? origem;

export async function salvarCondicaoPadrao(
  p: { empresa: string; fornecedor: string; condicao: CondicaoPagamento; usuario: string; podeEscrever: boolean },
): Promise<void> {
  exigirEscritaCompras(p.podeEscrever);
  const { data, error } = await supabase
    .from('fornecedor_condicao_pagamento_padrao')
    .upsert(
      {
        empresa: p.empresa,
        fornecedor_nome: p.fornecedor,
        ultima_condicao_codigo: p.condicao.codigo,
        ultima_condicao_descricao: p.condicao.descricao,
        ultimo_num_parcelas: p.condicao.num_parcelas,
        ultimos_dias_parcelas: p.condicao.dias_parcelas,
        ultima_atualizacao: new Date().toISOString(),
        definido_por: p.usuario,
      },
      { onConflict: 'empresa,fornecedor_nome' },
    )
    .select('fornecedor_nome');
  if (error) throw error;
  if ((data ?? []).length === 0) throw new Error('nada foi gravado');
}
