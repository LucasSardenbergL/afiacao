import { Sparkles, Package, Zap, TrendingUp } from "lucide-react";
import type { Cenario } from "./types";
import type { RecomendacaoCompra } from "@/lib/reposicao/compras-otimizador-helpers";

export const EMPRESA = "OBEN";
export const ALL = "__all__";

export const CENARIOS: Array<{ value: Cenario; label: string }> = [
  { value: "promo_flat", label: "Promoção flat" },
  { value: "promo_volume", label: "Promoção volume" },
  { value: "promo_e_aumento", label: "Promo + aumento" },
  { value: "aumento_apenas", label: "Aumento apenas" },
];

/** Chegou um valor, mas não é número (o PostgREST manda numeric NaN como a string "NaN"). `null` é ausência, não invalidez. */
export function numeroInvalido(v: number | null | undefined): boolean {
  return v != null && !Number.isFinite(Number(v));
}

/** Chave de ordenação: ausente ou inválido vale 0 — NaN no comparador embaralha a lista inteira. */
export function numeroParaOrdenar(v: number | null | undefined): number {
  return v == null || numeroInvalido(v) ? 0 : Number(v);
}

export function formatBRL(v: number | null | undefined): string {
  if (v === null || v === undefined || numeroInvalido(v)) return "—";
  return new Intl.NumberFormat("pt-BR", {
    style: "currency",
    currency: "BRL",
  }).format(Number(v));
}

export function formatNumber(v: number | null | undefined, digits = 2): string {
  if (v === null || v === undefined || numeroInvalido(v)) return "—";
  return Number(v).toLocaleString("pt-BR", {
    minimumFractionDigits: digits,
    maximumFractionDigits: digits,
  });
}

export function formatDate(d: string | null | undefined): string {
  if (!d) return "—";
  const [y, m, day] = d.split("-");
  return `${day}/${m}/${y}`;
}

export function formatDateLong(d: string | null | undefined): string {
  if (!d) return "—";
  const [, m, day] = d.split("-");
  const meses = [
    "janeiro",
    "fevereiro",
    "março",
    "abril",
    "maio",
    "junho",
    "julho",
    "agosto",
    "setembro",
    "outubro",
    "novembro",
    "dezembro",
  ];
  return `${parseInt(day, 10)} de ${meses[parseInt(m, 10) - 1]}`;
}

export function diasEntre(dateStr: string | null | undefined): number | null {
  if (!dateStr) return null;
  const [y, m, d] = dateStr.split("-").map(Number);
  const target = new Date(y, m - 1, d).getTime();
  const now = new Date();
  now.setHours(0, 0, 0, 0);
  return Math.round((target - now.getTime()) / (1000 * 60 * 60 * 24));
}

export function cenarioIcon(cenario: Cenario) {
  switch (cenario) {
    case "promo_flat":
      return <Sparkles className="h-4 w-4 text-status-warning" />;
    case "promo_volume":
      return <Package className="h-4 w-4 text-status-info" />;
    case "promo_e_aumento":
      return <Zap className="h-4 w-4 text-status-purple" />;
    case "aumento_apenas":
      return <TrendingUp className="h-4 w-4 text-status-error" />;
  }
}

export function cenarioLabel(cenario: Cenario): string {
  return CENARIOS.find((c) => c.value === cenario)?.label ?? cenario;
}

export function descontoBadgeClass(p: number | null | undefined): string {
  const v = Number(p ?? 0);
  if (v >= 15) return "bg-status-success/15 text-status-success border-status-success/30";
  if (v >= 7) return "bg-status-info/15 text-status-info border-status-info/30";
  if (v > 0) return "bg-status-warning/15 text-status-warning border-status-warning/30";
  return "bg-muted text-muted-foreground border-border";
}

export function diasBadge(dias: number | null | undefined) {
  const d = dias ?? 999;
  if (d < 3) return "bg-destructive/15 text-destructive border-destructive/30";
  if (d < 7) return "bg-status-warning/15 text-status-warning border-status-warning/30";
  return "bg-muted text-muted-foreground border-border";
}

export const RECOMENDACAO_LABEL: Record<RecomendacaoCompra, string> = {
  comprar_mais: "Comprar mais",
  manter_base: "Manter base",
  simulacao_parcial: "Simulação parcial",
  falta_dado: "Falta dado",
};

export function recomendacaoBadgeClass(r: RecomendacaoCompra): string {
  switch (r) {
    case "comprar_mais":
      return "bg-status-success/15 text-status-success border-status-success/30";
    case "simulacao_parcial":
      return "bg-status-info/15 text-status-info border-status-info/30";
    case "falta_dado":
      return "bg-status-warning/15 text-status-warning border-status-warning/30";
    case "manter_base":
      return "bg-muted text-muted-foreground border-border";
  }
}

/**
 * Soma a economia CONHECIDA das oportunidades. Economia desconhecida (`null`) não entra como R$ 0:
 * fica fora da soma e é contada em `economiaSemEstimativa`. Se NENHUMA é conhecida, o total é
 * `null` — nunca um "R$ 0" fabricado (money-path: ausente ≠ zero).
 */
export function somarEconomiaConhecida(
  oportunidades: ReadonlyArray<{ economia_bruta_estimada: number | null | undefined }>,
): { totalEconomia: number | null; economiaSemEstimativa: number } {
  let acc = 0;
  let semEstimativa = 0;
  for (const o of oportunidades) {
    const v = o.economia_bruta_estimada == null ? NaN : Number(o.economia_bruta_estimada);
    // Não-finito (null, NaN de string ruim) é DESCONHECIDO — não envenena a soma nem vira 0.
    if (!Number.isFinite(v)) semEstimativa += 1;
    else acc += v;
  }
  const nenhumaConhecida = oportunidades.length > 0 && semEstimativa === oportunidades.length;
  return { totalEconomia: nenhumaConhecida ? null : acc, economiaSemEstimativa: semEstimativa };
}

/**
 * Ganho líquido potencial = soma do net-R$ dos SKUs "comprar_mais". SKUs em "falta_dado" não têm
 * decisão: ficam fora e são CONTADOS (`semDado`) — senão um "R$ 0,00" escondia "não sei". Se TODOS
 * estão sem dado, o total é `null` (ausente ≠ zero). Sem nenhum "comprar_mais" com dado, 0 é legítimo.
 */
export function somarGanhoLiquido(
  oportunidades: ReadonlyArray<{ decisao: { recomendacao: string; beneficio_liquido_rs: number } }>,
): { ganhoLiquidoPotencial: number | null; ganhoSemDado: number } {
  let acc = 0;
  let semDado = 0;
  for (const o of oportunidades) {
    if (o.decisao.recomendacao === "falta_dado") semDado += 1;
    else if (o.decisao.recomendacao === "comprar_mais") acc += o.decisao.beneficio_liquido_rs;
  }
  const nenhumComDado = oportunidades.length > 0 && semDado === oportunidades.length;
  return { ganhoLiquidoPotencial: nenhumComDado ? null : acc, ganhoSemDado: semDado };
}

/** "1 SKU" / "3 SKUs". */
export function skus(n: number): string {
  return `${n} SKU${n === 1 ? "" : "s"}`;
}
