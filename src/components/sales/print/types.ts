// Tipos, constantes e helpers da Impressão de Pedidos (SalesPrintDashboard).
// Extraídos de src/pages/SalesPrintDashboard.tsx (god-component split).
import type { CondicaoDoCupom } from './condicaoDoCupom';
import type { Json } from '@/integrations/supabase/types';
import { ehDataPuraUtc, relogioSP } from '@/lib/pedido/data-pedido';
import { precoServicoDaOs, totalLinhaOuAusente } from '@/lib/format';

export type CompanyFilter = 'oben' | 'colacor' | 'afiacao';

export const COMPANY_LABELS: Record<CompanyFilter, string> = {
  oben: 'Oben',
  colacor: 'Colacor',
  afiacao: 'Afiação',
};

export const COMPANY_COLORS: Record<CompanyFilter, string> = {
  oben: 'bg-blue-100 text-blue-800 border-blue-300',
  colacor: 'bg-rose-100 text-rose-800 border-rose-300',
  afiacao: 'bg-amber-100 text-amber-800 border-amber-300',
};

export interface OrderItem {
  codigo?: string;
  omie_codigo?: string;
  descricao?: string;
  nome?: string;
  /** `null`/ausente = quantidade NÃO SABIDA: o cupom imprime "—". */
  quantidade?: number | null;
  unidade?: string;
  /** `null` = preco NAO SABIDO (o Omie nao informou). No cupom sai "-", nunca R$ 0,00. */
  valor_unitario?: number | null;
  valor_total?: number | null;
  tint_cor_id?: string;
  tint_nome_cor?: string;
  [k: string]: unknown;
}

export interface OmiePayload {
  cabecalho?: {
    codigo_parcela?: string;
    codigo_cliente?: number;
    [k: string]: unknown;
  };
  [k: string]: unknown;
}

export interface SalesOrderRow {
  id: string;
  customer_user_id: string;
  items: OrderItem[];
  /** `true` = o jsonb `items` não se leu: `items` é `[]` e o pedido NÃO vira cupom (revisão /sales #27). */
  itensIlegiveis?: true;
  /** `null` = não se sabe (afiação com subtotal no DEFAULT): o cupom imprime "—", nunca R$ 0,00. */
  subtotal: number | null;
  /** `null` = não se sabe (OS de afiação com total no DEFAULT 0 e subtotal ≠ 0): "a orçar" na lista; não imprime. */
  total: number | null;
  desconto?: number;
  frete?: number;
  status: string;
  omie_numero_pedido: string | null;
  created_at: string;
  notes: string | null;
  account?: string;
  customer_name?: string;
  customer_document?: string;
  /** `true` = o documento do cliente NÃO se leu (≠ cliente sem documento): o cupom não decide nada por ele. */
  customer_document_nao_lido?: boolean;
  customer_phone?: string;
  customer_address?: string;
  vendedor_name?: string;
  cond_pagamento?: string;
  user_id?: string;
  omie_payload?: OmiePayload;
  /** `true` = a RPC do payload (canal staff) FALHOU: o cupom sai sem "Prazo"/"Vencimentos" — a equipe é avisada (leva 6, P2-B). */
  payloadIndisponivel?: true;
  /** Procedência (hash `omie_*` = importado do Omie): decide "condição não lida" × "não informada" (leva 10). */
  hash_payload?: string | null;
  /** A condição de pagamento resolvida pela régua única (leva 10, ./condicaoDoCupom) — só quando o canal staff leu. */
  condicao_cupom?: CondicaoDoCupom;
}

/**
 * O nome que a via imprime quando o cadastro LEU mas não tem nome (ex.: alias fiscal sem `profiles`).
 * Antes saía "Cliente", que no papel parece um nome — a separação não sabia de quem era o pedido.
 * A leitura que FALHA não chega aqui: ela trava a impressão (leva 3, L2-d).
 */
export const NOME_CLIENTE_AUSENTE = 'Cliente sem nome no cadastro';

/** Pedido após enriquecimento (perfil/endereço) + a empresa resolvida. */
export type EnrichedOrder = SalesOrderRow & { _company: CompanyFilter };

/** Algum dos pedidos impressos saiu sem o payload (condição de pagamento) porque a leitura falhou? */
export function algumSemPayload(impressos: ReadonlyArray<Pick<SalesOrderRow, 'payloadIndisponivel'>>): boolean {
  return impressos.some((o) => o.payloadIndisponivel === true);
}

export function getPeriod(dateStr: string): 'manha' | 'tarde' {
  const d = new Date(dateStr);
  // Data-pura do sync Omie (00:00Z ou 12:00Z, sem hora real): não há período a decidir — fica na
  // "manhã", nos DOIS regimes (revisão leva 6: o 12:00Z caía em "tarde" pelo relógio UTC, e o 00:00Z
  // pelo relógio de SP seria 21:00 → "tarde"). Timestamp real: relógio de SP, o mesmo do cupom
  // (leva 6, P2-A) — o do navegador fora de SP punha o pedido das 22:30 na "manhã".
  if (ehDataPuraUtc(d)) return 'manha';
  return relogioSP(d).hora < 12 ? 'manha' : 'tarde';
}

/**
 * `items` (jsonb) como a impressão o consome: cada item é objeto livre — o `OrderItem` acima é
 * frouxo de propósito, porque a folha imprime pedido de venda e pedido de AFIAÇÃO (`orders.items`,
 * outra forma: category/name/quantity/unitPrice). NULL = sem itens; não-array ou item não-objeto lança.
 */
function itensImpressaoDoJson(v: Json | null, fonte: string): OrderItem[] {
  if (v === null) return [];
  if (!Array.isArray(v)) throw new Error(`${fonte}: items não é array`);
  return v.map((item, i) => {
    if (typeof item !== 'object' || item === null || Array.isArray(item)) {
      throw new Error(`${fonte}: item ${i} não é objeto`);
    }
    return item;
  });
}

/**
 * Leitura dos itens POR PEDIDO para a folha do dia: jsonb ilegível marca SÓ aquele pedido
 * (`itensIlegiveis`), em vez de lançar e tirar da tela todos os pedidos do dia da mesma origem — e
 * nunca vira "pedido sem itens" impresso com total positivo (revisão /sales #27).
 */
export function itensOuIlegivel(v: Json | null, fonte: string): { items: OrderItem[]; itensIlegiveis?: true } {
  try {
    return { items: itensImpressaoDoJson(v, fonte) };
  } catch (e) {
    console.warn('[impressão] itens ilegíveis — o pedido fica fora do cupom:', e);
    return { items: [], itensIlegiveis: true };
  }
}

/**
 * Item da OS de afiação (`orders.items`: category/name/quantity/unitPrice) na forma que o cupom lê —
 * a mesma normalização do painel de /sales (`mapAfiacaoDetail`). Antes a folha lia a OS com os nomes
 * do pedido de venda: descrição vazia e preço ausente.
 */
export function itemDaOsParaImpressao(item: OrderItem): OrderItem {
  const texto = (v: unknown) => (typeof v === 'string' && v.trim() !== '' ? v : null);
  // Ausente fica AUSENTE (leva 5, P2-4): o `: 1` imprimia "1" e o total da linha de uma quantidade que
  // ninguém informou — a mesma OS pelo /sales já sai "—".
  const quantidade = typeof item.quantity === 'number' && Number.isFinite(item.quantity) ? item.quantity : null;
  return {
    descricao: texto(item.category) ?? texto(item.name) ?? 'Afiação',
    quantidade,
    valor_unitario: precoServicoDaOs(item.unitPrice),
    valor_total: quantidade === null ? null : totalLinhaOuAusente(quantidade, precoServicoDaOs(item.unitPrice)),
  };
}
