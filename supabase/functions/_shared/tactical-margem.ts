// Margem no plano tático: gate de R$/h, cluster de comparação e objetivo estratégico.
//
// ESPELHO dos oráculos vitest do front (Deno não importa de src/) — mudou aqui, mude lá:
//   src/lib/tactical/pregeracao.ts        → profitPerHora · selecionarParaPregeracao
//   src/lib/scoring/objective.ts          → selectObjective
//   src/hooks/useTacticalPlan.ts:404-418  → calcularClusterMargin
//
// PRINCÍPIO (money-path, "ausente ≠ zero"): margem desconhecida degrada para `null` e o
// consumidor EXCLUI o cliente do cálculo. Nunca 0 (que significa "cliente não-lucrativo",
// um veredito de negócio) nem um número médio fabricado (que vira régua invisível).
// Mesma semântica que src/lib/scoring/margin.ts aplica a SKU sem custo (#1466/#1468).

export const PROFIT_PER_HOUR_THRESHOLD = 50; // R$/h — espelha src/lib/tactical/pregeracao.ts
const AVG_CALL_MINUTES = 15;

/** Margem utilizável, ou null se desconhecida/não-finita.
 *  ⚠️ `0` é CONHECIDO (margem nula real); só null/undefined/NaN/Infinity são ausência. */
export function margemConhecida(raw: unknown): number | null {
  if (raw == null) return null;
  const n = Number(raw);
  return Number.isFinite(n) ? n : null;
}

/** R$/h estimado por ligação. Margem desconhecida → `null` ("não sei"), nunca 0.
 *  `rev` ausente (revenue_potential sem writer) cai pro avgSpend — mesma régua de `rev` 0
 *  CONHECIDO, mas com guard EXPLÍCITO: `null > 0` é `false` em JS, então o desfecho aritmético
 *  já era certo por acidente; o guard troca a coincidência por decisão declarada (mesmo padrão
 *  de src/hooks/useTacticalPlan.ts:411 — `revPotential != null && revPotential > 0`). */
// `avg` null = gasto não medido (calculate-scores v1.8): sem base de receita o R$/h é INDECIDÍVEL (null),
// nunca o R$ 0/h que reprovaria o cliente como se tivesse medido zero (challenge Codex 2026-11-21).
export function profitPerHora(rev: number | null, avg: number | null, marginPct: unknown): number | null {
  const margem = margemConhecida(marginPct);
  if (margem == null) return null;
  const baseRev = rev != null && rev > 0 ? rev : avg;
  if (baseRev == null) return null;
  // 10% do GMV como proxy de margem operacional; visita ~15 min → 4 visitas/h.
  return (baseRev * (margem / 100) * 0.1) / (AVG_CALL_MINUTES / 60);
}

export interface LinhaSelecao {
  customer: string;
  priority: number;
  /** null = revenue_potential sem writer ("não medido"). Ver profitPerHora para o guard. */
  rev: number | null;
  /** null = gasto não medido (calculate-scores v1.8), nunca R$ 0. */
  avg: number | null;
  marginPct: number | null;
}

/** Top-N por priority desc DENTRE os que passam no gate de R$/h e ainda NÃO estão na fila
 *  (filtra ANTES de cortar).
 *
 *  Margem desconhecida sai em `semMargem`, não em `selecionados`: sem margem o gate não é
 *  decidível, e reprovar por omissão confundiria "não sei" com "cliente ruim". O chamador
 *  DEVE reportar `semMargem` — corte silencioso leria como "cobri todo mundo" sem ter
 *  coberto (money-path: no silent caps).
 *
 *  `jaNaFila` (clientes com plano ABERTO) é excluído AQUI, antes do corte, e a ordem é o ponto
 *  todo: com topN pequeno, filtrar DEPOIS congelaria a fila — o batch escolheria todo dia os
 *  mesmos topN de maior priority, a idempotência os pularia, e o cliente topN+1 nunca entraria.
 *
 *  `naFila` e `semMargem` PODEM SE SOBREPOR (recortes independentes, não partição): `semMargem`
 *  é contado sobre TODOS os scores porque mede a cegueira da carteira — excluir quem está na
 *  fila faria a cegueira "melhorar" só por a fila ter enchido. */
export function selecionarParaPregeracao(
  scores: LinhaSelecao[],
  topN: number,
  jaNaFila: ReadonlySet<string> = new Set(),
): { selecionados: LinhaSelecao[]; semMargem: LinhaSelecao[]; naFila: LinhaSelecao[] } {
  const ordenados = [...scores].sort((a, b) => b.priority - a.priority);
  const semMargem = ordenados.filter((s) => margemConhecida(s.marginPct) == null);
  const naFila = ordenados.filter((s) => jaNaFila.has(s.customer));
  const selecionados = ordenados
    .filter((s) => {
      if (jaNaFila.has(s.customer)) return false;
      const pph = profitPerHora(s.rev, s.avg, s.marginPct);
      return pph != null && pph >= PROFIT_PER_HOUR_THRESHOLD;
    })
    .slice(0, topN);
  return { selecionados, semMargem, naFila };
}

/** Margem média dos PARES da carteira, contando SÓ quem tem margem conhecida.
 *  Nenhum par com margem → `null`. NUNCA um default fabricado: este número é a RÉGUA
 *  contra a qual a margem do cliente é julgada (`marginPct < cluster * 0.8`), então um
 *  cluster inventado produz um veredito inventado — e plausível o bastante para passar. */
export function calcularClusterMargin(
  peers: Array<{ gross_margin_pct?: unknown }> | null | undefined,
): number | null {
  const margens = (peers ?? [])
    .map((p) => margemConhecida(p.gross_margin_pct))
    .filter((m): m is number => m != null);
  if (margens.length === 0) return null;
  return margens.reduce((s, m) => s + m, 0) / margens.length;
}

/** Fronteiras do perfil em FAMÍLIAS em 12m (decisão de 2026-11-22: mantidos 3/4, agora na unidade certa —
 *  em prod o corte ≤3 cai na mediana das famílias dos compradores). Espelho de src/lib/scoring/objective.ts. */
const PERFIL_FAMILIAS_FOCO_MAX = 3;
const PERFIL_FAMILIAS_AMPLO_MIN = 4;

/** Perfil comercial do cliente — espelho de `classifyProfile` em src/hooks/useTacticalPlan.ts e de
 *  `classifyCustomerProfile` em src/hooks/useBundleArguments.ts (mudou aqui, mude lá).
 *
 *  Os dois primeiros ramos dependem da margem e só disparam com margem CONHECIDA.
 *  ⚠️ Sem esse guard a coerção do JS fabricaria diagnóstico: `null < 20` é `true`
 *  (null coage a 0), então todo cliente de gasto baixo e margem desconhecida seria
 *  rotulado "sensível a preço" — e esse rótulo entra no prompt da IA e molda a
 *  abordagem que a vendedora leva para a rua.
 *
 *  `familias12m` = famílias de produto DISTINTAS em 12 meses (`familiasDoPerfil`). Antes era
 *  `category_count`, que conta PRODUTOS distintos (10 cores da mesma tinta = 10): o cliente focado em
 *  2 famílias com 15 SKUs nunca saía "orientado a qualidade". `null` = amplitude não medida → os ramos
 *  de mix NÃO disparam (sem `null <= 3`, que é `true` em JS e afirmaria "poucas famílias"). */
export function classifyProfile(
  healthScore: number,
  // null = gasto não medido (calculate-scores v1.8: sem linha na RPC de vendas). Guard explícito: em JS
  // `null < 500` é `true` e rotularia "não medido" como sensível a preço.
  avgSpend: number | null,
  marginPct: number | null,
  familias12m: number | null,
): string {
  const m = margemConhecida(marginPct);
  const f = familias12m != null && Number.isFinite(familias12m) ? familias12m : null;
  if (m != null && avgSpend != null && avgSpend < 500 && m < 20) return 'sensivel_preco';
  if (m != null && m > 35 && f != null && f <= PERFIL_FAMILIAS_FOCO_MAX) return 'orientado_qualidade';
  if (avgSpend != null && avgSpend > 2000 && f != null && f >= PERFIL_FAMILIAS_AMPLO_MIN && healthScore > 60) {
    return 'orientado_produtividade';
  }
  return 'misto';
}

/** Famílias em 12m para o PERFIL (≠ `mixGapFamilias`). Sem linha na RPC `familias_12m_clientes` ou
 *  `familias_12m` null → `null`: o perfil não afirma "poucas famílias" a partir de ausência. O mixGap
 *  trata comprador sem linha como 0 MEDIDO para empurrar expansão; aqui o mesmo 0 viraria o rótulo
 *  "orientado a qualidade" — um veredito sobre o cliente que a ausência de compra não sustenta. */
export function familiasDoPerfil(linha: { familias_12m: number | null } | null | undefined): number | null {
  const n = linha?.familias_12m;
  return n != null && Number.isFinite(n) ? n : null;
}

/** Meta da amplitude de mix: famílias de produto (omie_products.familia) distintas em 12 meses. */
const META_FAMILIAS_MIX = 6;

/**
 * mixGap do plano tático = META_FAMILIAS_MIX − famílias distintas do cliente em 12 meses (RPC
 * `familias_12m_clientes`, migration 20261121230000). Antes era `8 − category_count`, que conta PRODUTOS
 * distintos (10 cores da mesma tinta = 10): erro de unidade. Ausente ≠ zero:
 *  - status `sem_historico`/desconhecido → null (nunca comprou; selectObjective já decide `ativacao`);
 *  - comprador SEM linha na RPC (nenhum item válido na janela) → 0 família MEDIDA → gap = meta;
 *  - linha com `familias_12m` null (itens sem família cadastrada) → null (lacuna de cadastro, não zero).
 */
export function mixGapFamilias(
  salesHistoryStatus: string | null,
  linha: { familias_12m: number | null } | null | undefined,
): number | null {
  if (salesHistoryStatus !== 'ativo' && salesHistoryStatus !== 'stale') return null;
  if (linha == null) return META_FAMILIAS_MIX;
  const n = linha.familias_12m;
  if (n == null || !Number.isFinite(n)) return null;
  return Math.max(0, META_FAMILIAS_MIX - n);
}

/** Objetivo estratégico — espelho de src/lib/scoring/objective.ts.
 *  Regras em ORDEM (a primeira que casa vence); ver o oráculo para o porquê de cada fronteira.
 *
 *  Divergência DELIBERADA do oráculo: aqui `marginPct` também aceita null (o front recebe o
 *  valor já numerizado). Sem a margem do cliente a regra de consolidação é indecidível —
 *  não se afirma "margem baixa vs. pares" sem saber a margem. */
export function selectObjective(
  // null = sem histórico (calculate-scores v1.7): risco não medido não dispara recuperação.
  churnRisk: number | null,
  // null = mix não medido (nunca comprou, ou itens sem família) → não dispara expansao_mix.
  mixGap: number | null,
  marginPct: number | null,
  clusterMargin: number | null,
  // null = dias não medidos (calculate-scores v1.8): sem recência medida não se afirma "parou de comprar".
  daysSince: number | null,
  recencyCapDays: number,
  salesHistoryStatus: string | null = null,
): string {
  if (salesHistoryStatus === 'sem_historico') return 'ativacao';
  if (daysSince != null && daysSince >= recencyCapDays) return 'reativacao';
  if (churnRisk != null && churnRisk > 60) return 'recuperacao';
  if (mixGap != null && mixGap > 3) return 'expansao_mix';
  const m = margemConhecida(marginPct);
  const c = margemConhecida(clusterMargin);
  if (m != null && c != null && m < c * 0.8) return 'consolidacao_margem';
  return 'upsell_premium';
}

export interface CanariaResultado {
  nome: string;
  got: unknown;
  expected: unknown;
  ok: boolean;
}

/** CANÁRIA COMPORTAMENTAL do #1498 — prova de DEPLOY, não de fonte.
 *
 *  Roda as decisões deste módulo sobre fixtures fixos e confere contra o esperado. Cada caso é
 *  uma das fabricações que o #1498 removeu, e o `expected` difere do que o código ANTIGO daria —
 *  um fixture que os dois códigos resolvem igual não prova deploy. A edge `generate-tactical-plan`
 *  expõe isto via `{ canary: true }` (staff/cron-gated). Por que ela é necessária: o dado de prod
 *  NÃO discrimina os dois códigos (o gate de R$/h filtra estruturalmente quem não tem margem, o
 *  único caso onde eles divergem), então só um probe do COMPORTAMENTO deployado responde "está no
 *  ar?". Ver o comentário na edge para o histórico completo. */
export function avaliarCanariaMargem(): { ok: boolean; resultados: CanariaResultado[] } {
  const casos: Array<Omit<CanariaResultado, 'ok'>> = [
    // `?? 0`: margem ausente virava R$ 0/h e o cliente sumia do ranking como se fosse ruim.
    { nome: 'margem_ausente_nao_vira_zero', got: margemConhecida(null), expected: null },
    // Margem 0 é veredito REAL ("cliente não-lucrativo") e tem de sobreviver ao guard.
    { nome: 'zero_e_conhecido', got: margemConhecida(0), expected: 0 },
    // `: 25` mágico: sem par com margem, o cluster virava régua inventada.
    { nome: 'cluster_sem_pares_e_null', got: calcularClusterMargin([]), expected: null },
    // `null < 20` é true em JS: sem guard, gasto baixo + margem ausente = "sensivel_preco".
    { nome: 'perfil_nao_fabrica_sensivel_preco', got: classifyProfile(50, 400, null, 5), expected: 'misto' },
    // A régua de consolidação não decide sem os dois lados conhecidos.
    { nome: 'objetivo_sem_margem_nao_consolida', got: selectObjective(10, 1, null, 50, 5, 180), expected: 'upsell_premium' },
  ];
  const resultados = casos.map((c) => ({ ...c, ok: c.got === c.expected }));
  return { ok: resultados.every((r) => r.ok), resultados };
}
