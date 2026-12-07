import { supabase } from "@/integrations/supabase/client";
import { logger } from "@/lib/logger";
import { mensagemDoErroEdge } from "@/lib/invoke-function";

interface OrderData {
  items: Array<{
    category: string;
    quantity: number;
  }>;
  service_type: string;
  subtotal: number;
  delivery_fee: number;
  total: number;
  notes?: string;
  /** Modalidade escolhida (`DeliveryOption`) — a edge grava em orders.delivery_option. */
  delivery_option?: string;
  /** Turno escolhido (id de TIME_SLOTS) quando há coleta/entrega. */
  time_slot?: string | null;
}

interface ProfileData {
  name: string;
  email?: string;
  phone?: string;
  document?: string;
}

interface AddressData {
  street: string;
  number: string;
  complement?: string;
  neighborhood: string;
  city: string;
  state: string;
  zip_code: string;
}

interface OmieSyncResult {
  success: boolean;
  omie_cliente?: number;
  omie_os?: {
    nCodOS: number;
    cNumOS: string;
  };
  /** v1.15: a OS já existia para este pedido (reenvio do mesmo checkout). */
  reconciliada?: boolean;
  /** v1.15: a OS existente é o mesmo carrinho? `diverge` vem com success:false. */
  conferencia?: 'confere' | 'diverge';
  /** v1.15: desfecho que pede ação do vendedor (a mensagem vem em `error`). */
  motivo?: 'os_cancelada' | 'os_excluida' | 'pedido_mudou' | 'aguardar';
  error?: string;
}

export async function syncOrderToOmie(
  orderId: string,
  orderData: OrderData,
  profileData: ProfileData,
  addressData?: AddressData,
  staffContext?: {
    customerOmieCode: number;
    customerUserId?: string | null;
    customerCodigoVendedor?: number | null;
  },
  /** Assinatura da OS (ferramentas/serviço/qtd/pagamento/entrega): a edge a guarda na reserva do
   *  pedido e compara no reenvio do mesmo orderId. */
  assinaturaAfiacao?: string,
  /** 2.2 · B3: com o recibo por conta, a OS sai do recibo congelado. Ausente = corpo de sempre (a chave nem vai). */
  reciboId?: string,
): Promise<OmieSyncResult> {
  try {
    const { data, error } = await supabase.functions.invoke("omie-sync", {
      body: {
        action: "sync_order",
        orderId,
        orderData,
        profileData,
        addressData,
        staffContext,
        assinaturaAfiacao,
        ...(reciboId ? { recibo_id: reciboId } : {}),
      },
    });

    if (error) {
      logger.error("Omie sync_order failed", {
        functionName: "omie-sync",
        action: "sync_order",
        orderId,
        error,
      });
      // O 400 da edge (titular ausente, código de OUTRO cliente — onda D) traz a instrução no corpo;
      // o `error.message` do supabase-js é só "non-2xx".
      return { success: false, error: (await mensagemDoErroEdge(error)) ?? error.message };
    }

    return data as OmieSyncResult;
  } catch (err) {
    logger.error("Omie sync_order unexpected exception", {
      functionName: "omie-sync",
      action: "sync_order",
      orderId,
      error: err,
    });
    return {
      success: false,
      error: err instanceof Error ? err.message : "Erro desconhecido",
    };
  }
}

export interface OmieServico {
  omie_codigo_servico: number;
  omie_codigo_integracao: string;
  descricao: string;
  codigo_lc116: string;
  codigo_servico_municipio: string;
  valor_unitario: number;
  unidade: string;
}

export interface UpdateOrderData {
  items: Array<{
    category: string;
    quantity: number;
    omie_codigo_servico?: number;
    brandModel?: string;
    notes?: string;
    unitPrice?: number;
    /** R$ da linha confirmado pelo recibo (2.2 · B2): vai ao AlterarOS como nValorDesconto. Ausente = legado (0). */
    desconto?: number;
  }>;
  subtotal: number;
  delivery_fee: number;
  total: number;
  notes?: string;
  status?: string;
  /** Só a etapa (2.2 · B2): OS de recibo cujo save mudou só o status — os serviços/valor no Omie não são reenviados. */
  somente_etapa?: boolean;
  /** 2.2 · B4-pré, OS de recibo com preço novo: os itens CRUS que a tela carregou — a edge troca o preço por intenção e
   *  a RPC recusa (aba velha) se `orders.items` mudou desde então. A edge grava `orders`; o front não. */
  itens_base?: unknown[];
}

export interface UpdateOrderResult {
  success: boolean;
  nCodOS?: number;
  cNumOS?: string;
  error?: string;
}

export async function updateOrderInOmie(
  orderId: string,
  orderData: UpdateOrderData
): Promise<UpdateOrderResult> {
  try {
    const { data, error } = await supabase.functions.invoke("omie-sync", {
      body: {
        action: "update_order",
        orderId,
        orderData,
      },
    });

    if (error) {
      logger.error("Omie update_order failed", {
        functionName: "omie-sync",
        action: "update_order",
        orderId,
        error,
      });
      return { success: false, error: error.message };
    }

    return data as UpdateOrderResult;
  } catch (err) {
    logger.error("Omie update_order unexpected exception", {
      functionName: "omie-sync",
      action: "update_order",
      orderId,
      error: err,
    });
    return {
      success: false,
      error: err instanceof Error ? err.message : "Erro desconhecido",
    };
  }
}

export async function deleteOrderFromOmie(orderId: string): Promise<{ success: boolean; error?: string }> {
  try {
    const { data, error } = await supabase.functions.invoke("omie-sync", {
      body: { action: "delete_order", orderId },
    });
    if (error) return { success: false, error: error.message };
    return data;
  } catch (err) {
    return { success: false, error: err instanceof Error ? err.message : "Erro desconhecido" };
  }
}

export async function checkOsExistsInOmie(
  orderId: string,
): Promise<{ exists: boolean; indeterminado?: boolean; motivo?: string }> {
  try {
    const { data, error } = await supabase.functions.invoke("omie-sync", {
      body: { action: "check_os_exists", orderId },
    });
    // `indeterminado` acompanha o `exists` em vez de substituí-lo: quem consome faz
    // `if (!exists) → apaga o pedido`, então qualquer falsy novo viraria deleção por falha de
    // rede. O tipo precisa carregar a flag, senão o edge reporta "não consegui verificar" e a
    // informação morre aqui — a correção do wrapper só termina quando chega à tela (money-path §7).
    if (error) return { exists: true, indeterminado: true, motivo: error.message };
    return data;
  } catch (error) {
    logger.warn('Failed to check OS exists in Omie (assuming exists)', {
      functionName: "omie-sync",
      action: "check_os_exists",
      orderId,
      error,
    });
    return {
      exists: true,
      indeterminado: true,
      motivo: error instanceof Error ? error.message : 'falha ao consultar o Omie',
    };
  }
}
