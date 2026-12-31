// Lógica do modal de detalhes do pedido (queries, mutations, edição de itens, aprovação).
// Extraída verbatim de src/components/reposicao/pedidos/DetalhesModal.tsx (god-component split).
import { useEffect, useMemo, useState } from 'react';
import { useQuery, useMutation, useQueryClient } from '@tanstack/react-query';
import { supabase } from '@/integrations/supabase/client';
import { useAuth } from '@/contexts/AuthContext';
import { usePodeEscreverCompras } from '@/components/reposicao/escrita-compras';
import { toast } from 'sonner';
import { logger } from '@/lib/logger';
import { PedidoSugerido, PedidoItem, CondicaoPagamento } from './types';
import { aprovarEDisparar, itensConferidos } from './aprovar-disparar';
import { buscarPrecoNoPortal, lerPrecosDoPedido, precosQueChegaram, temItemParaBuscar } from './preco-portal';
import { podeEditarPrecoPedido, precoEditValido } from './preco-edit';
import { removerItensDoPedido, type ResultadoRemocao } from './remover-itens-pedido';
import { AjusteRecusado, montarAjustes, salvarAjustesDoPedido, semOsGravados } from './salvar-ajustes-pedido';
import { motivoBloqueioAprovacao } from './fila-do-dia';
import { aceitaCondicaoPadrao, salvarCondicaoPadrao } from './condicao-padrao';
import { quantidadeCompraInteira } from '@/lib/reposicao/compras-otimizador-helpers';
import { quantidadeCompraCanonica } from '@/lib/reposicao/qtde-portal';
import {
  codigosInativosOmie,
  type OmieProductAtivoRow,
  type SkuStatusAtivoRow,
} from '@/lib/reposicao/disparo-gate-helpers';

export type Linha = PedidoItem & { _qtd: number; _preco: number; _valor: number };

const PEDIDO_SUMIU =
  'Este pedido não existe mais (o motor regerou a lista) — nada foi salvo. Feche e abra o pedido novo.';

interface UseDetalhesModalArgs {
  pedido: PedidoSugerido | null;
  open: boolean;
  onOpenChange: (v: boolean) => void;
  onApproved: () => void;
}

export function useDetalhesModal({ pedido, open, onOpenChange, onApproved }: UseDetalhesModalArgs) {
  const { user } = useAuth();
  // Só o master grava em compras (o servidor recusa o resto): sem escrita, o detalhe é só leitura.
  const podeEscrever = usePodeEscreverCompras();
  const queryClient = useQueryClient();
  const [edits, setEdits] = useState<Record<number, number>>({});
  const [precoEdits, setPrecoEdits] = useState<Record<number, number>>({});
  const [obs, setObs] = useState('');
  const [condicaoCodigo, setCondicaoCodigo] = useState<string>('');
  const [removerItem, setRemoverItem] = useState<PedidoItem | null>(null);
  const [descontinuarItem, setDescontinuarItem] = useState<PedidoItem | null>(null);
  // Seleção em massa p/ remoção em lote (ids de pedido_compra_item).
  const [selecionados, setSelecionados] = useState<ReadonlySet<number>>(new Set());
  const [confirmarRemocaoLote, setConfirmarRemocaoLote] = useState(false);

  // Catálogo de condições de pagamento Omie (carregado uma vez)
  const { data: condicoes = [] } = useQuery({
    queryKey: ['condicoes-pagamento', pedido?.empresa],
    queryFn: async () => {
      if (!pedido) return [] as CondicaoPagamento[];
      const { data, error } = await supabase
        .from('omie_condicao_pagamento_catalogo')
        .select('codigo, descricao, num_parcelas, dias_parcelas')
        .eq('empresa', pedido.empresa)
        .eq('ativo', true)
        .order('descricao');
      if (error) throw error;
      return (data ?? []) as CondicaoPagamento[];
    },
    enabled: !!pedido && open,
  });

  const { data: itens, isLoading, isError: itensFalhou, refetch: refetchItens } = useQuery({
    queryKey: ['pedido-itens', pedido?.id],
    queryFn: async () => {
      if (!pedido) return [] as PedidoItem[];
      const { data, error } = await supabase
        .from('pedido_compra_item')
        .select('*, qtde_final_txt:qtde_final::text, preco_unitario_txt:preco_unitario::text, fator_embalagem_portal_txt:fator_embalagem_portal::text')
        .eq('pedido_id', pedido.id)
        .order('id', { ascending: true });
      if (error) throw error;
      const baseItens = data ?? [];
      if (baseItens.length === 0) return [] as PedidoItem[];

      // Buscar estoque_minimo de sku_parametros (JOIN manual)
      const skuCodigos = baseItens.map((it) => Number(it.sku_codigo_omie)).filter((n) => !isNaN(n));
      // Parâmetros e status ativo/inativo dependem só dos SKUs dos itens: as TRÊS leituras saem juntas
      // (revisão 2026-12-19, velocidade — antes, parâmetros e depois status, em fila).
      const [paramsRes, opRes, ssRes] = await Promise.all([
        supabase
          .from('sku_parametros')
          .select('sku_codigo_omie, estoque_minimo')
          .eq('empresa', pedido.empresa)
          .in('sku_codigo_omie', skuCodigos),
        // Status ativo/inativo no Omie (2 fontes, mesma semântica/fonte da trava do disparo em
        // disparo-gate-helpers): espelho omie_products.ativo + saída direta sku_status_omie.ativo_no_omie.
        // Marca o item que ficou inativo DEPOIS da geração (o pedido é snapshot; a exibição não filtra).
        // Falha da query degrada em silêncio (sem selo) — a barreira money-path é a trava do disparo.
        supabase
          .from('omie_products')
          .select('omie_codigo_produto, ativo')
          .eq('account', pedido.empresa.toLowerCase())
          .in('omie_codigo_produto', skuCodigos),
        supabase
          .from('sku_status_omie')
          .select('sku_codigo_omie, ativo_no_omie')
          .eq('empresa', pedido.empresa)
          .in('sku_codigo_omie', skuCodigos.map(String)),
      ]);
      // O `error` NÃO pode ficar de fora: sem ele a falha vira `params` null → `minMap` vazio →
      // `estoque_minimo: 0` (abaixo) exibido como se o SKU não tivesse mínimo cadastrado. Zero
      // fabricado no dado que baliza reposição.
      const { data: params, error: paramsErr } = paramsRes;
      if (paramsErr) throw paramsErr;
      const minMap = new Map<string, number>();
      (params ?? []).forEach((p) => {
        minMap.set(String(p.sku_codigo_omie), Number(p.estoque_minimo ?? 0));
      });

      const inativos = codigosInativosOmie(
        (opRes.data ?? []) as OmieProductAtivoRow[],
        (ssRes.data ?? []) as SkuStatusAtivoRow[],
      );

      return baseItens.map((it) => ({
        ...it,
        estoque_minimo: minMap.get(String(it.sku_codigo_omie)) ?? 0,
        inativo_no_omie: inativos.has(Number(it.sku_codigo_omie)),
      })) as PedidoItem[];
    },
    enabled: !!pedido && open,
  });

  useEffect(() => {
    if (!open) {
      setEdits({});
      setPrecoEdits({});
      setObs('');
      setCondicaoCodigo('');
      setSelecionados(new Set());
      setConfirmarRemocaoLote(false);
    } else if (pedido) {
      setCondicaoCodigo(pedido.condicao_pagamento_codigo ?? '');
    }
  }, [open, pedido]);

  const linhas = useMemo<Linha[]>(() => {
    return (itens ?? []).map((it) => {
      // [QTDE-INTEIRA] default exibido sempre inteiro: ceila a poeira decimal do estoque do Omie
      // em linhas legadas (ex.: qtde_final 3,99996 → 4). edits[] já vem inteiro do onEditQty.
      // [EMBALAGEM PORTAL] e, com fator do motor, o default exibido já é o MÚLTIPLO da embalagem —
      // a MESMA função que `montarUpdateItem` usa para gravar (challenge Codex do #2198, P0). Antes
      // daqui a tela usava só o ceil: um item de 37 L com fator 0,2 aparecia como 37 L / R$ 925 e era
      // gravado 40 L / R$ 1.000 numa edição SÓ de preço — e "Aprovar e disparar" salva ANTES de
      // disparar, então o fornecedor recebia 40 L que ninguém viu. Enviado = aprovado começa na tela.
      // `edits[it.id]` fica CRU de propósito: o input é `value={l._qtd}`, canonizar durante a digitação
      // brigaria com quem digita — quem sobe o valor editado ao múltiplo é o `onBlurQty`.
      const qtd = edits[it.id] ?? quantidadeCompraCanonica(it.qtde_final ?? it.qtde_sugerida, it.fator_embalagem_portal);
      const preco = precoEdits[it.id] ?? Number(it.preco_unitario ?? 0);
      return { ...it, _qtd: qtd, _preco: preco, _valor: qtd * preco };
    });
  }, [itens, edits, precoEdits]);

  const totalAtual = useMemo(
    () => linhas.reduce((acc, l) => acc + l._valor, 0),
    [linhas],
  );

  const salvarMutation = useMutation({
    mutationFn: async () => {
      if (!pedido) return;
      // Money-path: nunca gravar preço <= 0 (o disparo rejeita nValUnit=0 no Omie).
      const precoInvalido = Object.values(precoEdits).find((v) => !precoEditValido(v));
      if (precoInvalido !== undefined) {
        throw new Error('Custo inválido: informe um valor maior que zero.');
      }
      // UMA transação (RPC salvar_ajustes_pedido_sugerido, migration 20261220230000): itens + total
      // do cabeçalho juntos, ou nada. Antes eram N UPDATEs de item + 1 do cabeçalho e uma falha no
      // meio deixava o pedido meio alterado (Codex, Alto). O compare-and-set por item continua —
      // agora no servidor: `qtde_esperada` é o qtde_final que este modal carregou; se outra aba
      // mudou QUALQUER item, nenhum é gravado. valor_linha e valor_total saem do servidor.
      // Retrato das edições ENVIADAS: o onSuccess só limpa o que foi gravado (edição feita durante a
      // gravação continua na tela — Codex P1-6). `montarAjustes` LANÇA se um item editado sumiu do
      // pedido: gravar só o subconjunto e dizer "salvo" liberava o disparo (Codex P1-4).
      const enviados = { edits: { ...edits }, precoEdits: { ...precoEdits } };
      const ajustes = montarAjustes(itens ?? [], edits, precoEdits);
      if (ajustes.length === 0) throw new Error('Nenhum ajuste para salvar.');
      try {
        await salvarAjustesDoPedido(pedido.id, ajustes);
      } catch (e) {
        if (e instanceof AjusteRecusado && (e.codigo === 'conflito' || e.codigo === 'item_ausente')) {
          queryClient.invalidateQueries({ queryKey: ['pedido-itens', pedido.id] });
          // A edição dos itens em conflito SAI da tela: a recarga mostra o valor de quem gravou antes,
          // e o próximo salvar compara contra ELE só depois de o operador digitar de novo. Manter a
          // edição faria o 2º clique sobrescrever a outra pessoa sem que ela aparecesse (Codex P1-3).
          descartarEdicoes(e.itensEmConflito);
          const skus = e.itensEmConflito
            .map((id) => (itens ?? []).find((i) => i.id === id)?.sku_codigo_omie ?? String(id))
            .join(', ');
          throw new Error(
            `${skus ? `Item ${skus}` : 'Um item'} foi alterado por outra pessoa — nada foi salvo; confira o valor novo e ajuste de novo.`,
          );
        }
        if (e instanceof AjusteRecusado && e.codigo === 'pedido_nao_encontrado') throw new Error(PEDIDO_SUMIU);
        throw e;
      }
      return enviados;
    },
    onSuccess: (enviados) => {
      toast.success('Ajustes salvos');
      queryClient.invalidateQueries({ queryKey: ['pedido-itens', pedido?.id] });
      queryClient.invalidateQueries({ queryKey: ['pedidos-ciclo'] });
      if (!enviados) return;
      setEdits((prev) => semOsGravados(prev, enviados.edits));
      setPrecoEdits((prev) => semOsGravados(prev, enviados.precoEdits));
    },
    onError: (e: Error) => {
      logger.error('Erro ao salvar ajustes', { error: e });
      toast.error(`Erro ao salvar: ${e.message}`);
    },
  });

  const buscarPrecoMutation = useMutation({
    mutationFn: async () => {
      if (!pedido) throw new Error(PEDIDO_SUMIU);
      return buscarPrecoNoPortal(pedido.id);
    },
    onSuccess: ({ comPreco, semPreco, leituraFalhou }) => {
      if (leituraFalhou) toast.error('A leitura do portal falhou. O motivo está na linha do item.');
      if (comPreco > 0) toast.success(comPreco === 1 ? '1 item recebeu o preço do portal' : `${comPreco} itens receberam o preço do portal`);
      if (semPreco > 0 && !leituraFalhou) toast.warning(`${semPreco === 1 ? '1 item continua' : `${semPreco} itens continuam`} sem preço. O motivo está na linha.`);
      if (comPreco === 0 && semPreco === 0 && !leituraFalhou) toast.info('Nenhum item sem preço para buscar.');
    },
    onError: (e: Error) => {
      logger.error('Erro ao buscar preço no portal', { error: e });
      toast.error(`Preço não buscado: ${e.message}`);
    },
    // Também no erro: se a conexão cair, a leitura continua no servidor e pode já ter gravado.
    onSettled: () => {
      queryClient.invalidateQueries({ queryKey: ['pedido-itens', pedido?.id] });
      queryClient.invalidateQueries({ queryKey: ['pedidos-ciclo'] });
    },
  });

  const condicaoSelecionada = useMemo(
    () => condicoes.find((c) => c.codigo === condicaoCodigo) ?? null,
    [condicoes, condicaoCodigo],
  );

  const condicaoMudou = condicaoCodigo !== (pedido?.condicao_pagamento_codigo ?? '');

  const salvarCondicaoMutation = useMutation({
    mutationFn: async () => {
      if (!pedido || !condicaoSelecionada) return;
      const { data: atualizado, error } = await supabase
        .from('pedido_compra_sugerido')
        .update({
          condicao_pagamento_codigo: condicaoSelecionada.codigo,
          condicao_pagamento_descricao: condicaoSelecionada.descricao,
          num_parcelas: condicaoSelecionada.num_parcelas,
          condicao_origem: 'manual_humano',
          atualizado_em: new Date().toISOString(),
        })
        .eq('id', pedido.id)
        .select('id');
      if (error) throw error;
      // 0 linhas = o pedido não existe mais (regerado) ou a RLS barrou. Sem isto o toast dizia
      // "Condição de pagamento salva" sem nada gravado.
      if ((atualizado ?? []).length === 0) throw new Error(PEDIDO_SUMIU);
    },
    onSuccess: () => {
      toast.success('Condição de pagamento salva');
      queryClient.invalidateQueries({ queryKey: ['pedidos-ciclo'] });
    },
    onError: (e: Error) => {
      logger.error('Erro ao salvar condição', { error: e });
      toast.error(`Erro ao salvar condição: ${e.message}`);
    },
  });

  const usarSempreMutation = useMutation({
    mutationFn: async () => {
      if (!pedido?.fornecedor_nome || !condicaoSelecionada) throw new Error('Selecione a condição primeiro.');
      await salvarCondicaoPadrao({
        empresa: pedido.empresa,
        fornecedor: pedido.fornecedor_nome,
        condicao: condicaoSelecionada,
        usuario: user?.email ?? 'sistema',
        podeEscrever,
      });
      return condicaoSelecionada.descricao;
    },
    onSuccess: (descricao) => toast.success(`Próximos pedidos deste fornecedor nascem com ${descricao}`),
    onError: (e: Error) => {
      logger.error('Erro ao salvar condição padrão do fornecedor', { error: e });
      toast.error(`Condição padrão não salva: ${e.message}`);
    },
  });

  // Estado da leitura dos itens: erro com cache velho ainda é "erro" — o operador precisa
  // saber que o que vê pode não ser o que vai sair.
  const itensEstado: 'carregando' | 'erro' | 'ok' = isLoading ? 'carregando' : itensFalhou ? 'erro' : 'ok';
  const motivoBloqueioAprov = motivoBloqueioAprovacao({
    itensEstado,
    nItens: itens?.length ?? 0,
    condicaoSelecionada: !!condicaoSelecionada,
  });

  const aprovarMutation = useMutation({
    mutationFn: async () => {
      if (!pedido) return;
      // Mesma regra do botão, reforçada aqui: aprova-se o que se conferiu (itens LIDOS).
      if (motivoBloqueioAprov) throw new Error(motivoBloqueioAprov);
      // O preço do portal chega sozinho: item que a tela mostra sem preço pode já ter um, que ninguém conferiu.
      const semPrecoNaTela = (itens ?? []).some((i) => i.preco_unitario == null && precoEdits[i.id] === undefined);
      if (semPrecoNaTela && precosQueChegaram(itens ?? [], precoEdits, await lerPrecosDoPedido(pedido.id)).length > 0) {
        queryClient.invalidateQueries({ queryKey: ['pedido-itens', pedido.id] });
        throw new Error('O preço do portal chegou agora em item deste pedido. Confira o valor e aprove de novo.');
      }
      // Fotografado ANTES de salvar: é o que a pessoa conferiu, com os ajustes dela. Preço que chegar daqui até a
      // aprovação faz o servidor recusar, sob trava (a leitura acima só cobre até ela).
      const itensVistos = itensConferidos(itens ?? [], montarAjustes(itens ?? [], edits, precoEdits));
      // Salvar ajustes primeiro se houver — de QUANTIDADE ou de PREÇO. Só olhar `edits` descartava
      // a edição só-de-preço no "Aprovar e disparar", e o disparo lia o preço velho do banco (M-03).
      if (Object.keys(edits).length > 0 || Object.keys(precoEdits).length > 0) {
        await salvarMutation.mutateAsync();
      }
      // salvar condição se mudou ou se ainda não havia
      if (condicaoMudou) {
        await salvarCondicaoMutation.mutateAsync();
      }
      // Trilha canônica: APROVAR = DISPARAR NA HORA (RPC + edge + feedback).
      return aprovarEDisparar({
        pedidoId: pedido.id,
        empresa: pedido.empresa,
        usuario: user?.email ?? 'sistema',
        itensVistos,
        // Trocada aqui = acabou de ser gravada como escolha humana; senão, a que o pedido tinha ao abrir.
        condicaoVista: { codigo: condicaoCodigo, origem: condicaoMudou ? 'manual_humano' : pedido.condicao_origem ?? null },
      });
    },
    onSuccess: (result) => {
      if (result && !result.ok) {
        // Aprovação RECUSADA: o modal fica aberto. Fechar aqui parecia "aprovado" (4493/4497,
        // 2026-11-18) — o toast some em segundos e o operador seguia achando que tinha ido.
        toast.error(result.mensagem, { duration: 15000 });
        queryClient.invalidateQueries({ queryKey: ['pedido-itens', pedido?.id] });
        queryClient.invalidateQueries({ queryKey: ['pedidos-ciclo'] });
        return;
      }
      if (result) {
        const { tipo, mensagem } = result;
        if (tipo === 'error') toast.error(mensagem);
        else if (tipo === 'warning') toast.warning(mensagem);
        else if (tipo === 'info') toast.info(mensagem);
        else toast.success(mensagem);
      }
      queryClient.invalidateQueries({ queryKey: ['pedidos-ciclo'] });
      onApproved();
      onOpenChange(false);
    },
    onError: (e: Error) => {
      logger.error('Erro ao aprovar pedido', { error: e });
      toast.error(`Erro ao aprovar: ${e.message}`);
    },
  });

  // Remoção de item(ns) pela FRONTEIRA: uma RPC faz DELETE + recálculo + cancelamento-se-vazio
  // numa transação, com o guard de status no SERVIDOR (`FOR NO KEY UPDATE` + allowlist).
  //
  // ⚠️ Não volte a fazer isto por PostgREST cru. O que existia aqui era `DELETE` seguido de
  // `UPDATE … .eq('id', pedido.id)` gravando `status='cancelado_humano'` SEM nenhum predicado de
  // status: o único freio era o `podeEditar` abaixo, decidido no cliente sobre um `pedido.status`
  // que pode estar minutos velho. Um pedido aprovado e disparado com o modal aberto virava
  // "cancelado" sobre uma compra real no Omie — o [P1] do #2204 nesta via. Ver
  // `remover-itens-pedido.ts` e a migration 20260906105549.
  const removerItens = async (itemIds: readonly number[]): Promise<ResultadoRemocao> => {
    if (!pedido) throw new Error('nenhum pedido aberto');
    return await removerItensDoPedido(pedido.id, itemIds, user?.email ?? 'sistema');
  };

  // Invalidações + fechamento do modal são idênticos nas três vias de remoção.
  // Remoção intencional pelo próprio modal: a edição do item removido não tem mais para onde ir.
  const descartarEdicoes = (ids: readonly number[]) => {
    if (ids.length === 0) return;
    const fora = (prev: Record<number, number>) => {
      const next = { ...prev };
      for (const id of ids) delete next[id];
      return next;
    };
    setEdits(fora);
    setPrecoEdits(fora);
  };

  const aposRemocao = (res: ResultadoRemocao) => {
    queryClient.invalidateQueries({ queryKey: ['pedido-itens', pedido?.id] });
    queryClient.invalidateQueries({ queryKey: ['pedidos-ciclo'] });
    if (res.cancelado) onOpenChange(false);
  };

  const removerItemMutation = useMutation({
    mutationFn: async (itemId: number) => await removerItens([itemId]),
    onSuccess: (res, itemId) => {
      descartarEdicoes([itemId]);
      toast.success(res.cancelado ? 'Item removido. Pedido cancelado (sem itens restantes).' : 'Item removido');
      setRemoverItem(null);
      aposRemocao(res);
    },
    onError: (e: Error) => {
      toast.error(`Erro ao remover item: ${e.message}`);
    },
  });

  // Só ids que ainda existem em linhas contam (item removido individualmente sai da
  // seleção sozinho — a seleção "válida" é derivada, não estado duplicado).
  const linhasSelecionadas = useMemo(
    () => linhas.filter((l) => selecionados.has(l.id)),
    [linhas, selecionados],
  );

  const toggleSelecionado = (id: number) => {
    setSelecionados((prev) => {
      const next = new Set(prev);
      if (next.has(id)) next.delete(id);
      else next.add(id);
      return next;
    });
  };

  // Todos visíveis selecionados → limpa; senão seleciona todos.
  const toggleTodos = () => {
    setSelecionados((prev) => {
      const todos = linhas.length > 0 && linhas.every((l) => prev.has(l.id));
      return todos ? new Set() : new Set(linhas.map((l) => l.id));
    });
  };

  // Remoção em LOTE: mesma semântica de N remoções individuais, com UM delete (.in é
  // filtro simples — a armadilha PostgREST é o .or em UPDATE) e UM recálculo do cabeçalho.
  const removerLoteMutation = useMutation({
    mutationFn: async () => {
      const ids = linhasSelecionadas.map((l) => l.id);
      // A UI só habilita este botão com seleção não-vazia, então chegar aqui vazio é bug do
      // chamador — e LANÇAR mantém o desfecho visível. Devolver `null` e sair calado no
      // `onSuccess` seria o padrão "leitura vira return null" que o gate
      // erro-colapsado-em-vazio fiscaliza: o operador clicaria e nada aconteceria, sem sinal.
      if (ids.length === 0) throw new Error('nenhum item selecionado');
      // O lote inteiro vai numa chamada: a RPC apaga os ids e recalcula sob o MESMO lock, então
      // não há janela entre remoções parciais (era possível com N deletes + N recálculos).
      return { res: await removerItens(ids), ids };
    },
    onSuccess: ({ res, ids }) => {
      descartarEdicoes(ids);
      // `res.removidos` vem do BANCO (quantos o DELETE realmente pegou), não do tamanho da
      // seleção: um id já removido por outra sessão não pode ser contado como removido aqui.
      toast.success(
        res.cancelado
          ? `${res.removidos} itens removidos. Pedido cancelado (sem itens restantes).`
          : `${res.removidos} ${res.removidos === 1 ? 'item removido' : 'itens removidos'}`,
      );
      setSelecionados(new Set());
      setConfirmarRemocaoLote(false);
      aposRemocao(res);
    },
    onError: (e: Error) => {
      toast.error(`Erro ao remover itens: ${e.message}`);
    },
  });

  const descontinuarMutation = useMutation({
    mutationFn: async (item: PedidoItem) => {
      // ⚠️ ORDEM INVERTIDA de propósito (era: descontinua → remove). A remoção é a etapa que o
      // servidor pode RECUSAR (pedido já disparado); descontinuar primeiro deixaria o SKU marcado
      // `descontinuado` — mudando a reposição de todos os ciclos futuros — por uma ação combinada
      // que falhou. Removendo primeiro, uma recusa aborta a mutation inteira sem efeito colateral.
      // 1. remove a linha PELA FRONTEIRA (é aqui que o guard de status é aplicado)
      const res = await removerItens([item.id]);
      // 2. só então descontinua o SKU
      const { error: errSku } = await supabase
        .from('sku_parametros')
        .update({
          tipo_reposicao: 'descontinuado',
          habilitado_reposicao_automatica: false,
        })
        .eq('empresa', pedido!.empresa)
        .eq('sku_codigo_omie', Number(item.sku_codigo_omie));
      if (errSku) throw errSku;
      return res;
    },
    onSuccess: (res) => {
      toast.success(
        res.cancelado
          ? 'SKU descontinuado e item removido. Pedido cancelado (sem itens restantes).'
          : 'SKU descontinuado. Não será mais incluído em ciclos futuros.'
      );
      setDescontinuarItem(null);
      aposRemocao(res);
    },
    onError: (e: Error) => {
      toast.error(`Erro ao descontinuar SKU: ${e.message}`);
    },
  });

  const onEditQty = (id: number, raw: string) => {
    // [QTDE-INTEIRA] quantidade de pedido é sempre inteira (ceil; nunca fração). Campo vazio/NaN → 0.
    setEdits((prev) => ({ ...prev, [id]: quantidadeCompraInteira(Number(raw)) }));
  };

  // [EMBALAGEM PORTAL] ao SAIR do campo, sobe a quantidade ao múltiplo da embalagem com que o motor arredondou
  // (37 L → 40 L com fator 0,2). No blur, não no change: arredondar a cada tecla impede digitar "37" (o "3" viraria 5).
  // `montarUpdateItem` repete a regra na gravação — aqui é feedback; lá é a fronteira.
  const onBlurQty = (id: number) => {
    setEdits((prev) => {
      const atual = prev[id];
      if (atual === undefined) return prev;
      const fator = (itens ?? []).find((i) => i.id === id)?.fator_embalagem_portal;
      const canonica = quantidadeCompraCanonica(atual, fator);
      return canonica === atual ? prev : { ...prev, [id]: canonica };
    });
  };

  const onEditPreco = (id: number, raw: string) => {
    setPrecoEdits((prev) => {
      if (raw.trim() === '') {
        // Campo vazio: remove o edit (volta ao placeholder), não vira 0. Codex [P2].
        const next = { ...prev };
        delete next[id];
        return next;
      }
      const v = Number(raw);
      return { ...prev, [id]: Number.isNaN(v) ? 0 : v };
    });
  };

  const podeEditar =
    podeEscrever && (pedido?.status === 'pendente_aprovacao' || pedido?.status === 'bloqueado_guardrail');
  // falha_envio também: o disparo recusa o PO de pedido do portal sem condição real (D-1) e a saída é escolher aqui
  // (vira manual_humano) e disparar de novo — sem isso o pedido ficava preso (Codex P1, 2026-11-07).
  const podeEditarCondicao =
    podeEscrever && (podeEditar || pedido?.status === 'aprovado_aguardando_disparo' || pedido?.status === 'falha_envio');
  // Custo de primeira compra (preço 0): definível na tela tb em falha_envio
  // (recupera o pedido sem flip de status no SQL). Ver preco-edit.ts.
  const podeEditarPreco = podeEscrever && podeEditarPrecoPedido(pedido?.status);

  return {
    buscarPrecoMutation,
    podeBuscarPreco: podeEditar && temItemParaBuscar(pedido, itens ?? []),
    condicoes,
    itens,
    isLoading,
    itensEstado,
    refetchItens,
    motivoBloqueioAprov,
    edits,
    onEditQty,
    onBlurQty,
    precoEdits,
    onEditPreco,
    obs,
    setObs,
    condicaoCodigo,
    setCondicaoCodigo,
    removerItem,
    setRemoverItem,
    descontinuarItem,
    setDescontinuarItem,
    linhas,
    totalAtual,
    condicaoSelecionada,
    condicaoMudou,
    salvarMutation,
    salvarCondicaoMutation,
    usarSempreMutation,
    podeUsarSempre: podeEscrever && aceitaCondicaoPadrao(pedido?.fornecedor_nome),
    aprovarMutation,
    removerItemMutation,
    descontinuarMutation,
    somenteLeitura: !podeEscrever,
    podeEditar,
    podeEditarCondicao,
    podeEditarPreco,
    selecionados,
    toggleSelecionado,
    toggleTodos,
    linhasSelecionadas,
    confirmarRemocaoLote,
    setConfirmarRemocaoLote,
    removerLoteMutation,
  };
}
