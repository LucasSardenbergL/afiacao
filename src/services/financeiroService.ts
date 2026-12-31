import type { CmvGerencialSnapshot } from '@/lib/financeiro/cmv-gerencial';
import { supabase } from "@/integrations/supabase/client";
import type { Company } from "@/contexts/CompanyContext";
import { linhasCom } from "@/lib/linha-view";
import { agregarRealizadoPorDia } from "@/lib/financeiro/fluxo-realizado-helpers";
import { janelaTTM, calcularDsoDpo, type DsoDpoResult } from "@/lib/financeiro/dso-dpo-helpers";
import {
  OPEN_TITLE_STATUSES,
  OPEN_OR_PAGTO_PARCIAL_STATUSES,
  PAGTO_PARCIAL_STATUS,
  contaNoAberto,
  isPagtoParcialAtestado,
} from "@/lib/financeiro/titulo-status";
import { comporSaldoTitulos } from "@/lib/financeiro/saldo-titulos-agregado";
import { TITULOS_INDISPONIVEIS, type TotaisTitulos } from "@/lib/financeiro/resumo-titulos";
import { mensagemDeErro } from "@/lib/erro-mensagem";
import { baixaOuIndisponivel, type ProcedenciaBaixa } from "@/lib/financeiro/procedencia-baixa";
import { spBusinessDate } from "@/lib/time/sp-day";
import { referenciaFrescorSaldo, resumirSaldoContas, saldoExibivelDaConta } from "@/lib/financeiro/saldo-contas";
import { linhasDreMapeaveis } from "@/lib/financeiro/dre-helpers";
import { paraFinDRE } from "@/lib/financeiro/dre-borda";
import { fetchAllPagesComMensagem } from "@/lib/postgrest";
import type {
  FinAgingPagarView,
  FinAgingReceberView,
} from "./financeiroTypes";

// ═══════════════ TYPES ═══════════════

/**
 * Os totais de títulos (`total_*`, `posicao_liquida`, `titulos_motivo`) vêm de `TotaisTitulos` e têm
 * disponibilidade PRÓPRIA: `null` + motivo quando CR/CP não puderam ser lidos, sem apagar o saldo CC.
 */
export interface FinResumo extends TotaisTitulos {
  /**
   * Lista por conta. `saldo_atual` é `null` quando a conta não tem saldo FRESCO do extrato
   * (`saldoExibivelDaConta`): ausente ou velho ≠ R$ 0. `saldo_motivo` diz qual dos dois.
   */
  contas_correntes: { descricao: string; saldo_atual: number | null; saldo_motivo: string | null; banco: string }[];
  /**
   * Soma dos saldos das contas ativas — `null` quando INDISPONÍVEL (nenhuma conta ativa,
   * ou alguma conta com saldo desconhecido). Ausente ≠ zero: o `reduce` devolvia `0` tanto
   * para "não sei" quanto para "as contas somam zero", e os dois alimentavam a mesma
   * divisão de cobertura de caixa e a mesma projeção. Mesma blindagem que a
   * `fin-cashflow-engine` já aplica com `exigirLinhas` no caminho dela.
   */
  saldo_total_cc: number | null;
}

export interface FinContaPagar {
  id: string;
  company: string;
  omie_codigo_lancamento: number;
  nome_fornecedor: string | null;
  cnpj_cpf: string | null;
  numero_documento: string | null;
  data_emissao: string | null;
  data_vencimento: string | null;
  data_pagamento: string | null;
  valor_documento: number;
  valor_pago: number;
  saldo: number;
  status_titulo: string;
  categoria_codigo: string;
  categoria_descricao: string | null;
  tipo_documento: string | null;
  observacao: string | null;
}

export interface FinContaReceber {
  id: string;
  company: string;
  omie_codigo_lancamento: number;
  nome_cliente: string | null;
  cnpj_cpf: string | null;
  numero_documento: string | null;
  numero_pedido: string | null;
  data_emissao: string | null;
  data_vencimento: string | null;
  data_recebimento: string | null;
  valor_documento: number;
  valor_recebido: number;
  saldo: number;
  status_titulo: string;
  categoria_codigo: string;
  categoria_descricao: string | null;
  vendedor_id: number | null;
}

export interface FinDRE {
  company: string;
  ano: number;
  mes: number;
  regime: 'caixa' | 'competencia';
  receita_bruta: number;
  deducoes: number;
  receita_liquida: number;
  cmv: number;
  lucro_bruto: number;
  despesas_operacionais: number;
  despesas_administrativas: number;
  despesas_comerciais: number;
  despesas_financeiras: number;
  receitas_financeiras: number;
  resultado_operacional: number;
  outras_receitas: number;
  outras_despesas: number;
  resultado_antes_impostos: number;
  impostos: number;
  resultado_liquido: number;
  /** DRE fase 2 — saídas fora do DRE (fora de todo subtotal). null = snapshot pré-fase 2. */
  fora_dre?: number | null;
  /** DRE fase 2 — true = composição fora_dre pendente (resultado provisório); null = pré-fase 2/desconhecido. */
  resultado_provisorio?: boolean | null;
  /** CMV classificado pela heurística (R$) e sua fração do CMV (0..1) — edge omie-financeiro v1.14. Ausente/NULL = não medido. */
  cmv_heuristica?: number | null;
  cmv_heuristica_pct?: number | null;
  /** Só no consolidado: alguma empresa do mês sem o dado (pré-fase 2) ⇒ fora_dre é soma parcial. */
  fora_dre_parcial?: boolean;
  detalhamento: {
    receitas: Record<string, number>;
    despesas: Record<string, number>;
    categorias_nao_mapeadas?: string[];
    /** v1.37 — juros separados das parcelas de empréstimo pelo Endividamento (já em despesas_financeiras). */
    parcelas_divida?: { juros: number };
    // Onda 3a — sub-linhas de imposto regime-aware + confiança + flag de caixa estimado
    impostos?: Partial<Record<'ded_icms' | 'ded_iss' | 'ded_pis' | 'ded_cofins' | 'ded_ipi' | 'das' | 'irpj' | 'csll', number>>;
    regime_tributario?: 'simples' | 'presumido';
    caixa_estimado?: boolean;
    confianca?: { nivel: 'alta' | 'media' | 'baixa'; motivos: string[]; pct_mapeado_valor: number; fallback_pct: number };
    imposto_teorico?: Record<string, number | null> | null;
    delta_imposto_pct?: number | null;
    /** v1.38 — lançado × esperado do período que a guia PAGA (presumido: trimestre anterior; Simples: mês anterior). */
    conferencia_imposto?: { imposto: string; periodo: string; esperado: number | null; lancado: number | null; delta_pct: number | null; situacao: string };
    /** v1.38 — entradas do extrato em categoria de venda sem título: FORA da receita, origem a confirmar. */
    extrato?: { receita_sem_titulo?: { qtd: number; valor: number } };
    config_tributaria_completa?: boolean;
    // DRE fase 2
    fora_dre?: { saidas: number; entradas: number; por_codigo: Record<string, { saidas: number; entradas: number }>; composicao_pendente: boolean; motivo: string | null };
    /** v1.13: patrimonial definitivo fora do resultado (sem pendência). Ausente = snapshot anterior. */
    nao_resultado?: { saidas: number; entradas: number; por_codigo: Record<string, { saidas: number; entradas: number }> };
    mapeamentos_invalidos?: Array<{ codigo: string; valor: string; origem: 'exato' | 'prefixo'; motivo: string; codigo_titulo: string; valor_afetado: number; empresa?: string }>;
    /** v1.19: CMV gerencial (qtd faturada × CMC do mês). Ausente = snapshot anterior. */
    cmv_gerencial?: CmvGerencialSnapshot;
  };
}

export interface AgingData {
  a_vencer_qtd: number;
  a_vencer_valor: number;
  vencido_1_30_qtd: number;
  vencido_1_30_valor: number;
  vencido_31_60_qtd: number;
  vencido_31_60_valor: number;
  vencido_61_90_qtd: number;
  vencido_61_90_valor: number;
  vencido_90_plus_qtd: number;
  vencido_90_plus_valor: number;
}

export interface FluxoCaixaDiario {
  data: string;
  entradas_previstas: number;
  entradas_realizadas: number;
  saidas_previstas: number;
  saidas_realizadas: number;
  saldo_previsto: number;
  saldo_realizado: number;
}

const EMPTY_AGING: AgingData = {
  a_vencer_qtd: 0,
  a_vencer_valor: 0,
  vencido_1_30_qtd: 0,
  vencido_1_30_valor: 0,
  vencido_31_60_qtd: 0,
  vencido_31_60_valor: 0,
  vencido_61_90_qtd: 0,
  vencido_61_90_valor: 0,
  vencido_90_plus_qtd: 0,
  vencido_90_plus_valor: 0,
};

const AGING_KEYS = Object.keys(EMPTY_AGING) as (keyof AgingData)[];

type AgingViewRow = FinAgingPagarView | FinAgingReceberView;

// Both aging views share the same numeric columns; this helper consolidates
// nullable view rows into the strict AgingData shape.
function consolidateAging(rows: AgingViewRow[]): AgingData {
  const out: AgingData = { ...EMPTY_AGING };
  for (const row of rows) {
    for (const key of AGING_KEYS) {
      out[key] += row[key] ?? 0;
    }
  }
  return out;
}

function pickAgingForCompany(rows: AgingViewRow[], company: Company): AgingData {
  const row = rows.find((r) => r.company === company);
  if (!row) return { ...EMPTY_AGING };
  const out: AgingData = { ...EMPTY_AGING };
  for (const key of AGING_KEYS) {
    out[key] = row[key] ?? 0;
  }
  return out;
}

// ═══════════════ SYNC ACTIONS ═══════════════

export async function triggerFinanceiroSync(
  action: string,
  companies?: Company[],
  options?: Record<string, unknown>
) {
  const { data, error } = await supabase.functions.invoke("omie-financeiro", {
    body: {
      action,
      companies: companies || ["oben", "colacor", "colacor_sc"],
      ...options,
    },
  });

  if (error) throw new Error(error.message);
  return data;
}

// ═══════════════ QUERIES LOCAIS ═══════════════

// Vencidos = só 'ATRASADO' (vocabulário nativo do Omie; subconjunto de OPEN_TITLE_STATUSES).
const VENCIDO_TITLE_STATUSES = ['ATRASADO'] as const;

/**
 * Lê TODAS as páginas pelo `fetchAllPagesComMensagem` (→ `fetchAllPages`) — o paginador canônico de `@/lib/postgrest`: capa de
 * 1.000, rejeição de página perdida e de `data: null`, telemetria por `fonte`, tudo mora LÁ — e
 * só TRADUZ a falha de leitura para a mensagem de domínio que a aba exibe no banner
 * (`useFinanceiro` → `mensagemDeErro`). Sem a tradução o dono leria
 * "fetchAllPages: página 0 (0-999) falhou" no lugar de
 * "Falha ao carregar contas a pagar (oben): canceling statement due to statement timeout" —
 * perde O QUE falhou e POR QUÊ (money-path §7: a correção só termina na tela).
 * Não pagina nada: o callback DEVE aplicar `.order()` estável + `.range(de, ate)`, como em
 * qualquer caller do `fetchAllPages`. Só traduz o que o helper ASSINOU (`ehFalhaDePagina`):
 * bug de código (TypeError do builder) passa intocado. O erro assinado fica em `cause`.
 * ⚠️ Limitação conhecida (codex, pós-#722): a leitura paginada NÃO é snapshot — se o sync gravar
 * ENTRE as páginas, uma linha pode ser pulada/duplicada (ver a checagem de ID em listarContas).
 */
async function lerTodasAsPaginas<T>(
  buscarPagina: (de: number, ate: number) => PromiseLike<{ data: T[] | null; error: unknown }>,
  contexto: string,
): Promise<T[]> {
  return fetchAllPagesComMensagem(buscarPagina, contexto, `Falha ao carregar ${contexto}`);
}

/**
 * Totais de CR/CP abertos e vencidos por empresa, somados NO BANCO pela RPC
 * `fin_saldo_titulos_por_status` (plano v4, lote 13): 1 request para todas as empresas, no lugar
 * das 4 leituras paginadas de `saldo` por empresa (3.428 linhas em 12 requests por abertura do
 * cockpit, medido em 2026-11-01). Os conjuntos de status continuam sendo os do TS; a RPC é chamada
 * com o aberto e o vencido sai dos grupos 'ATRASADO'.
 *
 * Não lança: erro da RPC, empresa sem acesso/desconhecida, saldo NULL ou resposta fora do envelope
 * viram títulos INDISPONÍVEIS (null + motivo) — nunca R$ 0 — da empresa afetada, compostos uma a
 * uma, para que a falha de uma não derrube as outras nem o saldo CC lido em paralelo.
 */
async function lerSaldoTitulos(companies: readonly Company[]): Promise<Record<string, TotaisTitulos>> {
  let envelope: unknown = null;
  let falha: string | null = null;
  try {
    const { data, error } = await supabase.rpc("fin_saldo_titulos_por_status", {
      p_companies: [...companies],
      p_statuses: [...OPEN_TITLE_STATUSES],
    });
    if (error) falha = `Falha ao carregar saldo de títulos: ${error.message}`;
    else envelope = data;
  } catch (e) {
    falha = `Falha ao carregar saldo de títulos: ${mensagemDeErro(e) ?? "erro sem mensagem"}`;
  }

  const out: Record<string, TotaisTitulos> = {};
  for (const co of companies) {
    if (falha !== null) {
      out[co] = TITULOS_INDISPONIVEIS(falha, true);
      continue;
    }
    try {
      const t = comporSaldoTitulos(envelope, [co], OPEN_TITLE_STATUSES, VENCIDO_TITLE_STATUSES)[co];
      out[co] = { ...t, posicao_liquida: t.total_a_receber - t.total_a_pagar, titulos_motivo: null };
    } catch (e) {
      out[co] = TITULOS_INDISPONIVEIS(mensagemDeErro(e) ?? `saldo de títulos indisponível (${co})`);
    }
  }
  return out;
}

async function lerContasCorrentesAtivas(company: Company) {
  // Erro LANÇA: caixa R$0 falso engana tanto quanto total truncado
  const { data, error } = await supabase
    .from("fin_contas_correntes")
    .select("descricao, saldo_atual, saldo_data, banco")
    .eq("company", company)
    .eq("ativo", true);
  if (error) throw new Error(`Falha ao carregar contas correntes (${company}): ${error.message}`);
  return data ?? [];
}

export async function getResumoFinanceiro(companies: Company[]): Promise<Record<string, FinResumo>> {
  const resumo: Record<string, FinResumo> = {};
  if (companies.length === 0) return resumo;

  // Títulos (1 RPC) e contas correntes (1 leitura por empresa) em paralelo. Títulos não lançam (cada
  // empresa sai com totais ou null + motivo); só a falha do CC derruba o resumo.
  const [titulos, contasPorEmpresa] = await Promise.all([
    lerSaldoTitulos(companies),
    Promise.all(companies.map(lerContasCorrentesAtivas)),
  ]);

  companies.forEach((company, i) => {
    const contasBrutas = contasPorEmpresa[i];

    // Ausente ≠ zero. O `reduce` cru devolvia `0` em dois estados que NÃO são o mesmo fato:
    // "nenhuma conta ativa" (a leitura não errou — RLS ou flag `ativo` podem devolver lista
    // vazia sem erro) e "as contas somam zero". Esse zero fabricado desce para a divisão de
    // cobertura de caixa (`financeiroAlerts`) como alerta crítico falso, e para a projeção de
    // fluxo como âncora que a empresa não tem. Conta ativa com `saldo_atual` NULL contamina
    // igual: a soma sairia INCOMPLETA, com cara de completa. E saldo VELHO (extrato que falhou e
    // deixou o saldo de dias atrás, sem `saldo_data` novo) também: ver `resumirSaldoContas`.
    const refSaldo = referenciaFrescorSaldo(new Date());
    const saldoContas = resumirSaldoContas(contasBrutas, refSaldo);

    // A lista por conta segue a MESMA régua do total: o `saldo_atual ?? 0` exibia a conta sem
    // extrato como "R$ 0,00" (e a escondia entre as "zeradas") e a velha com o valor de dias atrás.
    const contasNorm = contasBrutas.map((c) => {
      const { saldo, motivo } = saldoExibivelDaConta(c, refSaldo);
      return {
        descricao: c.descricao ?? "",
        saldo_atual: saldo,
        saldo_motivo: motivo,
        banco: c.banco ?? "",
      };
    });

    resumo[company] = {
      contas_correntes: contasNorm,
      saldo_total_cc: saldoContas.total,
      ...titulos[company],
    };
  });

  return resumo;
}

export interface ContasFiltros {
  status?: string;
  dataInicio?: string;
  dataFim?: string;
  limit?: number;
}

/** Resultado de listagem com o total EXATO do filtro — `rows.length < total` significa
 * truncado (o caller avisa; padrão useSalesOrders). Sem `limit`, rows é o filtro inteiro. */
export interface ContasPage<T> {
  rows: T[];
  total: number;
}

/** Uma página [de, ate] do filtro, com `count: "exact"`. Builder NOVO por chamada (reusar instância entre
 * requests é bug do supabase-js), ordem TOTAL antes do `.range()`: `.order("id")` desempata
 * `data_vencimento` repetida — sem ela o `.range()` repete/pula linhas entre páginas (#1580). */
type PaginaContas<R> = (
  de: number,
  ate: number,
) => PromiseLike<{ data: R[] | null; error: { message: string } | null; count: number | null }>;
type FiltravelContas<Q> = {
  eq(coluna: string, valor: string): Q;
  gte(coluna: string, valor: string): Q;
  lte(coluna: string, valor: string): Q;
};

function filtrarContas<Q extends FiltravelContas<Q>>(query: Q, company: Company | 'all', filtros?: ContasFiltros): Q {
  let q = query;
  if (company !== 'all') q = q.eq("company", company);
  if (filtros?.status) q = q.eq("status_titulo", filtros.status);
  if (filtros?.dataInicio) q = q.gte("data_vencimento", filtros.dataInicio);
  if (filtros?.dataFim) q = q.lte("data_vencimento", filtros.dataFim);
  return q;
}

async function listarContas<R extends { id: string }>(
  pagina: PaginaContas<R>,
  contexto: string,
  filtros?: ContasFiltros,
): Promise<ContasPage<R>> {
  if (filtros?.limit) {
    // Truncagem HONESTA: janela limitada + count exato do filtro no MESMO request —
    // o caller distingue "acabou" de "tem mais" e avisa na tela/CSV.
    const { data, error, count } = await pagina(0, filtros.limit - 1);
    if (error) throw new Error(`Falha ao carregar ${contexto}: ${error.message}`);
    if (data == null) throw new Error(`Falha ao carregar ${contexto}: data=null sem error`);
    if (count == null) throw new Error(`Falha ao carregar ${contexto}: count=null com count:'exact'`);
    return { rows: data, total: count };
  }

  // Sem limite: o filtro INTEIRO, paginado contra a capa de 1.000 do PostgREST
  // (oben sozinha tem ~11k títulos de CP; single-shot devolvia os 1.000 primeiros
  // por vencimento como se fossem tudo — lista E export CSV nasciam truncados).
  const rows = await lerTodasAsPaginas(pagina, contexto);
  // K páginas são K instantes (§14): se um título muda de vencimento durante a leitura, o
  // offset desliza — um título é PULADO e outro REPETIDO, e `rows.length` continua batendo
  // com o total. Este resultado alimenta o CSV anunciado como "o filtro inteiro"; ID repetido
  // é a prova da deriva, e aí a resposta honesta é falhar e pedir nova tentativa (achado Codex:
  // 1.500 linhas, 1.499 IDs, CSV somando R$ 1.500 contra R$ 101.499).
  const ids = new Set(rows.map((r) => r.id));
  if (ids.size !== rows.length) {
    throw new Error(
      `Falha ao carregar ${contexto}: os títulos mudaram durante a leitura (${rows.length - ids.size} repetido(s)) — tente de novo`,
    );
  }
  return { rows, total: rows.length };
}

// Colunas nullable no schema que o título EXIGE: dinheiro, status e categoria entram em soma/filtro, então
// NULL LANÇA (nunca vira 0 nem some do total). Texto descritivo (nome, documento, cnpj, descrição) é
// anulável e a tela mostra "—". Medido em prod (psql-ro, 2026-10-20): 0 NULL nestas colunas em 16.248
// títulos de CP e 45.334 de CR.
const EXIGIDAS_CP = ["valor_pago", "saldo", "status_titulo", "categoria_codigo"] as const;
const EXIGIDAS_CR = ["valor_recebido", "saldo", "status_titulo", "categoria_codigo"] as const;

export async function getContasPagar(
  company: Company | 'all',
  filtros?: ContasFiltros
): Promise<ContasPage<FinContaPagar>> {
  const contexto = `contas a pagar (${company})`;
  const { rows, total } = await listarContas(
    (de, ate) =>
      filtrarContas(supabase.from("fin_contas_pagar").select("*", { count: "exact" }), company, filtros)
        .order("data_vencimento", { ascending: true }).order("id", { ascending: true })
        .range(de, ate),
    contexto,
    filtros,
  );
  return { rows: linhasCom(rows, EXIGIDAS_CP, contexto), total };
}

export async function getContasReceber(
  company: Company | 'all',
  filtros?: ContasFiltros
): Promise<ContasPage<FinContaReceber>> {
  const contexto = `contas a receber (${company})`;
  const { rows, total } = await listarContas(
    (de, ate) =>
      filtrarContas(supabase.from("fin_contas_receber").select("*", { count: "exact" }), company, filtros)
        .order("data_vencimento", { ascending: true }).order("id", { ascending: true })
        .range(de, ate),
    contexto,
    filtros,
  );
  return { rows: linhasCom(rows, EXIGIDAS_CR, contexto), total };
}

export async function getAgingReceber(company: Company | 'all'): Promise<AgingData> {
  const { data, error } = await supabase
    .from("fin_aging_receber")
    .select("*");

  // Falha LANÇA — o `return EMPTY_AGING` de antes FABRICAVA aging zerado em erro de
  // leitura ("R$0 vencido" indistinguível de carteira sã). View vazia (data: []) segue
  // adiante e produz zero LEGÍTIMO (sem títulos = aging zero de verdade).
  if (error) throw new Error(`Falha ao carregar aging de recebíveis: ${error.message}`);
  if (data == null) throw new Error("Falha ao carregar aging de recebíveis: data=null sem error");
  if (company === 'all') return consolidateAging(data);
  return pickAgingForCompany(data, company);
}

export async function getAgingPagar(company: Company | 'all'): Promise<AgingData> {
  const { data, error } = await supabase
    .from("fin_aging_pagar")
    .select("*");

  if (error) throw new Error(`Falha ao carregar aging de pagáveis: ${error.message}`);
  if (data == null) throw new Error("Falha ao carregar aging de pagáveis: data=null sem error");
  if (company === 'all') return consolidateAging(data);
  return pickAgingForCompany(data, company);
}

export async function getDRE(
  company: Company,
  ano: number,
  meses?: number[],
  regime: 'caixa' | 'competencia' = 'competencia'
): Promise<FinDRE[]> {
  let query = supabase
    .from("fin_dre_snapshots")
    .select("*")
    .eq("company", company)
    .eq("ano", ano)
    .eq("regime", regime)
    .order("mes", { ascending: true });

  if (meses && meses.length > 0) {
    query = query.in("mes", meses);
  }

  const { data, error } = await query;
  if (error) throw error;
  return (data || []).map(paraFinDRE);
}

/**
 * Status que admitem ENTRADA prevista no fluxo de caixa: só os três que o Omie manda de fato.
 * Os outros três do aberto canônico (`OPEN_TITLE_STATUSES`) não provam dinheiro a entrar:
 * 'ABERTO'/'VENCIDO' são o fallback do ingest quando o Omie NÃO manda status (e 'ABERTO' é o
 * DEFAULT da coluna), e 'PARCIAL' só tem remanescente confiável com a baixa gravada — sem ela
 * (#396) o `saldo` é o documento cheio, e a parte já recebida, que está no saldo âncora,
 * entraria de novo. A SAÍDA prevista usa o aberto canônico inteiro (`isOpenTitleStatus`): lá,
 * contar o ambíguo é o erro conservador, e deixá-lo de fora é que inflaria o saldo projetado.
 * A assimetria é deliberada — status ambíguo nunca infla o caixa projetado (decisão do founder
 * sobre o parecer Codex de 2026-09-10). Quando #396 gravar a baixa, rediscutir o 'PARCIAL'.
 */
const STATUS_ENTRADA_PREVISTA: ReadonlySet<string> = new Set(['A VENCER', 'ATRASADO', 'VENCE HOJE']);

export async function getFluxoCaixa(
  company: Company | 'all',
  dataInicio: string,
  dataFim: string
): Promise<FluxoCaixaDiario[]> {
  // Previsto: títulos a vencer na janela. Paginado + erro LANÇA. Sem `.range()` o
  // PostgREST capa em 1000 silenciosamente — prod 2026-07-21: 4.094 títulos de CR
  // na janela desta tela (oben sozinha 2.897), então ~76% das entradas previstas
  // sumiam na visão "todas". E o `error` descartado fazia falha de consulta virar
  // "nada a vencer": uma projeção menor não se anuncia como incompleta.
  const [crData, cpData] = await Promise.all([
    lerTodasAsPaginas((from, to) => {
      let q = supabase
        .from("fin_contas_receber")
        .select("data_vencimento, saldo, status_titulo, valor_recebido")
        .gte("data_vencimento", dataInicio)
        .lte("data_vencimento", dataFim);
      if (company !== 'all') q = q.eq("company", company);
      return q.order("id").range(from, to);
    }, `CR do fluxo de caixa (${company})`),
    lerTodasAsPaginas((from, to) => {
      let q = supabase
        .from("fin_contas_pagar")
        .select("data_vencimento, saldo, status_titulo, valor_pago")
        .gte("data_vencimento", dataInicio)
        .lte("data_vencimento", dataFim);
      if (company !== 'all') q = q.eq("company", company);
      return q.order("id").range(from, to);
    }, `CP do fluxo de caixa (${company})`),
  ]);

  // Agrupar por dia
  const fluxoMap = new Map<string, FluxoCaixaDiario>();

  const ensureDay = (d: string): FluxoCaixaDiario => {
    if (!fluxoMap.has(d)) {
      fluxoMap.set(d, {
        data: d,
        entradas_previstas: 0,
        entradas_realizadas: 0,
        saidas_previstas: 0,
        saidas_realizadas: 0,
        saldo_previsto: 0,
        saldo_realizado: 0,
      });
    }
    return fluxoMap.get(d)!;
  };

  // PREVISTO = `saldo` (coluna GERADA em prod: `valor_documento - COALESCE(valor_recebido/pago, 0)`),
  // nunca `valor_documento`. Um título com BAIXA PARCIAL continua em aberto, mas a parte já baixada
  // JÁ entrou na conta — e portanto já está no `saldo_atual` de `fin_contas_correntes`, que é a
  // ÂNCORA da projeção desta tela. Somar o valor CHEIO conta essa parte duas vezes: é o mesmo eixo
  // da dupla contagem corrigida no saldo projetado do FluxoCaixaTab (nível da SEMANA), um degrau
  // abaixo — no nível do TÍTULO (#2458).
  //
  // STATUS: assimétrico por direção — entrada só com status nativo do Omie
  // (`STATUS_ENTRADA_PREVISTA`, onde está o porquê), saída com o aberto canônico.
  //
  // PISO ZERO, POR TÍTULO: baixa maior que o documento (juros/multa na baixa, ou status defasado)
  // dá `saldo < 0` num título ainda aberto. Somado cru, vira entrada NEGATIVA no CR e, no CP, saída
  // negativa — que SOBE o acumulado. O piso descarta a contribuição que inverteria a direção do
  // título; não afirma que ele foi liquidado (juros, erro de baixa ou compensação, a coluna não
  // diz qual). Devolução ao cliente não passa por aqui: o Omie a lança como CP separada, que segue
  // entrando. Por título e não por dia: no dia, o negativo de um título comeria o vizinho.
  //
  // Onde isto encontra `somarSaldoAberto` (DSO, KPIs de /financeiro/gestao, resumo): na COLUNA e,
  // no CP, no filtro de status. O NÚMERO não converge por construção: lá é a soma dos saldos
  // armazenados (o negativo abate o total) de todo título aberto; aqui é caixa futuro por título,
  // só na janela da tela e, na entrada, só com status nativo.
  //
  // ⚠️ HOJE tudo isto é NUMERICAMENTE INERTE, e isso é medição, não esperança: o LIST do Omie não
  // traz a baixa (#396), então `valor_recebido`/`valor_pago` são 0 em 100% do universo — medido
  // 2026-10-08 via psql-ro: ZERO linhas com `saldo <> valor_documento` ou `saldo < 0` em 45.129 CR
  // + 16.223 CP, e zero com status 'ABERTO'/'VENCIDO'/'PARCIAL'. É defesa em profundidade: o gatilho
  // destes defeitos é o INGEST, não a tela.
  //
  // Por que aqui NÃO degrada para `null`/"—" como em `procedencia-baixa.ts` (#2437): aquele helper
  // separa dois casos e este é o PRIMEIRO — "quem soma `saldo` FILTRANDO status", que o guard de
  // `titulo-status.ts` protege. O segundo (coluna de baixa exibida CRUA: cards Recebido/Pago, a
  // coluna Saldo por linha, o CSV) é que vira "—", porque ali nenhum filtro de status conserta o
  // número. Aqui o filtro já exclui RECEBIDO/PAGO, que é onde `saldo == valor de face` mentiria;
  // o que sobra é o valor de face de título em aberto — o melhor fato disponível, não uma fabricação.
  //
  // O que gravar a baixa (#396) NÃO conserta sozinho: (1) desconto concedido reduz a obrigação sem
  // ser dinheiro recebido, e a coluna seguiria com o documento cheio; (2) a âncora e este fluxo são
  // carregados em momentos diferentes (FinanceiroDashboard.tsx), e o "Sincronizar" recarrega só o
  // resumo — um título que vira RECEBIDO na sincronização já está na âncora e segue aqui como
  // entrada prevista até o fluxo recarregar. O (2) já acontece hoje, sem #396.
  for (const cr of crData) {
    if (cr.data_vencimento) {
      const day = ensureDay(cr.data_vencimento);
      // PAGTO PARCIAL ATESTADO (pago > 0 gravado pelo sync v1.24) entra pelo `saldo`, que já é o
      // restante: a parte paga está na âncora e não volta. O indeterminado segue fora.
      if (
        (cr.status_titulo != null && STATUS_ENTRADA_PREVISTA.has(cr.status_titulo)) ||
        isPagtoParcialAtestado(cr.status_titulo, cr.valor_recebido)
      ) {
        day.entradas_previstas += Math.max(0, cr.saldo ?? 0);
      }
    }
  }

  for (const cp of cpData) {
    if (cp.data_vencimento) {
      const day = ensureDay(cp.data_vencimento);
      if (contaNoAberto(cp.status_titulo, cp.valor_pago)) {
        day.saidas_previstas += Math.max(0, cp.saldo ?? 0);
      }
    }
  }

  // Realizado: caixa que de fato entrou/saiu por dia (fin_movimentacoes).
  // A baixa-do-título (data_recebimento/data_pagamento) está sempre NULL — o
  // Omie não manda no endpoint LIST.
  // Paginado + erro LANÇA: a janela passa de 1000 (prod 2026-07-21: 14.104 linhas
  // = 15 páginas na visão "todas") e uma página perdida encerrando o laço
  // subnotificava o caixa — exibido como número firme, sem sinal de incompletude.
  // Ordem TOTAL (data_movimento, id): `data_movimento` sozinho NÃO desempata —
  // 100,0% das linhas da janela dividem o dia com outra (maior dia = 305, média
  // ~90), então toda fronteira de página cai dentro de um empate e o offset pula
  // e duplica linhas, sem erro nenhum. O `id` (PK) fecha a ordem.
  const movimentos = await lerTodasAsPaginas(
    (from, to) => {
      // ALLOWLIST POSITIVA de ótica. O Omie devolve o MESMO pagamento duas vezes — uma como
      // lançamento do TÍTULO (`CONTA_A_*`) e outra como lançamento na CONTA CORRENTE
      // (`CONTA_CORRENTE_*`) — e sem este filtro as duas somavam. Medido em ago/2026:
      // entradas R$ 832,9 mil contra R$ 371,3 mil da ótica bancária (+124,3%); saídas
      // +106,3%. Caixa REALIZADO é dinheiro que entrou/saiu da conta, então aqui vale a
      // ótica bancária — que é a OPOSTA da usada em `v_titulo_baixas` (lá a pergunta é
      // "quando o título foi baixado", e quem responde é a ótica do título).
      // Sem fallback para a ótica do título: ausência de movimento bancário significa que o
      // dinheiro não entrou na conta, não que entrou por outra via.
      // A allowlist é POSITIVA porque `PREVISAO_PEDIDO_VENDA`/`PREVISAO_ORDEM_SERVICO`
      // também são `tipo='E'` com valor>0 e título preenchido: por negação, PREVISÃO entraria
      // como caixa realizado (R$ 0,34 M hoje) — dinheiro que não entrou.
      // O filtro mora na QUERY, não no helper: o `.select()` abaixo não traz
      // `categoria_descricao`, e filtrar no helper por uma coluna não selecionada ZERA o
      // realizado em produção (armadilha achada pela revisão Codex — o mock do teste ignorava
      // o `.select()` e aprovava essa versão quebrada).
      let q = supabase
        .from('fin_movimentacoes')
        .select('data_movimento, tipo, valor, omie_codigo_lancamento')
        .in('categoria_descricao', ['CONTA_CORRENTE_REC', 'CONTA_CORRENTE_PAG'])
        .gte('data_movimento', dataInicio)
        .lte('data_movimento', dataFim);
      if (company !== 'all') q = q.eq('company', company);
      return q.order('data_movimento', { ascending: true }).order('id').range(from, to);
    },
    `movimentações do fluxo de caixa (${company})`,
  );

  const realizadoPorDia = agregarRealizadoPorDia(movimentos);
  for (const [dia, r] of realizadoPorDia) {
    const day = ensureDay(dia);
    day.entradas_realizadas += r.entradas;
    day.saidas_realizadas += r.saidas;
  }

  // Calcular saldos
  const result = Array.from(fluxoMap.values()).sort((a, b) =>
    a.data.localeCompare(b.data)
  );

  let acumPrevisto = 0;
  let acumRealizado = 0;
  for (const day of result) {
    acumPrevisto += day.entradas_previstas - day.saidas_previstas;
    acumRealizado += day.entradas_realizadas - day.saidas_realizadas;
    day.saldo_previsto = acumPrevisto;
    day.saldo_realizado = acumRealizado;
  }

  return result;
}

// ═══════════════ TOP INADIMPLENTES ═══════════════

export async function getTopInadimplentes(
  company: Company | 'all',
  limit = 10
): Promise<{ nome: string; cnpj: string; total_vencido: number; qtd_titulos: number }[]> {
  // Linhas individuais (o ranking precisa de nome/cnpj por título), paginadas:
  // truncado em 1000 pelo PostgREST, um devedor grande "depois" da 1ª página
  // sumia do top. Erro LANÇA (era [] silencioso = falso "ninguém inadimplente").
  const data = await lerTodasAsPaginas((from, to) => {
    let query = supabase
      .from("fin_contas_receber")
      .select("nome_cliente, cnpj_cpf, saldo, status_titulo, valor_recebido, data_vencimento")
      .in("status_titulo", [...VENCIDO_TITLE_STATUSES, PAGTO_PARCIAL_STATUS]);
    if (company !== 'all') query = query.eq("company", company);
    return query.order("id").range(from, to);
  }, `inadimplentes (${company})`);

  // PAGTO PARCIAL entra só ATESTADO (pago > 0 do sync v1.24) e vencido pela DATA (dia de SP), pelo
  // `saldo` = restante. O indeterminado sairia com o saldo cheio — fica fora.
  const hojeSp = spBusinessDate(new Date());
  const vencidos = data.filter(
    (r) =>
      r.status_titulo !== PAGTO_PARCIAL_STATUS ||
      (isPagtoParcialAtestado(r.status_titulo, r.valor_recebido) &&
        r.data_vencimento != null &&
        r.data_vencimento < hojeSp),
  );

  // Agrupar por cliente (nome_cliente como chave primária; cnpj_cpf como fallback)
  const map = new Map<string, { nome: string; cnpj: string; total: number; qtd: number }>();
  for (const r of vencidos) {
    const nomeRaw = (r.nome_cliente ?? '').trim();
    const cnpjRaw = (r.cnpj_cpf ?? '').trim();
    const key = nomeRaw || cnpjRaw || '__unknown__';
    const displayNome = nomeRaw
      || (cnpjRaw ? `CNPJ: ${cnpjRaw}` : 'Cliente não identificado');
    // `saldo` é coluna gerada (documento − recebido) — mesma fonte do resumo (#720).
    const saldo = r.saldo ?? 0;
    const existing = map.get(key) || {
      nome: displayNome,
      cnpj: cnpjRaw,
      total: 0,
      qtd: 0,
    };
    existing.total += saldo;
    existing.qtd += 1;
    map.set(key, existing);
  }

  return Array.from(map.values())
    .sort((a, b) => b.total - a.total)
    .slice(0, limit)
    .map(({ nome, cnpj, total, qtd }) => ({
      nome: nome || 'Cliente não identificado',
      cnpj: cnpj || '',
      total_vencido: total,
      qtd_titulos: qtd,
    }));
}

// ═══════════════ CAPITAL DE GIRO / WORKING CAPITAL ═══════════════

export interface CapitalDeGiro {
  company: string;
  // Posição
  total_cr_aberto: number;      // Contas a Receber em aberto
  total_cp_aberto: number;      // Contas a Pagar em aberto
  // Saldo bancário. NULL = indisponível (sem conta ativa, conta sem saldo do extrato ou saldo
  // mais velho que ontem — `resumirSaldoContas`); o motivo vem em `saldo_cc_motivo`. Nunca 0.
  saldo_cc: number | null;
  saldo_cc_motivo: string | null;
  capital_giro: number;         // CR - CP
  capital_giro_liquido: number | null; // CR + CC - CP (null com o saldo CC indisponível)
  // Prazos médios (dias). NULL = sem dado de baixa (data_recebimento/pagamento NULL no
  // sync → não dá pra calcular). Antes era 0, que parecia "conversão instantânea" e
  // enganava o CFO. UI mostra "—/sem dados" quando null. Ver §10 (auditoria 2026-05-27).
  pmr: number | null;           // Prazo Médio de Recebimento
  pmp: number | null;           // Prazo Médio de Pagamento
  ciclo_financeiro: number | null; // PMR - PMP (positivo = necessidade de capital)
  // Concentração
  top5_cr_pct: number;          // % do CR nos 5 maiores clientes
  top5_cp_pct: number;          // % do CP nos 5 maiores fornecedores
  // Projeção 30 dias
  entradas_30d: number;
  saidas_30d: number;
  saldo_projetado_30d: number | null; // CC + entradas − saídas (null com o saldo CC indisponível)
}

export async function getCapitalDeGiro(company: Company | 'all'): Promise<CapitalDeGiro[]> {
  const companies: Company[] = company === 'all'
    ? ['oben', 'colacor', 'colacor_sc']
    : [company];

  const results: CapitalDeGiro[] = [];
  // Janela no dia de SÃO PAULO, não UTC (codex, pós-#722): com toISOString(),
  // das ~21h às 24h locais o "hoje" já era amanhã → a projeção 30d excluía os
  // vencimentos de HOJE e incluía um 31º dia. Mesmo bug de fuso do #550;
  // data_vencimento é DATE de negócio → compara com a data-calendário de SP.
  const today = spBusinessDate(new Date());
  const in30 = spBusinessDate(new Date(Date.now() + 30 * 86400000));

  for (const co of companies) {
    // CR/CP abertos: linhas individuais (vencimento pra projeção 30d + nome pro
    // top-5 — soma pura seria somarSaldoPorStatus) paginadas: sem .range() o
    // PostgREST capa em 1000 e totais/concentração/projeção saíam truncados
    // (irmão do #719/#720). `saldo` é coluna gerada (documento − recebido/pago)
    // — mesma coluna do resumo. ⚠️ O resumo do cockpit (RPC `fin_saldo_titulos_por_status`) ainda
    // NÃO conta o PAGTO PARCIAL atestado que este total conta: diverge por ele até o PR SQL do parcial.
    const [crConsultado, cpConsultado] = await Promise.all([
      lerTodasAsPaginas((from, to) =>
        supabase
          .from("fin_contas_receber")
          .select("saldo, data_vencimento, nome_cliente, status_titulo, valor_recebido")
          .eq("company", co)
          .in("status_titulo", [...OPEN_OR_PAGTO_PARCIAL_STATUSES])
          .order("id")
          .range(from, to),
        `CR aberto (${co})`,
      ),
      lerTodasAsPaginas((from, to) =>
        supabase
          .from("fin_contas_pagar")
          .select("saldo, data_vencimento, nome_fornecedor, status_titulo, valor_pago")
          .eq("company", co)
          .in("status_titulo", [...OPEN_OR_PAGTO_PARCIAL_STATUSES])
          .order("id")
          .range(from, to),
        `CP aberto (${co})`,
      ),
    ]);
    // A consulta traz também o PAGTO PARCIAL; só o ATESTADO fica (o `saldo` dele é o restante).
    // O indeterminado (pago NULL) sairia com o saldo cheio — fica fora, como antes.
    const crAberto = crConsultado.filter((r) => contaNoAberto(r.status_titulo, r.valor_recebido));
    const cpAberto = cpConsultado.filter((r) => contaNoAberto(r.status_titulo, r.valor_pago));

    // Saldo CC — erro LANÇA: caixa R$0 falso engana tanto quanto total truncado
    const { data: ccs, error: ccError } = await supabase
      .from("fin_contas_correntes")
      .select("saldo_atual, saldo_data")
      .eq("company", co)
      .eq("ativo", true);
    if (ccError) throw new Error(`Falha ao carregar contas correntes (${co}): ${ccError.message}`);

    // PMR/PMP: baixa derivada das movimentações (view v_capital_giro_prazos), porque
    // o Omie NÃO traz data de baixa no LIST de títulos (data_recebimento/pagamento
    // sempre NULL — ver v_titulo_baixas). A view agrega PMR/PMP ponderado por valor +
    // a cobertura (fração dos liquidados com baixa derivável) por empresa.
    const COBERTURA_MIN = 0.4;
    // Erro aqui NÃO lança (≠ CR/CP/CC): prazo é acessório e null = "—" na UI,
    // que é degradação honesta — não fabrica número.
    const { data: prazos } = await supabase
      .from("v_capital_giro_prazos")
      .select("pmr, pmp, pmr_cobertura, pmp_cobertura")
      .eq("company", co)
      .maybeSingle();

    const totalCR = crAberto.reduce((s, r) => s + (r.saldo ?? 0), 0);
    const totalCP = cpAberto.reduce((s, r) => s + (r.saldo ?? 0), 0);
    // Ausente OU velho ≠ R$ 0: o `|| 0` somava conta sem saldo como zero e saldo de dias atrás
    // como de hoje, e os dois desciam para o CG Líquido e a Projeção 30d (plano v3, item 2).
    const saldoCC = resumirSaldoContas(ccs ?? [], referenciaFrescorSaldo(new Date()));
    const totalCC = saldoCC.total;

    // Gate de confiança por empresa: prazo só quando a cobertura é suficiente.
    // Cobertura baixa → NULL (= "—", degradação honesta) pra não mostrar o prazo de
    // uma amostra não-representativa (ex: colacor ~9% — liquida sem movimento `mf`).
    // oben/sc têm ~100% → mostram PMR/PMP reais. NULL (não 0) evita o falso
    // "recebimento instantâneo".
    const cobre = (c: number | null | undefined) => c != null && c >= COBERTURA_MIN;
    const pmr = cobre(prazos?.pmr_cobertura) && prazos?.pmr != null ? prazos.pmr : null;
    const pmp = cobre(prazos?.pmp_cobertura) && prazos?.pmp != null ? prazos.pmp : null;

    // Concentração top 5
    const crByClient = new Map<string, number>();
    for (const r of crAberto) {
      const key = r.nome_cliente || 'Outros';
      crByClient.set(key, (crByClient.get(key) || 0) + (r.saldo ?? 0));
    }
    const top5CR = Array.from(crByClient.values()).sort((a, b) => b - a).slice(0, 5);
    const top5CRSum = top5CR.reduce((s, v) => s + v, 0);

    const cpByFornecedor = new Map<string, number>();
    for (const p of cpAberto) {
      const key = p.nome_fornecedor || 'Outros';
      cpByFornecedor.set(key, (cpByFornecedor.get(key) || 0) + (p.saldo ?? 0));
    }
    const top5CP = Array.from(cpByFornecedor.values()).sort((a, b) => b - a).slice(0, 5);
    const top5CPSum = top5CP.reduce((s, v) => s + v, 0);

    // Projeção 30 dias: CR vencendo nos próx 30d + CP vencendo nos próx 30d
    const entradas30 = crAberto
      .filter((r) => r.data_vencimento && r.data_vencimento >= today && r.data_vencimento <= in30)
      .reduce((s, r) => s + (r.saldo ?? 0), 0);
    const saidas30 = cpAberto
      .filter((p) => p.data_vencimento && p.data_vencimento >= today && p.data_vencimento <= in30)
      .reduce((s, p) => s + (p.saldo ?? 0), 0);

    results.push({
      company: co,
      total_cr_aberto: totalCR,
      total_cp_aberto: totalCP,
      saldo_cc: totalCC,
      saldo_cc_motivo: saldoCC.motivo,
      capital_giro: totalCR - totalCP,
      capital_giro_liquido: totalCC == null ? null : totalCR + totalCC - totalCP,
      pmr,
      pmp,
      ciclo_financeiro: pmr !== null && pmp !== null ? pmr - pmp : null,
      top5_cr_pct: totalCR > 0 ? (top5CRSum / totalCR) * 100 : 0,
      top5_cp_pct: totalCP > 0 ? (top5CPSum / totalCP) * 100 : 0,
      entradas_30d: entradas30,
      saidas_30d: saidas30,
      saldo_projetado_30d: totalCC == null ? null : totalCC + entradas30 - saidas30,
    });
  }

  return results;
}

// ═══════════════ CATEGORY MAPPING ═══════════════

export interface FinCategoriaDREMapping {
  id: string;
  company: string;
  omie_codigo: string;
  dre_linha: string;
  notas: string | null;
}

export const DRE_LINHAS = [
  { value: 'receita_bruta', label: 'Receita Bruta', tipo: 'R' },
  { value: 'deducoes', label: '(-) Deduções', tipo: 'R' },
  { value: 'cmv', label: 'CMV', tipo: 'D' },
  { value: 'despesas_operacionais', label: 'Desp. Operacionais', tipo: 'D' },
  { value: 'despesas_administrativas', label: 'Desp. Administrativas', tipo: 'D' },
  { value: 'despesas_comerciais', label: 'Desp. Comerciais', tipo: 'D' },
  { value: 'despesas_financeiras', label: 'Desp. Financeiras', tipo: 'D' },
  { value: 'receitas_financeiras', label: 'Rec. Financeiras', tipo: 'R' },
  { value: 'outras_receitas', label: 'Outras Receitas', tipo: 'R' },
  { value: 'outras_despesas', label: 'Outras Despesas', tipo: 'D' },
  { value: 'impostos', label: 'Impostos', tipo: 'D' },
] as const;

// DRE fase 2: linhas que só existem no MAPEAMENTO (a grade do orçamento segue sendo DRE_LINHAS).
const DRE_LINHAS_SO_MAPA = [
  { value: 'ded_icms', label: '(-) ICMS', tipo: 'R' },
  { value: 'ded_iss', label: '(-) ISS', tipo: 'R' },
  { value: 'ded_pis', label: '(-) PIS', tipo: 'R' },
  { value: 'ded_cofins', label: '(-) COFINS', tipo: 'R' },
  { value: 'ded_ipi', label: '(-) IPI', tipo: 'R' },
  { value: 'das', label: '(-) DAS (Simples)', tipo: 'R' },
  { value: 'irpj', label: 'IRPJ', tipo: 'D' },
  { value: 'csll', label: 'CSLL', tipo: 'D' },
  { value: 'fora_dre', label: 'Fora do DRE (composição pendente)', tipo: 'D' },
  { value: 'nao_resultado', label: 'Não é resultado (aporte, imobilizado, empréstimo tomado, adiantamento, transferência)', tipo: 'D' },
] as const;

type OpcaoLinhaDRE = { value: string; label: string; tipo: 'R' | 'D' };
const TODAS_LINHAS_MAPA: readonly OpcaoLinhaDRE[] = [...DRE_LINHAS, ...DRE_LINHAS_SO_MAPA];
export const DRE_LINHA_LABEL: Record<string, string> = Object.fromEntries(TODAS_LINHAS_MAPA.map((l) => [l.value, l.label]));

/** Opções do Select de mapeamento para um escopo — filtradas por regime e sem fora_dre no _default. */
export function opcoesMapeamentoDRE(company: Company | '_default' | string): OpcaoLinhaDRE[] {
  const permitidas = new Set(linhasDreMapeaveis(company));
  return TODAS_LINHAS_MAPA.filter((l) => permitidas.has(l.value));
}

export async function getCategoryMappings(
  company: Company | '_default'
): Promise<FinCategoriaDREMapping[]> {
  // Paginado: o mapeamento é a ESPINHA do DRE — se passar da capa de 1.000 do
  // PostgREST, as categorias truncadas somem do DRE em silêncio (número errado,
  // não erro). Hoje são centenas de linhas; paginar custa um request vazio.
  const data = await lerTodasAsPaginas((from, to) =>
    supabase
      .from("fin_categoria_dre_mapping")
      .select("*")
      .in("company", company === '_default' ? ['_default'] : [company, '_default'])
      .order("omie_codigo", { ascending: true })
      .order("id", { ascending: true })
      .range(from, to),
    `mapeamento DRE (${company})`,
  );
  return data.map((row) => ({
    id: row.id,
    company: row.company,
    omie_codigo: row.omie_codigo,
    dre_linha: row.dre_linha,
    notas: row.notas,
  }));
}

export async function upsertCategoryMapping(
  mapping: Omit<FinCategoriaDREMapping, 'id'>
): Promise<void> {
  const { error } = await supabase
    .from("fin_categoria_dre_mapping")
    .upsert(
      { ...mapping, updated_at: new Date().toISOString() },
      { onConflict: "company,omie_codigo" }
    );
  if (error) throw error;
}

export async function deleteCategoryMapping(id: string): Promise<void> {
  const { error } = await supabase
    .from("fin_categoria_dre_mapping")
    .delete()
    .eq("id", id);
  if (error) throw error;
}

export async function getCategoriasOmie(company: Company): Promise<{
  omie_codigo: string;
  descricao: string;
  tipo: string;
}[]> {
  // Paginado: 508 categorias ativas hoje — meia capa. É a lista de destino do
  // mapeamento DRE: categoria truncada não aparece para mapear, o lançamento fica
  // "sem linha de DRE" e some do relatório sem nenhum erro.
  const data = await lerTodasAsPaginas((from, to) =>
    supabase
      .from("fin_categorias")
      .select("omie_codigo, descricao, tipo")
      .eq("company", company)
      .eq("ativo", true)
      .order("omie_codigo", { ascending: true })
      .range(from, to),
    `categorias Omie (${company})`,
  );
  return data.map((c) => ({
    omie_codigo: c.omie_codigo,
    descricao: c.descricao,
    tipo: c.tipo ?? '',
  }));
}

// ═══════════════ EXPORT CSV ═══════════════

function toCsvRow(values: (string | number)[]): string {
  return values
    .map(v => {
      const s = String(v ?? '');
      if (s.includes(',') || s.includes('"') || s.includes('\n')) {
        return `"${s.replace(/"/g, '""')}"`;
      }
      return s;
    })
    .join(',');
}

/**
 * ⚠️ A procedência é OBRIGATÓRIA e explícita porque o CSV é o caminho que SAI da tela: vira anexo,
 * planilha e decisão, longe de qualquer aviso que a página exiba. `valor_pago` e o `saldo` gerado
 * a partir dele são 0 em 100% do acervo (#396) — exportar o número seria mandar uma fabricação
 * para dentro de uma planilha. Quando a fonte não ingere a baixa, a célula leva o MOTIVO no lugar.
 *
 * O gatilho é a fonte declarada, nunca `valor === 0`: com a baixa ingerida, um 0 medido sai como
 * `0`. Ver `@/lib/financeiro/procedencia-baixa`.
 */
export function exportContasPagarCSV(data: FinContaPagar[], procedencia: ProcedenciaBaixa): string {
  const header = [
    'Empresa', 'Fornecedor', 'CNPJ/CPF', 'Documento', 'Emissão',
    'Vencimento', 'Pagamento', 'Valor', 'Pago', 'Saldo', 'Status', 'Categoria'
  ];
  const celulaBaixa = (v: number) => baixaOuIndisponivel(v, procedencia) ?? procedencia.motivo ?? '';
  const rows = data.map(cp => [
    cp.company, cp.nome_fornecedor ?? '', cp.cnpj_cpf ?? '', cp.numero_documento ?? '',
    cp.data_emissao || '', cp.data_vencimento || '', cp.data_pagamento || '',
    cp.valor_documento, celulaBaixa(cp.valor_pago), celulaBaixa(cp.saldo), cp.status_titulo,
    cp.categoria_descricao || cp.categoria_codigo
  ]);
  return [toCsvRow(header), ...rows.map(toCsvRow)].join('\n');
}

/** Gêmeo de recebíveis do acima — mesma fabricação, mesmo gatilho por FONTE. */
export function exportContasReceberCSV(data: FinContaReceber[], procedencia: ProcedenciaBaixa): string {
  const header = [
    'Empresa', 'Cliente', 'CNPJ/CPF', 'Documento', 'Pedido', 'Emissão',
    'Vencimento', 'Recebimento', 'Valor', 'Recebido', 'Saldo', 'Status', 'Categoria'
  ];
  const celulaBaixa = (v: number) => baixaOuIndisponivel(v, procedencia) ?? procedencia.motivo ?? '';
  const rows = data.map(cr => [
    cr.company, cr.nome_cliente ?? '', cr.cnpj_cpf ?? '', cr.numero_documento ?? '',
    cr.numero_pedido || '', cr.data_emissao || '', cr.data_vencimento || '',
    cr.data_recebimento || '', cr.valor_documento, celulaBaixa(cr.valor_recebido),
    celulaBaixa(cr.saldo), cr.status_titulo, cr.categoria_descricao || cr.categoria_codigo
  ]);
  return [toCsvRow(header), ...rows.map(toCsvRow)].join('\n');
}

export function exportDRECSV(data: FinDRE[]): string {
  const meses = ['Jan', 'Fev', 'Mar', 'Abr', 'Mai', 'Jun', 'Jul', 'Ago', 'Set', 'Out', 'Nov', 'Dez'];
  const lines: (keyof FinDRE)[] = [
    'receita_bruta', 'deducoes', 'receita_liquida', 'cmv', 'lucro_bruto',
    'despesas_operacionais', 'despesas_administrativas', 'despesas_comerciais',
    'despesas_financeiras', 'receitas_financeiras', 'resultado_operacional',
    'outras_receitas', 'outras_despesas', 'resultado_antes_impostos',
    'impostos', 'resultado_liquido'
  ];
  const header = ['Linha', ...data.map(d => `${meses[d.mes - 1]}/${d.ano}`)];
  const rows = lines.map(field => [
    field as string,
    ...data.map(d => {
      const v = d[field];
      return typeof v === 'number' ? v : 0;
    })
  ]);
  // DRE fase 2: o CSV sai da tela — o aviso de resultado provisório tem de ir junto com o número.
  // Ausente (snapshot pré-fase 2) é "n/d", nunca 0.
  const foraDre = [
    'fora_dre (composição pendente)',
    ...data.map(d => (typeof d.fora_dre === 'number' ? (d.fora_dre_parcial ? `${d.fora_dre} (parcial)` : d.fora_dre) : 'n/d')),
  ];
  const provisorio = [
    'status_resultado',
    ...data.map(d => (d.resultado_provisorio === true ? 'PROVISÓRIO' : d.resultado_provisorio === false ? 'sem pendência fora do DRE' : 'n/d (calculado antes da segregação)')),
  ];
  return [toCsvRow(header), ...rows.map(toCsvRow), toCsvRow(foraDre), toCsvRow(provisorio)].join('\n');
}

export function downloadCSV(content: string, filename: string): void {
  // BOM for Excel UTF-8
  const bom = '\uFEFF';
  const blob = new Blob([bom + content], { type: 'text/csv;charset=utf-8' });
  const url = URL.createObjectURL(blob);
  const a = document.createElement('a');
  a.href = url;
  a.download = filename;
  a.click();
  URL.revokeObjectURL(url);
}

// ═══════════════ LAST SYNC ═══════════════

/**
 * `updated_at` mais recente entre as tabelas financeiras. LANÇA se qualquer leitura falhar:
 * ignorar o `error` devolvia o máximo só das tabelas que responderam (um "último sync" mais
 * velho que o real) ou `null`, em silêncio. `null` aqui significa só "tabelas vazias".
 *
 * As 3 leituras saem JUNTAS: o `useFinanceiro` espera esta função antes de mostrar o resumo, e
 * fin_movimentacoes (147 k linhas) e fin_contas_pagar (desde o lote 11 do v5) não têm índice no
 * carimbo — o top-1 é seq scan com a RLS `fin_user_can_access` avaliada por linha. Em série a
 * latência era a SOMA; em paralelo é a da mais lenta. NÃO recriar índice em updated_at para
 * acelerar isto: ele zera o HOT do sync (docs/historico/hot-contas-pagar-lote11.md).
 */
export async function getLastSyncTime(): Promise<string | null> {
  const tables = ['fin_contas_receber', 'fin_contas_pagar', 'fin_movimentacoes'] as const;

  const carimbos = await Promise.all(
    tables.map(async (table) => {
      const { data, error } = await supabase
        .from(table)
        .select('updated_at')
        .order('updated_at', { ascending: false })
        .limit(1);
      if (error) throw new Error(`Falha ao ler o último sync (${table}): ${error.message}`);
      return data?.[0]?.updated_at ?? null;
    }),
  );

  let latest: string | null = null;
  for (const updatedAt of carimbos) {
    if (updatedAt && (!latest || updatedAt > latest)) latest = updatedAt;
  }
  return latest;
}

// ═══════════════ Lente contábil agregada — DSO/DPO (colacor) ═══════════════

/**
 * Soma paginada do `saldo` dos títulos da empresa nos `statuses` pedidos
 * (robusto vs cap 1000 do PostgREST). `saldo` é coluna GERADA
 * (valor_documento − COALESCE(valor_recebido/pago, 0)) — equivalente à
 * subtração client-side, sem depender de baixar as duas colunas.
 * Pagina ORDENADO por id: offset sem ORDER BY não é estável entre páginas
 * (o sync de CR/CP grava a cada 10min → linha pulada/duplicada silenciosa).
 * Pagina pelo `lerTodasAsPaginas` (→ `fetchAllPages`): erro de qualquer página ou
 * `data: null` sem error LANÇA Error real com a mensagem de domínio — nunca soma parcial
 * silenciosa — e a página perdida é medida (captureException com fonte/página). Materializar
 * só a coluna `saldo` (~11k números no pior caso) custa nada perto de manter um laço à mão.
 * Contrato travado em src/services/__tests__/somarSaldoAberto.test.ts.
 */
export async function somarSaldoPorStatus(
  tabela: 'fin_contas_receber' | 'fin_contas_pagar',
  company: Company,
  statuses: readonly string[],
): Promise<number> {
  // Com 'PAGTO PARCIAL' na lista, só o ATESTADO soma (pago > 0 do sync v1.24; o `saldo` dele é o
  // restante). O indeterminado (pago NULL) sairia com o saldo cheio — nunca soma.
  type Linha = { saldo: number | null; status_titulo: string | null; pago: number | null };
  const rotulo = `saldo de ${tabela} (${company})`;
  const rows: Linha[] =
    tabela === 'fin_contas_receber'
      ? (
          await lerTodasAsPaginas(
            (de, ate) =>
              supabase
                .from('fin_contas_receber')
                .select('saldo, status_titulo, valor_recebido')
                .eq('company', company)
                .in('status_titulo', [...statuses])
                .order('id')
                .range(de, ate),
            rotulo,
          )
        ).map((r) => ({ saldo: r.saldo, status_titulo: r.status_titulo, pago: r.valor_recebido }))
      : (
          await lerTodasAsPaginas(
            (de, ate) =>
              supabase
                .from('fin_contas_pagar')
                .select('saldo, status_titulo, valor_pago')
                .eq('company', company)
                .in('status_titulo', [...statuses])
                .order('id')
                .range(de, ate),
            rotulo,
          )
        ).map((r) => ({ saldo: r.saldo, status_titulo: r.status_titulo, pago: r.valor_pago }));
  let total = 0;
  for (const r of rows) {
    if (r.status_titulo === PAGTO_PARCIAL_STATUS && !isPagtoParcialAtestado(r.status_titulo, r.pago)) continue;
    total += r.saldo ?? 0;
  }
  return total;
}

/**
 * Soma paginada do `saldo` dos títulos EM ABERTO (OPEN_TITLE_STATUSES + o PAGTO PARCIAL atestado). Fonte
 * canônica de "total a receber/pagar aberto": consumida pelo DSO
 * (getDsoDpoColacor), pelos KPIs de /financeiro/gestao e pelo ciclo do cliente.
 */
export async function somarSaldoAberto(
  tabela: 'fin_contas_receber' | 'fin_contas_pagar',
  company: Company,
): Promise<number> {
  return somarSaldoPorStatus(tabela, company, OPEN_OR_PAGTO_PARCIAL_STATUSES);
}

/**
 * DSO/DPO contábil agregado (point-in-time) do colacor — alternativa honesta ao
 * PMR/PMP title-based (que fica em "—" pro colacor: liquida em lote, cobertura de
 * baixa ~10%). NÃO usa data de baixa: saldo aberto de hoje ÷ fluxo do DRE TTM.
 * Metodologia/degradação no helper. Client-side (sem edge/migration). Colacor-only (v1).
 */
export async function getDsoDpoColacor(hoje: Date = new Date()): Promise<DsoDpoResult> {
  const company: Company = 'colacor';
  const { pares, diasPeriodo, periodoLabel } = janelaTTM(hoje);

  // DRE competência TTM: getDRE recebe 1 ano por chamada → agrupa os pares por ano.
  const anos = Array.from(new Set(pares.map((p) => p.ano)));
  let receitaBrutaTTM = 0;
  let cmvTTM = 0;
  let mesesFechados = 0;
  for (const ano of anos) {
    const meses = pares.filter((p) => p.ano === ano).map((p) => p.mes);
    const dre = await getDRE(company, ano, meses, 'competencia');
    for (const row of dre) {
      receitaBrutaTTM += row.receita_bruta ?? 0;
      cmvTTM += row.cmv ?? 0;
      mesesFechados += 1;
    }
  }

  const [arAberto, apAberto] = await Promise.all([
    somarSaldoAberto('fin_contas_receber', company),
    somarSaldoAberto('fin_contas_pagar', company),
  ]);

  return calcularDsoDpo({
    arAberto,
    apAberto,
    receitaBrutaTTM,
    cmvTTM,
    mesesFechados,
    diasPeriodo,
    periodoLabel,
  });
}

// ═══════════════ A2 — Retorno & Valor (contrato com fin-valor-engine) ═══════════════

type ValorKeDecomposto = {
  ancora: number;
  premio_risco_equity: number;
  premio_tamanho_private: number;
  premio_iliquidez_controle: number;
};

export type ValorInputs = {
  ativo_fixo?: { valor: number; data_ref: string | null; fonte: 'book' | 'avaliacao' | 'reposicao' | 'seguro' | null; base: 'reposicao' | 'book' | null; operacional: boolean } | null;
  ajustes?: number;
  divida?: number | null;
  equity?: number | null;
  kd?: number | null;
  ke?: { conservador?: ValorKeDecomposto; base?: ValorKeDecomposto; agressivo?: ValorKeDecomposto };
  prolabore_real_mensal?: number | null;
  prolabore_mercado_mensal?: number | null;
  aluguel_mercado_mensal?: number | null;
  intercompany_giro?: number | null;
};

export interface ValorEmpresaResult {
  company: string;
  regime: 'simples' | 'presumido';
  ttm: { ano_mes_fim: string; meses: number; tem_anterior: boolean };
  /** DRE fase 2 — algum mês dos 2 TTMs com resultado provisório (fora_dre pendente). Ausente em edge anterior. */
  resultado_provisorio?: boolean;
  reportado: {
    ebit: number; nopat: number; imposto_operacional_nopat: number; carga_tributaria_regime_total: number;
    margem_operacional_pre_imposto: number; receita_liquida_ttm: number;
    capital_investido: number | null; capital_giro: number | null; ativo_fixo: number; ajustes: number; capital_parcial: boolean;
    giro_indisponivel: boolean; giro_snapshot_at: string | null; giro_dias: number | null;
    roic: number | null; wacc: number | null; spread: number | null; eva: number | null;
    roic_incremental: number | null;
    incremental: { delta_nopat: number | null; delta_capital: number | null; aviso: string | null };
    wacc_cenarios: { conservador: number | null; base: number | null; agressivo: number | null };
    peso_divida: number | null; peso_equity: number | null;
  };
  normalizado: {
    ebit: number; nopat: number; capital_investido: number | null;
    roic: number | null; spread: number | null; eva: number | null;
    ajuste_prolabore: number; ajuste_aluguel: number; ajuste_intercompany_capital: number; aplicado: boolean;
    nopat_aproximado: boolean;
  };
  confianca: { nivel: 'alta' | 'media' | 'baixa'; motivos: string[]; roic_disponivel: boolean; wacc_disponivel: boolean; eva_disponivel: boolean; normalizado_disponivel: boolean };
  motivos: string[];
  valor_inputs: ValorInputs;
}

// ═══════════════ A3 — Cockpit de Valor (contrato com fin-valor-cockpit) ═══════════════
interface CockpitConfig {
  margem_minima_pct: number;
  desconto_max_pct: number;
  prazo_alvo_dias: number;
  dias_estoque_max: number;
  sample_min_receita: number;
}
interface CockpitRecomendacao {
  acao: string;
  motivo: string;
  impacto_rs: number | null;
}
// evp = número AFIRMÁVEL (real + teto≤0 mantido; exclui teto>0 omitido). evp_teto = upper bound (todos os
// tetos). evp_incompleto = grupo tem fatia de EVP omitida por capital parcial (otimista) → o evp pode ser maior.
export interface CockpitRollupCliente {
  cliente: string;
  receita: number;
  cm: number | null;
  encargo: number | null;
  encargo_total: number | null;
  evp: number | null;
  evp_teto: number | null;
  evp_incompleto: boolean;
  perda_garantida: boolean;
  cm_incompleto: boolean;
  qtd_combos_sensiveis: number;  // combos REAIS frágeis ao hurdle (break-even na banda 25-35%)
  qtd_combos_quase_sensiveis: number;  // combos REAIS quase-frágeis (break-even na faixa 35-40%): geram valor mas folga fina ao hurdle
  min_folga_positiva_pp: number | null;  // menor folga POSITIVA fora do fio: "próximo combo lucrativo zera com +X pp de Ke"; null se nenhum
  min_folga_positiva_receita: number | null;  // receita do combo DONO do min — LOCATOR: a UI suprime o headline quando imaterial (< sample_min_receita)
  nome?: string | null;  // nome do cliente (profiles via customer_user_id) — UI mostra no lugar do código
}
export interface CockpitRollupSKU {
  sku: string;
  quantidade: number;
  receita: number;
  cm: number | null;
  encargo: number | null;
  encargo_total: number | null;
  evp: number | null;
  evp_teto: number | null;
  evp_incompleto: boolean;
  perda_garantida: boolean;
  cm_incompleto: boolean;
  qtd_combos_sensiveis: number;  // combos REAIS frágeis ao hurdle (break-even na banda 25-35%)
  qtd_combos_quase_sensiveis: number;  // combos REAIS quase-frágeis (break-even na faixa 35-40%): geram valor mas folga fina ao hurdle
  min_folga_positiva_pp: number | null;  // menor folga POSITIVA fora do fio: "próximo combo lucrativo zera com +X pp de Ke"; null se nenhum
  min_folga_positiva_receita: number | null;  // receita do combo DONO do min — LOCATOR: a UI suprime o headline quando imaterial (< sample_min_receita)
  descricao?: string | null;  // descrição do produto (omie_products) — UI mostra no lugar do código SKU
}
// Empresa DECOMPOSTA (capital parcial → um único evp seria mentira contábil; Codex 2026-06-23).
interface CockpitEmpresaEVP {
  receita: number;
  cm: number | null;
  encargo: number | null;
  encargo_total: number | null;
  evp_conhecido: number | null;       // só capital completo (afirmável)
  evp_teto_total: number | null;      // upper bound de todas as células
  evp_perda_garantida: number | null; // Σ tetos ≤0 (piso de perda da fatia parcial-negativa)
  evp: number | null;                 // null se há qualquer fatia omitida/indisponível (não finge total)
  evp_incompleto: boolean;
  perda_garantida: boolean;
  cm_incompleto: boolean;
  qtd_combos_sensiveis: number;     // combos REAIS no fio da navalha (granularidade que o agregado robusto esconde)
  qtd_combos_quase_sensiveis: number; // combos REAIS quase-frágeis (break-even em (k+δ, k+2δ]): geram valor mas folga fina — tira a falsa robustez residual
  min_folga_positiva_pp: number | null; // menor folga POSITIVA fora do fio: "próximo combo lucrativo zera com +X pp de Ke"; null se nenhum (sinal contínuo, complementa a contagem)
  min_folga_positiva_receita: number | null; // receita do combo DONO do min — LOCATOR, não severidade: a UI suprime o headline quando imaterial (< sample_min_receita)
  capital_conhecido: number | null; // Σ capital das células reais → deriva EVP a outros hurdles
}
// Canal do pedido (PR1 Cabreúva-Colacor): espelho de digitalização da venda + margem por canal.
// origem ~100% NULL em prod (2026-08-03) → hoje a leitura dominante é erp_direto; a comparação de
// margem entre canais fica ARMADA para quando o canal digital tiver volume.
export type CanalPedido = 'erp_direto' | 'app_cliente' | 'app_staff' | 'ligacao' | 'app_sem_origem' | 'outro';
export interface CockpitRollupCanal {
  canal: CanalPedido;
  pedidos: number;          // pedidos DISTINTOS com item Oben na janela
  clientes: number;         // clientes distintos
  receita: number;
  quantidade: number;
  desconto: number;
  cm: number | null;        // margem de contribuição (NÃO lucro): null se nenhum item com custo
  cm_incompleto: boolean;   // há itens sem custo → cm subestima a margem do canal
  receita_sem_cm: number;   // receita dos itens sem custo (transparência da fatia sem margem)
}
// Giro executivo (PR3 Cabreúva): capital em estoque nível-empresa + dinheiro morto +
// retorno-sobre-estoque PROXY (cm TTM ÷ snapshot; NÃO é GMROI — falta estoque médio histórico).
interface CockpitGiroExecutivo {
  capital_medido: number;
  capital_sem_venda_ttm: number;   // capital em SKUs SEM venda no TTM (dinheiro morto)
  skus_medidos: number;
  skus_sem_valor: number;          // presentes no estoque mas sem valor confiável (cmc/saldo)
  retorno_proxy: number | null;    // null se cm indisponível ou capital ≤ 0 (nunca Infinity)
}
export interface ValorCockpitResult {
  company: string;
  k: number | null;                 // hurdle (Ke); null quando ausente/inválido (não fabricado)
  hurdle_indisponivel?: boolean;    // sem Ke → EVP/encargo indisponíveis
  ttm: { inicio: string; fim: string };
  vazio?: boolean;
  motivo?: string;
  porCliente: CockpitRollupCliente[];
  porSKU: CockpitRollupSKU[];
  porCanal?: CockpitRollupCanal[]; // opcional: edge antiga (pré-deploy) não devolve — UI degrada honesta
  giroExecutivo?: CockpitGiroExecutivo; // idem (PR3): ausente na edge antiga → UI omite o bloco
  empresa: CockpitEmpresaEVP;
  recomendacoesCliente: Array<{ cliente: string; recomendacoes: CockpitRecomendacao[] }>;
  confianca: { nivel: 'alta' | 'media' | 'baixa'; motivos: string[] };
  cobertura_receita: number;
  cobertura_app_por_ar?: number;
  // pcts [0,1] por receita total elegível (transparência da omissão honesta do EVP otimista).
  evp_conhecido_receita_pct?: number;
  evp_omitido_otimista_receita_pct?: number;
  evp_perda_garantida_receita_pct?: number;
  sem_cm_receita_pct?: number;
  hurdle_banda?: { base: number; lo: number; hi: number } | null; // banda da sensibilidade (lo/base/hi → 25/30/35%)
  config: CockpitConfig;
}

// ═══════════════ A4 — Próxima Melhor Ação (contrato com fin-next-best-action) ═══════════════
export type StatusAcaoFila = 'financiar_ja' | 'financiar_condicional' | 'consertar_antes' | 'falta_dado' | 'nao_financiar';
type TipoAcaoFila = 'consertar_valor' | 'liberar_caixa' | 'crescer' | 'benchmark';
export interface AcaoFila {
  empresa: string;
  descricao: string;
  tipo: TipoAcaoFila;
  impacto_eva: number | null;
  caixa_consumido: number | null;
  payback_meses: number | null;
  spread_positivo: boolean | null;
  confianca: 'alta' | 'media' | 'baixa';
  hurdle: number | null;
  status: StatusAcaoFila;
}
export interface ProximaAcaoResult {
  fila: AcaoFila[];
  // disponivel null = DESCONHECIDO (≠ R$0). Campos novos opcionais: bundle de edge anterior à v1.1 não os manda.
  caixa_por_empresa: Record<string, {
    disponivel: number | null;
    confianca: 'alta' | 'media' | 'baixa';
    saldo_tesouraria?: number | null;
    dias_cobertura?: number | null;
    motivos?: string[];
  }>;
  confianca: { nivel: 'alta' | 'media' | 'baixa'; motivos: string[] };
  gerado_em: string;
}

// ═══════════════ Custo Marginal de Funding (contrato com fin-funding) ═══════════════
import type { DecisaoTitulo, PlanoCobertura } from '@/lib/financeiro/funding-helpers';

export type FundingInputs = {
  fontes: {
    antecipacao: {
      taxa_desconto_mensal_perc: number;
      tarifa_fixa: number;
      tipo: 'desconto' | 'factoring';
      coobrigacao: boolean;
      ativo: boolean;
    };
    capital_giro: {
      cet_anual_perc: number;
      ativo: boolean;
    };
    cheque_especial: {
      cet_anual_perc: number;
      ativo: boolean;
    };
  };
  reserva_dias_min: number;
  gap_estrutural_semanas_min: number;
};

export interface FundingResult {
  company: string;
  gerado_em: string;
  cm_anual: number | null;
  tem_projecao: boolean;
  /** edge v1.4+: a A1 não atestou fonte de folha → saldos semanais podem não descontar a folha.
   *  Ausente (edge anterior) = não informado. */
  folha_sem_fonte?: boolean;
  /** edge v1.5+: semanas da projeção sem folha atestada pela A1 (v2.9+). Ausente (edge anterior) = não informado. */
  folha_semanas_descobertas?: number;
  estrutural: boolean;
  reserva_rs: number;
  titulos: DecisaoTitulo[];
  confianca: { nivel: 'alta' | 'media' | 'baixa'; motivos: string[] };
  // sub-PR B: planejador de cobertura de gap + composição A4.
  caixa_livre: number | null;
  retorno_marginal: number | null;
  plano_cobertura: PlanoCobertura | null;
}

// ═══════════════ Otimizador Tributário — Comparador de Regime (contrato com fin-regime-tributario) ═══════════════
export type RegimeNome = 'simples' | 'presumido' | 'real';
type StatusElegibilidade = 'elegivel' | 'sublimite_excedido' | 'inelegivel';
export type StatusRecomendacao = 'recomenda' | 'empate_tecnico' | 'manter' | 'incompleto';

export type RegimeInputs = {
  folha_cpp_anual: number | null;
  massa_fator_r_anual: number | null;
  encargo_patronal_pct: number | null;
  presuncao_irpj: number | null;
  presuncao_csll: number | null;
  credito_pis_cofins_estimado: number | null;
  receita_tributavel_pis_cofins_pct: number | null;
  anexo_simples: 'I' | 'II' | 'III' | 'IV' | 'V' | null;
};

export interface RegimeComparado {
  regime: RegimeNome;
  elegivel: boolean;
  status_elegibilidade: StatusElegibilidade;
  motivo_inelegivel: string | null;
  total_federal_cpp: number;
  aliquota_efetiva: number | null;
  detalhe: Record<string, number>;
  aproximado: boolean;
  flags: string[];
}

export interface RegimeEmpresaResult {
  empresa: string;
  regime_atual: RegimeNome;
  ttm: { ano_mes_fim: string; meses: number };
  comparados: RegimeComparado[];
  recomendado: RegimeNome | null;
  economia_anual: number | null;
  status: StatusRecomendacao;
  /** DRE fase 2 — causa do 'incompleto' quando não é folha/meses. Ausente em edge anterior. */
  motivo_incompleto?: 'resultado_provisorio' | null;
  break_even: { margem_real_vs_presumido: number | null; fator_r: number };
  eixo_indireto: { icms_iss_ipi_simples: number | null; observacao: string };
  confianca: { nivel: 'alta' | 'media' | 'baixa'; motivos: string[] };
  regime_inputs: RegimeInputs;
}

export interface RegimeTributarioResult {
  por_empresa: RegimeEmpresaResult[];
  consolidado: {
    imposto_atual_total: number;
    imposto_otimizado_total: number;
    economia_total: number;
    confianca: 'alta' | 'media' | 'baixa';
    /** Empresas em 'incompleto' (entram com economia 0): o total é subtotal das comparáveis. */
    empresas_incompletas?: string[];
  };
  gerado_em: string;
}
