// Data de exibição de pedido (sales_orders.created_at).
//
// Pedidos importados do Omie (omie-vendas-sync, sync_pedidos) têm created_at = data PURA
// do pedido (DD/MM/YYYY, sem hora): o sync de recência (20260624170000) grava como MEIO-DIA
// UTC (= order_date_kpi às 12:00Z, timezone-safe p/ created_at::date bater em UTC e SP);
// pedidos legados/pré-backfill estão em meia-noite UTC (data_previsao). Formatar esse
// timestamp com hora no fuso local fabricaria hora falsa ("às 09:00"/"às 21:00") e escorrega
// o dia → ehDataPuraUtc trata AMBOS como data-pura. Pedidos do wizard têm created_at real
// (now() do banco) e mantêm data + hora locais.
//
// Fuso: o dia e a hora do pedido são os de AMERICA/SAO_PAULO, não os do navegador (revisão /sales pós-leva 4,
// P2-7). Um navegador em outro fuso (viagem, máquina mal configurada) agrupava, rotulava "Hoje" e imprimia
// a hora de outro relógio — o dia civil do negócio é o de SP.
import { format } from 'date-fns';
import { ptBR } from 'date-fns/locale';
import { hojeSP } from '@/lib/time/sp-day';

const PARTES_SP = new Intl.DateTimeFormat('en-US', {
  timeZone: 'America/Sao_Paulo',
  year: 'numeric', month: 'numeric', day: 'numeric', hour: 'numeric', minute: 'numeric', second: 'numeric',
  hourCycle: 'h23',
});

/** Campos do relógio de PAREDE de São Paulo em `d` (mês 1–12, hora 0–23). */
export interface RelogioSP { ano: number; mes: number; dia: number; hora: number; minuto: number; segundo: number }

/**
 * O relógio de PAREDE de São Paulo em `d`, lido do `Intl` — NUNCA como um Date local. O antigo `paredeSP`
 * montava `new Date(ano, mes, dia, hora…)` no fuso do NAVEGADOR: num fuso com horário de verão, a hora de
 * SP que cai na hora PULADA do navegador (ex.: 02:30 de SP em 08/03/2026, num navegador em Los Angeles)
 * não existe localmente e o Date escorregava para 03:30 — cupom e lista com a hora errada.
 */
export function relogioSP(d: Date): RelogioSP {
  const p = Object.fromEntries(PARTES_SP.formatToParts(d).map((x) => [x.type, x.value]));
  return {
    ano: Number(p.year), mes: Number(p.month), dia: Number(p.day),
    hora: Number(p.hour), minuto: Number(p.minute), segundo: Number(p.second),
  };
}

const dois = (n: number) => String(n).padStart(2, '0');

/** "HH:mm" do relógio de SP em `d`. */
export function horaMinutoSP(d: Date): string {
  const r = relogioSP(d);
  return `${dois(r.hora)}:${dois(r.minuto)}`;
}

// Data-pura do Omie (sem hora real) = meia-noite UTC (legado: created_at de data_previsao
// como 00:00Z) OU meio-dia UTC (sync de recência 20260624170000: order_date_kpi às 12:00Z).
// Um pedido do wizard criado EXATAMENTE em 00:00:00.000Z ou 12:00:00.000Z perderia a hora —
// 2 instantes em 86,4 milhões por dia, aceitável.
export function ehDataPuraUtc(d: Date): boolean {
  const h = d.getUTCHours();
  return (
    (h === 0 || h === 12) &&
    d.getUTCMinutes() === 0 &&
    d.getUTCSeconds() === 0 &&
    d.getUTCMilliseconds() === 0
  );
}

/** Os formatos que a exibição de pedido usa — fechados de propósito: montados das partes de SP, sem `date-fns`. */
export type FormatoDataPedido = "dd/MM/yyyy 'às' HH:mm" | 'dd/MM/yyyy HH:mm';

export function formatarDataPedido(
  createdAt: string,
  formatoComHora: FormatoDataPedido = "dd/MM/yyyy 'às' HH:mm",
): string {
  const d = new Date(createdAt);
  if (Number.isNaN(d.getTime())) return '—';
  if (ehDataPuraUtc(d)) {
    return `${dois(d.getUTCDate())}/${dois(d.getUTCMonth() + 1)}/${d.getUTCFullYear()}`;
  }
  const r = relogioSP(d);
  const sep = formatoComHora === 'dd/MM/yyyy HH:mm' ? ' ' : ' às ';
  return `${dois(r.dia)}/${dois(r.mes)}/${r.ano}${sep}${dois(r.hora)}:${dois(r.minuto)}`;
}

/**
 * Dia civil do pedido como `yyyy-MM-dd` (chave de agrupamento da listagem), ou `null` se a data é
 * inválida. Data-pura do Omie usa o dia UTC (é a data do pedido, sem hora); pedido do wizard usa o
 * dia de SÃO PAULO — o mesmo critério de `formatarDataPedido`, senão o grupo e a data exibida divergiriam.
 */
export function diaDoPedido(createdAt: string): string | null {
  const d = new Date(createdAt);
  if (Number.isNaN(d.getTime())) return null;
  if (ehDataPuraUtc(d)) {
    return `${d.getUTCFullYear()}-${String(d.getUTCMonth() + 1).padStart(2, '0')}-${String(d.getUTCDate()).padStart(2, '0')}`;
  }
  return hojeSP(d);
}

/** Hora do pedido em São Paulo ("14:32"), ou `null` quando ela não existe (data-pura do Omie, data inválida). */
export function horaDoPedido(createdAt: string): string | null {
  const d = new Date(createdAt);
  if (Number.isNaN(d.getTime()) || ehDataPuraUtc(d)) return null;
  return horaMinutoSP(d);
}

/**
 * Rótulo do cabeçalho de dia da listagem: "Hoje", "Ontem", "Seg, 17 nov" (mesmo ano) ou
 * "17 nov 2025". `dia` é a chave de `diaDoPedido`; `hoje` também (injetável p/ teste).
 */
export function rotuloDiaPedido(dia: string, hoje: string = hojeSP()): string {
  if (dia === hoje) return 'Hoje';
  const [a, m, d] = dia.split('-').map(Number);
  const data = new Date(a, m - 1, d);
  const [ha, hm, hd] = hoje.split('-').map(Number);
  const ontem = new Date(ha, hm - 1, hd - 1);
  if (data.getTime() === ontem.getTime()) return 'Ontem';
  const fmt = a === ha ? "EEE, d 'de' MMM" : "d 'de' MMM 'de' yyyy";
  const txt = format(data, fmt, { locale: ptBR });
  return txt.charAt(0).toUpperCase() + txt.slice(1);
}
