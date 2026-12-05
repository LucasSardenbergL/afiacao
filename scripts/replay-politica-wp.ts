/**
 * Replay cronológico da política WP (giro de corante, Fase 2, spec §7.2) — ANÁLISE, não roda em produção.
 *
 * Pergunta: com a fórmula do §7.2 (pp = max(P99 das somas em W dias, d·W, maior dose); lote = max(810, d·R);
 * máx = pp + lote), qual folga E (W = LTc + E) e qual R mantêm ≥ 99% dos ciclos sem ruptura com o menor caixa?
 *
 * Simulação dia a dia, sem vazamento temporal: a política do dia t só vê os dias < t. Ordem do dia: chega o que
 * estava previsto para t → o motor decide (roda 06:15 SP, antes da loja abrir) → a loja dosa o dia. Ruptura = a dose
 * do dia maior que o saldo disponível (o GL que chega depois do esgotamento não atende a dose de ontem).
 * Lote em QT (810 ml). Prazo de entrega por cenário (ver CENARIOS). Ciclo = pedido colocado; ciclo com ruptura =
 * evento de falta (dias de dose não atendida sem chegada de lata entre eles).
 *
 * Entrada (exportada por db/consultas/replay-politica-wp-serie.sql via psql-ro):
 *   serie.csv  wp,dia,ml_dia,maior_dose_dia     (todos os dias cobertos, zeros incluídos)
 *   lt.csv     wp,emb,sku,lt_medio_du,lt_p95_du,... (sku_parametros)
 *   cmc.csv    wp,cmc_por_litro
 * Uso: bun scripts/replay-politica-wp.ts <dir>
 */
import { readFileSync } from "node:fs";
import { join } from "node:path";

export interface Dia {
  ml: number;
  maior: number;
}

/** percentile_cont do Postgres (interpolação linear entre vizinhos), sobre uma cópia ordenada. */
export function percentileCont(valores: number[], p: number): number {
  const v = [...valores].sort((a, b) => a - b);
  if (v.length === 0) return Number.NaN;
  const pos = p * (v.length - 1);
  const lo = Math.floor(pos);
  const hi = Math.ceil(pos);
  return v[lo] + (v[hi] - v[lo]) * (pos - lo);
}

/** LTc da Fase 1: n + 2·⌈n/5⌉, n = ⌈max(LT médio, LT P95)⌉ d.u. (cadeia QT → GL → mediana dos WP). */
export function ltc(n: number): number {
  return n + 2 * Math.ceil(n / 5);
}

export interface Politica {
  d: number;
  pp: number;
  lote: number;
  max: number;
}

/** A fórmula do §7.2 sobre o histórico (só o passado). Mesma regra que tint_politica_wp_recalcular aplica em SQL. */
/**
 * Regra do pp. 'p99' = a do §7.2. 'p99_mais_dia' soma ao P99 a maior soma DIÁRIA do histórico: o motor decide uma vez
 * por dia, antes da loja abrir, então um dia de solavanco derruba o saldo abaixo do pp antes da decisão (undershoot).
 * 'max_w' = a maior soma em W dias já vista.
 */
export type RegraPp = "p99" | "p99_mais_dia" | "max_w";

export function politica(hist: Dia[], w: number, r: number, regra: RegraPp = "p99"): Politica | null {
  if (hist.length < 60) return null;
  const h = hist.slice(-365);
  const soma = h.reduce((s, x) => s + x.ml, 0);
  const d = soma / h.length;
  if (d === 0) return { d: 0, pp: 0, lote: 0, max: 0 };
  const janelas: number[] = [];
  let acc = 0;
  for (let i = 0; i < h.length; i++) {
    acc += h[i].ml;
    if (i >= w) acc -= h[i - w].ml;
    if (i >= w - 1) janelas.push(acc);
  }
  const p99 = janelas.length ? percentileCont(janelas, 0.99) : 0;
  const maior = h.reduce((m, x) => Math.max(m, x.maior), 0);
  const maiorDia = h.reduce((m, x) => Math.max(m, x.ml), 0);
  const maxW = janelas.length ? Math.max(...janelas) : 0;
  const base = regra === "max_w" ? maxW : regra === "p99_mais_dia" ? p99 + maiorDia : p99;
  const pp = Math.max(base, d * w, maior);
  const lote = Math.max(810, d * r);
  // ao motor vão litros arredondados para cima em 0,01 L
  const ppL = Math.ceil(pp / 10) * 10;
  const maxL = Math.ceil((pp + lote) / 10) * 10;
  return { d, pp: ppL, lote, max: maxL };
}

export interface Resultado {
  ciclos: number;
  ciclosComRuptura: number;
  diasRuptura: number;
  mlNaoAtendido: number;
  estoqueMedioMl: number;
  idadeMaxLataDias: number;
}

/** prazo(diaPedido, k) → dias corridos até a lata utilizável na loja. */
export function simular(serie: Dia[], w: number, r: number, prazo: (t: number, k: number) => number, inicio = 60, regra: RegraPp = "p99"): Resultado {
  let saldo = 0;
  const lotes: { chegada: number; ml: number }[] = []; // FIFO do físico
  const chegando: { dia: number; ml: number }[] = [];
  const pedidos: number[] = [];
  const chegadas: number[] = [];
  const rupturaDias: number[] = [];
  let mlNaoAtendido = 0;
  let somaEstoque = 0;
  let idadeMax = 0;
  for (let t = inicio; t < serie.length; t++) {
    const pol = politica(serie.slice(0, t), w, r, regra);
    if (t === inicio && pol) {
      saldo = pol.max;
      lotes.push({ chegada: t, ml: saldo });
    }
    for (let i = chegando.length - 1; i >= 0; i--) {
      if (chegando[i].dia === t) {
        saldo += chegando[i].ml;
        lotes.push({ chegada: t, ml: chegando[i].ml });
        chegando.splice(i, 1);
      }
    }
    if (pol && pol.max > 0) {
      const posicao = saldo + chegando.reduce((s, c) => s + c.ml, 0);
      if (posicao <= pol.pp) {
        const n = Math.ceil((pol.max - posicao) / 810);
        if (n > 0) {
          const dia = t + prazo(t, pedidos.length);
          chegando.push({ dia, ml: n * 810 });
          chegadas.push(dia);
          pedidos.push(t);
        }
      }
    }
    const dose = serie[t].ml;
    if (dose > saldo + 1e-9) {
      rupturaDias.push(t);
      mlNaoAtendido += dose - saldo;
    }
    let consumir = Math.min(dose, saldo);
    saldo -= consumir;
    while (consumir > 1e-9 && lotes.length) {
      const l = lotes[0];
      const tira = Math.min(l.ml, consumir);
      l.ml -= tira;
      consumir -= tira;
      if (l.ml <= 1e-9) {
        idadeMax = Math.max(idadeMax, t - l.chegada);
        lotes.shift();
      }
    }
    for (const l of lotes) idadeMax = Math.max(idadeMax, t - l.chegada);
    somaEstoque += saldo;
  }
  // Evento de falta = dias de ruptura sem chegada de lata entre eles (a mesma falta não conta em dois ciclos).
  // Serviço do ciclo = 1 − eventos ÷ pedidos.
  let ciclosComRuptura = 0;
  for (let i = 0; i < rupturaDias.length; i++) {
    const ant = rupturaDias[i - 1];
    const d = rupturaDias[i];
    if (i === 0 || chegadas.some((c) => c > ant && c <= d)) ciclosComRuptura++;
  }
  return {
    ciclos: pedidos.length,
    ciclosComRuptura,
    diasRuptura: rupturaDias.length,
    mlNaoAtendido,
    estoqueMedioMl: somaEstoque / Math.max(1, serie.length - inicio),
    idadeMaxLataDias: idadeMax,
  };
}

/** Dias úteis (seg–sex) a partir do dia t (índice desde 2026-01-26, segunda-feira) → dias corridos. */
export function corridos(t: number, uteis: number): number {
  let c = 0;
  let u = 0;
  while (u < uteis) {
    c++;
    const dow = (t + c) % 7; // 0 = segunda
    if (dow < 5) u++;
  }
  return c;
}

function lerCsv(p: string): string[][] {
  return readFileSync(p, "utf8")
    .trim()
    .split("\n")
    .map((l) => l.split(","));
}

if (import.meta.main) {
  const dir = process.argv[2];
  if (!dir) {
    console.error("uso: bun scripts/replay-politica-wp.ts <dir com serie.csv, lt.csv, cmc.csv>");
    process.exit(2);
  }
  const serie = new Map<string, Dia[]>();
  for (const [wp, , ml, maior] of lerCsv(join(dir, "serie.csv"))) {
    if (!serie.has(wp)) serie.set(wp, []);
    serie.get(wp)?.push({ ml: Number(ml), maior: Number(maior) });
  }
  const ltBruto = new Map<string, { qt?: number; gl?: number }>();
  for (const [wp, emb, , med, p95] of lerCsv(join(dir, "lt.csv"))) {
    const vals = [med, p95].filter((x) => x !== "").map(Number);
    const n = vals.length ? Math.ceil(Math.max(...vals)) : undefined;
    const cur = ltBruto.get(wp) ?? {};
    if (emb === "QT") cur.qt = n;
    else cur.gl = n;
    ltBruto.set(wp, cur);
  }
  const proprios = [...ltBruto.values()].map((x) => x.qt ?? x.gl).filter((x): x is number => x !== undefined).sort((a, b) => a - b);
  const mediana = proprios[Math.floor((proprios.length - 1) / 2)]; // percentile_disc(0.5)
  const cmc = new Map(lerCsv(join(dir, "cmc.csv")).map(([wp, v]) => [wp, v === "" ? Number.NaN : Number(v)]));

  // Cenários de prazo (dias corridos da decisão até a lata utilizável), medidos em prod 2026-12-05: desde 01/10 os
  // episódios WP levaram 5, 5, 8, 8 e 22 dias (LTc 13, 13, 13, 13, 21) e um segue aberto com ≥ 19 (WP02, LTc 13).
  // Excesso sobre o LTc: −8..+1, e ≥ +6 no aberto. A aprovação humana leva P50 0,01 d, mas os dias com disparo têm
  // intervalo P90 de 3,7 d (pedido que expira é regenerado no dia seguinte).
  const CENARIOS: Record<string, (n: number) => (t: number, k: number) => number> = {
    planejado: (n) => (t) => corridos(t, n),
    aprovacao4: (n) => (t) => 4 + corridos(t + 4, n),
    estresse: (n) => (t) => 4 + corridos(t + 4, n) + 6,
  };
  const ES = [0, 2, 4, 6, 8, 10, 14];
  const REGRAS: RegraPp[] = ["p99", "p99_mais_dia", "max_w"];
  const RS = [7, 14, 21, 28];
  const linhas: string[] = [];
  const agregado = new Map<string, { ciclos: number; rompidos: number; caixa: number }>();
  for (const [wp, s] of [...serie.entries()].sort()) {
    const lt = ltBruto.get(wp);
    const n = lt?.qt ?? lt?.gl ?? mediana;
    const L = ltc(n);
    for (const regra of REGRAS) for (const [cen, mk] of Object.entries(CENARIOS)) {
      for (const e of ES) {
        for (const r of RS) {
          const res = simular(s, L + e, r, mk(n), 60, regra);
          const reais = (res.estoqueMedioMl / 1000) * (cmc.get(wp) ?? Number.NaN);
          linhas.push(
            [wp, regra, cen, e, r, L + e, res.ciclos, res.ciclosComRuptura, res.diasRuptura, Math.round(res.mlNaoAtendido),
              (res.estoqueMedioMl / 1000).toFixed(2), Number.isNaN(reais) ? "" : reais.toFixed(0), res.idadeMaxLataDias].join(","),
          );
          const key = `${regra},${cen},${e},${r}`;
          const a = agregado.get(key) ?? { ciclos: 0, rompidos: 0, caixa: 0 };
          a.ciclos += res.ciclos;
          a.rompidos += res.ciclosComRuptura;
          a.caixa += Number.isNaN(reais) ? 0 : reais;
          agregado.set(key, a);
        }
      }
    }
  }
  console.log("wp,regra,cenario,E,R,W,ciclos,ciclos_com_ruptura,dias_ruptura,ml_nao_atendido,estoque_medio_l,estoque_medio_rs,idade_max_lata_d");
  for (const l of linhas) console.log(l);
  console.log("\n# agregado (14 WP): regra,cenario,E,R,ciclos,ciclos_com_ruptura,servico,caixa_medio_rs");
  for (const [k, a] of agregado) {
    console.log(`# ${k},${a.ciclos},${a.rompidos},${(1 - a.rompidos / Math.max(1, a.ciclos)).toFixed(4)},${a.caixa.toFixed(0)}`);
  }
}
