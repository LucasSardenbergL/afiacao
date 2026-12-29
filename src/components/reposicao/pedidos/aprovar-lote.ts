/**
 * Aprovar pedidos de compra em LOTE. A regra é a do individual (motivoBloqueioAprovacao + aprovarEDisparar), repetida
 * pedido a pedido: o que muda é só o resumo antes e o desfecho por pedido depois.
 *
 * O resumo LÊ do banco na hora de abrir, e é essa leitura que vira o token `itensVistos`. O token cobre os ITENS; a
 * condição de pagamento e o status ficam fora dele, por isso são relidos logo antes de cada aprovação.
 */
import { supabase as defaultClient } from '@/integrations/supabase/client';
import { logger } from '@/lib/logger';
import { fetchAllPages } from '@/lib/postgrest';
import { quantidadeCompraCanonica } from '@/lib/reposicao/qtde-portal';
import { aprovarEDisparar, itensConferidos, type ItemVisto } from './aprovar-disparar';
import { ehSayerlack } from './condicao-padrao';
import { motivoBloqueioAprovacao } from './fila-do-dia';
import { precoEditValido } from './preco-edit';
import type { PedidoItem, PedidoSugerido } from './types';

const MOTIVO_GUARDRAIL = 'Bloqueado por guardrail: abra e aprove este pedido sozinho';
const MOTIVO_SUMIU = 'Este pedido não existe mais: o motor regerou a lista. Marque o pedido novo';

/** Por que a linha não pode ser marcada. `null` = pode. Só vale para pedido que ainda espera decisão. */
export const motivoNaoMarcavel = (status: string): string | null =>
  status === 'pendente_aprovacao' ? null : status === 'bloqueado_guardrail' ? MOTIVO_GUARDRAIL : `O pedido já está em "${status}"`;

type Contato = { fornecedor_nome: string; canal_pedido: string | null; email_pedido: string | null; whatsapp_pedido: string | null };
type PedidoLido = Pick<
  PedidoSugerido,
  'id' | 'empresa' | 'fornecedor_nome' | 'grupo_codigo' | 'status' | 'condicao_pagamento_codigo' | 'condicao_pagamento_descricao' | 'condicao_origem'
>;
type ItemLido = Pick<PedidoItem, 'id' | 'pedido_id' | 'sku_codigo_omie' | 'sku_descricao' | 'qtde_final' | 'preco_unitario' | 'fator_embalagem_portal'> &
  Partial<Pick<PedidoItem, 'qtde_final_txt' | 'preco_unitario_txt' | 'fator_embalagem_portal_txt'>>;

export interface LeituraDoLote {
  pedidos: PedidoLido[];
  itens: ItemLido[];
  contatos: Contato[];
  /** Códigos ATIVOS no catálogo do Omie: condição fora daqui conta como não selecionada, como no modal. */
  condicoesAtivas: string[];
}

/** Quem avisa o fornecedor, pela MESMA regra do disparo (canal + contato preenchido). */
export type AvisoAoFornecedor = 'portal' | 'email' | 'equipe' | 'por_fora';

export function avisoAoFornecedor(fornecedor: string | null, contato: Contato | undefined): AvisoAoFornecedor {
  if (ehSayerlack(fornecedor)) return 'portal';
  const canal = (contato?.canal_pedido ?? '').toLowerCase();
  if (canal === 'email' && contato?.email_pedido?.trim()) return 'email';
  if (canal === 'whatsapp' && contato?.whatsapp_pedido?.trim()) return 'equipe';
  return 'por_fora';
}

export interface PedidoRevisado {
  id: number;
  empresa: string;
  fornecedor: string;
  grupo: string | null;
  /** Soma dos itens lidos. `null` quando algum não tem preço ou quantidade: ausente não é zero. */
  total: number | null;
  condicaoCodigo: string | null;
  condicaoDescricao: string | null;
  condicaoOrigem: string | null;
  aviso: AvisoAoFornecedor;
  itens: { id: number; descricao: string; qtde: number | null; preco: number | null }[];
  itensVistos: ItemVisto[];
  /** Por que ficou fora do lote. `null` = entra. */
  motivoFora: string | null;
}

const positivo = (n: number | null | undefined): n is number => n != null && precoEditValido(Number(n));

export function montarRevisao(marcados: ReadonlyMap<number, string>, leitura: LeituraDoLote): PedidoRevisado[] {
  return [...marcados].map(([id, nomeMarcado]) => {
    const p = leitura.pedidos.find((x) => x.id === id);
    const itens = leitura.itens.filter((i) => i.pedido_id === id);
    const semPreco = itens.filter((i) => !positivo(i.preco_unitario)).length;
    const semQtde = itens.filter((i) => !positivo(i.qtde_final)).length;

    let motivoFora: string | null;
    if (!p) motivoFora = MOTIVO_SUMIU;
    else {
      motivoFora =
        motivoNaoMarcavel(p.status) ??
        motivoBloqueioAprovacao({
          itensEstado: 'ok',
          nItens: itens.length,
          condicaoSelecionada: !!p.condicao_pagamento_codigo && leitura.condicoesAtivas.includes(p.condicao_pagamento_codigo),
        });
      if (!motivoFora && semPreco > 0) motivoFora = `${semPreco === 1 ? '1 item sem preço' : `${semPreco} itens sem preço`}: abra o pedido e defina o custo`;
      if (!motivoFora && semQtde > 0) motivoFora = `${semQtde === 1 ? '1 item sem quantidade' : `${semQtde} itens sem quantidade`}: abra o pedido e ajuste`;
    }

    const linhas = itens.map((i) => ({
      id: i.id,
      descricao: i.sku_descricao ?? `Item ${i.sku_codigo_omie}`,
      qtde: positivo(i.qtde_final) ? quantidadeCompraCanonica(i.qtde_final, i.fator_embalagem_portal) : null,
      preco: positivo(i.preco_unitario) ? Number(i.preco_unitario) : null,
    }));
    const completo = linhas.length > 0 && semPreco === 0 && semQtde === 0;
    return {
      id,
      empresa: p?.empresa ?? '',
      fornecedor: p?.fornecedor_nome ?? nomeMarcado,
      grupo: p?.grupo_codigo ?? null,
      total: completo ? linhas.reduce((s, l) => s + (l.qtde ?? 0) * (l.preco ?? 0), 0) : null,
      condicaoCodigo: p?.condicao_pagamento_codigo ?? null,
      condicaoDescricao: p?.condicao_pagamento_descricao ?? null,
      condicaoOrigem: p?.condicao_origem ?? null,
      aviso: avisoAoFornecedor(p?.fornecedor_nome ?? nomeMarcado, leitura.contatos.find((c) => c.fornecedor_nome === p?.fornecedor_nome)),
      itens: linhas,
      itensVistos: itensConferidos(itens, []),
      motivoFora,
    };
  });
}

/** Falha em QUALQUER leitura derruba o resumo inteiro: aprovar sobre leitura pela metade é aprovar sem ver. */
export async function lerLote(ids: readonly number[], empresa: string): Promise<LeituraDoLote> {
  const [pedidos, itens, contatos, condicoes] = await Promise.all([
    fetchAllPages(
      (de, ate) => defaultClient.from('pedido_compra_sugerido').select('*').eq('empresa', empresa).in('id', [...ids]).order('id', { ascending: true }).range(de, ate),
      'pedido_compra_sugerido/lote',
    ),
    fetchAllPages(
      (de, ate) =>
        defaultClient
          .from('pedido_compra_item')
          .select('*, qtde_final_txt:qtde_final::text, preco_unitario_txt:preco_unitario::text, fator_embalagem_portal_txt:fator_embalagem_portal::text')
          .in('pedido_id', [...ids])
          .order('id', { ascending: true })
          .range(de, ate),
      'pedido_compra_item/lote',
    ),
    fetchAllPages(
      (de, ate) =>
        defaultClient
          .from('fornecedor_habilitado_reposicao')
          .select('fornecedor_nome, canal_pedido, email_pedido, whatsapp_pedido')
          .eq('empresa', empresa)
          .order('id', { ascending: true })
          .range(de, ate),
      'fornecedor_habilitado_reposicao/lote',
    ),
    fetchAllPages(
      (de, ate) =>
        defaultClient
          .from('omie_condicao_pagamento_catalogo')
          .select('codigo')
          .eq('empresa', empresa)
          .eq('ativo', true)
          .order('codigo', { ascending: true })
          .range(de, ate),
      'omie_condicao_pagamento_catalogo/lote',
    ),
  ]);
  return {
    pedidos: pedidos as PedidoLido[],
    itens: itens as ItemLido[],
    contatos: contatos as Contato[],
    condicoesAtivas: condicoes.map((c) => c.codigo),
  };
}

/**
 * - `aprovado`: aprovado e o envio saiu (ou começou, no portal).
 * - `aprovado_conferir`: aprovado, mas o envio falhou ou não saiu agora.
 * - `recusado`: nada foi aprovado.
 * - `incerto`: a conexão caiu no meio; pode ter sido aprovado.
 * - `nao_processado`: o lote parou antes dele.
 */
export type Desfecho = 'aprovado' | 'aprovado_conferir' | 'recusado' | 'incerto' | 'nao_processado';
export type ResultadoDoLote = { id: number; fornecedor: string; desfecho: Desfecho; mensagem: string };

async function motivoMudou(p: PedidoRevisado): Promise<string | null> {
  const { data, error } = await defaultClient
    .from('pedido_compra_sugerido')
    .select('id, status, condicao_pagamento_codigo, condicao_origem')
    .eq('id', p.id)
    .maybeSingle();
  if (error) return 'Não consegui reler o pedido antes de aprovar. Nada foi aprovado';
  if (!data) return `${MOTIVO_SUMIU}. Nada foi aprovado`;
  const foraDoLote = motivoNaoMarcavel(data.status);
  if (foraDoLote) return `${foraDoLote}. O lote não mexeu nele`;
  if (data.condicao_pagamento_codigo !== p.condicaoCodigo || data.condicao_origem !== p.condicaoOrigem) {
    return 'A condição de pagamento mudou depois do resumo. Nada foi aprovado: revise de novo';
  }
  return null;
}

const INCERTO = 'A conexão falhou no meio da aprovação: o pedido pode ter sido aprovado. Confira na lista antes de tentar de novo';

async function aprovarUm(p: PedidoRevisado, usuario: string): Promise<Pick<ResultadoDoLote, 'desfecho' | 'mensagem'>> {
  try {
    const mudou = await motivoMudou(p);
    if (mudou) return { desfecho: 'recusado', mensagem: mudou };
  } catch (e) {
    logger.error('Lote: releitura do pedido falhou', { error: e, pedidoId: p.id });
    return { desfecho: 'recusado', mensagem: 'Não consegui reler o pedido antes de aprovar. Nada foi aprovado' };
  }
  try {
    const r = await aprovarEDisparar({ pedidoId: p.id, empresa: p.empresa, usuario, itensVistos: p.itensVistos });
    if (r.incerto) return { desfecho: 'incerto', mensagem: INCERTO };
    if (!r.ok) return { desfecho: 'recusado', mensagem: r.mensagem };
    return { desfecho: r.tipo === 'success' ? 'aprovado' : 'aprovado_conferir', mensagem: r.mensagem };
  } catch (e) {
    logger.error('Lote: aprovação sem resposta', { error: e, pedidoId: p.id });
    return { desfecho: 'incerto', mensagem: INCERTO };
  }
}

/** Em SEQUÊNCIA (cada disparo chama o Omie). A falha de um não derruba os outros. */
export async function aprovarLote(
  pedidos: readonly PedidoRevisado[],
  o: { usuario: string; continuar: () => boolean; onResultado?: (r: ResultadoDoLote) => void },
): Promise<ResultadoDoLote[]> {
  const resultados: ResultadoDoLote[] = [];
  for (const p of pedidos) {
    let r: Pick<ResultadoDoLote, 'desfecho' | 'mensagem'>;
    if (p.motivoFora) r = { desfecho: 'recusado', mensagem: p.motivoFora };
    else if (!o.continuar()) r = { desfecho: 'nao_processado', mensagem: 'O lote parou antes deste pedido. Nada foi aprovado' };
    else r = await aprovarUm(p, o.usuario);
    const completo = { id: p.id, fornecedor: p.fornecedor, ...r };
    resultados.push(completo);
    o.onResultado?.(completo);
  }
  return resultados;
}

export function contarDesfechos(resultados: readonly Pick<ResultadoDoLote, 'desfecho'>[]): Record<Desfecho, number> {
  const n: Record<Desfecho, number> = { aprovado: 0, aprovado_conferir: 0, recusado: 0, incerto: 0, nao_processado: 0 };
  for (const r of resultados) n[r.desfecho]++;
  return n;
}
