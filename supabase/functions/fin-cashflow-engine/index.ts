import { createClient, type SupabaseClient } from "npm:@supabase/supabase-js@2";
// Anti-truncamento do PostgREST (cap default de 1000 linhas): a colacor tem ~11k CP e
// ~29k CR não-cancelados; um .select() simples carregaria só as 1000 primeiras (quase
// tudo PAGO/RECEBIDO antigo) e PERDERIA a maioria dos títulos em aberto → NCG/projeção
// subcontados. A cópia LOCAL deste helper coalescia `data ?? []` (2026-07-23): resposta
// malformada (data:null SEM error) virava página vazia → EOF falso → o acumulado PARCIAL
// passava por tabela inteira. O canônico lança nos DOIS casos (money-path §6/§9).
// Todo call-site DEVE encadear `.order()` numa coluna estável (gate paginacao-delegada).
// v1.7: CR/CP saíram do `fetchAll` (offset, páginas EM SÉRIE) para `fetchAllParticionadoUuid`
// (keyset em 8 faixas de uuid CONCORRENTES) — colacor levava 19–22 s em 31 idas e voltas.
import { criarLimitador, fetchAllParticionadoUuid } from "../_shared/paginate-particionado.ts";
// Irmã single-shot do mesmo defeito: as leituras NÃO paginadas do Promise.all abaixo
// descartavam `error`, e o consumidor coalescia com `?? []`/`?? 0` — falha de transporte
// (RLS, timeout 57014, 500) virava saldo/CMV/estoque = 0, e a projeção de 13 semanas saía
// calculada sobre caixa zero sem NENHUM sinal na tela (money-path §2 "ausente ≠ zero").
import { exigirLeitura, exigirLinhas } from "../_shared/leitura-critica.ts";
// E o terceiro lado da mesma moeda, no eixo da PERSISTÊNCIA: o supabase-js resolve normal
// com `error` preenchido, então um `await ....insert()` cujo retorno é ignorado devolve
// HTTP 200 sem ter gravado. Medido em prod: 8 de 9 snapshots em 2026-07-28. O par com o
// contrato de leitura acima é o que fecha a engine — ler certo e não gravar é tão
// silencioso quanto gravar lixo; nenhum dos dois basta sozinho.
import { escritaCritica } from "../_shared/escrita-critica.ts";
import { carregarBaixasCr } from "../_shared/baixas-cr.ts";
import { lerPrazosEmpresa } from "./prazos-empresa.ts";
import {
  marcarAlertasDoSaldoDatado,
  referenciaFrescorSaldo,
  saldoInicialDasContas,
  type ContaComSaldo,
  type SaldoInicialParcial,
} from "./saldo-contas.ts";
import { classificarSonda, EFEITO, erroSondaAmbigua, respostaSonda, VERSAO } from "./versao.ts";
// Observabilidade da execução (acoes_execucoes): sem ela, uma falha diária isolada é
// INVISÍVEL — o consumidor "latest wins" serve o snapshot de ontem e o fin-valor-engine
// só considera stale após 45 dias. Medido: em 2026-07-28 faltou 1 dos 9 combos e o rastro
// HTTP (net._http_response) já havia sido purgado quando fui investigar.
import { comRegistro, type DbRegistro } from "../_shared/registro-execucao.ts";
import { hojeSP, somarDias } from "../_shared/hoje-sp.ts";
import { authorizeCronOrStaff } from "../_shared/auth.ts";
import { recusarHumanoNaoMaster } from "../_shared/gate-master.ts";
// PME honesto (2026-10-18): estoque = inventário manual recente OU estoque de GIRO do Omie
// (sem imobilizado/uso e consumo); CMV = 12 meses fechados exigidos. Ausente → null + motivo.
import { calcularPme, cmvTtmFechado, colunasSerieEstoque, resolverEstoque, type EstoqueOmie } from "./estoque-pme.ts";
import { colunasCpVencidoFora, medirCpVencidoForaProjecao, type CpVencidoForaProjecao } from "./cp-vencido.ts";
import { colunaParcelamento, colunasComposicaoNcg } from "./ncg-composicao.ts";
import { classificarPcoNcg, type LinhaMapa } from "./ncg-folha-tributos.ts";
import { folhaCobertaAte, semanaFolhaCoberta, semanasDescobertasDaJanela, semanasDoBurn } from "./folha-cobertura.ts";
import { criarResolverLinhaFluxo } from "./linha-fluxo.ts";
import { expandirRecorrenteDeno } from "./recorrente.ts";
import { carregarFotosPagtoParcial, codigosPagtoParcial, motivoPagtoParcial, resolverPagtoParcial, type ResumoPagtoParcial } from "./pagto-parcial.ts";

const SUPABASE_URL = Deno.env.get("SUPABASE_URL")!;
const SERVICE_ROLE = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers":
    "authorization, x-client-info, apikey, content-type, x-cron-secret",
};

// =============================================================
// Edge function: motor de Inteligência de Caixa (A1)
// =============================================================
type Company = 'oben' | 'colacor' | 'colacor_sc';

// ⚠️ ESPELHO VERBATIM de src/lib/financeiro/titulo-status.ts (testado em vitest).
// VOCABULÁRIO REAL do banco = valores NATIVOS do Omie ('A VENCER'/'ATRASADO'/
// 'VENCE HOJE' = aberto; 'RECEBIDO'/'PAGO' = liquidado). O filtro legado
// ['ABERTO','PARCIAL','VENCIDO'] NUNCA casava → NCG=0 e projeção vazia.
// NÃO incluir liquidados em "aberto": saldo é coluna gerada e valor_recebido=0
// (#396) → liquidado tem saldo cheio → contá-lo infla o NCG em dezenas de milhões.
// Editou aqui? Edite lá também.
// + fallbacks do ingest ('ABERTO'/'VENCIDO' quando o Omie não manda status;
// 'PARCIAL' = baixa parcial) — espelho de src/lib/financeiro/titulo-status.ts.
const OPEN_TITLE_STATUSES = ['A VENCER', 'ATRASADO', 'VENCE HOJE', 'ABERTO', 'VENCIDO', 'PARCIAL'] as const;
const OPEN_NOT_OVERDUE_TITLE_STATUSES = ['A VENCER', 'VENCE HOJE', 'ABERTO'] as const;
const SETTLED_TITLE_STATUSES = ['RECEBIDO', 'PAGO', 'LIQUIDADO'] as const;
const OPEN_SET = new Set<string>(OPEN_TITLE_STATUSES);
const OPEN_NOT_OVERDUE_SET = new Set<string>(OPEN_NOT_OVERDUE_TITLE_STATUSES);
const SETTLED_SET = new Set<string>(SETTLED_TITLE_STATUSES);

function isOpenTitleStatus(status: string | null | undefined): boolean {
  return status != null && OPEN_SET.has(status);
}
function isOpenNotOverdueTitleStatus(status: string | null | undefined): boolean {
  return status != null && OPEN_NOT_OVERDUE_SET.has(status);
}
type TituloStatusClass = 'open' | 'settled' | 'cancelled' | 'unknown';
function classifyTituloStatus(status: string | null | undefined): TituloStatusClass {
  if (status == null) return 'unknown';
  if (OPEN_SET.has(status)) return 'open';
  if (SETTLED_SET.has(status)) return 'settled';
  if (status === 'CANCELADO') return 'cancelled';
  return 'unknown';
}

type Cenario = 'realista' | 'otimista' | 'pessimista';
const CENARIOS: readonly Cenario[] = ['realista', 'otimista', 'pessimista'];

type Input = {
  company: Company;
  cenario?: Cenario;
  // v2.3 (D10 do plano v7): os cenários de UMA execução, com UMA carga de dados. É o caminho do cron
  // (1 chamada por empresa). Exclusivo com `cenario`; o contrato de cenário único segue intacto.
  cenarios?: Cenario[];
  horizon_weeks?: number;
  save_snapshot?: boolean;
};

/**
 * Valida `cenarios` ANTES de qualquer leitura. `null` = campo ausente (caminho de cenário único);
 * string = erro 400. Recusa vazio, repetido, desconhecido e a mistura com `cenario`: o cron que
 * mandasse os dois teria um dos campos ignorado em silêncio, e um cenário repetido gravaria dois
 * snapshots do mesmo combo no mesmo dia (a persistência é INSERT).
 */
function validarCenarios(payload: Record<string, unknown>): Cenario[] | null | string {
  if (!('cenarios' in payload) || payload.cenarios === undefined) return null;
  if ('cenario' in payload && payload.cenario !== undefined) return 'use cenario OU cenarios, não os dois';
  const lista = payload.cenarios;
  if (!Array.isArray(lista) || lista.length === 0) return 'cenarios: lista não vazia';
  const vistos = new Set<string>();
  for (const c of lista) {
    if (typeof c !== 'string' || !(CENARIOS as readonly string[]).includes(c)) return 'cenarios: valor inválido';
    if (vistos.has(c)) return 'cenarios: valor repetido';
    vistos.add(c);
  }
  return lista as Cenario[];
}

Deno.serve(async (req: Request) => {
  if (req.method === 'OPTIONS') return new Response(null, { headers: corsHeaders });

  // Tempos por fase para o header Server-Timing (v1.9). Começa antes do gate para o `auth` entrar.
  const tempos: Tempos = {};
  const t0 = performance.now();
  const auth = await medir(tempos, 'auth', authorizeCronOrStaff(req));
  if (!auth.ok) return auth.response;

  // ⚠️ SONDA DE VERSÃO — logo após o gate (que já aceita x-cron-secret) e ANTES do createClient e
  // de toda a projeção. É o único caminho barato desta edge: mesmo sem `save_snapshot`, responder
  // custa a projeção de 13 semanas inteira. Com `save_snapshot:true` (o caminho do cron) grava
  // `fin_projecao_snapshots` e mexe em `fin_alertas`.
  // req.json() é one-shot: o corpo lido aqui é reaproveitado como `payload` abaixo.
  // Ver versao.ts / _shared/sonda-versao.ts.
  let corpoBruto: unknown;
  try {
    corpoBruto = await req.json();
  } catch {
    return jsonResponse({ error: 'invalid JSON' }, 400);
  }
  const decisaoSonda = classificarSonda(corpoBruto);
  if (decisaoSonda.tipo === 'sonda') return jsonResponse(respostaSonda(VERSAO), 200);
  if (decisaoSonda.tipo === 'ambiguo') {
    return jsonResponse({ error: erroSondaAmbigua(decisaoSonda.valor, EFEITO) }, 400);
  }

  // Corpo já consumido acima. Não-objeto vira {} — cai no 400 de "company inválido", como antes
  // (o JSON malformado continua saindo no 400 de 'invalid JSON' do parse).
  const payload: Input =
    typeof corpoBruto === 'object' && corpoBruto !== null && !Array.isArray(corpoBruto)
      ? corpoBruto as Input
      : {} as Input;

  if (!payload.company || !['oben', 'colacor', 'colacor_sc'].includes(payload.company)) {
    return jsonResponse({ error: 'company inválido' }, 400);
  }
  const cenarios = validarCenarios(payload as unknown as Record<string, unknown>);
  if (typeof cenarios === 'string') return jsonResponse({ error: cenarios }, 400);

  const cenario: Cenario = payload.cenario ?? 'realista';
  const horizon = payload.horizon_weeks ?? 13;
  const save = payload.save_snapshot ?? false;
  if (!Number.isInteger(horizon) || horizon < 1 || horizon > 52) {
    return jsonResponse({ error: 'horizon_weeks inválido: use um inteiro de 1 a 52' }, 400);
  }
  // Salvar vira a foto oficial do dia e abre ou dispensa alerta de caixa: humano, só master. A tela
  // só projeta (nunca manda save_snapshot); quem salva é o cron.
  if (save) {
    const recusa = await recusarHumanoNaoMaster(req, auth, 'salvar a projeção de caixa');
    if (recusa) return recusa;
  }

  const supabase = createClient(SUPABASE_URL, SERVICE_ROLE);

  if (cenarios) {
    const r = await calcularCenarios(supabase, payload.company, cenarios, horizon, save, auth, tempos);
    tempos.total = performance.now() - t0;
    return jsonResponse(r.corpo, r.status, tempos);
  }

  try {
    // Só a execução que PERSISTE entra no registro: é a do cron diário (9/dia) e a única
    // cuja ausência importa. Consulta ad-hoc (save=false) não polui a série.
    // O registro é FAIL-OPEN por desenho (registro-execucao.ts) — observabilidade nunca
    // derruba a ação real —, e isso não cega a medição: quando ele não abre, o combo
    // simplesmente NÃO aparece, e a cobertura se mede contra o esperado (3 empresas × 3
    // cenários), não contra o que o próprio registro julgou ter acontecido. Ausência é o
    // sinal. O que o registro acrescenta ao snapshot é a distinção diagnóstica entre
    // "nem começou" (linha ausente), "começou e morreu" (linha aberta sem finalizado_em)
    // e "falhou" (status erro) — precisamente o que faltou para diagnosticar 2026-07-28.
    const executar = () => calcular(supabase, payload.company, cenario, horizon, save, tempos);
    const result = save
      ? await comRegistro(
        supabase as unknown as DbRegistro,
        'fin_cashflow.snapshot_diario',
        auth,
        executar,
        (r) => ({
          company: payload.company,
          cenario,
          horizon,
          alertas: r.alertas.length,
        }),
      )
      : await executar();
    tempos.total = performance.now() - t0;
    return jsonResponse(result, 200, tempos);
  } catch (err) {
    tempos.total = performance.now() - t0;
    return jsonResponse({ error: String((err as Error).message ?? err) }, 500, tempos);
  }
});

/**
 * Tempos por fase (ms), expostos no header `Server-Timing` (v1.9) — a decomposição da latência que
 * a v1.7 só conseguia INFERIR (colacor 5,2–7,2 s, sem saber quanto era paginação, baixas, prazos ou
 * cálculo). Header e não corpo: o corpo vira snapshot no cron, e o diagnóstico não pode mudá-lo.
 * As chaves são CONSTANTES do código (nome de fase), nunca dado da linha.
 */
type Tempos = Record<string, number>;

function medir<R>(tempos: Tempos | undefined, fase: string, p: PromiseLike<R>): Promise<R> {
  const inicio = performance.now();
  return Promise.resolve(p).finally(() => {
    if (tempos) tempos[fase] = performance.now() - inicio;
  });
}

function serverTiming(tempos: Tempos): string {
  return Object.entries(tempos).map(([fase, ms]) => `${fase};dur=${ms.toFixed(1)}`).join(', ');
}

function jsonResponse(body: unknown, status: number, tempos?: Tempos): Response {
  // `versao` em TODA resposta (sucesso e erro), não só na da sonda: a pergunta "essa correção
  // subiu?" quase sempre é feita sobre um snapshot que JÁ foi gravado — e o caso que mais importa
  // é o do run que devolveu número errado sem devolver erro.
  // O `body` é declarado `unknown`: só dá para espalhar quando de fato for objeto. Não-objeto
  // (nunca ocorre hoje — os quatro chamadores passam objeto) segue intacto, sem `versao`, em vez
  // de virar `{"0":...}` por spread de string.
  const comVersao = typeof body === 'object' && body !== null && !Array.isArray(body)
    ? { ...body as Record<string, unknown>, versao: VERSAO }
    : body;
  return new Response(JSON.stringify(comVersao), {
    status,
    headers: {
      ...corsHeaders,
      'Content-Type': 'application/json',
      // `Timing-Allow-Origin` e `Access-Control-Expose-Headers`: sem os dois, o navegador da aba
      // (outra origem) recebe o header mas esconde os tempos do `PerformanceResourceTiming`.
      ...(tempos
        ? {
          'Server-Timing': serverTiming(tempos),
          'Timing-Allow-Origin': '*',
          'Access-Control-Expose-Headers': 'Server-Timing',
        }
        : {}),
    },
  });
}

type CR = {
  id: string;
  saldo: number;
  valor_documento: number;
  valor_recebido: number;
  data_emissao: string | null;
  data_vencimento: string | null;
  data_recebimento: string | null;
  status_titulo: string;
  cliente_id: string | null;
  nome_cliente: string | null;
  categoria_codigo: string | null;
  omie_codigo_lancamento: number | null; // join com v_titulo_baixas (baixa derivada)
};

type CP = {
  id: string;
  saldo: number;
  valor_documento: number;
  /** v2.10: `valor_documento` veio nulo do banco (o número acima é o 0 da leitura antiga, não um valor medido). */
  valor_documento_ausente?: boolean;
  valor_pago: number;
  data_emissao: string | null;
  data_vencimento: string | null;
  data_pagamento: string | null;
  status_titulo: string;
  categoria_codigo: string | null;
  omie_codigo_lancamento: number | null;
};

type EventoRecorrente = {
  id: string;
  descricao: string;
  valor: number;
  tipo: 'entrada' | 'saida';
  categoria_dre: string | null;
  is_folha: boolean;
  dia_do_mes: number;
  inicio: string;
  fim: string | null;
};

type EventoEventual = {
  id: string;
  descricao: string;
  valor: number;
  tipo: 'entrada' | 'saida';
  categoria_dre: string | null;
  data_prevista: string;
  status: 'previsto' | 'confirmado' | 'cancelado' | 'realizado';
};

type Config = {
  overrides_cenario: {
    otimista: { recebimento_no_prazo_pct_delta: number; inadimplencia_pct_delta: number };
    pessimista: { recebimento_no_prazo_pct_delta: number; inadimplencia_pct_delta: number };
  };
  thresholds: {
    caixa_negativo_semanas: number;
    ncg_deficit_alerta: number;
    dias_cobertura_min: number;
    inadimplencia_max_pct: number;
    concentracao_top1_max_pct: number;
    pmr_crescimento_max_pct_90d: number;
  };
  adiantamento_categorias_codigos: string[];
};

// === Onda 2 — Curvas de cobrança por faixa de aging ===
// Espelho VERBATIM de src/lib/financeiro/aging-helpers.ts (testado em vitest).
// Qualquer mudança aqui deve ser refletida lá e vice-versa.
type Faixa = 'a_vencer' | '1-30' | '31-60' | '61-90' | '+90';

type CurvaFaixa = {
  taxa_recebimento: number; // [0,1]
  lag_dias: number;         // média ponderada por R$ do atraso (recebimento - vencimento)
  lag_mediana: number;
  exposicao: number;
  pago: number;
  aberto: number;
  confianca: 'alta' | 'baixa';
};

type TituloHist = {
  valor_documento: number;
  valor_recebido: number;
  saldo: number;
  data_vencimento: string | null;
  // Baixa REAL derivada das movimentações (v_titulo_baixas) — NÃO a coluna base
  // data_recebimento (sempre NULL no LIST do Omie). null = sem movimento joinável.
  data_baixa_derivada: string | null;
  status_titulo: string;
};

// Espelho VERBATIM de aging-helpers.ts: liquidação por STATUS + valorPagoEfetivo robusto.
// STATUS_LIQUIDADO = mesmo conjunto que SETTLED_TITLE_STATUSES acima (mantido verbatim
// do helper p/ o mirror ser fiel). valor_recebido=0 + saldo cheio nos liquidados (#396)
// → o fallback de valorPagoEfetivo cai em valor_documento (face) = recuperação correta.
const STATUS_LIQUIDADO = ['RECEBIDO', 'LIQUIDADO', 'PAGO'];
function statusLiquidado(status: string | null | undefined): boolean {
  return !!status && STATUS_LIQUIDADO.includes(status);
}
function valorPagoEfetivo(t: { valor_recebido: number; valor_documento: number; saldo: number }): number {
  if (t.valor_recebido > 0) return t.valor_recebido;
  const liq = t.valor_documento - t.saldo;
  if (liq > 0) return liq;
  return t.valor_documento;
}
const COBERTURA_MIN_EMPRESA = 0.4;
const MIN_LIQUIDADOS_COM_DATA = 5;
// Gate de confiança do prazo (PMR/PMP) pela cobertura de baixa derivada (espelho de
// aging-helpers.ts). Abaixo de COBERTURA_MIN_EMPRESA → null ("—", amostra não-representativa).
function prazoComGate(
  valor: number | null | undefined,
  cobertura: number | null | undefined,
  min = COBERTURA_MIN_EMPRESA,
): number | null {
  return (cobertura ?? 0) >= min && valor != null ? Number(valor) : null;
}
// Espelho de aging-helpers.ts (Fase 3 B2): dias_cobertura do caixa operacional projetado.
function diasCoberturaProjetado(
  saldoCc: number,
  saidasHorizonte: number,
  horizonWeeks: number,
): number | null {
  if (saldoCc <= 0) return 0;
  const saidaDiaria = saidasHorizonte / Math.max(1, horizonWeeks * 7);
  return saidaDiaria > 0.01 ? saldoCc / saidaDiaria : null;
}

const FAIXAS: Faixa[] = ['a_vencer', '1-30', '31-60', '61-90', '+90'];

const LAG_MAX: Record<Faixa, number> = {
  'a_vencer': 45, '1-30': 60, '31-60': 90, '61-90': 120, '+90': 365,
};

const CURVA_DEFAULT: Record<Faixa, { taxa_recebimento: number; lag_dias: number }> = {
  'a_vencer': { taxa_recebimento: 0.98, lag_dias: 5 },
  '1-30':     { taxa_recebimento: 0.95, lag_dias: 20 },
  '31-60':    { taxa_recebimento: 0.90, lag_dias: 40 },
  '61-90':    { taxa_recebimento: 0.80, lag_dias: 70 },
  '+90':      { taxa_recebimento: 0.50, lag_dias: 150 },
};

type DadosBase = {
  crs: CR[];
  cps: CP[];
  saldo_cc: number;
  // Não-null quando alguma conta entrou com saldo datado (./saldo-contas.ts) — vai para o snapshot.
  saldo_cc_motivo: string | null;
  // O mesmo saldo datado, em partes, para marcar os alertas que partem dele.
  saldo_cc_parcial: SaldoInicialParcial | null;
  // null = sem fonte (nem manual recente nem estoque de giro com custo no Omie) — nunca 0.
  estoque_valor: number | null;
  estoque_data_ref: string | null;
  estoque_fonte: 'manual' | 'omie' | null;
  // false ⇒ estoque_valor é subtotal (cobertura de custo < 95%): serve à NCG, não ao PME.
  estoque_cobertura_ok: boolean;
  // null = DRE sem os 12 meses fechados (ou zerado) → PME null, motivo em motivos_confianca.
  cmv_ttm: number | null;
  eventos_rec: EventoRecorrente[];
  eventos_ev: EventoEventual[];
  curvas_aging: Record<Faixa, CurvaFaixa>;
  // PMR/PMP + cobertura da baixa derivada (a linha de v_capital_giro_prazos da empresa, lida pela
  // RPC fin_capital_giro_prazos_empresa — cópia da view travada por md5 e igualdade, A6).
  // Fonte ÚNICA do prazo (mesma do card client-side getCapitalDeGiro) → consistência.
  prazos: { pmr: number | null; pmp: number | null; pmr_cobertura: number | null; pmp_cobertura: number | null } | null;
  config: Config;
  // v2.7: o mapa curado por empresa + código (`fin_categoria_fluxo_mapping`), só as linhas de folha e
  // tributos — a fonte de `folha_30d` e `tributos_a_pagar` na NCG (./ncg-folha-tributos.ts).
  mapa_fluxo_ncg: LinhaMapa[];
  company: Company;
  // Canal de degradação HONESTA: motivos das leituras que falharam mas NÃO derrubam o
  // cálculo (hoje só `prazos`, que já virava null e mostrava "—" sem dizer por quê).
  // Leitura cujo valor não pode virar zero LANÇA e nunca chega aqui. Domínio fechado
  // (fonte + código), nunca texto livre do servidor — a resposta vai ao cliente.
  motivos_confianca: string[];
  // v2.12: contagem dos 'PAGTO PARCIAL' resolvidos pela foto do Omie × deixados fora (./pagto-parcial.ts).
  pagto_parcial: { cr: ResumoPagtoParcial; cp: ResumoPagtoParcial };
};

/** Teto da leitura do mapa de fluxo: a página cheia é tratada como truncada (cap de 1000 do PostgREST). */
const MAPA_FLUXO_TETO = 1000;

async function carregarDados(
  supabase: SupabaseClient,
  company: Company,
  tempos?: Tempos,
): Promise<DadosBase> {
  // CR/CP paginados (anti-truncamento, ver o import de fetchAllParticionadoUuid); o resto cabe
  // em <1000 e vai em Promise.all. Tudo em paralelo. O build segue o contrato do helper: faixa
  // por `.gte/.lt`, cursor por `.gt`, `.order('id')` ascendente e `.limit` — o helper LANÇA se
  // uma linha voltar fora da faixa, então esquecer um filtro não duplica título em silêncio.
  // `.order().limit()` no PRÓPRIO `let q =` (gate single-shot-truncado lê a expressão inicial);
  // filtro encadeado depois do `limit` só acrescenta parâmetro na URL — a semântica é a mesma.
  // Teto de 12 requisições em voo para CR + CP JUNTAS (não por tabela): o cron dispara os 3
  // cenários da empresa no mesmo minuto. Era 8 na v1.7 (zero 500/503 medido); 12 na v1.9 porque a
  // latência é por RODADA (~0,5 s, medido) e cada página segura o pool do PostgREST por ~2 ms.
  // `count: 'exact'` em cada página: o helper encerra a faixa quando o servidor prova que não há
  // nada além (rows === count no mesmo statement), sem a página vazia — 64 → 48 requisições na colacor.
  const limitador = criarLimitador(12);
  const [crsData, cpsData, baixaCrData, [ccRes, recRes, evRes, configRes, estoqueRes, dreRes, mapaRes, prazosRes, estoqueOmieRes]] = await Promise.all([
    medir(tempos, 'cr', fetchAllParticionadoUuid<Record<string, unknown>>((faixa, cursor, limite) => {
      // @ts-expect-error - fin_contas_receber may not be in generated supabase types yet
      let q = supabase.from('fin_contas_receber').select('id, saldo, valor_documento, valor_recebido, data_emissao, data_vencimento, data_recebimento, status_titulo, omie_codigo_cliente, omie_codigo_lancamento, nome_cliente, categoria_codigo', { count: 'exact' })
        .eq('company', company).neq('status_titulo', 'CANCELADO')
        .order('id', { ascending: true }).limit(limite);
      if (faixa.de !== null) q = q.gte('id', faixa.de);
      if (faixa.ate !== null) q = q.lt('id', faixa.ate);
      if (cursor !== null) q = q.gt('id', cursor);
      return q;
    }, (linha) => linha.id, 'fin_contas_receber', { limitador })),
    medir(tempos, 'cp', fetchAllParticionadoUuid<Record<string, unknown>>((faixa, cursor, limite) => {
      // @ts-expect-error - fin_contas_pagar may not be in generated supabase types yet
      let q = supabase.from('fin_contas_pagar').select('id, saldo, valor_documento, valor_pago, data_emissao, data_vencimento, data_pagamento, status_titulo, categoria_codigo, omie_codigo_lancamento', { count: 'exact' })
        .eq('company', company).neq('status_titulo', 'CANCELADO')
        .order('id', { ascending: true }).limit(limite);
      if (faixa.de !== null) q = q.gte('id', faixa.de);
      if (faixa.ate !== null) q = q.lt('id', faixa.ate);
      if (cursor !== null) q = q.gt('id', cursor);
      return q;
    }, (linha) => linha.id, 'fin_contas_pagar', { limitador })),
    // Fase 3: baixa REAL derivada (v_titulo_baixas, tipo CR) p/ calibrar o TIMING do
    // aging. UMA leitura via RPC (jsonb, fora do cap de 1000): paginar a view reavaliava-a
    // inteira a cada página e estourou o statement_timeout na colacor (ver _shared/baixas-cr.ts).
    // Usado SÓ na calibração, PMR/PMP/dias_cobertura do engine ficam intactos.
    medir(tempos, 'baixas', carregarBaixasCr(supabase, company)),
    medir(tempos, 'demais', Promise.all([
      // @ts-expect-error - fin_contas_correntes may not be in generated supabase types yet
      supabase.from('fin_contas_correntes').select('saldo_atual, saldo_data')
        .eq('company', company).eq('ativo', true),
      // @ts-expect-error - fin_eventos_recorrentes not in generated supabase types yet (A1 table)
      supabase.from('fin_eventos_recorrentes').select('id, descricao, valor, tipo, categoria_dre, is_folha, dia_do_mes, inicio, fim')
        .eq('company', company).eq('ativo', true),
      // @ts-expect-error - fin_eventos_eventuais not in generated supabase types yet (A1 table)
      supabase.from('fin_eventos_eventuais').select('id, descricao, valor, tipo, categoria_dre, data_prevista, status')
        .eq('company', company).in('status', ['previsto', 'confirmado']),
      // @ts-expect-error - fin_config_cashflow not in generated supabase types yet (A1 table)
      supabase.from('fin_config_cashflow').select('overrides_cenario, thresholds, adiantamento_categorias_codigos')
        .eq('company', company).maybeSingle(),
      // Só inventário MANUAL e não-futuro conta como override (uma foto 'omie_estimado' salva
      // pelo diálogo é a regra antiga, com imobilizado). A validade (45d) é do resolverEstoque.
      // @ts-expect-error - fin_estoque_valor (Onda 1) não está nos types gerados
      supabase.from('fin_estoque_valor').select('valor, data_ref')
        .eq('company', company).eq('fonte', 'manual').lte('data_ref', hojeSP())
        .order('data_ref', { ascending: false }).limit(1).maybeSingle(),
      // @ts-expect-error - fin_dre_snapshots não está nos types gerados
      supabase.from('fin_dre_snapshots').select('cmv, ano, mes')
        .eq('company', company).eq('regime', 'competencia'),
      // v2.7: fonte de folha/tributos da NCG = mapa curado por empresa + código (o mesmo do DFC). O mapa
      // INTEIRO da empresa (todas as linhas): código ausente é o que acusa mapa incompleto. 26/11: 40–125
      // linhas por empresa; truncamento no cap de 1000 do PostgREST LANÇA abaixo.
      supabase.from('fin_categoria_fluxo_mapping').select('omie_codigo, fluxo_linha')
        .eq('company', company).order('omie_codigo', { ascending: true }).limit(MAPA_FLUXO_TETO),
      // Fase 3 (B): PMR/PMP + cobertura da baixa derivada — a linha de v_capital_giro_prazos
      // desta empresa, via RPC com o filtro de empresa dentro do CTE (a view varria
      // fin_movimentacoes inteira 2× por chamada; ver ./prazos-empresa.ts).
      medir(tempos, 'prazos', supabase.rpc('fin_capital_giro_prazos_empresa', { p_company: company })),
      // Estoque de GIRO do Omie (inventory_position × cmc, classe por tipo SPED + família).
      medir(tempos, 'estoque_giro', supabase.rpc('fin_estoque_giro_valor', { p_company: company }).maybeSingle()),
    ])),
  ]);

  // ── Contrato das leituras single-shot: erro ≠ ausente ≠ zero ─────────────────────────
  // `exigirLeitura` LANÇA no erro de transporte e devolve `data` intacto quando não há
  // erro — então o `?? []`/`?? 0` de cada linha continua valendo, mas agora só para o
  // caso legítimo (sem linha), nunca para "não consegui ler". A decisão de LANÇAR (em vez
  // de degradar) é por consumidor: saldo, eventos, estoque e CMV entram em somas que
  // viram o saldo inicial das 13 semanas e o NCG — não há "—" possível, o número sairia
  // errado e persistido (o cron grava snapshot + alertas). Ver money-path §7.

  // Saldo em conta: é o saldo INICIAL de todas as semanas e a base de dias_cobertura e
  // saldo_tesouraria. Zero fabricado aqui dispara alerta de caixa negativo falso.
  // `exigirLinhas` (não `exigirLeitura`): aqui a lista VAZIA também é fabricação — o
  // `reduce` devolve 0 tanto para "nenhuma conta cadastrada" quanto para "as contas somam
  // zero", e os dois disparam o mesmo alerta. Só linha existente prova saldo. Medido em
  // prod (2026-07-28): as 3 empresas têm conta ativa (colacor 14, colacor_sc 9, oben 14),
  // então nenhuma operação legítima depende do ramo vazio.
  // Conta sem saldo do extrato LANÇA (o `Number(c.saldo_atual ?? 0)` a somava como zero) e conta
  // com saldo VELHO entra datada, com motivo em `motivos_confianca` — ver ./saldo-contas.ts.
  // Medido em 2026-10-26: 40 contas ativas, 0 nulas, todas com saldo_data de hoje.
  const saldoInicial = saldoInicialDasContas(exigirLinhas(ccRes, 'fin_contas_correntes') as ContaComSaldo[], referenciaFrescorSaldo(new Date()));
  const saldo_cc = saldoInicial.saldo;

  // Estoque: entra no ACO da NCG e no PME. Antes, sem LINHA em fin_estoque_valor (nunca
  // escrita em prod) virava 0 → PME 0d e NCG sem estoque nas 3 empresas. Agora: manual
  // recente > estoque de giro do Omie > null + motivo. Falha de leitura continua LANÇANDO.
  const estoqueRow = exigirLeitura(estoqueRes, 'fin_estoque_valor') as { valor?: number | null; data_ref?: string } | null;
  const estoqueOmie = exigirLeitura(estoqueOmieRes, 'fin_estoque_giro_valor') as EstoqueOmie;
  const estoque = resolverEstoque(
    estoqueRow?.valor != null && estoqueRow.data_ref ? { valor: Number(estoqueRow.valor), data_ref: estoqueRow.data_ref } : null,
    estoqueOmie ? {
      valor_giro: estoqueOmie.valor_giro == null ? null : Number(estoqueOmie.valor_giro),
      skus_giro: Number(estoqueOmie.skus_giro),
      cobertura_pct: estoqueOmie.cobertura_pct == null ? null : Number(estoqueOmie.cobertura_pct),
      valor_sem_classificacao: estoqueOmie.valor_sem_classificacao == null ? null : Number(estoqueOmie.valor_sem_classificacao),
    } : null,
    hojeSP(),
  );

  // CMV TTM: os 12 meses FECHADOS de DRE competência (mês de SP), todos exigidos.
  const cmv = cmvTtmFechado(
    (exigirLeitura(dreRes, 'fin_dre_snapshots') ?? []) as Array<{ cmv?: number | null; ano: number; mes: number }>,
    hojeSP(),
  );

  // Config: já lançava, mas a mensagem afirmava "aplique o seed" mesmo quando a causa era
  // RLS/timeout — diagnóstico errado colado num erro real. Agora o erro fala por si.
  const configRow = exigirLeitura(configRes, 'fin_config_cashflow');
  if (!configRow) {
    throw new Error(`Config ausente pra ${company}. Aplique seed em fin_config_cashflow.`);
  }

  const crsBrutos: CR[] = (crsData as Array<Record<string, unknown>>).map((c) => ({
    id: c.id as string,
    saldo: Number(c.saldo ?? 0),
    valor_documento: Number(c.valor_documento ?? 0),
    valor_recebido: Number(c.valor_recebido ?? 0),
    data_emissao: (c.data_emissao as string | null) ?? null,
    data_vencimento: (c.data_vencimento as string | null) ?? null,
    data_recebimento: (c.data_recebimento as string | null) ?? null,
    status_titulo: c.status_titulo as string,
    cliente_id: c.omie_codigo_cliente ? String(c.omie_codigo_cliente) : null,
    nome_cliente: (c.nome_cliente as string | null) ?? null,
    categoria_codigo: (c.categoria_codigo as string | null) ?? null,
    omie_codigo_lancamento: c.omie_codigo_lancamento != null ? Number(c.omie_codigo_lancamento) : null,
  }));

  // Fase 3: mapa da baixa derivada por omie_codigo_lancamento (CR), pra calibrar as
  // curvas de aging com o TIMING real do recebimento (não a coluna base sempre-NULL).
  const baixaCrPorCod = new Map<number, string>();
  for (const b of baixaCrData) baixaCrPorCod.set(b.omie_codigo_lancamento, b.data_baixa_final);

  const cpsBrutos: CP[] = (cpsData as Array<Record<string, unknown>>).map((c) => ({
    id: c.id as string,
    saldo: Number(c.saldo ?? 0),
    valor_documento: Number(c.valor_documento ?? 0),
    valor_documento_ausente: c.valor_documento == null,
    valor_pago: Number(c.valor_pago ?? 0),
    data_emissao: (c.data_emissao as string | null) ?? null,
    data_vencimento: (c.data_vencimento as string | null) ?? null,
    data_pagamento: (c.data_pagamento as string | null) ?? null,
    status_titulo: c.status_titulo as string,
    categoria_codigo: (c.categoria_codigo as string | null) ?? null,
    omie_codigo_lancamento: c.omie_codigo_lancamento != null ? Number(c.omie_codigo_lancamento) : null,
  }));

  // v2.12: 'PAGTO PARCIAL' — o saldo da linha é CHEIO (o Omie não manda o pago parcial). O aberto vem
  // da foto de resumo do Omie em fin_movimentacoes; sem foto atestada o título fica FORA e é contado.
  // Erro na leitura LANÇA (ver ./pagto-parcial.ts).
  const codigosParcial = [...codigosPagtoParcial(crsBrutos), ...codigosPagtoParcial(cpsBrutos)];
  const fotosParcial = codigosParcial.length > 0
    ? await carregarFotosPagtoParcial(supabase, company, codigosParcial)
    : [];
  const hojeParcial = hojeSP();
  const parcialCr = resolverPagtoParcial(crsBrutos, fotosParcial, 'CR', hojeParcial, 'valor_recebido');
  const parcialCp = resolverPagtoParcial(cpsBrutos, fotosParcial, 'CP', hojeParcial, 'valor_pago');
  const crs = parcialCr.titulos;
  const cps = parcialCp.titulos;
  const pagto_parcial = { cr: parcialCr.resumo, cp: parcialCp.resumo };

  // Telemetria de qualidade de dado (codex): se o Omie introduzir um status_titulo
  // novo, ele cai em 'unknown' e NÃO conta como aberto (fail-safe) — mas precisamos
  // SABER, senão um título aberto desconhecido somia silenciosamente do NCG/projeção.
  // Log com os valores distintos pra diagnóstico nos logs da edge.
  const statusDesconhecidos = new Map<string, number>();
  for (const s of [...crs.map((c) => c.status_titulo), ...cps.map((c) => c.status_titulo)]) {
    if (classifyTituloStatus(s) === 'unknown') {
      const k = s ?? '(null)';
      statusDesconhecidos.set(k, (statusDesconhecidos.get(k) ?? 0) + 1);
    }
  }
  if (statusDesconhecidos.size > 0) {
    const resumo = [...statusDesconhecidos.entries()].map(([k, n]) => `${k}=${n}`).join(', ');
    console.warn(`[Cashflow][${company}] status_titulo DESCONHECIDO (não conta como aberto): ${resumo}`);
  }

  const config = configRow as unknown as Config;
  // v2.7: o mapa de folha/tributos. Erro de leitura LANÇA (senão a composição sairia "não medida" por um
  // timeout, ou pior, folha zero medida nas empresas de folha centralizada); mapa vazio é legítimo e vira
  // fonte vazia → composição não medida (ncg-folha-tributos.ts).
  // Corpo que não é lista (HTTP 200 com `null`) também LANÇA — não vira "mapa vazio" (achado Codex v2.7).
  const mapaLinhas = exigirLeitura(mapaRes, 'fin_categoria_fluxo_mapping');
  if (!Array.isArray(mapaLinhas)) throw new Error('leitura crítica malformada: fin_categoria_fluxo_mapping (corpo não é lista)');
  if (mapaLinhas.length >= MAPA_FLUXO_TETO) throw new Error(`leitura crítica truncada: fin_categoria_fluxo_mapping (≥ ${MAPA_FLUXO_TETO} linhas)`);
  const mapa_fluxo_ncg = (mapaLinhas as Array<Record<string, unknown>>)
    .map((m) => ({ omie_codigo: String(m.omie_codigo), fluxo_linha: String(m.fluxo_linha) }));

  // Fase 3 (B): PMR/PMP + cobertura da baixa derivada. Degrada p/ null se a view não tiver
  // linha pra empresa → calcularIndicadores mostra "—" honesto. Esta leitura TOLERA o erro
  // (o "—" já é honesto), mas o motivo deixa de mentir: antes um erro de leitura era
  // logado como "sem linha", e a tela mostrava "—" indistinguível de empresa sem dado.
  const motivos_confianca: string[] = [
    ...(saldoInicial.motivo ? [saldoInicial.motivo] : []),
    ...estoque.motivos,
    ...(cmv.motivo ? [cmv.motivo] : []),
    ...[motivoPagtoParcial('CR', parcialCr.resumo), motivoPagtoParcial('CP', parcialCp.resumo)].filter((m): m is string => m != null),
  ];
  const prazosLeitura = lerPrazosEmpresa(prazosRes);
  const prazos = prazosLeitura.dados;
  if (prazosLeitura.motivo) {
    motivos_confianca.push(`${prazosLeitura.motivo} PMR/PMP/CCC ficam indisponíveis.`);
    console.error(`[Cashflow][${company}] ${prazosLeitura.motivo}`);
  } else if (!prazos) {
    console.warn(`[Cashflow][${company}] fin_capital_giro_prazos_empresa: existe=false → PMR/PMP/CCC = null`);
  }

  // Onda 2: curvas de cobrança por aging, calibradas POR EXPOSIÇÃO sobre todos os
  // títulos (não só liquidados — corrige o viés otimista). Uma vez por empresa.
  const hojeIso = hojeSP(); // o dia de SP (no servidor UTC, toISOString é amanhã das 21h BRT em diante)
  const curvas_aging = calibrarCurvas(
    crs.map((c) => ({
      valor_documento: c.valor_documento,
      valor_recebido: c.valor_recebido,
      saldo: c.saldo,
      data_vencimento: c.data_vencimento,
      // baixa derivada das movimentações (NÃO a coluna base data_recebimento, sempre NULL)
      data_baixa_derivada: c.omie_codigo_lancamento != null
        ? (baixaCrPorCod.get(c.omie_codigo_lancamento) ?? null)
        : null,
      status_titulo: c.status_titulo,
    })),
    hojeIso,
  );

  return {
    crs,
    cps,
    saldo_cc,
    saldo_cc_motivo: saldoInicial.motivo,
    saldo_cc_parcial: saldoInicial.parcial,
    estoque_valor: estoque.valor,
    estoque_data_ref: estoque.data_ref,
    estoque_fonte: estoque.fonte,
    estoque_cobertura_ok: estoque.cobertura_ok,
    cmv_ttm: cmv.valor,
    // Eventos: a falha aqui é a MAIS perigosa da função, porque erra para o lado otimista
    // — sem os recorrentes some a folha (de `folha_30d` e das saídas de todas as semanas)
    // e o caixa projetado sobe. Um "0 despesas" fabricado se parece com um mês bom.
    eventos_rec: (exigirLeitura(recRes, 'fin_eventos_recorrentes') ?? []) as unknown as EventoRecorrente[],
    eventos_ev: (exigirLeitura(evRes, 'fin_eventos_eventuais') ?? []) as unknown as EventoEventual[],
    curvas_aging,
    prazos,
    config,
    mapa_fluxo_ncg,
    company,
    motivos_confianca,
    pagto_parcial,
  };
}

type TaxasHistoricas = {
  atraso_medio_dias: number;
  inadimplencia_observada_pct: number;
  amostra_suficiente: boolean;
  qtd_titulos: number;
};

function calcularTaxasHistoricas(crs: CR[]): TaxasHistoricas {
  const agora = Date.now();
  const noventa = 90 * 24 * 60 * 60 * 1000;
  const cutoff = somarDias(hojeSP(), -12 * 30); // a borda da janela em dia de SP (data_vencimento é date)

  const recentes = crs.filter(c =>
    c.data_vencimento && c.data_vencimento >= cutoff
  );

  const liquidados = recentes.filter(c => c.data_recebimento && c.data_vencimento);
  let somaAtraso = 0;
  for (const c of liquidados) {
    const venc = new Date(c.data_vencimento!).getTime();
    const rec = new Date(c.data_recebimento!).getTime();
    somaAtraso += Math.max(0, (rec - venc) / (24 * 60 * 60 * 1000));
  }
  const atraso_medio_dias = liquidados.length > 0 ? somaAtraso / liquidados.length : 0;

  const vencidoLongo = recentes.filter(c =>
    c.data_vencimento &&
    c.saldo > 0 &&
    (agora - new Date(c.data_vencimento).getTime()) > noventa
  ).reduce((s, c) => s + c.saldo, 0);

  const faturamento12m = recentes.reduce((s, c) => s + c.valor_documento, 0);
  const inadimplencia_observada_pct = faturamento12m > 0
    ? (vencidoLongo / faturamento12m) * 100
    : 0;

  return {
    atraso_medio_dias,
    inadimplencia_observada_pct,
    amostra_suficiente: liquidados.length >= 30,
    qtd_titulos: liquidados.length,
  };
}

type PremissasAplicadas = {
  inadimplencia_pct: number;
  atraso_medio_dias: number;
  overrides_cenario: Record<string, unknown>;
  // Onda 2: curvas por faixa COM cenário aplicado (clamps) — driver do timing.
  curvas: Record<Faixa, CurvaFaixa>;
};

function aplicarCenario(
  taxas: TaxasHistoricas,
  cenario: Cenario,
  config: Config,
  curvasAging: Record<Faixa, CurvaFaixa>,
): PremissasAplicadas {
  // Onda 2: deltas do cenário aplicados a cada curva, com clamp (taxa∈[0,1], lag∈[0,LAG_MAX]).
  // No realista os deltas são 0 → curva calibrada pura.
  const deltas = cenario === 'realista'
    ? { recebimento_no_prazo_pct_delta: 0, inadimplencia_pct_delta: 0 }
    : config.overrides_cenario[cenario];
  const curvas = {} as Record<Faixa, CurvaFaixa>;
  for (const f of FAIXAS) {
    curvas[f] = aplicarCenarioCurva(curvasAging[f], f, deltas);
  }

  if (cenario === 'realista') {
    return {
      inadimplencia_pct: taxas.inadimplencia_observada_pct,
      atraso_medio_dias: taxas.atraso_medio_dias,
      overrides_cenario: {},
      curvas,
    };
  }

  const overrides = config.overrides_cenario[cenario];
  const inadAjustado = taxas.inadimplencia_observada_pct * (1 + overrides.inadimplencia_pct_delta / 100);
  const atrasoAjustado = taxas.atraso_medio_dias * (1 - overrides.recebimento_no_prazo_pct_delta / 100);

  return {
    inadimplencia_pct: Math.max(0, inadAjustado),
    atraso_medio_dias: Math.max(0, atrasoAjustado),
    overrides_cenario: overrides as Record<string, unknown>,
    curvas,
  };
}

type LinhaCashflow = {
  origem: 'cr_omie' | 'cp_omie' | 'evento_recorrente' | 'evento_eventual';
  desc: string;
  data: string;
  valor: number;
  id_origem: string;
  /** Linha do mapa de fluxo (v2.8): null = título sem categoria; 'nao_classificado' = fora do mapa. Só em cr_omie/cp_omie. */
  fluxo_linha?: string | null;
};

type Semana = {
  inicio: string;
  fim: string;
  saldo_inicial: number;
  entradas: LinhaCashflow[];
  saidas: LinhaCashflow[];
  total_entradas: number;
  total_saidas: number;
  saldo_final: number;
  /** v2.9: a folha está atestada nesta semana (./folha-cobertura.ts)? `false` = o saldo PODE não descontar a
   *  folha. Preenchido em calcularComDados, depois da NCG. */
  folha_coberta?: boolean;
};

function inicioSemanaUTC(isoDate: string): string {
  const d = new Date(isoDate + 'T00:00:00Z');
  const day = d.getUTCDay();
  const diff = day === 0 ? -6 : 1 - day;
  d.setUTCDate(d.getUTCDate() + diff);
  return d.toISOString().slice(0, 10);
}

function addDays(isoDate: string, days: number): string {
  const d = new Date(isoDate + 'T00:00:00Z');
  d.setUTCDate(d.getUTCDate() + Math.round(days)); // Math.round: lag_dias pode ser fracionário
  return d.toISOString().slice(0, 10);
}

// === Onda 2 — helpers de aging (espelho VERBATIM de aging-helpers.ts) ===
function daysBetween(a: string, b: string): number {
  return Math.round(
    (new Date(a + 'T00:00:00Z').getTime() - new Date(b + 'T00:00:00Z').getTime()) / 86400000,
  );
}

function faixaAging(diasAtraso: number): Faixa {
  if (diasAtraso <= 0) return 'a_vencer';
  if (diasAtraso <= 30) return '1-30';
  if (diasAtraso <= 60) return '31-60';
  if (diasAtraso <= 90) return '61-90';
  return '+90';
}

function mediaPonderada(itens: Array<{ valor: number; peso: number }>): number {
  const somaPeso = itens.reduce((s, i) => s + i.peso, 0);
  if (somaPeso <= 0) return 0;
  return itens.reduce((s, i) => s + i.valor * i.peso, 0) / somaPeso;
}

function mediana(xs: number[]): number {
  if (xs.length === 0) return 0;
  const s = [...xs].sort((a, b) => a - b);
  const mid = Math.floor(s.length / 2);
  return s.length % 2 ? s[mid] : (s[mid - 1] + s[mid]) / 2;
}

function calibrarCurvas(
  titulos: TituloHist[],
  hoje: string,
  minTitulos = 20,
  minVolume = 50000,
  minLiquidadosComData = MIN_LIQUIDADOS_COM_DATA,
  coberturaMinEmpresa = COBERTURA_MIN_EMPRESA,
): Record<Faixa, CurvaFaixa> {
  // Cobertura da empresa: fração dos liquidados-por-status que têm baixa derivada.
  let liqTotal = 0, liqComData = 0;
  for (const t of titulos) {
    if (statusLiquidado(t.status_titulo)) {
      liqTotal += 1;
      if (t.data_baixa_derivada) liqComData += 1;
    }
  }
  const coberturaEmpresa = liqTotal > 0 ? liqComData / liqTotal : 0;
  const empresaCalibravel = coberturaEmpresa >= coberturaMinEmpresa;

  const acc: Record<Faixa, {
    exposicao: number; pago: number; aberto: number; count: number; countLiqData: number;
    topValor: number; lags: Array<{ valor: number; peso: number }>; lagsRaw: number[];
  }> = Object.fromEntries(
    FAIXAS.map((f) => [f, { exposicao: 0, pago: 0, aberto: 0, count: 0, countLiqData: 0, topValor: 0, lags: [], lagsRaw: [] }]),
  ) as unknown as Record<Faixa, {
    exposicao: number; pago: number; aberto: number; count: number; countLiqData: number;
    topValor: number; lags: Array<{ valor: number; peso: number }>; lagsRaw: number[];
  }>;

  for (const t of titulos) {
    if (!t.data_vencimento) continue;
    const liquidado = statusLiquidado(t.status_titulo);
    const temData = !!t.data_baixa_derivada;
    if (liquidado && temData) {
      const faixa = faixaAging(daysBetween(t.data_baixa_derivada!, t.data_vencimento));
      const a = acc[faixa];
      const pago = valorPagoEfetivo(t);
      a.exposicao += t.valor_documento;
      a.count += 1;
      a.countLiqData += 1;
      a.topValor = Math.max(a.topValor, t.valor_documento);
      a.pago += pago;
      const lag = Math.max(0, daysBetween(t.data_baixa_derivada!, t.data_vencimento));
      a.lags.push({ valor: lag, peso: pago });
      a.lagsRaw.push(lag);
    } else if (!liquidado) {
      const faixa = faixaAging(daysBetween(hoje, t.data_vencimento));
      const a = acc[faixa];
      a.exposicao += t.valor_documento;
      a.count += 1;
      a.topValor = Math.max(a.topValor, t.valor_documento);
      a.aberto += t.saldo;
    }
    // liquidado && !temData → EXCLUÍDO (sabemos QUE pagou, não QUANDO)
  }

  const out = {} as Record<Faixa, CurvaFaixa>;
  for (const f of FAIXAS) {
    const a = acc[f];
    const volOk = a.exposicao >= minVolume;
    const countOk = a.count >= minTitulos;
    const concentracaoOk = a.exposicao > 0 ? (a.topValor / a.exposicao) <= 0.6 : false;
    const liqDataOk = a.countLiqData >= minLiquidadosComData && a.pago > 0;
    const confiavel = empresaCalibravel && countOk && volOk && concentracaoOk && liqDataOk;
    if (confiavel) {
      out[f] = {
        taxa_recebimento: Math.min(1, Math.max(0, a.exposicao > 0 ? a.pago / a.exposicao : 0)),
        lag_dias: mediaPonderada(a.lags),
        lag_mediana: mediana(a.lagsRaw),
        exposicao: a.exposicao, pago: a.pago, aberto: a.aberto,
        confianca: 'alta',
      };
    } else {
      out[f] = {
        taxa_recebimento: CURVA_DEFAULT[f].taxa_recebimento,
        lag_dias: CURVA_DEFAULT[f].lag_dias,
        lag_mediana: CURVA_DEFAULT[f].lag_dias,
        exposicao: a.exposicao, pago: a.pago, aberto: a.aberto,
        confianca: 'baixa',
      };
    }
  }
  return out;
}

function dataRecebimentoEsperada(input: {
  data_vencimento: string;
  hoje: string;
  faixa: Faixa;
  lag_dias_faixa: number;
  lag_residual_default?: number;
}): string {
  const residual = input.lag_residual_default ?? 15;
  if (input.faixa === 'a_vencer') {
    return addDays(input.data_vencimento, input.lag_dias_faixa);
  }
  const diasAtraso = daysBetween(input.hoje, input.data_vencimento);
  const lagRestante = input.lag_dias_faixa - diasAtraso;
  // Estimativa positiva = ainda dentro do lag esperado → usa ela.
  // Se já passou do lag esperado (≤0), usa residual pra não cair "hoje seco".
  return addDays(input.hoje, lagRestante > 0 ? lagRestante : residual);
}

function aplicarCenarioCurva(
  curva: CurvaFaixa,
  faixa: Faixa,
  deltas: { recebimento_no_prazo_pct_delta: number; inadimplencia_pct_delta: number },
): CurvaFaixa {
  const perda = 1 - curva.taxa_recebimento;
  const perdaNova = perda * (1 + deltas.inadimplencia_pct_delta / 100);
  const taxa = Math.min(1, Math.max(0, 1 - perdaNova));
  const lagBruto = curva.lag_dias * (1 - deltas.recebimento_no_prazo_pct_delta / 100);
  const lag = Math.min(LAG_MAX[faixa], Math.max(0, lagBruto));
  return { ...curva, taxa_recebimento: taxa, lag_dias: lag };
}

function inadimplenciaPonderada(
  crsAbertos: Array<{ saldo: number; faixa: Faixa }>,
  curvas: Record<Faixa, { taxa_recebimento: number }>,
): number {
  const itens = crsAbertos.map((c) => ({ valor: 1 - curvas[c.faixa].taxa_recebimento, peso: c.saldo }));
  return mediaPonderada(itens) * 100;
}

function prazoMedioPonderado(titulos: Array<{ dias: number; valor: number }>): number {
  return mediaPonderada(titulos.map((t) => ({ valor: t.dias, peso: t.valor })));
}


type ResultadoSemanas = {
  semanas: Semana[];
  apos_horizonte: number; // R$ esperado a entrar DEPOIS das 13 semanas (não vira caixa projetado)
  ar_impaired: number;    // R$ de perda esperada sobre o CR aberto ((1 − taxa) × saldo)
  // v2.4: CP aberto vencido antes da segunda corrente — fora de TODAS as semanas. Só medida: não
  // entra em saída nem em saldo até a conferência (decisão do founder, 14/11/2026). Ver cp-vencido.ts.
  cp_vencido_fora: CpVencidoForaProjecao | null;
};

function gerarSemanas(
  dados: DadosBase,
  premissas: PremissasAplicadas,
  horizon: number,
): ResultadoSemanas {
  // O dia de SP: com o UTC, domingo das 21h BRT em diante a semana corrente sumia do horizonte (a mesma classe
  // que a 20260927202603 consertou em fin_projecao_13_semanas, no SQL).
  const hoje = hojeSP();
  const semanaInicio = inicioSemanaUTC(hoje);
  const horizonFim = addDays(semanaInicio, horizon * 7); // exclusivo: 1º dia FORA do horizonte

  // === Onda 2: alocação de CR por curva de aging (uma vez, fora do loop de semanas) ===
  // Vencido reagenda pra frente (não some); recebimento esperado fora das 13s vai pra
  // ponte "após horizonte"; a parte não-recebível (1−taxa) acumula em ar_impaired.
  let apos_horizonte = 0;
  let ar_impaired = 0;
  const crPorSemana: LinhaCashflow[][] = Array.from({ length: horizon }, () => []);
  const linhaFluxo = criarResolverLinhaFluxo(dados.mapa_fluxo_ncg);
  for (const cr of dados.crs) {
    if (!cr.data_vencimento || cr.saldo <= 0) continue;
    if (!isOpenTitleStatus(cr.status_titulo)) continue;
    const diasAtraso = daysBetween(hoje, cr.data_vencimento);
    const faixa = faixaAging(diasAtraso);
    const curva = premissas.curvas[faixa];
    const valor = cr.saldo * curva.taxa_recebimento;
    ar_impaired += cr.saldo * (1 - curva.taxa_recebimento);
    const dataEsp = dataRecebimentoEsperada({
      data_vencimento: cr.data_vencimento,
      hoje,
      faixa,
      lag_dias_faixa: curva.lag_dias,
    });
    if (dataEsp < semanaInicio || dataEsp >= horizonFim) {
      apos_horizonte += valor;
      continue;
    }
    const idx = Math.floor(daysBetween(dataEsp, semanaInicio) / 7);
    if (idx < 0 || idx >= horizon) { apos_horizonte += valor; continue; }
    crPorSemana[idx].push({
      origem: 'cr_omie',
      desc: cr.nome_cliente || 'Cliente',
      data: dataEsp,
      valor,
      id_origem: cr.id,
      fluxo_linha: linhaFluxo(cr.categoria_codigo),
    });
  }

  const semanas: Semana[] = [];
  let saldoAtual = dados.saldo_cc;

  for (let i = 0; i < horizon; i++) {
    const inicio = addDays(semanaInicio, i * 7);
    const fim = addDays(inicio, 6);

    const entradas: LinhaCashflow[] = [...crPorSemana[i]];
    const saidas: LinhaCashflow[] = [];

    for (const cp of dados.cps) {
      if (!cp.data_vencimento || cp.saldo <= 0) continue;
      // P1 (codex): SÓ CP em aberto projeta saída. Sem isto, um título PAGO com
      // vencimento futuro entraria como saída fantasma — seu `saldo` é cheio porque
      // valor_pago=0 (#396). Simétrico ao filtro do loop de CR acima.
      if (!isOpenTitleStatus(cp.status_titulo)) continue;
      if (cp.data_vencimento < inicio || cp.data_vencimento > fim) continue;
      saidas.push({
        origem: 'cp_omie',
        desc: cp.categoria_codigo || 'Fornecedor',
        data: cp.data_vencimento,
        valor: cp.saldo,
        id_origem: cp.id,
        fluxo_linha: linhaFluxo(cp.categoria_codigo),
      });
    }

    for (const rec of dados.eventos_rec) {
      const ocorrencias = expandirRecorrenteDeno(rec, inicio, fim);
      for (const dataOc of ocorrencias) {
        const linha: LinhaCashflow = {
          origem: 'evento_recorrente',
          desc: rec.descricao,
          data: dataOc,
          valor: rec.valor,
          id_origem: rec.id,
        };
        if (rec.tipo === 'entrada') entradas.push(linha);
        else saidas.push(linha);
      }
    }

    for (const ev of dados.eventos_ev) {
      if (ev.data_prevista < inicio || ev.data_prevista > fim) continue;
      const linha: LinhaCashflow = {
        origem: 'evento_eventual',
        desc: ev.descricao,
        data: ev.data_prevista,
        valor: ev.valor,
        id_origem: ev.id,
      };
      if (ev.tipo === 'entrada') entradas.push(linha);
      else saidas.push(linha);
    }

    const total_entradas = entradas.reduce((s, l) => s + l.valor, 0);
    const total_saidas = saidas.reduce((s, l) => s + l.valor, 0);
    const saldo_final = saldoAtual + total_entradas - total_saidas;

    semanas.push({
      inicio, fim,
      saldo_inicial: saldoAtual,
      entradas, saidas,
      total_entradas, total_saidas,
      saldo_final,
    });

    saldoAtual = saldo_final;
  }

  // Com o MESMO `semanaInicio`/`hoje` do laço acima (complemento exato do filtro de CP). Só medida.
  const cp_vencido_fora = medirCpVencidoForaProjecao(dados.cps, semanaInicio, hoje, isOpenTitleStatus);

  return { semanas, apos_horizonte, ar_impaired, cp_vencido_fora };
}

type NCG = {
  // estoque null = sem fonte; o total então soma só o que existe e `parcial` diz isso
  // (antes o 0 fabricado deixava a NCG parcial com cara de completa — §5.4.8 da spec).
  aco: { cr_aberto: number; estoque: number | null; adiantamentos: number; total: number };
  pco: { cp_fornecedor: number; folha_30d: number; tributos_a_pagar: number; total: number };
  valor: number;
  parcial: boolean;
  /** A regra de cada parcela achou obrigação aberta (ou recorrente de folha)? `false` = fonte vazia. */
  fontes: { folha: boolean; tributos: boolean };
  /** v2.9: último dia em que a folha está atestada nas semanas (null = nenhum). Ver ./folha-cobertura.ts. */
  folha_coberta_ate: string | null;
  /**
   * v2.10: a cobertura chega ao fim da janela de 30 dias (`folha_30d` completa). `fontes.folha = true` atesta
   * que há folha na janela; isto atesta que ela está INTEIRA. A A4 lê os dois (o saldo_tesouraria desconta folha_30d).
   */
  folha_30d_coberta: boolean;
  /**
   * v2.11: parcelamento de impostos aberto, FORA do PCO e do total da NCG (dívida fiscal, não ciclo operacional).
   * Ver ./ncg-folha-tributos.ts. Vai ao snapshot em `passivo_parcelamento_tributario`.
   */
  parcelamento_tributario: { saldo: number; titulos: number; vencidos: number; ate_12m: number; medido: boolean };
  /** Motivos de confiança da composição (folha fora da janela, fonte vazia) — vão a `confianca_dados`. */
  motivos: string[];
  projecao_12m: Array<{ mes: string; valor: number }>;
};

function calcularNCG(dados: DadosBase, horizonteFim: string): NCG {
  const cr_aberto = dados.crs
    .filter(c => isOpenTitleStatus(c.status_titulo) && c.saldo > 0)
    .reduce((s, c) => s + c.saldo, 0);
  const adiantamentos = dados.cps
    .filter(c =>
      c.categoria_codigo &&
      dados.config.adiantamento_categorias_codigos.includes(c.categoria_codigo) &&
      isOpenNotOverdueTitleStatus(c.status_titulo) &&
      c.saldo > 0
    )
    .reduce((s, c) => s + c.saldo, 0);
  const aco = {
    cr_aberto,
    estoque: dados.estoque_valor,
    adiantamentos,
    total: cr_aberto + (dados.estoque_valor ?? 0) + adiantamentos, // null → `parcial` abaixo
  };

  // v2.7: cp_fornecedor / folha_30d / tributos_a_pagar vêm do mapa curado por empresa + código
  // (`fin_categoria_fluxo_mapping`) — regras, janela da folha e "fonte" em ./ncg-folha-tributos.ts.
  // Cada título aberto cai em UM balde; o que sai de cp_fornecedor entra em folha/tributos, então o
  // total da NCG só muda pelo recorrente de folha (max), como antes.
  const hoje = hojeSP();
  const { cp_fornecedor, folha_30d, tributos_a_pagar, parcelamento_tributario, fontes, motivos, folha_centralizada_fora, fim_janela_folha } = classificarPcoNcg({
    company: dados.company,
    hoje,
    cps: dados.cps,
    mapa: dados.mapa_fluxo_ncg,
    adiantamentoCodigos: dados.config.adiantamento_categorias_codigos,
    recorrentes: dados.eventos_rec,
    aberto: isOpenTitleStatus,
  });

  const pco = {
    cp_fornecedor,
    folha_30d,
    tributos_a_pagar,
    total: cp_fornecedor + folha_30d + tributos_a_pagar,
  };

  const valor = aco.total - pco.total;

  // Os rótulos partem do MÊS de SP (no servidor UTC, getMonth() da noite do último dia já é o seguinte).
  const [anoSp, mesSp] = hojeSP().split('-').map(Number);
  const projecao_12m: Array<{ mes: string; valor: number }> = [];
  for (let i = 0; i < 12; i++) {
    const idx = anoSp * 12 + (mesSp - 1) + i;
    projecao_12m.push({
      mes: `${Math.floor(idx / 12)}-${String((idx % 12) + 1).padStart(2, '0')}`,
      valor,
    });
  }

  const folha_coberta_ate = folhaCobertaAte({
    hoje,
    horizonteFim,
    fonteFolha: fontes.folha,
    centralizadaFora: folha_centralizada_fora,
    // Valor nulo segue nulo até a cobertura (ausente ≠ 0): o mês sai da referência.
    cps: dados.cps.map((c) => ({ ...c, valor_documento: c.valor_documento_ausente ? null : c.valor_documento })),
    mapa: dados.mapa_fluxo_ncg,
    adiantamentoCodigos: dados.config.adiantamento_categorias_codigos,
    recorrentes: dados.eventos_rec,
  });

  const folha_30d_coberta = semanaFolhaCoberta(fim_janela_folha, folha_coberta_ate);
  return { aco, pco, valor, parcial: dados.estoque_valor == null, fontes, folha_coberta_ate, folha_30d_coberta, parcelamento_tributario, motivos, projecao_12m };
}

type Indicadores = {
  // null quando não há base de saída projetada (Fase 3 B2) → alerta de cobertura pula.
  dias_cobertura: number | null;
  liquidez_operacional_liquida: number;
  saldo_tesouraria: number;
  inadimplencia_pct: number;
  concentracao_top5_clientes: Array<{ cliente: string; pct: number; valor: number }>;
  // null quando a cobertura de baixa derivada é baixa (< COBERTURA_MIN_EMPRESA) → "—".
  // PME: null sem estoque, sem os 12 meses fechados de CMV ou com custo < 95% (motivo em
  // confianca_dados) — antes era sempre number e o ausente saía 0d.
  prazo_medio_recebimento: number | null;
  prazo_medio_pagamento: number | null;
  prazo_medio_estoque: number | null;
  cash_conversion_cycle: number | null;
  // De onde veio o estoque do PME/NCG: o card mostra "Omie, agora" / "manual, dd/mm".
  estoque_valor: number | null;
  estoque_fonte: 'manual' | 'omie' | null;
  estoque_data_ref: string | null;
};

function calcularIndicadores(
  dados: DadosBase,
  ncg: NCG,
  saidasHorizonte: number,
  horizonWeeks: number,
  company?: string,
): Indicadores {
  const hoje = hojeSP();
  // Fase 3 (B2): dias_cobertura do CAIXA OPERACIONAL PROJETADO, não da coluna base
  // data_pagamento (sempre NULL → dava 999 "infinito" e desligava o alerta). Saída
  // diária = Σ total_saidas do horizonte / (horizon*7) = CP por vencimento + folha/
  // impostos (eventos) — operacional por construção, SEM transferência entre contas
  // próprias (que não entram em CP/eventos). saldo<=0 → 0 (crítico); saída ~0 → null
  // ("sem base de saída", não cobertura infinita); o alerta pula quando null. (codex)
  const dias_cobertura = diasCoberturaProjetado(dados.saldo_cc, saidasHorizonte, horizonWeeks);
  console.log(`[Cashflow][${company ?? '?'}] dias_cobertura=${dias_cobertura ?? 'null'} saidas_horizonte=${saidasHorizonte.toFixed(2)}`);

  // Estoque null: soma sem ele; `ncg.parcial` cobre os dois números (mesma variável de estoque).
  const liquidez_operacional_liquida = dados.saldo_cc + ncg.aco.cr_aberto + (ncg.aco.estoque ?? 0) - ncg.pco.total;
  const saldo_tesouraria = dados.saldo_cc - ncg.pco.folha_30d;

  // Fase 3 (B): PMR/PMP da baixa DERIVADA (view v_capital_giro_prazos), com gate de
  // cobertura — mesma fonte e mesmo gate do card client-side (getCapitalDeGiro). A
  // coluna base data_recebimento/data_pagamento é sempre NULL no LIST do Omie; usá-la
  // dava PMR=PMP=0d (mostrado em NcgDecomposicao). null = "—" (cobertura < 40%).
  const pmr = prazoComGate(dados.prazos?.pmr, dados.prazos?.pmr_cobertura);
  const pmp = prazoComGate(dados.prazos?.pmp, dados.prazos?.pmp_cobertura);

  // null (nunca 0) sem estoque, sem os 12 meses de CMV ou com custo incompleto — motivo em confianca_dados.
  const pme = calcularPme(dados.estoque_valor, dados.cmv_ttm, dados.estoque_cobertura_ok);
  // CCC só faz sentido com PMR, PMP E PME (sem um dos três, ciclo parcial engana).
  const ccc = (pmr !== null && pmp !== null && pme !== null) ? pmr + pme - pmp : null;

  // Onda 2: inadimplência = média ponderada por R$ de (1 − taxa_recebimento[faixa]) sobre
  // o CR aberto. Taxa de perda limpa — não mistura mais estoque (saldo >90) com fluxo (12m).
  const crsAbertos = dados.crs.filter(c =>
    isOpenTitleStatus(c.status_titulo) && c.saldo > 0 && c.data_vencimento,
  );
  const inadimplencia_pct = inadimplenciaPonderada(
    crsAbertos.map(c => ({ saldo: c.saldo, faixa: faixaAging(daysBetween(hoje, c.data_vencimento!)) })),
    dados.curvas_aging,
  );

  const porCliente = new Map<string, number>();
  for (const cr of dados.crs) {
    if (cr.saldo <= 0) continue;
    const key = cr.nome_cliente || cr.cliente_id || 'sem cliente';
    porCliente.set(key, (porCliente.get(key) ?? 0) + cr.saldo);
  }
  const totalAberto = ncg.aco.cr_aberto;
  const concentracao_top5_clientes = Array.from(porCliente.entries())
    .sort((a, b) => b[1] - a[1])
    .slice(0, 5)
    .map(([cliente, valor]) => ({
      cliente,
      valor,
      pct: totalAberto > 0 ? (valor / totalAberto) * 100 : 0,
    }));

  return {
    dias_cobertura,
    liquidez_operacional_liquida,
    saldo_tesouraria,
    inadimplencia_pct,
    concentracao_top5_clientes,
    prazo_medio_recebimento: pmr,
    prazo_medio_pagamento: pmp,
    prazo_medio_estoque: pme,
    cash_conversion_cycle: ccc,
    estoque_valor: dados.estoque_valor,
    estoque_fonte: dados.estoque_fonte,
    estoque_data_ref: dados.estoque_data_ref,
  };
}

type Alerta = {
  tipo: string;
  severidade: 'info' | 'aviso' | 'critico';
  mensagem: string;
  valor: number | null;
  threshold: number | null;
  contexto: Record<string, unknown>;
};

function avaliarAlertas(
  semanas: Semana[],
  ncg: NCG,
  indicadores: Indicadores,
  config: Config,
): Alerta[] {
  const alertas: Alerta[] = [];
  const t = config.thresholds;

  const semanaNeg = semanas.slice(0, t.caixa_negativo_semanas).findIndex(s => s.saldo_final < 0);
  if (semanaNeg >= 0) {
    const s = semanas[semanaNeg];
    alertas.push({
      tipo: 'caixa_negativo',
      severidade: 'critico',
      mensagem: `Caixa fica negativo em ${s.inicio} (semana ${semanaNeg + 1}): ${formatBRLSimple(s.saldo_final)}`,
      valor: s.saldo_final,
      threshold: 0,
      contexto: { semana: semanaNeg + 1, inicio: s.inicio },
    });
  } else {
    // v2.10: semana sem folha atestada sai com saldo otimista — "não fica negativo" ali não é prova.
    const descobertas = semanasDescobertasDaJanela(semanas, t.caixa_negativo_semanas);
    if (descobertas.length > 0) {
      alertas.push({
        tipo: 'caixa_nao_atestado',
        severidade: 'aviso',
        mensagem: `Caixa não atestado: ${descobertas.length} da(s) próxima(s) ${t.caixa_negativo_semanas} semana(s) sem a folha completa no Omie — a projeção não fica negativa, mas essas semanas saem sem a folha.`,
        valor: descobertas.length,
        threshold: 0,
        contexto: { semanas_descobertas: descobertas.length, primeira: descobertas[0].inicio, folha_coberta_ate: ncg.folha_coberta_ate },
      });
    }
  }

  // 2. NCG > Liquidez Operacional Líquida (déficit)
  if (ncg.valor > indicadores.liquidez_operacional_liquida) {
    const gap = ncg.valor - indicadores.liquidez_operacional_liquida;
    alertas.push({
      tipo: 'ncg_deficit',
      severidade: 'aviso',
      mensagem: `NCG ${formatBRLSimple(ncg.valor)} excede Liquidez Operacional Líquida ${formatBRLSimple(indicadores.liquidez_operacional_liquida)} em ${formatBRLSimple(gap)}. Risco de liquidez.`,
      valor: gap,
      threshold: 0,
      contexto: { ncg: ncg.valor, cgp: indicadores.liquidez_operacional_liquida },
    });
  }

  // dias_cobertura null = sem base de saída projetada → não dá pra avaliar (pula, não floda).
  if (indicadores.dias_cobertura !== null && indicadores.dias_cobertura < t.dias_cobertura_min) {
    alertas.push({
      tipo: 'cobertura_baixa',
      severidade: 'aviso',
      mensagem: `Caixa cobre só ${indicadores.dias_cobertura.toFixed(1)} dias de operação (mín: ${t.dias_cobertura_min})`,
      valor: indicadores.dias_cobertura,
      threshold: t.dias_cobertura_min,
      contexto: {},
    });
  }

  if (indicadores.inadimplencia_pct > t.inadimplencia_max_pct) {
    alertas.push({
      tipo: 'inadimplencia_alta',
      severidade: 'aviso',
      mensagem: `Inadimplência ${indicadores.inadimplencia_pct.toFixed(1)}% acima do limite de ${t.inadimplencia_max_pct}%`,
      valor: indicadores.inadimplencia_pct,
      threshold: t.inadimplencia_max_pct,
      contexto: {},
    });
  }

  const top1 = indicadores.concentracao_top5_clientes[0];
  if (top1 && top1.pct > t.concentracao_top1_max_pct) {
    alertas.push({
      tipo: 'concentracao_top1',
      severidade: 'info',
      mensagem: `Cliente "${top1.cliente}" representa ${top1.pct.toFixed(1)}% do CR aberto (limite: ${t.concentracao_top1_max_pct}%)`,
      valor: top1.pct,
      threshold: t.concentracao_top1_max_pct,
      contexto: { cliente: top1.cliente, valor: top1.valor },
    });
  }

  const s0 = semanas[0];
  if (s0 && s0.total_entradas > 0 && s0.total_saidas > s0.total_entradas * 2) {
    alertas.push({
      tipo: 'saida_spike',
      severidade: 'info',
      mensagem: `Próxima semana: saídas ${formatBRLSimple(s0.total_saidas)} vs entradas ${formatBRLSimple(s0.total_entradas)}`,
      valor: s0.total_saidas,
      threshold: s0.total_entradas * 2,
      contexto: { semana_inicio: s0.inicio },
    });
  }

  return alertas;
}

function formatBRLSimple(value: number): string {
  const sign = value < 0 ? '-' : '';
  const abs = Math.abs(value);
  const formatted = abs.toFixed(2).replace('.', ',').replace(/\B(?=(\d{3})+(?!\d))/g, '.');
  return `${sign}R$ ${formatted}`;
}

async function calcular(
  supabase: SupabaseClient,
  company: Company,
  cenario: Cenario,
  horizon: number,
  save: boolean,
  tempos?: Tempos,
) {
  const dados = await medir(tempos, 'dados', carregarDados(supabase, company, tempos));
  return calcularComDados(supabase, company, cenario, horizon, save, dados);
}

type ResultadoCenario = Awaited<ReturnType<typeof calcularComDados>>;

/**
 * D10 (plano v7): os cenários de UMA execução com UMA carga. Antes o cron disparava 3 chamadas por
 * empresa e cada uma relia tudo — inclusive o mapa de baixas (`fin_titulo_baixas_cr_mapa`, ~3,9 s e
 * spill de temp na colacor) que estourou o statement_timeout e derrubou o realista da colacor em
 * 2026-11-05. O cálculo e a gravação de cada cenário são os MESMOS de `calcular` (paridade provada
 * em `multi-cenario_test.ts`); `calcularComDados` não muta `dados`, então compartilhá-lo é seguro.
 *
 * Isolamento: a falha DO CÁLCULO OU DA GRAVAÇÃO de um cenário (INSERT recusado, alerta) não impede
 * os outros, e cada um abre o SEU registro em `acoes_execucoes` — a série de cobertura (3 empresas
 * × 3 cenários) continua contando um registro por combo. Mas duas falhas passam a ser
 * COMPARTILHADAS, o preço da carga única: a carga (preguiçosa, memoizada dentro do registro do 1º
 * cenário) que falha falha os três, onde antes uma das 3 cargas podia passar; e a invocação que
 * morre (wall-clock/CPU) leva os cenários que ainda não rodaram. Em troca, a carga pesada sai 1×
 * em vez de 3× concorrentes — a causa medida de 05/11. Sem retry. Qualquer falha → HTTP 500 com
 * o detalhe por cenário; `cenarios_ok` = cenários que terminaram inteiros (um snapshot gravado
 * cujo alerta falhou fica fora dela).
 */
async function calcularCenarios(
  supabase: SupabaseClient,
  company: Company,
  cenarios: Cenario[],
  horizon: number,
  save: boolean,
  auth: Parameters<typeof comRegistro>[2],
  tempos: Tempos,
): Promise<{ status: number; corpo: Record<string, unknown> }> {
  let carga: Promise<DadosBase> | null = null;
  const obterDados = () => (carga ??= medir(tempos, 'dados', carregarDados(supabase, company, tempos)));

  const resultados: Array<{ cenario: Cenario } & ResultadoCenario> = [];
  const falhas: Array<{ cenario: Cenario; error: string }> = [];
  for (const cen of cenarios) {
    const executar = async () => calcularComDados(supabase, company, cen, horizon, save, await obterDados());
    try {
      const r = save
        ? await comRegistro(
          supabase as unknown as DbRegistro,
          'fin_cashflow.snapshot_diario',
          auth,
          executar,
          (x) => ({ company, cenario: cen, horizon, alertas: x.alertas.length }),
        )
        : await executar();
      resultados.push({ cenario: cen, ...r });
    } catch (err) {
      falhas.push({ cenario: cen, error: String((err as Error).message ?? err) });
    }
  }

  if (falhas.length > 0) {
    return {
      status: 500,
      corpo: {
        error: `${falhas.length} de ${cenarios.length} cenário(s) falharam: ${falhas.map((f) => `${f.cenario}: ${f.error}`).join(' | ')}`,
        falhas,
        cenarios_ok: resultados.map((r) => r.cenario),
      },
    };
  }
  return { status: 200, corpo: { resultados } };
}

async function calcularComDados(
  supabase: SupabaseClient,
  company: Company,
  cenario: Cenario,
  horizon: number,
  save: boolean,
  dados: DadosBase,
) {
  const taxas = calcularTaxasHistoricas(dados.crs);
  const premissas = aplicarCenario(taxas, cenario, dados.config, dados.curvas_aging);
  const { semanas, apos_horizonte, ar_impaired, cp_vencido_fora } = gerarSemanas(dados, premissas, horizon);
  const ncg = calcularNCG(dados, semanas.length > 0 ? semanas[semanas.length - 1].fim : hojeSP());
  // v2.9: cobertura de folha por semana. Com a fonte da janela atestada, semana além da cobertura vira motivo
  // (sem fonte, o motivo da janela já está em ncg.motivos).
  for (const s of semanas) s.folha_coberta = semanaFolhaCoberta(s.fim, ncg.folha_coberta_ate);
  const semanasSemFolha = semanas.filter((s) => s.folha_coberta !== true).length;
  if (ncg.fontes.folha && semanasSemFolha > 0) {
    ncg.motivos.push(
      `${semanasSemFolha} de ${semanas.length} semana(s) sem folha atestada (${ncg.folha_coberta_ate == null ? 'nenhum mês com a folha completa no Omie, ou histórico curto para medir' : `folha completa até ${ncg.folha_coberta_ate}`}): o saldo dessas semanas pode não descontar a folha.`,
    );
  }
  // Fase 3 (B2): saída operacional projetada do horizonte → dias_cobertura.
  // v2.10: o burn sai SÓ das semanas com folha atestada (as descobertas saem sem a folha e esticavam a
  // cobertura — a A4 dimensiona a reserva por ela). Nenhuma coberta → todas, como antes (o motivo já avisa).
  const semanasBurn = semanasDoBurn(semanas);
  const saidasHorizonte = semanasBurn.reduce((s, w) => s + w.total_saidas, 0);
  const indicadores = calcularIndicadores(dados, ncg, saidasHorizonte, semanasBurn.length > 0 ? semanasBurn.length : horizon, company);
  // Saldo inicial datado → os alertas que partem dele carregam a marca (mensagem + contexto).
  const alertas = marcarAlertasDoSaldoDatado(avaliarAlertas(semanas, ncg, indicadores, dados.config), dados.saldo_cc_parcial);

  // Auditoria: premissas aplicadas (curvas c/ cenário) + curvas calibradas puras + ponte.
  const premissasSnapshot = {
    ...premissas,
    curvas_aging: dados.curvas_aging,
    apos_horizonte,
    ar_impaired,
    // Leitores do snapshot (Cockpit) não veem `ncg.parcial` da resposta: sem isto a NCG sem
    // estoque persistia com cara de completa. Snapshot sem a chave = completude desconhecida.
    ncg_parcial: ncg.parcial,
    estoque_fonte: dados.estoque_fonte,
    // Saldo inicial datado (conta cujo extrato falhou): o snapshot carrega a marca, não só a resposta.
    saldo_cc_parcial: dados.saldo_cc_motivo,
  };

  // ⚠️ ORDEM DELIBERADA: o SNAPSHOT grava ANTES dos alertas (invertido em 2026-07-28).
  // Não há transação cobrindo os dois — cada escrita é sua própria transação —, então a
  // ordem decide qual estado sobra quando a execução morre no meio. Com alertas primeiro,
  // uma falha no snapshot deixava alerta já DISMISSADO e snapshot AUSENTE, e o consumidor
  // "latest wins" (getProjecaoSnapshotsCockpit: order(snapshot_at desc).limit(1)) serve
  // silenciosamente o de ONTEM — estado que não se auto-corrige.
  //
  // ⚠️ Isto NÃO é atomicidade, e o residual não é benigno (challenge Codex xhigh): se a
  // execução morre no meio do bloco de alertas, uma condição NOVA posicionada depois da
  // falha fica ausente (falso negativo — inclusive caixa_negativo) e uma condição
  // RESOLVIDA continua ativa, porque o dismiss em massa roda no fim. A convergência no
  // ciclo seguinte pressupõe que haja um ciclo seguinte bem-sucedido e que 24h de atraso
  // seja tolerável — premissa que vale para alerta stale, não para alerta ausente. O que
  // esta ordem garante é só isto: o artefato AUTORITATIVO não é sacrificado pelo acessório.
  // Fechar de verdade exige reconciliar os alertas numa única transação (RPC pequena, sem
  // o payload do snapshot) — follow-up registrado, fora do escopo desta entrega.
  if (save) {
    await escritaCritica(
      'fin_projecao_snapshots.insert',
      // @ts-expect-error - fin_projecao_snapshots not in generated supabase types yet (A1 table)
      supabase.from('fin_projecao_snapshots').insert({
        company,
        cenario,
        horizon_weeks: horizon,
        dados: semanas as unknown as Record<string, unknown>,
        ncg: ncg.valor,
        liquidez_operacional_liquida: indicadores.liquidez_operacional_liquida,
        saldo_tesouraria: indicadores.saldo_tesouraria,
        dias_cobertura: indicadores.dias_cobertura,
        premissas: premissasSnapshot as unknown as Record<string, unknown>,
        // v2.2: série diária de estoque de giro em colunas DEDICADAS (migration 20261031210000) — o PME
        // por estoque MÉDIO dos 90 d (aba Ciclo) lê daqui. Ausente = null (nunca 0); cobertura_ok=false
        // marca subtotal. 1 writer: este cron. Não em `premissas` (jsonb multi-chave, sinal money-path).
        // Fora de faixa vira ausência ANTES do INSERT: o CHECK da tabela nunca derruba o snapshot.
        ...colunasSerieEstoque(dados),
        // v2.4: CP vencido fora da projeção em colunas DEDICADAS (db/2026-11-14-fin-projecao-snapshots-cp-vencido.sql), 1 writer:
        // este cron. Só medida — o `dados` (semanas) acima não muda. Exige a migration aplicada ANTES.
        ...colunasCpVencidoFora(cp_vencido_fora),
        // v2.5: composição da NCG (ACO/PCO) em 6 colunas DEDICADAS (db/2026-11-22-fin-projecao-snapshots-ncg-composicao.sql),
        // 1 writer: este cron. `ncg_cr_aberto` NULL = não medido; com ele presente, `ncg_estoque` NULL = NCG parcial. Exige a migration ANTES.
        // Sem categoria de adiantamento configurada o adiantamento não é segregado → NULL, não 0 medido.
        ...colunasComposicaoNcg(ncg, dados.config.adiantamento_categorias_codigos.length > 0),
        // v2.11: o parcelamento que saiu da NCG. NÃO-nulo também marca a metodologia nova (o fin-valor-engine
        // compara o ROIC incremental na mesma base); fora de faixa → null (o CHECK espelha).
        passivo_parcelamento_tributario: colunaParcelamento(ncg.parcelamento_tributario),
      }),
    );
  }

  // Persistência de alertas (codex): SÓ no cenário canônico 'realista' do snapshot
  // autoritativo (save). Antes a engine só INSERIA → alerta resolvido ficava preso
  // pra sempre (ex.: o ncg_deficit=0 do bug histórico de status). Agora:
  //   - condição persiste → ATUALIZA o ativo (valores frescos; corrige mensagem stale)
  //   - condição nova → INSERE
  //   - condição resolvida → DISMISSA
  // ⚠️ TIPOS_AVALIADOS escopa o dismiss SÓ aos tipos DESTA engine — a tabela
  // fin_alertas também guarda sync_*/data_health_* (watchdog/sentinela); dismissar
  // por exclusão sem esse escopo apagaria alertas de outros sistemas. Manter 1:1
  // com avaliarAlertas().
  if (save && cenario === 'realista') {
    const TIPOS_AVALIADOS = [
      'caixa_negativo', 'ncg_deficit', 'cobertura_baixa',
      'inadimplencia_alta', 'concentracao_top1', 'saida_spike', 'caixa_nao_atestado',
    ];
    const tiposAtivos = new Set(alertas.map((a) => a.tipo));
    const nowIso = new Date().toISOString();

    for (const a of alertas) {
      const { data: existente, error: erroBusca } = await supabase.from('fin_alertas')
        .select('id').eq('company', company).eq('tipo', a.tipo).is('dismissed_at', null).maybeSingle();
      // Esta LEITURA decide entre UPDATE e INSERT, então falhar calada não é leitura
      // degradada: `existente` vira null e o fluxo cai no ramo INSERT. NÃO nasce alerta
      // duplicado — `fin_alertas_unique_ativo` UNIQUE (company, tipo) WHERE dismissed_at
      // IS NULL existe em prod (conferido 2026-07-28) e recusa com 23505. O efeito real é
      // pior de perceber: o insert é rejeitado, o UPDATE que deveria ter acontecido não
      // acontece, e o alerta ativo fica com valor/mensagem STALE indefinidamente — dado
      // velho apresentado como fresco. Ausente ≠ "não consegui ler".
      if (erroBusca) {
        console.error('[fin-cashflow] fin_alertas.select FALHOU', {
          code: erroBusca.code ?? null,
          message: erroBusca.message ?? null,
          tipo: a.tipo,
        });
        throw new Error(
          `leitura crítica falhou: fin_alertas.select (SQLSTATE ${erroBusca.code ?? 'desconhecido'})`,
        );
      }
      if (existente) {
        await escritaCritica(
          'fin_alertas.update',
          supabase.from('fin_alertas').update({
            severidade: a.severidade, mensagem: a.mensagem,
            valor: a.valor, threshold: a.threshold, contexto: a.contexto,
          }).eq('id', (existente as { id: string }).id),
        );
      } else {
        await escritaCritica(
          'fin_alertas.insert',
          // @ts-expect-error - fin_alertas not in supabase types yet
          supabase.from('fin_alertas').insert({
            company, tipo: a.tipo, severidade: a.severidade, mensagem: a.mensagem,
            valor: a.valor, threshold: a.threshold, contexto: a.contexto,
          }),
        );
      }
    }

    const tiposParaDismiss = TIPOS_AVALIADOS.filter((t) => !tiposAtivos.has(t));
    if (tiposParaDismiss.length > 0) {
      await escritaCritica(
        'fin_alertas.dismiss',
        supabase.from('fin_alertas').update({ dismissed_at: nowIso })
          .eq('company', company).in('tipo', tiposParaDismiss).is('dismissed_at', null),
      );
    }
  }

  return {
    semanas,
    ncg,
    indicadores,
    alertas,
    premissas_aplicadas: premissas,
    // Onda 2: ponte de horizonte + curvas calibradas (pra UI mostrar timing + confiança)
    apos_horizonte,
    ar_impaired,
    curvas_aging: dados.curvas_aging,
    // v2.4: CP aberto vencido antes da segunda corrente, FORA da projeção (o painel avisa quando > 0).
    cp_vencido_fora_projecao: cp_vencido_fora,
    // v2.12: títulos 'PAGTO PARCIAL' — quantos entraram pelo aberto do Omie e quantos ficaram fora (contagens).
    pagto_parcial: dados.pagto_parcial,
    // Degradação honesta: leitura que falhou mas não derruba o cálculo entra aqui com o
    // motivo (fonte + código). Vazio = nenhuma degradação. O que NÃO pode virar zero
    // lança e não chega a este ponto — a resposta 200 nunca carrega número fabricado.
    // `saldo_inicial`: o motivo do saldo datado, à parte, para a tela das 13 semanas (que parte dele).
    confianca_dados: { motivos: [...dados.motivos_confianca, ...ncg.motivos], saldo_inicial: dados.saldo_cc_motivo },
    metadados: {
      cenario,
      horizon,
      amostra_taxas: { suficiente: taxas.amostra_suficiente, qtd_titulos: taxas.qtd_titulos },
    },
  };
}
