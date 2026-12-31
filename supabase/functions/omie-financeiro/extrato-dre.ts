// Onda B (v1.18) — lançamento de EXTRATO sem título na DRE (tarifa, rendimento, aporte, estorno de
// cheque…): `fin_movimentacoes` natureza EXTP/EXTR, ótica CONTA_CORRENTE_*. Até a v1.17 a DRE só lia
// títulos (CP/CR) e esses lançamentos ficavam FORA do resultado. Diário:
// docs/historico/dre-mapa-proprio-nao-resultado.md (tabela "Andamento das pendências técnicas").
//
// Precisão > recall (money-path §1) — cada lançamento passa por uma TRIAGEM e só entra quando
// nada indica erro:
//   1. `invalido` — valor não finito ou ≤ 0 (o filtro da leitura já exige > 0; defesa da fronteira).
//   2. `dobra`    — o MESMO fato já está num título do mesmo lado (EXTP↔CP, EXTR↔CR): mesma empresa,
//                   |valor| < 1 centavo e vencimento OU emissão a ±5 dias — ±60 nas linhas que
//                   normalmente nascem de título (receita, deduções, CMV): revisão adversarial
//                   2026-11-28 mediu 29 EXTR em receita_bruta (R$ 15,4k) com título CR de mesmo
//                   valor vencendo a 6–60 dias. Entrar dobraria.
//   3. `sem_mapa` — categoria sem mapa EXATO (empresa ou _default) ou com mapa inválido. NUNCA vai à
//                   heurística: em movimentação `categoria_descricao` é a ÓTICA, não o nome, e a
//                   heurística mandava TODO EXTR para receita_bruta (medido: oben 1.02.02 R$ 338k).
//                   Herança por prefixo também não vale aqui — um 1.01.99 "Receitas Diretas" de
//                   R$ 139k herdaria a receita bruta de 1.01.
//   4. `teto`     — tarifa/rendimento com lançamento ≥ R$ 1.000 (decisão do founder, 2026-11-28):
//                   medido, essas categorias carregam PIX de até R$ 50k que não são tarifa.
//   5. `receita_sem_titulo` — entrada (EXTR) cuja linha é receita_bruta (v1.38, decisão do founder,
//                   2026-12-29): venda nasce de título. A conta Omie.CASH da colacor_sc recebe Pix de vendas
//                   da oben e da colacor, que já contam lá: R$ 220,7 mil viraram receita da SC em set–dez/2026.
//                   A `dobra` só olha a PRÓPRIA empresa e o Omie não diz quem pagou, então sai toda.
//   6. `incluir`.
// Os cinco primeiros ficam FORA do resultado, mas VISÍVEIS em `detalhamento.extrato` e no motivo
// de confiança — nunca somem.

const VERSAO_EXTRATO = "extrato-v2";
/** Teto por lançamento nas categorias de tarifa/rendimento (R$). Decisão do founder 2026-11-28. */
export const TETO_LANCAMENTO_EXTRATO = 1000;
/** Códigos que, por NOME nas 3 empresas, são tarifa/despesa bancária (2.05.04/2.05.99) ou rendimento (1.02.02). */
const CODIGOS_COM_TETO: ReadonlySet<string> = new Set(["2.05.04", "2.05.99", "1.02.02"]);
/**
 * O teto só vale se o código caiu numa linha FINANCEIRA: em colacor 2.05.99 é "Devolução Cheques" e
 * 1.02.02 é "Reapresentação de Cheque" (mapeados em nao_resultado, já fora do resultado).
 */
const LINHAS_COM_TETO: ReadonlySet<string> = new Set(["despesas_financeiras", "receitas_financeiras"]);
const JANELA_DOBRA_DIAS = 5;
const JANELA_DOBRA_TITULO_DIAS = 60;
/** Linhas cujo fato costuma ter título: aí a coincidência de valor pesa mais que a data. */
const LINHAS_DE_TITULO: ReadonlySet<string> = new Set([
  "receita_bruta", "deducoes", "cmv", "ded_icms", "ded_iss", "ded_pis", "ded_cofins", "ded_ipi",
]);

/** Janela (dias) da dobra para a linha em que o lançamento cairia; sem mapa = a curta. */
export function janelaDobraDias(linha: string | null | undefined): number {
  return linha != null && LINHAS_DE_TITULO.has(linha) ? JANELA_DOBRA_TITULO_DIAS : JANELA_DOBRA_DIAS;
}
const MAX_ITENS_LISTADOS = 10;

type Natureza = "EXTP" | "EXTR";
export type DestinoExtrato = "incluir" | "invalido" | "dobra" | "sem_mapa" | "teto" | "receita_sem_titulo";

export interface LancamentoExtrato {
  natureza: Natureza;
  valor: number;
  data_movimento: string; // YYYY-MM-DD
  categoria_codigo: string;
}

export interface TituloIdentidade {
  valor_documento: number | null;
  data_vencimento: string | null;
  data_emissao: string | null;
}

const DIA_MS = 86_400_000;
function diaUTC(iso: string): number | null {
  if (!/^\d{4}-\d{2}-\d{2}/.test(iso)) return null;
  const t = Date.parse(`${iso.slice(0, 10)}T00:00:00Z`);
  return Number.isFinite(t) ? t / DIA_MS : null;
}

/** Soma `dias` a uma data YYYY-MM-DD (UTC, sem fuso: só calendário). */
export function somarDias(iso: string, dias: number): string {
  const d = diaUTC(iso);
  if (d == null) throw new Error(`data inválida: ${iso}`);
  // Aritmética de CALENDÁRIO (não é "hoje"): formata pelos campos UTC da própria data somada.
  const r = new Date((d + dias) * DIA_MS);
  const pad = (n: number) => String(n).padStart(2, "0");
  return `${r.getUTCFullYear()}-${pad(r.getUTCMonth() + 1)}-${pad(r.getUTCDate())}`;
}

/** Janela das datas de título que podem casar com um lançamento do mês [inicioMes, fimMes) — a MAIOR. */
export function janelaDobra(inicioMes: string, fimMes: string): { de: string; ate: string } {
  return { de: somarDias(inicioMes, -JANELA_DOBRA_TITULO_DIAS), ate: somarDias(fimMes, JANELA_DOBRA_TITULO_DIAS) };
}

/** Valores (2 casas) para o filtro `in` da leitura de títulos candidatos. */
export function valoresParaDobra(lancamentos: readonly LancamentoExtrato[]): string[] {
  const s = new Set<string>();
  for (const l of lancamentos) if (Number.isFinite(l.valor) && l.valor > 0) s.add(l.valor.toFixed(2));
  return [...s].sort();
}

function pertoDe(dataTitulo: string | null, diaLanc: number, janelaDias: number): boolean {
  if (!dataTitulo) return false;
  const d = diaUTC(dataTitulo);
  return d != null && Math.abs(d - diaLanc) <= janelaDias;
}

/**
 * O lançamento é o mesmo fato de algum título do MESMO lado? (|valor| < 1c e venc./emissão a
 * ±`janelaDias` — ver `janelaDobraDias`).
 */
export function temDobra(
  l: LancamentoExtrato,
  titulosMesmoLado: readonly TituloIdentidade[],
  janelaDias: number = JANELA_DOBRA_DIAS,
): boolean {
  const dia = diaUTC(l.data_movimento);
  if (dia == null) return false;
  for (const t of titulosMesmoLado) {
    const v = Number(t.valor_documento);
    if (t.valor_documento == null || !Number.isFinite(v)) continue;
    // < 1 centavo com folga de ponto flutuante: 1268.41 − 1268.40 = 0.00999… em IEEE-754.
    if (Math.abs(v - l.valor) >= 0.01 - 1e-6) continue;
    if (pertoDe(t.data_vencimento, dia, janelaDias) || pertoDe(t.data_emissao, dia, janelaDias)) return true;
  }
  return false;
}

/**
 * Destino do lançamento. `classificacao` é o resultado do classificador do motor SÓ quando o
 * código tem mapa EXATO; `null` = sem mapa exato.
 */
export function triarLancamento(
  l: LancamentoExtrato,
  opts: {
    dobra: boolean;
    classificacao: { linha: string; mapeado: boolean; viaFallback: boolean; mapeamentoInvalido: unknown } | null;
  },
): DestinoExtrato {
  if (!(Number.isFinite(l.valor) && l.valor > 0)) return "invalido";
  if (opts.dobra) return "dobra";
  const c = opts.classificacao;
  if (c == null || !c.mapeado || c.viaFallback || c.mapeamentoInvalido) return "sem_mapa";
  if (CODIGOS_COM_TETO.has(l.categoria_codigo) && LINHAS_COM_TETO.has(c.linha) && l.valor >= TETO_LANCAMENTO_EXTRATO) {
    return "teto";
  }
  if (l.natureza === "EXTR" && c.linha === "receita_bruta") return "receita_sem_titulo";
  return "incluir";
}

interface Balde { qtd: number; valor: number }
// `incluido` = passou na triagem e foi CLASSIFICADO pelo mapa — inclui fora_dre/nao_resultado, que o
// motor tira do resultado pela linha (ex.: 2.05.03 pagamento de empréstimo). `por_linha` diz qual.
interface ItemPendente { data: string; natureza: Natureza; codigo: string; valor: number }
export interface ResumoExtrato {
  versao: typeof VERSAO_EXTRATO;
  teto_lancamento: number;
  incluido: Balde & { por_linha: Record<string, number> };
  dobra: Balde;
  invalido: Balde;
  sem_mapa: Balde & { codigos: string[] };
  teto: Balde & { maiores: ItemPendente[] };
  receita_sem_titulo: Balde & { maiores: ItemPendente[] };
}

export function novoResumoExtrato(): ResumoExtrato {
  return {
    versao: VERSAO_EXTRATO,
    teto_lancamento: TETO_LANCAMENTO_EXTRATO,
    incluido: { qtd: 0, valor: 0, por_linha: {} },
    dobra: { qtd: 0, valor: 0 },
    invalido: { qtd: 0, valor: 0 },
    sem_mapa: { qtd: 0, valor: 0, codigos: [] },
    teto: { qtd: 0, valor: 0, maiores: [] },
    receita_sem_titulo: { qtd: 0, valor: 0, maiores: [] },
  };
}

const r2 = (v: number) => Math.round(v * 100) / 100;

/** Acumula o lançamento no balde do destino. `linha` só para `incluir`. Valores em ABSOLUTO. */
export function acumularResumoExtrato(
  r: ResumoExtrato,
  destino: DestinoExtrato,
  l: LancamentoExtrato,
  linha?: string,
): void {
  const v = Number.isFinite(l.valor) ? l.valor : 0;
  switch (destino) {
    case "incluir": {
      r.incluido.qtd++;
      r.incluido.valor = r2(r.incluido.valor + v);
      const k = linha ?? "?";
      r.incluido.por_linha[k] = r2((r.incluido.por_linha[k] ?? 0) + v);
      return;
    }
    case "dobra":
    case "invalido":
      r[destino].qtd++;
      r[destino].valor = r2(r[destino].valor + v);
      return;
    case "sem_mapa":
      r.sem_mapa.qtd++;
      r.sem_mapa.valor = r2(r.sem_mapa.valor + v);
      if (l.categoria_codigo && !r.sem_mapa.codigos.includes(l.categoria_codigo)) {
        r.sem_mapa.codigos.push(l.categoria_codigo);
        r.sem_mapa.codigos.sort();
      }
      return;
    case "teto":
    case "receita_sem_titulo": {
      const balde = r[destino];
      balde.qtd++;
      balde.valor = r2(balde.valor + v);
      balde.maiores.push({ data: l.data_movimento, natureza: l.natureza, codigo: l.categoria_codigo, valor: r2(v) });
      balde.maiores.sort((a, b) => b.valor - a.valor || a.data.localeCompare(b.data));
      if (balde.maiores.length > MAX_ITENS_LISTADOS) balde.maiores.length = MAX_ITENS_LISTADOS;
      return;
    }
  }
}

/**
 * Motivo de confiança quando há extrato FORA da DRE por falta de decisão (sem mapa, teto,
 * receita sem título ou inválido). `dobra` não entra: é o mesmo fato já contado pelo título. `null` = nada pendente.
 */
export function motivoExtratoPendente(r: ResumoExtrato): string | null {
  const qtd = r.sem_mapa.qtd + r.teto.qtd + r.receita_sem_titulo.qtd + r.invalido.qtd;
  if (qtd === 0) return null;
  const valor = r2(r.sem_mapa.valor + r.teto.valor + r.receita_sem_titulo.valor + r.invalido.valor);
  const partes: string[] = [];
  if (r.sem_mapa.qtd > 0) partes.push(`${r.sem_mapa.qtd} sem mapa (${r.sem_mapa.codigos.join(", ")})`);
  if (r.teto.qtd > 0) partes.push(`${r.teto.qtd} acima de R$ ${TETO_LANCAMENTO_EXTRATO} em tarifa/rendimento`);
  if (r.receita_sem_titulo.qtd > 0) {
    partes.push(`${r.receita_sem_titulo.qtd} em categoria de venda sem título, R$ ${r.receita_sem_titulo.valor.toFixed(2)} (origem a confirmar: pode ser venda de outra empresa do grupo)`);
  }
  if (r.invalido.qtd > 0) partes.push(`${r.invalido.qtd} com valor inválido`);
  return `Extrato: ${qtd} lançamento(s) sem título fora da DRE (R$ ${valor.toFixed(2)}) — ${partes.join("; ")}. Revisar a categoria no Omie.`;
}
