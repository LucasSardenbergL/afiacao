// 2.2 · PR-B3 — o que o front faz com o recibo por conta: a decisão do `preparar_envio` antes da edge e o estado da
// conta DEPOIS, sempre RELIDO do recibo (`pedido_recibo_conta`, legível pelo staff). A resposta da edge não decide nada
// aqui: a edge do PV LANÇA no divergente (não devolve campo), uma resposta perdida não diz nada, e o "já enviado" pela
// marca do localStorage morreu — quem responde é o recibo (desenho v2 §3).
//
// Money-path: ausente ≠ zero. Valor do ERP desconhecido nunca vira número; "confirmado" exige recibo `confirmada` com o
// valor do ERP IGUAL ao total congelado, em centavos exatos. Qualquer leitura ilegível degrada para `pendente`.
import { centavosDoValor } from '@/lib/pedido/centavos';

import type { ContaRecibo } from './linhas';

const DECISOES = [
  'enviar', 'reenviar_mesma', 'resolver_antes', 'ja_enviado', 'ja_enviado_diverge', 'ja_cancelado', 'conflito_cliente', 'indeterminado',
] as const;
type DecisaoPreparo = (typeof DECISOES)[number];

export interface RespostaPreparo {
  decisao: DecisaoPreparo;
  motivo: string | null;
  reciboId: string | null;
}

const ESTADOS = ['aberta', 'despachada', 'confirmada', 'divergente', 'sem_efeito', 'cancelado_no_erp'] as const;
type EstadoRecibo = (typeof ESTADOS)[number];

export interface ReciboLido {
  id: string;
  account: ContaRecibo;
  estado: EstadoRecibo;
  erpId: number | null;
  erpNumero: string | null;
  /** Total que o ERP TEM (R$). `null` = não observado. */
  valorObservado: number | null;
  /** Total congelado das linhas (R$). `null` = há linha a orçar. */
  totalEnviado: number | null;
  totalCompleto: boolean;
  confirmadaEm: string | null;
}

export type SituacaoConta = 'confirmada' | 'valor_a_confirmar' | 'divergente' | 'cancelada' | 'pendente' | 'recusada';

export interface EstadoContaRecibo {
  account: ContaRecibo;
  situacao: SituacaoConta;
  numero: string | null;
  /** Valor do ERP em centavos, SÓ quando conferido com o recibo (situacao `confirmada`). */
  valorErpCentavos: number | null;
  /** O documento já existia antes deste clique (decisão `ja_enviado`): a edge nem foi chamada. */
  jaEnviado: boolean;
  confirmadaEm: string | null;
  /** O que o vendedor precisa saber/fazer; `null` quando confirmada. */
  mensagem: string | null;
  /** Só na RECUSA: o que o recibo vivo da conta diz de uma tentativa ANTERIOR. `ausente` é a única prova de
   *  "não enviado"; `no_erp` = já há documento no Omie; `nao_conferido` = a leitura falhou (≠ ausente). */
  anterior?: 'ausente' | 'no_erp' | 'nao_conferido';
}

function texto(v: unknown): string | null {
  return typeof v === 'string' && v.trim() !== '' ? v : null;
}

/** Número do JSON do PostgREST (numeric chega como number ou string). Ilegível → `null`, nunca 0. */
function numeroOuNulo(v: unknown): number | null {
  if (v === null || v === undefined) return null;
  const n = typeof v === 'number' ? v : typeof v === 'string' && v.trim() !== '' ? Number(v) : Number.NaN;
  return Number.isFinite(n) ? n : null;
}

/** Resposta do `preparar_envio`. Decisão desconhecida (servidor mais novo) → `null`: o chamador recusa o envio. */
export function lerRespostaPreparo(data: unknown): RespostaPreparo | null {
  if (!data || typeof data !== 'object') return null;
  const d = data as Record<string, unknown>;
  const decisao = (DECISOES as readonly string[]).includes(d.decisao as string) ? (d.decisao as DecisaoPreparo) : null;
  if (!decisao) return null;
  const reciboId = texto(d.recibo_id);
  // Toda decisão que envia ou que fala de um documento carrega o recibo; sem ele, não há o que reler.
  if ((decisao === 'enviar' || decisao === 'reenviar_mesma' || decisao === 'ja_enviado') && !reciboId) return null;
  return { decisao, motivo: texto(d.motivo), reciboId };
}

/** Linha de `pedido_recibo_conta`. Qualquer campo de dinheiro ilegível → `null` (o estado degrada para pendente). */
export function lerRecibo(row: unknown): ReciboLido | null {
  if (!row || typeof row !== 'object') return null;
  const r = row as Record<string, unknown>;
  const id = texto(r.id);
  const account = r.account === 'oben' || r.account === 'colacor' || r.account === 'afiacao' ? r.account : null;
  const estado = (ESTADOS as readonly string[]).includes(r.estado as string) ? (r.estado as EstadoRecibo) : null;
  if (!id || !account || !estado) return null;
  const erpId = numeroOuNulo(r.erp_id);
  return {
    id,
    account,
    estado,
    erpId: erpId !== null && erpId > 0 ? erpId : null,
    erpNumero: texto(r.erp_numero) ?? (typeof r.erp_numero === 'number' ? String(r.erp_numero) : null),
    valorObservado: numeroOuNulo(r.valor_observado),
    totalEnviado: numeroOuNulo(r.total_enviado),
    totalCompleto: r.total_completo === true,
    confirmadaEm: texto(r.confirmada_em),
  };
}

const NOME: Record<ContaRecibo, string> = { oben: 'PV Oben', colacor: 'PV Colacor', afiacao: 'OS de Afiação' };

/** O que fazer com a decisão do `preparar_envio`. `enviar`/`reenviar_mesma` → edge com o recibo; `ja_enviado` → nem
 *  chama a edge (o documento existe e é este carrinho); o resto recusa ANTES de qualquer chamada ao ERP. */
export type AcaoPreparo =
  | { tipo: 'enviar'; reciboId: string }
  | { tipo: 'ja_enviado'; reciboId: string }
  | { tipo: 'recusar'; reciboId: string | null; mensagem: string };

export function acaoDoPreparo(conta: ContaRecibo, r: RespostaPreparo | null): AcaoPreparo {
  const nome = NOME[conta];
  if (!r) {
    return { tipo: 'recusar', reciboId: null, mensagem: `${nome}: resposta do servidor ilegível — nada foi enviado. Atualize a página e reenvie.` };
  }
  switch (r.decisao) {
    case 'enviar':
    case 'reenviar_mesma':
      return { tipo: 'enviar', reciboId: r.reciboId! };
    case 'ja_enviado':
      return { tipo: 'ja_enviado', reciboId: r.reciboId! };
    case 'ja_enviado_diverge':
      return {
        tipo: 'recusar', reciboId: r.reciboId,
        mensagem: `${nome} já está no Omie com o conteúdo de uma tentativa anterior, diferente do carrinho atual. Corrija direto no Omie — não reenvie.`,
      };
    case 'ja_cancelado':
      return {
        tipo: 'recusar', reciboId: r.reciboId,
        mensagem: `${nome}: o PV deste pedido foi CANCELADO no Omie — reenviar não cria outro. Faça um pedido novo.`,
      };
    case 'resolver_antes':
      return {
        tipo: 'recusar', reciboId: r.reciboId,
        mensagem: `${nome}: uma tentativa anterior com outro conteúdo ainda não foi resolvida no Omie. Reenvie sem mudar o carrinho ou aguarde alguns minutos — nada foi enviado agora.`,
      };
    case 'conflito_cliente':
      return {
        tipo: 'recusar', reciboId: null,
        mensagem: `${nome}: o cliente da conta mudou desde a 1ª tentativa deste pedido (${r.motivo ?? 'sem detalhe'}). Nada foi enviado — confira o cadastro.`,
      };
    case 'indeterminado':
    default:
      return {
        tipo: 'recusar', reciboId: null,
        mensagem: `${nome}: não foi possível decidir o envio com segurança (${r.motivo ?? 'sem detalhe'}). Nada foi enviado.`,
      };
  }
}

/** Estado da conta pelo recibo RELIDO. `null` (leitura falhou) = pendente: nunca "enviado" sem prova. */
export function estadoDaConta(
  account: ContaRecibo,
  recibo: ReciboLido | null,
  opts: { jaEnviado?: boolean } = {},
): EstadoContaRecibo {
  const nome = NOME[account];
  const base = { account, jaEnviado: opts.jaEnviado === true, numero: recibo?.erpNumero ?? null, confirmadaEm: recibo?.confirmadaEm ?? null };
  if (!recibo || recibo.account !== account) {
    return {
      ...base, situacao: 'pendente', valorErpCentavos: null,
      mensagem: `${nome}: não consegui reler o recibo depois do envio — confira no Omie antes de reenviar.`,
    };
  }
  if (recibo.estado === 'confirmada') {
    const erp = recibo.valorObservado === null ? Number.NaN : centavosDoValor(recibo.valorObservado);
    const congelado = recibo.totalEnviado === null ? Number.NaN : centavosDoValor(recibo.totalEnviado);
    if (recibo.totalCompleto && Number.isSafeInteger(erp) && Number.isSafeInteger(congelado) && erp === congelado) {
      return { ...base, situacao: 'confirmada', valorErpCentavos: erp, mensagem: null };
    }
    // Confirmada sem o valor conferido: não é o que o servidor promete — degrada, nunca imprime "confirmado".
    return {
      ...base, situacao: 'divergente', valorErpCentavos: null,
      mensagem: `${nome}${recibo.erpNumero ? ` ${recibo.erpNumero}` : ''}: o valor do Omie não confere com o pedido — confira no Omie.`,
    };
  }
  if (recibo.estado === 'cancelado_no_erp') {
    // B1c: terminal gravado só sobre o fato (cancelamento observado com a chave, o PV e o cliente ecoados). A chave é
    // fixa por pedido: reenviar não cria outro PV — o caminho é um pedido novo.
    return {
      ...base, situacao: 'cancelada', valorErpCentavos: null,
      mensagem: `${nome}${recibo.erpNumero ? ` ${recibo.erpNumero}` : ''} foi CANCELADO no Omie — nada foi vendido nesta conta. Faça um pedido novo.`,
    };
  }
  if (recibo.estado === 'divergente') {
    return {
      ...base, situacao: 'divergente', valorErpCentavos: null,
      mensagem: `${nome}${recibo.erpNumero ? ` ${recibo.erpNumero}` : ''} está no Omie com itens ou valor diferentes do pedido. Corrija direto no Omie — não reenvie.`,
    };
  }
  if (recibo.estado === 'despachada' && recibo.erpId !== null && account === 'afiacao' && !recibo.totalCompleto) {
    // OS com serviço a orçar: o documento existe; o valor só existe depois de orçar (nunca `confirmada` pelo SQL).
    return {
      ...base, situacao: 'valor_a_confirmar', valorErpCentavos: null,
      mensagem: `${nome}${recibo.erpNumero ? ` ${recibo.erpNumero}` : ''} criada — valor a confirmar (há serviço a orçar).`,
    };
  }
  if (recibo.estado === 'despachada' && recibo.erpId !== null) {
    return {
      ...base, situacao: 'pendente', valorErpCentavos: null,
      mensagem: `${nome}${recibo.erpNumero ? ` ${recibo.erpNumero}` : ''} chegou ao Omie, mas a conferência não fechou. Reenvie sem mudar o carrinho para reconciliar.`,
    };
  }
  if (recibo.estado === 'sem_efeito') {
    return { ...base, situacao: 'pendente', valorErpCentavos: null, mensagem: `${nome}: a tentativa não criou documento no Omie. Reenvie.` };
  }
  return {
    ...base, situacao: 'pendente', valorErpCentavos: null,
    mensagem: `${nome}: sem confirmação do Omie. Reenvie sem mudar o carrinho — o envio é idempotente.`,
  };
}

export function estadoRecusado(account: ContaRecibo, mensagem: string): EstadoContaRecibo {
  return { account, situacao: 'recusada', numero: null, valorErpCentavos: null, jaEnviado: false, confirmadaEm: null, mensagem };
}

/** O documento existe no ERP e é o deste carrinho: a conta não precisa de reenvio (o carrinho pode ser limpo). */
export function contaEnviada(e: EstadoContaRecibo): boolean {
  return e.situacao === 'confirmada' || e.situacao === 'valor_a_confirmar';
}

/** Step de erro que desconfirma a conta em `contasConfirmadasDoEnvio` (o cupom e o `allConfirmed` leem a mesma). */
export function stepDaConta(account: ContaRecibo): string {
  return account === 'afiacao' ? 'afiacao_recibo' : `recibo_${account}`;
}
