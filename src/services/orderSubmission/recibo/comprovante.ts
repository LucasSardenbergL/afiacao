// 2.2 · PR-B3 — comprovante, tela, WhatsApp e cupom do envio por recibo, POR CONTA.
//
// A trava do cupom (desenho v2 §3): o cupom nunca junta as linhas do carrinho com o total do ERP. Só a conta
// `confirmada` (recibo confirmado E valor do ERP = total congelado, em centavos) leva valor — e o valor é o do ERP, que
// é o das linhas porque conferiu. A conta que não confirmou não tem valor: sai "valor a confirmar", nunca o do carrinho.
// A OS com serviço a orçar existe no ERP, mas o valor só nasce ao orçar: as linhas com preço somam (exato) e o resto
// fica "a orçar", como no legado.
import { centavosDaLinhaExata, reaisDosCentavos } from '@/lib/pedido/centavos';

import type { LastOrderItem } from '../types';
import type { EstadoContaRecibo, SituacaoConta } from './estado';
import type { ContaRecibo } from './linhas';

export interface ResumoContaRecibo {
  account: ContaRecibo;
  rotulo: string;
  situacao: SituacaoConta;
  numero: string | null;
  /** R$ do ERP conferido (só `confirmada`). `null` = valor a confirmar. */
  valor: number | null;
  jaEnviado: boolean;
  confirmadaEm: string | null;
  mensagem: string | null;
  anterior?: EstadoContaRecibo['anterior'];
  /** A linha do resumo, pronta para a tela (`linhaDoResumo`). */
  texto: string;
}

/** "05/12 às 14:03" no fuso do navegador; ilegível → o texto cru (nunca uma data inventada). */
function dataCurta(iso: string): string {
  const d = new Date(iso);
  if (Number.isNaN(d.getTime())) return iso;
  const dois = (n: number) => String(n).padStart(2, '0');
  return `${dois(d.getDate())}/${dois(d.getMonth() + 1)} às ${dois(d.getHours())}:${dois(d.getMinutes())}`;
}

const ROTULO: Record<ContaRecibo, string> = { oben: 'PV Oben', colacor: 'PV Colacor', afiacao: 'OS de Afiação' };

export interface ComprovanteRecibo {
  items: LastOrderItem[];
  total: number;
  itensAOrcar: number;
  contas: ResumoContaRecibo[];
  /** Número do ERP por conta, para o cupom (sem o sufixo de estado que vai no resumo). */
  numeros: Partial<Record<ContaRecibo, string>>;
  /** Total do cupom por conta: SÓ a confirmada, e é o valor do ERP. */
  totaisCupom: Partial<Record<ContaRecibo, number>>;
}

function semEstado(account: ContaRecibo): EstadoContaRecibo {
  return {
    account, situacao: 'pendente', numero: null, valorErpCentavos: null, jaEnviado: false, confirmadaEm: null,
    mensagem: `${ROTULO[account]}: sem confirmação do Omie — confira antes de reenviar.`,
  };
}

export function comprovantePorRecibo(args: {
  contas: ContaRecibo[];
  estados: Partial<Record<ContaRecibo, EstadoContaRecibo>>;
  /** Os itens de cada conta como o resumo os mostra (preço `null` = a orçar). */
  itensPorConta: Record<ContaRecibo, LastOrderItem[]>;
  frete: number;
  formatarData?: (iso: string) => string;
}): ComprovanteRecibo {
  const items: LastOrderItem[] = [];
  const contas: ResumoContaRecibo[] = [];
  const numeros: Partial<Record<ContaRecibo, string>> = {};
  const totaisCupom: Partial<Record<ContaRecibo, number>> = {};
  let centavos = 0;
  let totalLegivel = true;

  for (const account of args.contas) {
    const e = args.estados[account] ?? semEstado(account);
    const itens = args.itensPorConta[account] ?? [];
    let valor: number | null = null;
    if (e.situacao === 'confirmada' && e.valorErpCentavos !== null) {
      items.push(...itens);
      centavos += e.valorErpCentavos;
      valor = reaisDosCentavos(e.valorErpCentavos);
      if (!Number.isFinite(valor)) { valor = null; totalLegivel = false; } else totaisCupom[account] = valor;
    } else if (e.situacao === 'valor_a_confirmar') {
      items.push(...itens);
      for (const i of itens) {
        if (i.unitPrice === null) continue;
        const c = centavosDaLinhaExata(i.quantity, i.unitPrice);
        if (Number.isSafeInteger(c)) centavos += c; else totalLegivel = false;
      }
    } else {
      // Não confirmou: nenhum valor do carrinho vira comprovante.
      items.push(...itens.map((i) => ({ ...i, unitPrice: null, valorAConfirmar: true as const })));
    }
    if (e.numero && (e.situacao === 'confirmada' || e.situacao === 'valor_a_confirmar')) numeros[account] = e.numero;
    const resumo = {
      account, rotulo: ROTULO[account], situacao: e.situacao, numero: e.numero, valor,
      jaEnviado: e.jaEnviado, confirmadaEm: e.confirmadaEm, mensagem: e.mensagem, anterior: e.anterior,
    };
    contas.push({ ...resumo, texto: linhaDoResumo(resumo, args.formatarData ?? dataCurta) });
  }

  const total = totalLegivel ? reaisDosCentavos(centavos) : Number.NaN;
  return {
    items,
    // Ilegível (fora do inteiro seguro) não vira número: NaN sai "—" no comprovante.
    total: Number.isFinite(total) ? total + args.frete : Number.NaN,
    itensAOrcar: items.filter((i) => i.unitPrice === null).length,
    contas,
    numeros,
    totaisCupom,
  };
}

/** Uma linha do resumo por conta: "PV Oben 123 — R$ 30,01 confirmado", "… já enviado, confirmado em 05/12 14:03: R$ X",
 *  "OS 55 — valor a confirmar", "PV Colacor — conferir no Omie". */
function linhaDoResumo(r: Omit<ResumoContaRecibo, 'texto'>, formatarData: (iso: string) => string): string {
  const nome = `${r.rotulo}${r.numero ? ` ${r.numero}` : ''}`;
  const brl = (v: number) => v.toLocaleString('pt-BR', { style: 'currency', currency: 'BRL' });
  if (r.situacao === 'confirmada' && r.valor !== null) {
    if (r.jaEnviado) {
      return `${nome} — já enviado${r.confirmadaEm ? `, confirmado em ${formatarData(r.confirmadaEm)}` : ''}: ${brl(r.valor)}`;
    }
    return `${nome} — ${brl(r.valor)} confirmado no Omie`;
  }
  if (r.situacao === 'valor_a_confirmar') return `${nome} — valor a confirmar`;
  if (r.situacao === 'divergente') return `${nome} — diverge do pedido: conferir no Omie`;
  if (r.situacao === 'cancelada') return `${nome} — CANCELADO no Omie: nada vendido nesta conta`;
  if (r.situacao === 'recusada') {
    // "não enviado" só com prova de ausência (recibo vivo lido e vazio); o resto manda conferir antes de reenviar.
    if (r.anterior === 'ausente') return `${nome} — não enviado`;
    if (r.anterior === 'no_erp') return `${nome} — já no Omie por tentativa anterior: conferir antes de reenviar`;
    return `${nome} — recusado; não consegui conferir tentativa anterior: conferir no Omie antes de reenviar`;
  }
  return `${nome} — sem confirmação (valor a confirmar)`;
}
