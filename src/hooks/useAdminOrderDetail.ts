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
import { precoDigitado, totalDaOs } from '@/components/admin-order/total-os';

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
  }, [order, defaultPrices, priceHistory]);

  const loadOrder = async () => {
    if (!id) return;

    try {
      const { data, error } = await supabase
        .from('orders')
        .select('*')
        .eq('id', id)
        .single();

      if (error) throw error;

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
          // O desconto da linha que o recibo confirmou (2.2 · B2) vai COMO ESTÁ — ausente fica ausente (legado = 0) e
          // ilegível fica ilegível (o totalDaOs recusa); a whitelist o descartava e o save gravava o total cheio.
          ...(Object.prototype.hasOwnProperty.call(i, 'desconto') ? { desconto: i.desconto as number } : {}),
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
      setOrder(orderData);
      setSelectedStatus(orderData.status);
      setCustomerUserId(orderData.user_id);

      const initialPrices: Record<number, string> = {};
      orderData.items.forEach((item, index) => {
        initialPrices[index] = item.unitPrice ? item.unitPrice.toString() : '';
      });
      setItemPrices(initialPrices);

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
      // Linha = round(q × preço − desconto, 2) em centavos (régua única do pedido); desconto ilegível ou maior que a
      // linha recusa ANTES de gravar e de chamar o Omie (2.2 · B2).
      const conta = totalDaOs(order.items, itemPrices, order.delivery_fee);
      if (!conta.ok) {
        const qual = conta.indice >= 0 ? `Item ${conta.indice + 1} (${order.items[conta.indice]?.category ?? ''}): ` : '';
        toast.error('Pedido não salvo', { description: `${qual}${conta.motivo}. Ajuste o preço e tente de novo.` });
        return;
      }
      const updatedItems = order.items.map((item, index) => ({
        ...item,
        unitPrice: precoDigitado(itemPrices[index]),
      }));
      const { subtotal, total } = conta;

      const { error } = await supabase
        .from('orders')
        .update({
          items: updatedItems,
          subtotal,
          total,
          status: selectedStatus,
          updated_at: new Date().toISOString(),
        })
        .eq('id', order.id);

      if (error) throw error;

      for (const item of updatedItems) {
        if (item.unitPrice && item.unitPrice > 0) {
          await savePriceEntry(item.userToolId || null, item.category, item.unitPrice);
        }
      }

      if (syncToOmie) {
        const omieResult = await updateOrderInOmie(order.id, {
          items: updatedItems,
          subtotal,
          delivery_fee: order.delivery_fee || 0,
          total,
          notes: order.notes || undefined,
          status: selectedStatus,
        });

        if (omieResult.success) {
          toast.success('Pedido sincronizado!', { description: `OS ${omieResult.cNumOS} atualizada no Omie` });
        } else {
          toast.error('Erro ao sincronizar com Omie', { description: omieResult.error || 'Tente novamente' });
          setSaving(false);
          setSyncingOmie(false);
          return;
        }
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

  // Computed totals
  // Mesma conta do save (com o desconto da linha); linha recusada → NaN, que a tela mostra como ilegível.
  const contaAtual = order ? totalDaOs(order.items, itemPrices, order.delivery_fee) : null;
  const currentSubtotal = !contaAtual ? 0 : contaAtual.ok ? contaAtual.subtotal : Number.NaN;
  const currentTotal = !contaAtual ? 0 : contaAtual.ok ? contaAtual.total : Number.NaN;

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
  };
}
