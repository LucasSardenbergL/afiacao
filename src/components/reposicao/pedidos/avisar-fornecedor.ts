/**
 * Pedido de compra que existe no Omie e o fornecedor não recebeu aviso.
 *
 * Fora do portal da Sayerlack, o disparo só escreve ao fornecedor quando há E-MAIL no cadastro; com
 * WhatsApp ele manda à equipe um link para alguém clicar. Sem contato
 * ele cria o PC e grava `resposta_canal.fornecedor_notificado = false` — e nada na tela dizia isso: o
 * pedido aparecia como "Disparado" e o motor já contava a mercadoria como a caminho.
 */
import { supabase } from '@/integrations/supabase/client';
import { fetchAllPages } from '@/lib/postgrest';
import { ehSayerlack } from './condicao-padrao';
import { formatBRL } from './shared';

/** O controle começa aqui: antes disso não há como saber quem foi avisado por fora. */
const INICIO_DO_CONTROLE = '2026-12-27';

interface ItemDoAviso {
  sku_codigo_omie: string | null;
  sku_descricao: string | null;
  qtde_final: number | null;
  preco_unitario: number | null;
}

export interface PedidoSemAviso {
  id: number;
  fornecedor_nome: string | null;
  valor_total: number | null;
  omie_pedido_compra_numero: string | null;
  condicao_pagamento_descricao: string | null;
  aprovado_em: string | null;
  canal_usado: string | null;
  resposta_canal: unknown;
  pedido_compra_item: ItemDoAviso[];
}

/**
 * Falta avisar, a menos que haja PROVA do aviso. O disparo grava `fornecedor_notificado: true` junto com o
 * PC, ANTES de tentar avisar, e só depois regrava com `notificacao_detalhe`. Sem o detalhe (edge morta no
 * meio, PC reconciliado, e-mail não configurado) o `true` não quer dizer nada.
 * E o detalhe diz a QUEM foi: `email→` é o fornecedor; `whatsapp link→staff` e `portal_b2b→staff` são a equipe.
 * Na Sayerlack o fornecedor recebe pelo próprio portal.
 */
export function faltaAvisar(p: Pick<PedidoSemAviso, 'fornecedor_nome' | 'canal_usado' | 'resposta_canal'>): boolean {
  if (p.canal_usado === 'portal_sayerlack' || ehSayerlack(p.fornecedor_nome)) return false;
  const r = (p.resposta_canal ?? {}) as { fornecedor_notificado?: unknown; notificacao_detalhe?: unknown };
  const paraOFornecedor = typeof r.notificacao_detalhe === 'string' && r.notificacao_detalhe.startsWith('email→');
  return !(r.fornecedor_notificado === true && paraOFornecedor);
}

export async function lerPedidosSemAviso(empresa: string): Promise<PedidoSemAviso[]> {
  const disparados = await fetchAllPages<PedidoSemAviso>(
    (de, ate) =>
      supabase
        .from('pedido_compra_sugerido')
        .select(
          'id, fornecedor_nome, valor_total, omie_pedido_compra_numero, condicao_pagamento_descricao, aprovado_em, canal_usado, resposta_canal, pedido_compra_item(sku_codigo_omie, sku_descricao, qtde_final, preco_unitario)',
        )
        .eq('empresa', empresa)
        .eq('status', 'disparado')
        .is('fornecedor_avisado_em', null)
        .gte('data_ciclo', INICIO_DO_CONTROLE)
        .order('id', { ascending: true })
        .range(de, ate),
    'pedido_compra_sugerido/sem-aviso',
  );
  return disparados.filter(faltaAvisar);
}

const quantidade = (n: number | null) => (n == null ? 'quantidade a confirmar' : `${Math.ceil(n).toLocaleString('pt-BR')} un.`);

/** Texto pronto para colar no WhatsApp ou e-mail. Valor ausente é dito, nunca vira R$ 0. */
export function mensagemParaFornecedor(p: PedidoSemAviso): string {
  const itens = p.pedido_compra_item.map((i) => {
    const preco = i.preco_unitario == null ? 'preço a confirmar' : `${formatBRL(i.preco_unitario)}/un.`;
    return `- ${i.sku_descricao ?? `Item ${i.sku_codigo_omie ?? 'sem código'}`}: ${quantidade(i.qtde_final)} (${preco})`;
  });
  return [
    `Olá! Segue o pedido de compra${p.omie_pedido_compra_numero ? ` ${p.omie_pedido_compra_numero}` : ''}:`,
    '',
    ...itens,
    '',
    `Total: ${p.valor_total == null ? 'a confirmar' : formatBRL(p.valor_total)}`,
    `Pagamento: ${p.condicao_pagamento_descricao ?? 'a combinar'}`,
    '',
    'Pode confirmar o recebimento e a previsão de entrega?',
  ].join('\n');
}

export async function marcarFornecedorAvisado(pedidoId: number, usuario: string): Promise<void> {
  const { data, error } = await supabase
    .from('pedido_compra_sugerido')
    .update({ fornecedor_avisado_em: new Date().toISOString(), fornecedor_avisado_por: usuario })
    .eq('id', pedidoId)
    .is('fornecedor_avisado_em', null)
    .select('id');
  if (error) throw error;
  // 0 linhas = a RLS barrou, ou outra pessoa já marcou. Sem isto a tela diria "registrado" sem gravar.
  if ((data ?? []).length === 0) throw new Error('nada foi gravado. Atualize a tela e confira o pedido');
}
