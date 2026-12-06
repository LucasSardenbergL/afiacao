import { useState, useEffect } from 'react';
import { useNavigate } from 'react-router-dom';
import { supabase } from '@/integrations/supabase/client';
import { lerContatoOperacional } from '@/lib/contato-cliente';
import { useAuth } from '@/contexts/AuthContext';
import { toast } from 'sonner';
import { usePriceHistory } from '@/hooks/usePriceHistory';
import { usePricingEngine } from '@/hooks/usePricingEngine';
import { updateOrderInOmie, deleteOrderFromOmie, checkOsExistsInOmie } from '@/services/omieService';
import { logger } from '@/lib/logger';
import type { Order, OrderItem, Profile } from '@/components/admin-order/types';
import {
  campoDesconto, itensDaTrocaDePreco, planoDoSave, precoInicial, precoMudou, reciboPertenceAOs, totalDaOs, totalLegado, type LinhaReciboAdmin,
} from '@/components/admin-order/total-os';

/** Recibo da OS pela MESMA fonte da edge (`omie_ordens_servico.recibo_id`, gravado pelo registro local do recibo):
 *  sem espelho ou sem recibo_id = pedido sem recibo (o de antes, `null`). Leitura falhou, ou o recibo não é DESTA OS
 *  (conta, pedido, OS do Omie — Codex r2 #4) → 'erro' (fail-closed no save). `select('*')`: a coluna recibo_id
 *  (migration 20261204141359) ainda não está no types.ts gerado. */
type ReciboDaOs = { id: string; linhas: LinhaReciboAdmin[] } | null | 'erro';
async function lerReciboDaOs(orderId: string): Promise<ReciboDaOs> {
  const { data: espelho, error: espelhoErr } = await supabase
    .from('omie_ordens_servico').select('*').eq('order_id', orderId).maybeSingle();
  if (espelhoErr) {
    logger.error('Failed to load OS mirror', { stage: 'load_recibo', orderId, error: espelhoErr });
    return 'erro';
  }
  const e = espelho as Record<string, unknown> | null;
  const reciboId = e?.recibo_id;
  if (typeof reciboId !== 'string' || reciboId === '') return null;
  const { data: rec, error: recErr } = await supabase
    .from('pedido_recibo_conta').select('linhas, account, os_order_id, erp_id').eq('id', reciboId).maybeSingle();
  if (recErr) logger.error('Failed to load recibo', { stage: 'load_recibo', orderId, error: recErr });
  if (recErr || !rec || !Array.isArray(rec.linhas)) return 'erro';
  if (!reciboPertenceAOs(rec, orderId, e?.omie_codigo_os)) {
    logger.error('Recibo is not of this OS', { stage: 'load_recibo', orderId, reciboId });
    return 'erro';
  }
  return { id: reciboId, linhas: rec.linhas as unknown as LinhaReciboAdmin[] };
}

export function useAdminOrderDetail(id: string | undefined) {
  const navigate = useNavigate();
  const { isStaff, loading: authLoading, role } = useAuth();

  const [order, setOrder] = useState<Order | null>(null);
  const [profile, setProfile] = useState<Profile | null>(null);
  const [loading, setLoading] = useState(true);
  const [saving, setSaving] = useState(false);
  const [syncingOmie, setSyncingOmie] = useState(false);
  const [deleting, setDeleting] = useState(false);
  const [itemPrices, setItemPrices] = useState<Record<number, string>>({});
  const [precosIniciais, setPrecosIniciais] = useState<Record<number, string>>({});
  // Recibo congelado da OS (2.2 · B2): null = pedido SEM recibo (cálculo de antes, idêntico); 'erro' = não consegui ler
  // → o save recusa (sem saber a origem, o desconto não vale nem some).
  const [reciboDaOs, setReciboDaOs] = useState<ReciboDaOs>(null);
  // `orders.items` como veio do banco (2.2 · B4-pré): a base da troca de preço de OS de recibo (a edge confere).
  const [itensCrus, setItensCrus] = useState<unknown[]>([]);
  const linhasDoRecibo: LinhaReciboAdmin[] | null | 'erro' =
    reciboDaOs === null || reciboDaOs === 'erro' ? reciboDaOs : reciboDaOs.linhas;
  const [selectedStatus, setSelectedStatus] = useState('');

  const [customerUserId, setCustomerUserId] = useState<string | undefined>();
  const { priceHistory, loadPriceHistory, getLastPrice, savePriceEntry } = usePriceHistory(customerUserId);
  const { defaultPrices, loadDefaultPrices, calculatePrice } = usePricingEngine();

  // Auth guard
  useEffect(() => {
    if (!authLoading && role !== null && !isStaff) {
      navigate('/', { replace: true });
    }
  }, [authLoading, isStaff, role, navigate]);

  // Load order
  useEffect(() => {
    if (id && isStaff) {
      loadOrder();
      loadDefaultPrices();
    }
  }, [id, isStaff]);

  // Load price history
  useEffect(() => {
    if (customerUserId) {
      loadPriceHistory();
    }
  }, [customerUserId, loadPriceHistory]);

  // Auto-apply prices
  useEffect(() => {
    if (!order || !defaultPrices.length) return;
    // OS de recibo (ou recibo ilegível): sem autofill — preço só muda por gesto do funcionário (o "Usar sugerido" é um),
    // senão o save de status viraria reprecificação (Codex r2 #1).
    if (linhasDoRecibo !== null) return;

    const newPrices = { ...itemPrices };
    let changed = false;

    order.items.forEach((item, index) => {
      if (newPrices[index] && parseFloat(newPrices[index]) > 0) return;

      const lastPrice = getLastPrice(item.userToolId, item.category);
      if (lastPrice !== null) {
        newPrices[index] = lastPrice.toString();
        changed = true;
        return;
      }

      if (item.toolCategoryId) {
        const tablePrice = calculatePrice({
          tool_category_id: item.toolCategoryId,
          specifications: item.toolSpecs || null,
        });
        if (tablePrice !== null) {
          newPrices[index] = tablePrice.toString();
          changed = true;
        }
      }
    });

    if (changed) setItemPrices(newPrices);
  }, [order, defaultPrices, priceHistory, linhasDoRecibo]);

  const loadOrder = async () => {
    if (!id) return;

    try {
      const { data, error } = await supabase
        .from('orders')
        .select('*')
        .eq('id', id)
        .single();

      if (error) throw error;

      const recibo = await lerReciboDaOs(data.id);
      const deRecibo = recibo !== null;

      const rawItems = Array.isArray(data.items) ? data.items : [];
      const parsedItems: OrderItem[] = rawItems.map((item: unknown) => {
        const i = item as Record<string, unknown>;
        return {
          category: (i.category as string) || '',
          quantity: (i.quantity as number) || 1,
          omie_codigo_servico: i.omie_codigo_servico as number | undefined,
          brandModel: i.brandModel as string | undefined,
          notes: i.notes as string | undefined,
          photos: (i.photos as string[]) || [],
          userToolId: i.userToolId as string | undefined,
          unitPrice: i.unitPrice as number | undefined,
          toolCategoryId: i.toolCategoryId as string | undefined,
          toolSpecs: i.toolSpecs as Record<string, string> | undefined,
          // O desconto da linha que o recibo confirmou (2.2 · B2), como está — SÓ em OS de recibo: sem recibo o campo
          // veio do corpo/titular e não vale (Codex r1 do B2, P0).
          ...(deRecibo ? campoDesconto(i) : {}),
        };
      });

      const enrichedItems = await Promise.all(
        parsedItems.map(async (item) => {
          if (item.userToolId && !item.toolCategoryId) {
            const { data: toolData } = await supabase
              .from('user_tools')
              .select('tool_category_id, specifications')
              .eq('id', item.userToolId)
              .single();

            if (toolData) {
              return {
                ...item,
                toolCategoryId: toolData.tool_category_id,
                toolSpecs: (toolData.specifications as Record<string, string>) || {},
              };
            }
          }
          return item;
        })
      );

      const orderData: Order = {
        id: data.id,
        status: data.status,
        created_at: data.created_at,
        updated_at: data.updated_at,
        items: enrichedItems,
        total: data.total,
        subtotal: data.subtotal,
        delivery_fee: data.delivery_fee,
        delivery_option: data.delivery_option,
        user_id: data.user_id,
        notes: data.notes,
      };
      setReciboDaOs(recibo);
      setItensCrus(rawItems);
      setOrder(orderData);
      setSelectedStatus(orderData.status);
      setCustomerUserId(orderData.user_id);

      const initialPrices: Record<number, string> = {};
      orderData.items.forEach((item, index) => {
        initialPrices[index] = precoInicial(item.unitPrice, deRecibo);
      });
      setItemPrices(initialPrices);
      setPrecosIniciais(initialPrices);

      // Nome = identidade (profiles); documento/telefone pelo contexto OPERACIONAL da OS (onda D:
      // objeto = esta OS; a leitura fora da carteira fica no ledger).
      const [{ data: profileData }, contato] = await Promise.all([
        supabase.from('profiles').select('name').eq('user_id', orderData.user_id).single(),
        lerContatoOperacional('ordem_servico', [data.id], 'detalhe_os'),
      ]);
      const c = contato.get(data.id);
      if (profileData) setProfile({ ...profileData, document: c?.document ?? null, phone: c?.phone ?? null });

      const osCheck = await checkOsExistsInOmie(data.id);
      // `indeterminado` vem ANTES do teste de existência de propósito. A edge devolve
      // `exists: true` quando não consegue verificar — fail-safe correto, porque este ramo APAGA
      // o pedido —, mas sem o aviso a tela ficaria idêntica à de uma verificação bem-sucedida:
      // "não consegui falar com o Omie" com cara de "OS confirmada" (money-path §2, e o achado
      // do challenge Codex de que o campo novo era diagnóstico morto no consumidor).
      if (osCheck.indeterminado) {
        toast.warning('Não foi possível verificar a OS no Omie', {
          description: 'O pedido foi mantido. Se ela tiver sido excluída no Omie, a limpeza acontece no próximo ciclo.',
        });
      } else if (!osCheck.exists) {
        // A edge pode RECUSAR a limpeza (outra OS do pedido viva no Omie, envio em andamento, consulta repetida em
        // menos de 60 s): só sai do detalhe quando o pedido saiu de fato — senão mostra o motivo e fica (Codex r3 da
        // A3, P1 #4).
        const limpeza = await deleteOrderFromOmie(data.id);
        if (limpeza?.success) {
          toast.error('Pedido excluído no Omie', {
            description: 'Esta OS foi excluída no Omie. O pedido foi removido do app.',
          });
          navigate('/admin');
          return;
        }
        toast.warning('A OS sumiu do Omie, mas o pedido foi mantido', {
          description: limpeza?.error ?? 'A exclusão do pedido não foi confirmada.',
        });
      }
    } catch (error) {
      logger.error('Failed to load order', { stage: 'load_order', orderId: id, error });
      toast.error('Erro', {
        description: 'Não foi possível carregar o pedido',
      });
    } finally {
      setLoading(false);
    }
  };

  const applySuggestedPrice = (index: number, item: OrderItem) => {
    const lastPrice = getLastPrice(item.userToolId, item.category);
    if (lastPrice !== null) {
      setItemPrices((prev) => ({ ...prev, [index]: lastPrice.toString() }));
      toast.success('Preço do histórico aplicado', { description: `Último preço cobrado: R$ ${lastPrice.toFixed(2)}` });
      return;
    }

    if (item.toolCategoryId) {
      const tablePrice = calculatePrice({
        tool_category_id: item.toolCategoryId,
        specifications: item.toolSpecs || null,
      });
      if (tablePrice !== null) {
        setItemPrices((prev) => ({ ...prev, [index]: tablePrice.toString() }));
        toast.success('Preço da tabela aplicado', { description: `Valor da tabela padrão: R$ ${tablePrice.toFixed(2)}` });
        return;
      }
    }

    toast.success('Sem preço sugerido', { description: 'Nenhum preço encontrado no histórico ou tabela padrão' });
  };

  const hasAnySuggestedPrice = (item: OrderItem): boolean => {
    if (getLastPrice(item.userToolId, item.category) !== null) return true;
    if (item.toolCategoryId) {
      const tablePrice = calculatePrice({
        tool_category_id: item.toolCategoryId,
        specifications: item.toolSpecs || null,
      });
      if (tablePrice !== null) return true;
    }
    return false;
  };

  const getSuggestedPriceSource = (item: OrderItem): 'history' | 'table' | null => {
    if (getLastPrice(item.userToolId, item.category) !== null) return 'history';
    if (item.toolCategoryId) {
      const tablePrice = calculatePrice({
        tool_category_id: item.toolCategoryId,
        specifications: item.toolSpecs || null,
      });
      if (tablePrice !== null) return 'table';
    }
    return null;
  };

  const handleSave = async (syncToOmie: boolean = false) => {
    if (!order) return;

    setSaving(true);
    if (syncToOmie) setSyncingOmie(true);

    try {
      // 2.2 · B2: sem recibo, o cálculo de antes; OS de recibo, desconto conferido com o recibo e a régua da linha.
      // Recusa ANTES de gravar e de chamar o Omie.
      if (linhasDoRecibo === 'erro') {
        toast.error('Pedido não salvo', { description: 'Não consegui ler (ou conferir) o recibo desta OS. Recarregue a página.' });
        return;
      }
      // O vínculo com o recibo é conferido de novo NA GRAVAÇÃO: a aba pode ter aberto antes de o vínculo mudar
      // (Codex r2 #4). Mudou (outro recibo, recibo que surgiu ou sumiu) ou não deu para ler → recusa.
      const reciboAgora = await lerReciboDaOs(order.id);
      const idAgora = reciboAgora === null ? null : reciboAgora === 'erro' ? 'erro' : reciboAgora.id;
      const idCarregado = reciboDaOs === null ? null : reciboDaOs === 'erro' ? 'erro' : reciboDaOs.id;
      if (idAgora === 'erro' || idAgora !== idCarregado) {
        toast.error('Pedido não salvo', { description: 'O recibo desta OS mudou ou não pôde ser conferido. Recarregue a página.' });
        return;
      }
      const plano = planoDoSave({
        itens: order.items, precos: itemPrices, precosIniciais, taxaEntrega: order.delivery_fee, linhasDoRecibo,
        sincronizar: syncToOmie,
      });
      if (!plano.ok) {
        toast.error('Pedido não salvo', { description: `${plano.motivo}. Ajuste e tente de novo.` });
        return;
      }
      // Só o status mudou numa OS de recibo: o valor confirmado/observado não é recalculado.
      const updatedItems = plano.somenteStatus ? order.items : plano.itens;
      const subtotal = plano.somenteStatus ? order.subtotal : plano.subtotal;
      const total = plano.somenteStatus ? order.total : plano.total;
      // OS de recibo com preço novo (2.2 · B4-pré): a EDGE grava o preço (intenção conferida com `orders.items`, que o
      // front não grava mais nessas OS); vão os itens crus com só o unitário novo e a base que a tela carregou.
      const omieAntes = linhasDoRecibo !== null && !plano.somenteStatus;
      const itensDaTroca = omieAntes ? itensDaTrocaDePreco(itensCrus, updatedItems) : null;
      if (omieAntes && itensDaTroca === null) {
        toast.error('Pedido não salvo', { description: 'Os itens desta OS não puderam ser conferidos. Recarregue a página.' });
        return;
      }
      const envioAoOmie = () => updateOrderInOmie(order.id, {
        // OS de recibo com só o status mudado: só a etapa vai ao Omie (o valor de lá não é reescrito).
        ...(plano.somenteStatus ? { somente_etapa: true } : {}),
        ...(itensDaTroca !== null ? { itens_base: itensCrus } : {}),
        items: (itensDaTroca ?? updatedItems) as typeof updatedItems,
        subtotal,
        delivery_fee: order.delivery_fee || 0,
        total,
        notes: order.notes || undefined,
        status: selectedStatus,
      });
      const falhaNoOmie = (erro: string | undefined) => {
        toast.error('Erro ao sincronizar com Omie', { description: erro || 'Tente novamente' });
        setSaving(false);
        setSyncingOmie(false);
      };

      // OS de recibo com preço novo: o OMIE PRIMEIRO, e o preço no app é gravado pela edge no sucesso (Codex r2 #2;
      // B4-pré: o "Omie aceitou e o app não gravou" vira intenção pendente reconciliável, não um update solto daqui).
      let omieResult: Awaited<ReturnType<typeof updateOrderInOmie>> | null = null;
      if (omieAntes) {
        omieResult = await envioAoOmie();
        if (!omieResult.success) return falhaNoOmie(omieResult.error);
      }

      const agora = new Date().toISOString();
      // OS de recibo: o front só grava o status (o preço, quando muda, a edge já gravou acima).
      const { error } = plano.somenteStatus || omieAntes
        ? await supabase.from('orders').update({ status: selectedStatus, updated_at: agora }).eq('id', order.id)
        : await supabase
          .from('orders')
          .update({
            items: plano.itens.map((item) => ({ ...item })),
            subtotal: plano.subtotal,
            total: plano.total,
            status: selectedStatus,
            updated_at: agora,
          })
          .eq('id', order.id);

      if (error) throw error;

      for (const item of updatedItems) {
        if (item.unitPrice && item.unitPrice > 0) {
          await savePriceEntry(item.userToolId || null, item.category, item.unitPrice);
        }
      }

      if (syncToOmie) {
        if (!omieResult) {
          omieResult = await envioAoOmie();
          if (!omieResult.success) return falhaNoOmie(omieResult.error);
        }
        toast.success('Pedido sincronizado!', { description: `OS ${omieResult.cNumOS} atualizada no Omie` });
      } else {
        toast.success('Pedido atualizado!', { description: 'Preços salvos localmente' });
      }

      navigate('/admin');
    } catch (error) {
      logger.critical('Failed to save order — possible data inconsistency', {
        stage: 'update_status', orderId: order.id, syncToOmie, error,
      });
      toast.error('Erro', { description: 'Não foi possível salvar o pedido' });
    } finally {
      setSaving(false);
      setSyncingOmie(false);
    }
  };

  const handleDelete = async () => {
    if (!order) return;
    setDeleting(true);
    try {
      const result = await deleteOrderFromOmie(order.id);
      if (result.success) {
        toast.success('Pedido excluído', { description: 'O pedido foi excluído do app' });
        navigate('/admin');
      } else {
        toast.error('Erro ao excluir', { description: result.error });
      }
    } catch (error) {
      logger.error('Failed to delete order', { stage: 'delete_order', orderId: order.id, error });
      toast.error('Erro', { description: 'Não foi possível excluir o pedido' });
    } finally {
      setDeleting(false);
    }
  };

  // Computed totals — a mesma conta do save:
  // - sem recibo: a de antes;
  // - recibo ilegível/de outra OS: "—" (NaN) — nenhum desconto sem conferência na tela (Codex r2, P2);
  // - OS de recibo sem preço mudado: o total GRAVADO (inclusive o divergente observado no Omie), que é o que o save
  //   de status preserva; com preço mudado: a régua da linha com o desconto (linha recusada → "—").
  const contaAtual = !order
    ? { ok: true as const, subtotal: 0, total: 0 }
    : linhasDoRecibo === null
      ? { ok: true as const, ...totalLegado(order.items, itemPrices, order.delivery_fee) }
      : linhasDoRecibo === 'erro'
        ? { ok: false as const }
        : !precoMudou(itemPrices, precosIniciais, order.items.length)
          ? { ok: true as const, subtotal: order.subtotal, total: order.total }
          : totalDaOs(order.items, itemPrices, order.delivery_fee);
  const currentSubtotal = contaAtual.ok ? contaAtual.subtotal : Number.NaN;
  const currentTotal = contaAtual.ok ? contaAtual.total : Number.NaN;

  return {
    order,
    profile,
    loading: authLoading || loading,
    saving,
    syncingOmie,
    deleting,
    isStaff,
    itemPrices,
    setItemPrices,
    selectedStatus,
    setSelectedStatus,
    currentSubtotal,
    currentTotal,
    applySuggestedPrice,
    hasAnySuggestedPrice,
    getSuggestedPriceSource,
    handleSave,
    handleDelete,
    deRecibo: linhasDoRecibo !== null,
  };
}
