import type { SupabaseClient, User } from '@supabase/supabase-js';
import type { Database } from '@/integrations/supabase/types';
import type { PrintOrderData } from '@/components/OrderPrintLayout';
import type {
  OmieCustomer,
  ProductCartItem,
  ServiceCartItem,
  FormaPagamento,
  AddressData,
  CompanyProfile,
} from '@/hooks/unifiedOrder/types';
import type { DeliveryOption } from '@/types';
import type { PrazoDecisaoPorConta } from './prazoDecisao';
import type { MarcaOsAfiacao } from './checkout-envelope';

export type SubmitClient = SupabaseClient<Database>;

interface SubmitCart {
  obenProductItems: ProductCartItem[];
  colacorProductItems: ProductCartItem[];
  serviceItems: ServiceCartItem[];
}

interface SubmitSubtotals {
  oben: number;
  colacor: number;
  service: number;
}

interface SubmitVolumes {
  oben: number;
  colacor: number;
}

interface SubmitPayment {
  parcelaOben: string;
  parcelaColacor: string;
  afiacaoMethod: string;
  formasPagamentoOben: FormaPagamento[];
  formasPagamentoColacor: FormaPagamento[];
}

interface SubmitDelivery {
  option: DeliveryOption;
  selectedAddress: AddressData | undefined;
  /** B6 (rodada 2): horário preferido de coleta/entrega da Afiação (`TIME_SLOTS[].id`). Vazio = não escolhido. */
  timeSlot?: string;
}

interface SubmitMeta {
  notes: string;
  readyByDate: string;
  ordemCompra: string;
}

export interface SubmitOrderParams {
  customer: OmieCustomer;
  customerUserId: string | null;
  user: User;
  cart: SubmitCart;
  subtotals: SubmitSubtotals;
  volumes: SubmitVolumes;
  payment: SubmitPayment;
  delivery: SubmitDelivery;
  meta: SubmitMeta;
  companyProfiles: Record<string, CompanyProfile>;
  defaultProductionAssigneeId: string | null;
  getServicePrice: (item: ServiceCartItem) => number | null;
  supabase: SubmitClient;
  /** True em autoatendimento (cliente não-staff): cliente sintético
   *  (codigo_cliente=0, sem código por-conta), só itens de afiação; o edge
   *  resolve a identidade por user/documento. Desliga o preflight de identidade
   *  por-conta (que é regra de pedido STAFF multi-conta). Default: false. */
  isCustomerMode?: boolean;
  /** Chave de idempotência por TENTATIVA de envio (estável entre retries; ver useUnifiedOrder). */
  checkoutId: string;
  /** ATP fase 2: backorder autorizado pelo VENDEDOR (decisão explícita no painel
   *  de recusa). Vai no payload do edge; o servidor valida (bloqueio prévio +
   *  fingerprint) e audita em atp_decisoes. Nunca setar sem decisão humana. */
  atpBackorder?: { autorizado: true; motivo: string };
  /** Canal de origem. Na Fase 0 é null/'web_*'; a Fase 1 grava 'ligacao_sainte' etc. */
  origem?: string | null;
  /** Liga ligação ↔ N pedidos. null na Fase 0 (Fase 1 preenche). */
  atendimentoId?: string | null;
  /** Frente B (PR1): o que o aviso de prazo mostrou por conta; gravado após o envio de cada conta
   *  com o desfecho real (fail-open: nunca segura a venda). Ausente = sem aviso na tela. */
  prazoDecisao?: PrazoDecisaoPorConta;
  /** A1 (rodada 2): marca da OS de Afiação JÁ confirmada neste MESMO envelope de checkout.
   *  Presente = NÃO chamar a edge no reenvio (a edge também é idempotente pelo checkoutId). */
  afiacaoJaEnviada?: MarcaOsAfiacao | null;
  /** A1: chamado assim que a OS de Afiação é confirmada, ANTES do resto do envio terminar —
   *  o caller persiste a marca no envelope (sobrevive a exceção posterior e a refresh). */
  aoConfirmarOsAfiacao?: (marca: MarcaOsAfiacao) => void;
  /** Follow-up Codex do #4042: uma tentativa ANTERIOR deste envelope chamou a edge da OS e não
   *  recebeu confirmação — a OS pode existir no Omie. Remover todas as ferramentas não pode
   *  "confirmar" o pedido por cima dela. */
  afiacaoPendente?: boolean;
  /** Chamado ANTES de chamar a edge da OS: o caller marca o envelope como "OS possivelmente criada".
   *  `false` (ou exceção) = a marca não foi gravada → a edge NÃO é chamada. */
  aoIniciarOsAfiacao?: () => boolean;
  /** 2.2 · B3: envia pelo recibo por conta. Ausente = o gate do front (`@/lib/pedido/recibo-por-conta-gate`, ligado desde o B4b). */
  reciboPorConta?: boolean;
  /** 2.2 · B8 (P1): o envelope deste checkout foi comprometido com OUTRO carrinho e o hook o reusou mesmo assim (com o
   *  recibo, quem decide é o `preparar_envio` + a resolução da tentativa anterior — não o envelope). Só vale pelo
   *  recibo: sem ele (gate desligado, autoatendimento, ou o servidor devolve `legado`) nada sai e volta o aviso antigo. */
  envelopeEmConflito?: boolean;
}

export interface SubmitErrorEntry {
  step: string;
  message: string;
}

export interface LastOrderItem {
  description: string;
  quantity: number;
  /** B4 (rodada 2): `null` = serviço A ORÇAR — o resumo e o WhatsApp mostram "A orçar", nunca R$ 0,00. */
  unitPrice: number | null;
  codigo?: string;
  unidade?: string;
  tintCorId?: string;
  tintNomeCor?: string;
  /** 2.2 · B3: a conta deste item não confirmou no Omie — sai "Valor a confirmar", nunca o preço do carrinho. */
  valorAConfirmar?: true;
}

export interface LastOrderDataShape {
  customerName: string;
  customerDocument: string;
  items: LastOrderItem[];
  /** Soma do que tem preço. Com `itensAOrcar > 0` é SUBTOTAL CONHECIDO, não o total do pedido. */
  total: number;
  /** B4 (rodada 2): quantos itens saíram sem preço (a orçar). 0 = `total` é o total de fato. */
  itensAOrcar: number;
  orderNumbers: string[];
  printDataList: PrintOrderData[];
  /** 2.2 · B3: estado de cada conta pelo recibo (só no envio por recibo; ausente no legado). */
  contasRecibo?: import('./recibo/comprovante').ResumoContaRecibo[];
}

/** Bloqueio da trava de crédito (Fase 2) devolvido pelo edge — o PV NÃO foi criado.
 *  Carrega o contexto que a UI de exceção precisa (a exceção é POR PEDIDO). */
export interface BloqueioCreditoPedido {
  account: 'oben' | 'colacor';
  salesOrderId: string;
  omieCodigoCliente: number;
  nomeCliente: string;
  /** Snapshot computado pelo gate no edge. null = gate não informou (nunca fabricar 0). */
  vencido: number | null;
  titulos: number | null;
  /** PR 1 crédito-IA: dívida vencida por empresa do GRUPO (o gate olha as 3). Ausente = edge antigo. */
  pares?: ParVencidoCredito[];
}

/** Uma empresa do grupo com vencido > 60 d, como o gate venda_gate_credito_grupo devolve. */
export interface ParVencidoCredito {
  company: 'oben' | 'colacor' | 'colacor_sc';
  codigo: number;
  /** null = valor INDETERMINADO (PAGTO PARCIAL ou saldo/vencimento ausente): o par segura, mas o
   *  resíduo não é conhecido — nunca exibir como R$ 0 nem como o valor cheio. */
  vencido: number | null;
  titulos: number;
  vencimento_mais_antigo: string | null;
}

export interface SubmitOrderResult {
  success: boolean;
  results: string[];
  printDataList: PrintOrderData[];
  lastOrderData: LastOrderDataShape | null;
  errors: SubmitErrorEntry[];
  /** true só quando TODA conta com itens foi confirmada/reconciliada (sem 'pendente ERP').
   *  O caller usa isso p/ decidir limpar o carrinho + resetar o checkout_id (idempotência). */
  allConfirmed: boolean;
  /** 2.2 · B4a: o rascunho do envio por recibo (= `sales_orders.checkout_id` dos PVs e `order_id` da OS); `null` no
   *  legado. O sensor do funil leva os dois ids: o envelope (`checkout_id`) e este, que é o que o banco grava. */
  rascunhoId?: string | null;
  /** 2.2 · B10: recibos das contas que a tela mostra no Omie; a tela grava o visto deles DEPOIS de mostrar. */
  recibosParaVisto?: string[];
  /** Contas bloqueadas pela trava de crédito neste envio (vazio quando nenhuma). */
  bloqueiosCredito?: BloqueioCreditoPedido[];
  /** ATP fase 2: bloqueio de estoque devolvido pelo edge (o PV Oben NÃO foi criado).
   *  A UI abre o painel de backorder explícito com este contexto. */
  bloqueioAtp?: import('./atp').BloqueioAtpPedido | null;
}

export interface SubmitQuoteParams {
  customer: OmieCustomer;
  customerUserId: string | null;
  /** O próprio cliente comprando. Ausente = staff (ver `titularDoPedido`). */
  isCustomerMode?: boolean;
  user: User;
  cart: Pick<SubmitCart, 'obenProductItems' | 'colacorProductItems'>;
  subtotals: Pick<SubmitSubtotals, 'oben' | 'colacor'>;
  delivery: SubmitDelivery;
  meta: Pick<SubmitMeta, 'notes'>;
  supabase: SubmitClient;
}

export interface SubmitQuoteResult {
  /** true = ALGUMA conta gravou (pode ser parcial — ver contasPendentes). */
  success: boolean;
  results: string[];
  errors: SubmitErrorEntry[];
  /** A4 (rodada 2): contas cujo orçamento FOI gravado. O caller tira do carrinho só estas. */
  contasSalvas?: Array<'oben' | 'colacor'>;
  /** A4: contas com itens cujo orçamento NÃO foi gravado — as linhas ficam no carrinho. */
  contasPendentes?: Array<'oben' | 'colacor'>;
}
