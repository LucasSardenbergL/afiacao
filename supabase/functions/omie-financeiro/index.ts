import { createClient, type SupabaseClient } from "npm:@supabase/supabase-js@2";
import { valorDocumentoTitulo } from "./mapear-titulo.ts";
import {
  type BancoTitulos,
  buscarExtratoSemTitulo,
  buscarTitulosCaixa,
  buscarTitulosCompetencia,
  buscarTitulosParaDobra,
  carregarBaixaMap,
  type ClienteRpcBaixas,
} from "./titulos-dre.ts";
import {
  carregarCaixaPorBaixa,
  CONTRATO_CAIXA_POR_BAIXA,
  decidirCaixaDoTitulo,
  novoResumoCaixaPorBaixa,
  type PlanoCaixa,
} from "./caixa-por-baixa.ts";
// Gate da SONDA, não da edge: o `validateCaller` do handler ACEITA `x-cron-secret`, mas exige o
// client Supabase — que só nasce depois do ponto onde a sonda tem de responder. Por isso ela vem
// antes, com gate próprio (ver versao.ts, lista GATE_PROPRIO do gate de contrato).
import { authorizeCronOrStaff } from "../_shared/auth.ts";
import { classificarSonda, EFEITO, erroSondaAmbigua, respostaSonda, VERSAO } from "./versao.ts";
import {
  aplicarPagoAtestado,
  carregarFotosPagtoParcial,
  codigosComFotoVencendo,
  codigosPagtoParcialSync,
  type LinhaSyncPagtoParcial,
  novoResumoPagtoParcial,
  type ResumoPagtoParcial,
  somarResumoPagtoParcial,
  STATUS_PAGTO_PARCIAL,
  type TipoTitulo,
} from "../_shared/pagto-parcial.ts";
import { fetchAllKeyset } from "../_shared/paginate.ts";
import {
  lerTitulo,
  type PaginaRefoto,
  REFOTO_APOS_DIAS,
  refotografarPagtoParcial,
  renovouFotoDoTitulo,
  type ResumoRefoto,
  rotacionar,
  SEM_TEMPO,
} from "./refoto-pagto-parcial.ts";
import { relerTitulos, validarPedidoReleitura } from "./releitura-titulos.ts";
import { MARCADOR_INCLUSAO_OK, type ResumoInclusao, varrerIncluidos } from "./inclusao-movimentos.ts";
import { hojeSP, paraDataOmie } from "../_shared/hoje-sp.ts";
import { mensagemDeErro } from "../_shared/erro-mensagem.ts";
import { somarMeses } from "../_shared/meses-sp.ts";
// Guards do total declarado pelo Omie (PISO, não verdade — docs/agent/sync.md):
// proximoTotalPaginas mantém o piso monotônico entre respostas (uma intermediária sem o
// campo NÃO encolhe o teto), avaliarPagina separa "fim real" de "página vazia antes do
// fim declarado" (fault transiente/rate-limit disfarçado) e validarTotalPaginas faz o
// fail-fast anti-runaway na declaração. money-path §9 / gate G4.
import {
  avaliarPagina,
  proximoTotalPaginas,
  validarTotalPaginas,
  desfechoVarreduraReversa,
  fingerprintPagina,
} from "../_shared/omie-paginacao.ts";
import { colunasResumo, type ColunasResumo, idOmie } from "./resumo-movimento.ts";
import {
  aplicarChaves,
  chavesDoMovimentoOmie,
  hashLegadoMovimento,
  identidadeSemDatas,
  type ItemChave,
  SensorColapso,
} from "./chave-movimento.ts";
import { colunasCmvHeuristica } from "./cmv-heuristica.ts";
import { type ClienteTrava, DreMesFechado, ehTravaMesFechado, lerTrava, recalcularMeses } from "./mes-fechado.ts";
import {
  type CmvGerencial, ContratoCmvGerencialInvalido, indisponivelPorFalha, interpretarCmvGerencial, motivoCmvGerencial,
} from "./cmv-gerencial.ts";
import { codigoDoErro, exigirLeitura, exigirLinhas } from "../_shared/leitura-critica.ts";
import { lerSaldosExtrato, mesesDoCorpo, planoDeLeitura } from "./conferencia-saldo.ts";
import { cicloDaInvocacao, elegivelParaAusencia, janelaAusencia, lerCicloIniciadoEm, podeMarcarAusencia } from "./ausencia-movimentos.ts";
import { type Candidata, confirmarAusencias, duvidaDoMovimento } from "./confirmar-ausencia.ts";
import { acumularComposicaoCmv, novaComposicaoCmv, valorComSinal } from "./sinal-natureza.ts";
import {
  acumularResumoExtrato,
  janelaDobra,
  janelaDobraDias,
  motivoExtratoPendente,
  novoResumoExtrato,
  temDobra,
  type TituloIdentidade,
  triarLancamento,
  valoresParaDobra,
} from "./extrato-dre.ts";
import { dozeMesesAntes, lerAnteriores, montarConferenciaImposto, motivoConferenciaImposto, periodoDaGuia, receitaDaBase } from "./conferencia-imposto.ts";
import {
  type Abertura,
  carregarAberturas,
  CODIGOS_PARCELA_EMPRESTIMO,
  novoResumoParcelasDivida,
  separarValorDoMes,
} from "./parcelas-divida.ts";
import { chamarOmieComPolitica, resfriamentoPendenteMs } from "./omie-chamada.ts";
import {
  decidirModoCR,
  type DepsIncrementalCR,
  type EstadoCR,
  executarIncrementalCR,
  falhaVarreduraEstrita,
  MARCADOR_FULL_INICIO,
  MARCADOR_FULL_OK,
  MARCADOR_INCREMENTAL_OK,
  PAGINA_PROVA,
  type TituloProva,
} from "./cr-incremental.ts";
import { type DepsReconciliacaoCP, executarReconciliacaoCP, MARCADOR_CP_FULL_INICIO } from "./cp-reconciliacao.ts";

// Extrai a LISTA de uma resposta do Omie exigindo que ela seja um ARRAY DE VERDADE.
// O `(result.x as T[] | undefined) || []` histórico é o mesmo furo do `data ?? []` do
// PostgREST (money-path §6/§9), só que na resposta do ERP: campo ausente/null num 200
// virava "página vazia" e, portanto, FIM — completando a lista com a cauda faltando
// (achado do challenge Codex). Só `[]` de verdade é fim; qualquer outra coisa é resposta
// malformada e LANÇA. Aceita aliases porque o Omie varia o nome do campo por endpoint.
function listaOmie<T>(result: OmieGenericResponse, campos: string[], rotulo: string): T[] {
  for (const campo of campos) {
    const valor = result[campo];
    if (Array.isArray(valor)) return valor as T[];
  }
  throw new Error(
    `${rotulo}: resposta sem array em nenhum de {${campos.join(", ")}} — malformada, não é lista vazia`,
  );
}

// Teto anti-runaway das listagens financeiras. CP/CR da colacor são as maiores (~292
// págs de 100 no CR); 2.000 dá >6× de folga e ainda barra um total lixo/gigante ANTES
// de girar a edge por minutos contra o Omie.
const MAX_PAGINAS_FIN = 2000;

// ═══════════════ VALIDAÇÃO DE PERÍODO DO DRE (anti-injeção) ═══════════════
// ⚠️ ESPELHO VERBATIM de src/lib/financeiro/dre-period.ts (testado em vitest).
// Fecha injeção PostgREST via ano/mes crus no .or() do calcularDRE + evita
// persistir DRE de período inválido. Editou aqui? Edite lá também.
class DrePeriodError extends Error {
  constructor(message: string) {
    super(message);
    this.name = "DrePeriodError";
  }
}

function asInteger(value: unknown, field: string): number {
  if (typeof value === "number") {
    if (!Number.isInteger(value)) {
      throw new DrePeriodError(`${field} deve ser inteiro (recebido: ${value})`);
    }
    return value;
  }
  if (typeof value === "string") {
    const t = value.trim();
    if (!/^\d+$/.test(t)) {
      throw new DrePeriodError(`${field} inválido (recebido: "${value}")`);
    }
    return Number(t);
  }
  throw new DrePeriodError(`${field} inválido (recebido: ${String(value)})`);
}

function validateAno(ano: unknown): number {
  const n = asInteger(ano, "ano");
  if (n < 2000 || n > 2100) {
    throw new DrePeriodError(`ano fora do intervalo 2000-2100 (recebido: ${n})`);
  }
  return n;
}

function validateMes(mes: unknown): number {
  const n = asInteger(mes, "mes");
  if (n < 1 || n > 12) {
    throw new DrePeriodError(`mes fora do intervalo 1-12 (recebido: ${n})`);
  }
  return n;
}

function resolveDrePeriod(input: {
  ano?: unknown;
  mes?: unknown;
  meses?: unknown;
  defaultAno: number;
  defaultMes: number;
}): { ano: number; meses: number[] } {
  const ano = input.ano == null ? input.defaultAno : validateAno(input.ano);
  let meses: number[];
  if (input.meses != null) {
    if (!Array.isArray(input.meses)) {
      throw new DrePeriodError("meses deve ser um array de inteiros");
    }
    if (input.meses.length === 0) {
      throw new DrePeriodError("meses não pode ser vazio");
    }
    meses = input.meses.map((m) => validateMes(m));
  } else if (input.mes != null) {
    meses = [validateMes(input.mes)];
  } else {
    meses = [input.defaultMes];
  }
  return { ano, meses };
}

// ═══════════════ VALIDAÇÃO DE EMPRESA (allow-list) ═══════════════
// ⚠️ ESPELHO VERBATIM de src/lib/financeiro/omie-request.ts (testado em vitest).
// Valida company/companies do body contra o allow-list (evita resultado vazio /
// chave-lixo silenciosa). Editou aqui? Edite lá também.
const ALLOWED_COMPANIES = ["oben", "colacor", "colacor_sc"] as const;

class OmieRequestError extends Error {
  constructor(message: string) {
    super(message);
    this.name = "OmieRequestError";
  }
}

function validateCompany(value: unknown, allowed: readonly string[]): string {
  if (typeof value === "string" && allowed.includes(value)) {
    return value;
  }
  throw new OmieRequestError(`company inválida (recebido: ${JSON.stringify(value)})`);
}

function resolveCompanies(input: {
  companies?: unknown;
  company?: unknown;
  allowed: readonly string[];
}): string[] {
  const { companies, company, allowed } = input;
  if (companies != null) {
    if (!Array.isArray(companies)) {
      throw new OmieRequestError("companies deve ser um array");
    }
    if (companies.length === 0) {
      throw new OmieRequestError("companies não pode ser vazio");
    }
    return companies.map((c) => validateCompany(c, allowed));
  }
  if (company != null) {
    return [validateCompany(company, allowed)];
  }
  return [...allowed];
}

// ═══════════════ GATE DE ACESSO FINANCEIRO ═══════════════
// ⚠️ ESPELHO VERBATIM de src/lib/financeiro/omie-request.ts (testado em vitest).
// Autoriza master (user_roles) OU gestor comercial (commercial_roles em
// GESTOR_COMMERCIAL_ROLES). Espelha o gate do fin-valor-cockpit. Editou aqui?
// Edite lá também.
const GESTOR_COMMERCIAL_ROLES = ["gerencial", "estrategico", "super_admin"] as const;

function hasFinanceiroAccess(input: {
  userRoles: ReadonlyArray<{ role?: string | null }> | null | undefined;
  commercialRoles: ReadonlyArray<{ commercial_role?: string | null }> | null | undefined;
}): boolean {
  const isMaster = (input.userRoles ?? []).some((r) => r?.role === "master");
  if (isMaster) return true;
  const gestor = new Set<string>(GESTOR_COMMERCIAL_ROLES);
  return (input.commercialRoles ?? []).some(
    (c) => c?.commercial_role != null && gestor.has(c.commercial_role),
  );
}

type OmieGenericResponse = Record<string, unknown> & { faultstring?: string };

interface OmieListResponse<T> {
  total_de_paginas?: number;
  nTotPaginas?: number;
  faultstring?: string;
  [key: string]: T[] | number | string | undefined;
}

interface OmieCategoria {
  codigo?: string;
  descricao?: string;
  tipo_categoria?: string;
  codigo_conta_pai?: string | null;
  nivel?: number;
  conta_totalizadora?: string;
  conta_inativa?: string;
}

interface OmieContaCorrente {
  nCodCC?: number;
  descricao?: string;
  cDescricao?: string;
  codigo_banco?: string;
  cNomeBanco?: string;
  banco?: string;
  codigo_agencia?: string;
  cAgencia?: string;
  agencia?: string;
  numero_conta_corrente?: string;
  cNumeroConta?: string;
  numero_conta?: string;
  tipo_conta_corrente?: string;
  tipo?: string;
  cTipo?: string;
  inativo?: string;
  cInativa?: string;
}

// Resposta de financas/extrato/ ListarExtrato — saldos no top-level.
interface OmieExtratoResponse {
  nSaldoAtual?: number;        // saldo realizado disponível hoje
  nSaldoDisponivel?: number;   // saldo disponível hoje (fallback)
}

interface OmieContaPagar {
  codigo_lancamento_omie?: number;
  nCodTitulo?: number;
  codigo_lancamento?: number;
  codigo_cliente_fornecedor_integracao?: string | null;
  codigo_cliente_fornecedor?: number;
  nome_cliente_fornecedor?: string;
  nome_fornecedor?: string;
  cnpj_cpf?: string;
  numero_documento?: string;
  cNumDocumento?: string;
  numero_documento_fiscal?: string | null;
  data_emissao?: string;
  dDtEmissao?: string;
  data_vencimento?: string;
  dDtVenc?: string;
  data_pagamento?: string;
  dDtPagamento?: string;
  data_previsao?: string;
  dDtPreworst?: string;
  valor_documento?: number;
  nValorTitulo?: number;
  valor_pago?: number;
  nValorPago?: number;
  // Sem `valor_desconto`/`valor_juros`/`valor_multa`: a API NÃO os envia neste endpoint (0
  // ocorrências na doc oficial). Declará-los aqui era o que dava ao `t.valor_desconto` a
  // aparência de leitura legítima. Ver o bloco do upsert e docs/historico/.
  status_titulo?: string;
  codigo_categoria?: string;
  cCodCateg?: string;
  descricao_categoria?: string;
  departamento?: string | null;
  centro_custo?: string | null;
  observacao?: string | null;
  nCodCC?: number | null;
  codigo_barras?: string | null;
  tipo_documento?: string | null;
  id_origem?: string | null;
  parcela?: number;
  total_parcelas?: number;
  baixa_obs?: string;
}

interface OmieContaReceber {
  codigo_lancamento_omie?: number;
  nCodTitulo?: number;
  codigo_lancamento?: number;
  codigo_cliente_fornecedor?: number;
  codigo_cliente_fornecedor_integracao?: string | null;
  nome_cliente_fornecedor?: string;
  nome_cliente?: string;
  cnpj_cpf?: string;
  numero_documento?: string;
  numero_documento_fiscal?: string | null;
  numero_pedido?: string | null;
  data_emissao?: string;
  dDtEmissao?: string;
  data_vencimento?: string;
  dDtVenc?: string;
  data_recebimento?: string;
  dDtPagamento?: string;
  data_previsao?: string;
  valor_documento?: number;
  nValorTitulo?: number;
  valor_recebido?: number;
  nValorPago?: number;
  // Sem `valor_desconto`/`valor_juros`/`valor_multa`: a API NÃO os envia neste endpoint (0
  // ocorrências na doc oficial). Declará-los aqui era o que dava ao `t.valor_desconto` a
  // aparência de leitura legítima. Ver o bloco do upsert e docs/historico/.
  status_titulo?: string;
  codigo_categoria?: string;
  cCodCateg?: string;
  descricao_categoria?: string;
  departamento?: string | null;
  centro_custo?: string | null;
  observacao?: string | null;
  nCodCC?: number | null;
  nCodVend?: number | null;
  tipo_documento?: string | null;
  id_origem?: string | null;
  parcela?: number;
  total_parcelas?: number;
}

interface OmieMovimentoDetalhes {
  nCodTitulo?: number;
  nCodCC?: number | null;
  cGrupo?: string;
  cNatureza?: string;
  cOrigem?: string;
  cStatus?: string;
  cNumDocFiscal?: string;
  cNumTitulo?: string;
  cNumOS?: string;
  cNumParcela?: string;
  cCodCateg?: string;
  dDtPagamento?: string;
  dDtRegistro?: string;
  dDtPrevisao?: string;
  dDtVenc?: string;
  dDtEmissao?: string;
  nValorTitulo?: number;
  cTipo?: string;
  nCodBaixa?: number;
  dDtCredito?: string;
}

interface OmieMovimentoResumo {
  nValPago?: number;
  nValLiquido?: number;
  nDesconto?: number;
  nJuros?: number;
  nMulta?: number;
  nValAberto?: number;
  cLiquidado?: string;
}

interface OmieMovimento {
  detalhes?: OmieMovimentoDetalhes;
  resumo?: OmieMovimentoResumo;
}

// O resumo (pago/líquido/desconto/juros/multa) vai em COLUNAS TIPADAS (ColunasResumo), não no
// jsonb: é sinal money-path (encargo efetivamente recebido — v_titulo_encargos_cr).
interface MovimentoRow extends ColunasResumo {
  company: Company;
  omie_ncodmov: string;
  omie_ncodcc: number | null;
  data_movimento: string;
  tipo: string;
  valor: number;
  descricao: string;
  categoria_codigo: string;
  categoria_descricao: string;
  conciliado: boolean;
  omie_codigo_lancamento: number | null;
  natureza: string | null;
  metadata: null; // antes {detalhes, resumo} bruto; o útil agora vai tipado (ColunasResumo)
  resumo_lido_em: string;
  updated_at: string;
  // Vista agora ⇒ não está ausente (db/2026-11-29-fin-movimentos-ausentes-omie.sql: a 2ª falta seguida arquiva e remove).
  ausente_omie_desde: null;
}

interface CategoriaDreMappingRow {
  omie_codigo: string;
  dre_linha: string;
  company: string;
}

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers":
    "authorization, x-client-info, apikey, content-type, x-supabase-client-platform, x-supabase-client-platform-version, x-supabase-client-runtime, x-supabase-client-runtime-version",
};

const OMIE_API_URL = "https://app.omie.com.br/api/v1";

async function setAuditOrigem(
  supabase: SupabaseClient,
  origem: 'omie_sync' | 'edge_fn' | 'cron',
): Promise<void> {
  // Wrapper RPC restrito ao namespace 'fin.'. Session-level (is_local=false)
  // permite que mutações subsequentes nesta conexão herdem o valor.
  await supabase.rpc('set_config', {
    parameter: 'fin.origem',
    value: origem,
    is_local: false,
  });
}

// Observability counters (reset per invocation)
let apiCallCount = 0;
let rateLimitHits = 0;
let globalStartTime = Date.now();
// 100s (não 130s): folga real antes do kill DURO de 150s da edge fn. Como o
// budget é checado no TOPO de cada página, um callOmie/upsert lento começando
// perto do teto pode overshootar os 150s e a plataforma mata a função
// mid-página → linha fin_sync_log órfã em 'running' (medido: mov p95 129s/max
// 131s raspava os 130s antigos). Todos os syncs que usam isto têm cursor de
// continuação + cron */10, então mais ciclos é trade aceitável por zero órfã.
const TIME_BUDGET_MS = 100_000;

function isTimeBudgetExhausted(): boolean {
  return Date.now() - globalStartTime >= TIME_BUDGET_MS;
}

function orcamentoRestanteMs(): number {
  return TIME_BUDGET_MS - (Date.now() - globalStartTime);
}

type Company = "oben" | "colacor" | "colacor_sc";

function getCredentials(company: Company) {
  switch (company) {
    case "oben":
      return {
        key: Deno.env.get("OMIE_OBEN_APP_KEY"),
        secret: Deno.env.get("OMIE_OBEN_APP_SECRET"),
      };
    case "colacor":
      return {
        key: Deno.env.get("OMIE_COLACOR_APP_KEY"),
        secret: Deno.env.get("OMIE_COLACOR_APP_SECRET"),
      };
    case "colacor_sc":
      return {
        key: Deno.env.get("OMIE_COLACOR_SC_APP_KEY"),
        secret: Deno.env.get("OMIE_COLACOR_SC_APP_SECRET"),
      };
  }
}

// ── Classificação de faults do Omie (decide política de retry) ──────────────
// ⚠️ ESPELHADO VERBATIM de src/lib/omie/omie-fault.ts (testado em vitest).
// Qualquer mudança aqui deve refletir lá e vice-versa.
type OmieFaultClass = 'rate_limit' | 'transient' | 'fatal';

function classifyOmieFault(faultstring: string | null | undefined): OmieFaultClass {
  const fs = faultstring ?? '';

  if (
    fs.includes('Já existe uma requisição desse método') ||
    fs.includes('Consumo redundante') ||
    fs.includes('consumo redundante') ||
    fs.includes('REDUNDANT')
  ) {
    return 'rate_limit';
  }

  // Transitório: instabilidade de infra do servidor do Omie. NÃO inclui o
  // "SOAP-ERROR" genérico (SOAP fault também cobre erro de contrato/cliente).
  if (
    fs.includes('Broken response') ||
    fs.includes('Application Server') ||
    fs.includes('ERROR_INTERNAL') ||
    fs.includes('Internal Server Error') ||
    fs.includes('Service Unavailable') ||
    fs.includes('Service Temporarily Unavailable')
  ) {
    return 'transient';
  }

  return 'fatal';
}

// Laço de tentativas (rede, 5xx, fault, resfriamento pós-vazia) em `omie-chamada.ts`, testado em Deno.
// Aqui ficam só as credenciais e o `fetch` cru.
const ultimaRespostaVaziaOmie = new Map<string, number>();

async function callOmie(
  company: Company,
  endpoint: string,
  call: string,
  params: Record<string, unknown>,
  opts: { cortarTentativaAposBudget?: boolean } = {},
): Promise<OmieGenericResponse | null> {
  const creds = getCredentials(company);
  if (!creds.key || !creds.secret)
    throw new Error(`Credenciais Omie (${company}) não configuradas`);

  const body = {
    call,
    app_key: creds.key,
    app_secret: creds.secret,
    param: [params],
  };

  return await chamarOmieComPolitica(company, `${company}:${endpoint}:${call}`, JSON.stringify(body), {
    // AbortSignal.timeout(30s): teto DURO por request. Sem ele, um fetch pendurado
    // deixaria a invocação viva ALÉM do TTL do lease (300s) → outra invocação roubaria
    // o lease e rodaria concorrente na mesma conta (o buraco que o lease fecha). Com o
    // teto, a invocação nunca passa de ~budget(100s)+30s << TTL. O TimeoutError cai no
    // catch de rede → tratado como transitório (retry). (Revisão Codex 2026-07-04.)
    enviar: (corpo) =>
      fetch(`${OMIE_API_URL}/${endpoint}`, {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: corpo,
        signal: AbortSignal.timeout(30_000),
      }),
    classificar: classifyOmieFault,
    dormir: (ms) => new Promise((r) => setTimeout(r, ms)),
    agora: () => Date.now(),
    orcamentoEsgotado: isTimeBudgetExhausted,
    orcamentoRestanteMs,
    log: (m) => console.log(m),
    aoChamar: () => { apiCallCount++; },
    aoRateLimit: () => { rateLimitHits++; },
    ultimaVazia: ultimaRespostaVaziaOmie,
    cortarTentativaAposBudget: opts.cortarTentativaAposBudget,
  });
}

// ═══════════════ SYNC CATEGORIAS ═══════════════
async function syncCategorias(
  db: SupabaseClient,
  company: Company
) {
  let pagina = 1;
  let totalPaginas = 1;
  let totalSynced = 0;

  while (pagina <= totalPaginas) {
    const result = await callOmie(
      company,
      "geral/categorias/",
      "ListarCategorias",
      { pagina, registros_por_pagina: 500 }
    );
    if (!result) throw new Error(`[Fin][${company}] Categorias p${pagina}: Omie sem resposta após retries — não é fim da lista`);

    // Piso MONOTÔNICO (nunca `|| 1` por resposta): uma intermediária sem o campo
    // encolheria o teto e o laço terminaria com o cadastro PARCIAL como se completo.
    totalPaginas = proximoTotalPaginas(totalPaginas, result.total_de_paginas as number | undefined, MAX_PAGINAS_FIN);
    const categorias = listaOmie<OmieCategoria>(result, ["categoria_cadastro"], `[Fin][${company}] Categorias p${pagina}`);

    // Página vazia ANTES do fim declarado = fault transiente disfarçado, não fim.
    const veredicto = avaliarPagina(categorias.length, pagina, totalPaginas);
    if (veredicto === "anomalia") {
      throw new Error(`[Fin][${company}] Categorias p${pagina}/${totalPaginas}: página vazia antes do fim declarado (anomalia Omie) — abortando sem completar parcial`);
    }
    if (veredicto === "fim") break;

    const rows = categorias.map((c) => ({
      company,
      omie_codigo: c.codigo,
      descricao: c.descricao,
      tipo: c.tipo_categoria === "R" ? "R" : c.tipo_categoria === "D" ? "D" : "T",
      conta_pai: c.codigo_conta_pai || null,
      nivel: c.nivel || 1,
      totalizadora: c.conta_totalizadora === "S",
      ativo: c.conta_inativa !== "S",
      updated_at: new Date().toISOString(),
    }));

    if (rows.length > 0) {
      const { error } = await db
        .from("fin_categorias")
        .upsert(rows, { onConflict: "company,omie_codigo" });
      // LANÇA: engolir o erro deixava a página fora do espelho e o sync terminava
      // 'complete' — categoria faltando reclassifica linha do DRE em silêncio.
      if (error) throw new Error(`[Fin][${company}] Erro categorias p${pagina}: ${error.message}`);
      totalSynced += rows.length;
    }

    console.log(`[Fin][${company}] Categorias p${pagina}/${totalPaginas}`);
    pagina++;
  }
  return { totalSynced };
}

// ═══════════════ SYNC CONTAS CORRENTES ═══════════════
async function syncContasCorrentes(
  db: SupabaseClient,
  company: Company
) {
  let pagina = 1;
  let totalPaginas = 1;
  let totalSynced = 0;

  while (pagina <= totalPaginas) {
    const result = await callOmie(
      company,
      "geral/contacorrente/",
      "ListarContasCorrentes",
      { pagina, registros_por_pagina: 50 }
    );
    if (!result) throw new Error(`[Fin][${company}] Contas correntes p${pagina}: Omie sem resposta após retries — não é fim da lista`);

    // Piso monotônico + guard de página vazia (ver syncCategorias).
    totalPaginas = proximoTotalPaginas(totalPaginas, result.nTotPaginas as number | undefined, MAX_PAGINAS_FIN);
    const contas = listaOmie<OmieContaCorrente>(
      result,
      ["ListarContasCorrentes", "conta_corrente_lista"],
      `[Fin][${company}] Contas correntes p${pagina}`,
    );

    const veredictoCC = avaliarPagina(contas.length, pagina, totalPaginas);
    if (veredictoCC === "anomalia") {
      throw new Error(`[Fin][${company}] Contas correntes p${pagina}/${totalPaginas}: página vazia antes do fim declarado (anomalia Omie) — abortando sem completar parcial`);
    }
    if (veredictoCC === "fim") break;

    // Saldo atual vem de financas/extrato/ (ListarExtrato), NÃO de geral/contacorrente/.
    // dPeriodoInicial/Final são obrigatórios (DD/MM/AAAA); pra saldo "hoje" usamos a data atual nos dois.
    // O dia de SP: no servidor UTC, getDate() das 21h BRT em diante é amanhã — o saldo pedido ao Omie e o
    // saldo_data gravado iam juntos para D+1 no sync noturno da tela.
    const hoje = hojeSP();
    const dataBR = paraDataOmie(hoje);

    for (const c of contas) {
      // Busca saldo real via ListarExtrato (cExibirApenasSaldo=S => só os saldos, sem movimentos).
      let saldoAtual: number | null = null;
      let saldoData: string | null = null;
      let saldoOk = false;
      try {
        const saldoResult = (await callOmie(
          company,
          "financas/extrato/",
          "ListarExtrato",
          {
            nCodCC: c.nCodCC,
            dPeriodoInicial: dataBR,
            dPeriodoFinal: dataBR,
            cExibirApenasSaldo: "S",
          }
        )) as OmieExtratoResponse | null;
        if (saldoResult && (saldoResult.nSaldoAtual != null || saldoResult.nSaldoDisponivel != null)) {
          saldoAtual = saldoResult.nSaldoAtual ?? saldoResult.nSaldoDisponivel ?? null;
          saldoData = hoje;
          saldoOk = true;
        }
      } catch (e) {
        // NÃO zera em falha: preserva o saldo anterior (não inclui saldo_atual no upsert).
        console.log(`[Fin][${company}] Saldo CC ${c.nCodCC} falhou, preservando saldo anterior: ${e}`);
      }

      const row: Record<string, unknown> = {
        company,
        omie_ncodcc: c.nCodCC,
        descricao: c.descricao || c.cDescricao,
        banco: c.codigo_banco || c.cNomeBanco || c.banco,
        agencia: c.codigo_agencia || c.cAgencia || c.agencia,
        numero_conta: c.numero_conta_corrente || c.cNumeroConta || c.numero_conta,
        tipo: c.tipo_conta_corrente || c.tipo || c.cTipo || "CC",
        ativo: c.inativo !== "S" && c.cInativa !== "S",
        updated_at: new Date().toISOString(),
      };
      // Só grava saldo quando o extrato respondeu; em falha, o upsert não mexe em saldo_atual/saldo_data.
      if (saldoOk) {
        row.saldo_atual = saldoAtual;
        row.saldo_data = saldoData;
      }

      const { error } = await db
        .from("fin_contas_correntes")
        .upsert(row, { onConflict: "company,omie_ncodcc" });
      // LANÇA: conta corrente que não grava deixa saldo stale alimentando caixa/NCG/
      // dias de cobertura — com o sync carimbando 'complete'.
      if (error) throw new Error(`[Fin][${company}] Erro CC ${c.nCodCC}: ${error.message}`);
      totalSynced++;
    }

    pagina++;
  }
  return { totalSynced };
}

// ═══════════════ SYNC CONTAS A PAGAR ═══════════════
// Valor pago dos 'PAGTO PARCIAL' da página (v1.24): o ListarContas* não manda o pago, e gravar 0 deixava o
// `saldo` gerado CHEIO. Resolve pela foto de `fin_movimentacoes` com a regra da A1 (_shared/pagto-parcial.ts)
// ANTES do upsert — o sync é o escritor único da coluna. Leitura das fotos que falha LANÇA (a página não é
// gravada e o cursor não avança): tratá-la como "sem foto" gravaria null em massa por um erro transitório.
async function atestarPagoDaPagina<T extends LinhaSyncPagtoParcial>(
  db: SupabaseClient,
  company: Company,
  rows: T[],
  tipo: TipoTitulo,
  campoPago: "valor_recebido" | "valor_pago",
): Promise<{ rows: T[]; resumo: ResumoPagtoParcial }> {
  const codigos = codigosPagtoParcialSync(rows);
  if (codigos.length === 0) return aplicarPagoAtestado(rows, [], tipo, hojeSP(), campoPago);
  const fotos = await carregarFotosPagtoParcial(db, company, codigos);
  const r = aplicarPagoAtestado(rows, fotos, tipo, hojeSP(), campoPago);
  if (r.resumo.nao_resolvidos > 0) {
    console.warn(`[Fin][${company}] ${tipo}: ${r.resumo.nao_resolvidos} de ${r.resumo.titulos} PAGTO PARCIAL sem aberto atestado — pago gravado null ${JSON.stringify(r.resumo.por_motivo)}`);
  }
  return r;
}

async function syncContasPagar(
  db: SupabaseClient,
  company: Company,
  filtroDataDe?: string,
  filtroDataAte?: string,
  maxPages = 500,
  startPage = 1
) {
  // Ver nota em syncContasReceber: 100 = limite real do Omie; paginação data-driven —
  // pagina até a página VAZIA (fim real), não confia no total_de_paginas sub-reportado.
  const PAGE_SIZE = 100;
  let pagina = startPage;
  let totalPaginas = 1;
  let totalSynced = 0;
  let pagesProcessed = 0;
  let reachedEnd = false;
  let lastFingerprint = "";
  const pagtoParcial = novoResumoPagtoParcial();

  while (pagesProcessed < maxPages && !isTimeBudgetExhausted()) {
    const result = await callOmie(
      company,
      "financas/contapagar/",
      "ListarContasPagar",
      { pagina, registros_por_pagina: PAGE_SIZE }
    );
    // `break` mudo era falha SEM sinal: o retorno saía normal (complete:false — não mentia
    // completude, mas também não gerava fin_sync_log='error' nem acordava o watchdog, e o
    // cursor era gravado como se a pausa fosse planejada). Estouro de BUDGET é pausa
    // legítima e resumível; retries esgotados por outro motivo é FALHA e lança (Codex).
    if (!result) {
      if (isTimeBudgetExhausted()) break;
      throw new Error(`[Fin][${company}] CP p${pagina}: Omie sem resposta após retries (fora do estouro de budget) — falha, não fim da lista`);
    }

    // Piso MONOTÔNICO do total declarado. Ele NÃO decide completude (o Omie sub-reporta
    // em listas grandes — ver a nota do syncContasReceber; a paginação segue data-driven
    // até a página vazia), mas serve de PISO para separar "fim real" de "página vazia no
    // meio" — que antes virava reachedEnd/complete e ZERAVA o cursor com a cauda faltando.
    totalPaginas = proximoTotalPaginas(totalPaginas, result.total_de_paginas as number | undefined, MAX_PAGINAS_FIN);
    const titulos = listaOmie<OmieContaPagar>(
      result,
      ["conta_pagar_cadastro", "titulosEncontrados"],
      `[Fin][${company}] CP p${pagina}`,
    );
    const veredictoCP = avaliarPagina(titulos.length, pagina, totalPaginas);
    if (veredictoCP === "anomalia") {
      // LANÇA: não grava cursor (writeCursor só roda no retorno normal) → o ciclo
      // seguinte retoma nesta página em vez de carimbar completo um retrato furado.
      throw new Error(`[Fin][${company}] CP p${pagina}: página vazia antes do piso declarado (${totalPaginas}) — anomalia Omie, não fim da lista`);
    }
    if (veredictoCP === "fim") { reachedEnd = true; break; } // página vazia no/além do piso = fim real
    const fp = fingerprintPagina(titulos.map((t) => (t as { codigo_lancamento_omie?: number }).codigo_lancamento_omie));
    // Página REPETIDA: SEMPRE anomalia, nunca fim. A 1ª versão deste fix usava o piso
    // declarado como discriminador ("no piso ou além = fim") — o challenge do Codex
    // derrubou: o piso é SUB-reportado, então "no/após o piso" não significa "no fim"
    // (piso 80 numa lista de 292: repetição na p100 completava e descartava 101–292).
    // O fingerprint agora é hash de TODOS os códigos (o antigo, `1ºcódigo:count`,
    // colidia em ":100" quando o 1º título não tinha código — e com always-throw uma
    // colisão travaria o sync).
    if (fp === lastFingerprint) {
      throw new Error(`[Fin][${company}] CP p${pagina}: página repetida (Omie não avançou; piso declarado ${totalPaginas}) — anomalia, não fim da lista`);
    }
    lastFingerprint = fp;

    const rows = titulos.map((t) => {
      const statusMap: Record<string, string> = {
        LIQUIDADO: "PAGO",
        CANCELADO: "CANCELADO",
        RECEBIDO: "PAGO",
      };

      let status = t.status_titulo || "ABERTO";
      if (statusMap[status]) status = statusMap[status];

      // Verifica vencido
      if (
        status === "ABERTO" &&
        t.data_vencimento &&
        new Date(t.data_vencimento.split("/").reverse().join("-")) <
          new Date()
      ) {
        status = "VENCIDO";
      }

      return {
        company,
        omie_codigo_lancamento:
          t.codigo_lancamento_omie || t.nCodTitulo || t.codigo_lancamento,
        omie_codigo_cliente_fornecedor:
          t.codigo_cliente_fornecedor_integracao
            ? null
            : t.codigo_cliente_fornecedor || null,
        nome_fornecedor: t.nome_cliente_fornecedor || t.nome_fornecedor || "",
        cnpj_cpf: (t.cnpj_cpf || "").replace(/\D/g, ""),
        numero_documento: t.numero_documento || t.cNumDocumento || "",
        numero_documento_fiscal: t.numero_documento_fiscal || null,
        data_emissao: parseOmieDate(t.data_emissao || t.dDtEmissao),
        data_vencimento: parseOmieDate(t.data_vencimento || t.dDtVenc),
        data_pagamento: parseOmieDate(t.data_pagamento || t.dDtPagamento),
        data_previsao: parseOmieDate(t.data_previsao || t.dDtPreworst),
        valor_documento: t.valor_documento || t.nValorTitulo || 0,
        valor_pago: t.valor_pago || t.nValorPago || 0,
        // Sem desconto/juros/multa AQUI, de propósito — AUSENTE ≠ ZERO. `ListarContasPagar` não
        // informa nada disso sobre o TÍTULO: na doc oficial (app.omie.com.br/api/v1/financas/
        // contapagar/, lida em 2026-09-08) os campos chamam-se `desconto`/`juros`/`multa` e vivem
        // na sub-tag `pagamento` — "Detalhes do pagamento (baixa)" —, e o nome `valor_desconto`
        // tem ZERO ocorrências na doc inteira. O `|| 0` daqui afirmava "não houve desconto" onde a
        // verdade é "este endpoint não diz": 0 em 60.607/60.607 títulos, com `valor_documento`
        // 100% preenchido na MESMA linha como controle positivo.
        // Por que OMITIR e não gravar `null`: o sync roda em ciclo. Escrever `null` explícito
        // tornaria esta função um writer DESTRUTIVO — apagaria, a cada volta, qualquer valor que
        // uma futura ingestão de baixas viesse a gravar nessas colunas. Omitir preserva no UPDATE.
        // ⚠️ Depende do `DROP DEFAULT` nas colunas: com `DEFAULT 0`, o INSERT de título NOVO
        // ressuscita o zero fabricado. Ver o bloco SQL em docs/historico/.
        status_titulo: status,
        categoria_codigo: t.codigo_categoria || t.cCodCateg || "",
        categoria_descricao: t.descricao_categoria || "",
        departamento: t.departamento || null,
        centro_custo: t.centro_custo || null,
        observacao: t.observacao || null,
        omie_ncodcc: t.nCodCC || null,
        codigo_barras: t.codigo_barras || null,
        tipo_documento: t.tipo_documento || null,
        id_origem: t.id_origem || null,
        metadata: {
          codigo_cliente_fornecedor_integracao:
            t.codigo_cliente_fornecedor_integracao,
          parcela: t.parcela,
          total_parcelas: t.total_parcelas,
          baixa_obs: t.baixa_obs,
        },
        updated_at: new Date().toISOString(),
      };
    });

    // Filter out rows with null primary key (prevents upsert failure)
    const atestado = await atestarPagoDaPagina(db, company, rows.filter((r) => r.omie_codigo_lancamento != null), "CP", "valor_pago");
    somarResumoPagtoParcial(pagtoParcial, atestado.resumo);
    const validRows = atestado.rows;
    const skipped = rows.length - validRows.length;
    if (skipped > 0) console.log(`[Fin][${company}] CP p${pagina}: ${skipped} títulos sem código, ignorados`);

    if (validRows.length > 0) {
      const { error } = await db
        .from("fin_contas_pagar")
        .upsert(validRows, { onConflict: "company,omie_codigo_lancamento" });
      // LANÇA: a página não gravada sumia do espelho enquanto o cursor AVANÇAVA por
      // cima dela — buraco permanente de CP em DPO/NCG/projeção, com 'complete'.
      if (error) throw new Error(`[Fin][${company}] Erro CP p${pagina}: ${error.message}`);
      totalSynced += validRows.length;
    }

    console.log(`[Fin][${company}] CP p${pagina}/${totalPaginas} (+${validRows.length})`);
    pagina++;
    pagesProcessed++;
  }

  const timedOut = isTimeBudgetExhausted();
  if (timedOut) console.log(`[Fin][${company}] CP stopped: time budget exhausted`);
  return {
    totalSynced,
    complete: reachedEnd,
    nextPage: reachedEnd ? null : pagina,
    timedOut,
    pagto_parcial: pagtoParcial,
  };
}

// ═══════════════ SYNC CONTAS A RECEBER ═══════════════
// `filtros` vai DIRETO ao `ListarContasReceber` (o full manda nenhum; o incremental manda o conjunto aberto
// ou a janela de alteração). `estrito` é o modo do incremental: os códigos vistos alimentam a reconciliação
// de exclusões, então qualquer coisa que torne o retrato incompleto LANÇA em vez de pausar — título sem
// código, budget/maxPages antes do fim real, contagem lida < declarada.
async function syncContasReceber(
  db: SupabaseClient,
  company: Company,
  filtroDataDe?: string,
  filtroDataAte?: string,
  maxPages = 500,
  startPage = 1,
  filtros: Record<string, string> = {},
  estrito?: { codigos: Set<number> },
  pagtoParcial: ResumoPagtoParcial = novoResumoPagtoParcial(),
) {
  // 100 = limite real do Omie p/ contareceber. O 500 antigo era IGNORADO pelo Omie
  // (retornava 100/pág) mas o total_de_paginas vinha sub-reportado p/ listas grandes →
  // a paginação parava cedo e perdia os títulos recentes (colacor: ~29k no Omie, só
  // ~12.8k sincronizados, faltando 3,5 anos de recebíveis). Paginação agora é data-driven:
  // pagina até a página VAZIA (fim real). Página parcial no meio NÃO trunca.
  const PAGE_SIZE = 100;
  let pagina = startPage;
  let totalPaginas = 1;
  let totalSynced = 0;
  let pagesProcessed = 0;
  let reachedEnd = false;
  let lastFingerprint = "";
  let lidos = 0;
  let declarados: unknown;

  while (pagesProcessed < maxPages && !isTimeBudgetExhausted()) {
    const result = await callOmie(
      company,
      "financas/contareceber/",
      "ListarContasReceber",
      { pagina, registros_por_pagina: PAGE_SIZE, ...filtros }
    );
    // Ver CP: budget estourado = pausa resumível; retries esgotados = falha que LANÇA.
    if (!result) {
      if (isTimeBudgetExhausted()) break;
      throw new Error(`[Fin][${company}] CR p${pagina}: Omie sem resposta após retries (fora do estouro de budget) — falha, não fim da lista`);
    }
    // Estrito: a contagem é lida ANTES do veredito da página — 1ª vazia com contagem > 0 não é fim.
    if (estrito && pagina === startPage) declarados = result.total_de_registros;

    // Piso MONOTÔNICO (mesma regra do CP): o total sub-reportado segue NÃO decidindo
    // completude — só separa "fim real" de "vazia no meio" (fault/rate-limit).
    totalPaginas = proximoTotalPaginas(totalPaginas, result.total_de_paginas as number | undefined, MAX_PAGINAS_FIN);
    const titulos = listaOmie<OmieContaReceber>(
      result,
      ["conta_receber_cadastro", "titulosEncontrados"],
      `[Fin][${company}] CR p${pagina}`,
    );
    const veredictoCR = avaliarPagina(titulos.length, pagina, totalPaginas);
    if (veredictoCR === "anomalia") {
      // LANÇA (cursor preservado): completar aqui era o defeito mais caro do arquivo —
      // CR alimenta DSO/PMR, aging, NCG e a projeção de 13 semanas.
      throw new Error(`[Fin][${company}] CR p${pagina}: página vazia antes do piso declarado (${totalPaginas}) — anomalia Omie, não fim da lista`);
    }
    if (veredictoCR === "fim") { reachedEnd = true; break; } // página vazia no/além do piso = fim real
    // Guard anti-loop: se o Omie repetir a mesma página (em vez de vazia além do fim),
    // pararíamos só no maxPages e o cursor resumiria pra sempre. Fingerprint = 1º código
    // + count; página repetida = fim (anômalo, logado).
    const fp = fingerprintPagina(titulos.map((t) => (t as { codigo_lancamento_omie?: number }).codigo_lancamento_omie));
    // Mesmo tratamento do CP (ver comentário lá): repetição SEMPRE lança — o piso
    // sub-reportado não autoriza EOF, e aqui o truncamento silencioso seria da carteira
    // de recebíveis (DSO, aging, projeção).
    if (fp === lastFingerprint) {
      throw new Error(`[Fin][${company}] CR p${pagina}: página repetida (Omie não avançou; piso declarado ${totalPaginas}) — anomalia, não fim da lista`);
    }
    lastFingerprint = fp;

    const rows = titulos.map((t) => {
      let status = t.status_titulo || "ABERTO";
      if (status === "LIQUIDADO") status = "RECEBIDO";
      if (
        status === "ABERTO" &&
        t.data_vencimento &&
        new Date(t.data_vencimento.split("/").reverse().join("-")) <
          new Date()
      ) {
        status = "VENCIDO";
      }

      return {
        company,
        omie_codigo_lancamento:
          t.codigo_lancamento_omie || t.nCodTitulo || t.codigo_lancamento,
        omie_codigo_cliente: t.codigo_cliente_fornecedor || null,
        nome_cliente: t.nome_cliente_fornecedor || t.nome_cliente || "",
        cnpj_cpf: (t.cnpj_cpf || "").replace(/\D/g, ""),
        numero_documento: t.numero_documento || "",
        numero_documento_fiscal: t.numero_documento_fiscal || null,
        numero_pedido: t.numero_pedido || null,
        data_emissao: parseOmieDate(t.data_emissao || t.dDtEmissao),
        data_vencimento: parseOmieDate(t.data_vencimento || t.dDtVenc),
        data_recebimento: parseOmieDate(t.data_recebimento || t.dDtPagamento),
        data_previsao: parseOmieDate(t.data_previsao),
        // Ausente ≠ zero: título sem valor legível NÃO é gravado como R$ 0 (some da trava de crédito).
        valor_documento: valorDocumentoTitulo(t),
        valor_recebido: t.valor_recebido || t.nValorPago || 0,
        // Idem, endpoint espelho (ver o bloco em syncContasPagar): em /financas/contareceber/ os
        // campos `desconto`/`juros`/`multa` pertencem à sub-tag `recebimento` ("Detalhes do
        // recebimento (baixa)"), ao lado de "Data da Baixa". No nível raiz do
        // `conta_receber_cadastro` os únicos `valor_*` são documento/pis/cofins/csll/ir/iss/inss.
        status_titulo: status,
        categoria_codigo: t.codigo_categoria || t.cCodCateg || "",
        categoria_descricao: t.descricao_categoria || "",
        departamento: t.departamento || null,
        centro_custo: t.centro_custo || null,
        observacao: t.observacao || null,
        omie_ncodcc: t.nCodCC || null,
        vendedor_id: t.nCodVend || null,
        tipo_documento: t.tipo_documento || null,
        id_origem: t.id_origem || null,
        metadata: {
          codigo_cliente_fornecedor_integracao:
            t.codigo_cliente_fornecedor_integracao,
          parcela: t.parcela,
          total_parcelas: t.total_parcelas,
        },
        updated_at: new Date().toISOString(),
      };
    });

    const comCodigo = rows.filter((r) => r.omie_codigo_lancamento != null);
    const atestado = await atestarPagoDaPagina(db, company, comCodigo.filter((r) => r.valor_documento != null), "CR", "valor_recebido");
    somarResumoPagtoParcial(pagtoParcial, atestado.resumo);
    const validRows = atestado.rows;
    const skipped = rows.length - comCodigo.length;
    const semValor = comCodigo.length - validRows.length;
    if (skipped > 0) console.log(`[Fin][${company}] CR p${pagina}: ${skipped} títulos sem código, ignorados`);
    if (semValor > 0) console.warn(`[Fin][${company}] CR p${pagina}: ${semValor} título(s) sem valor_documento legível — NÃO gravados como R$ 0`);
    if (estrito) {
      // Título sem valor no retrato que decide ausência: seria "não visto" → tratado como fantasma.
      if (semValor > 0) throw new Error(`[Fin][${company}] CR p${pagina}: ${semValor} título(s) sem valor_documento no modo estrito — retrato não serve para decidir ausência`);
      // Título ilegível no retrato que decide ausência: o real dele ficaria "não visto" (Codex, desenho).
      if (skipped > 0) throw new Error(`[Fin][${company}] CR p${pagina}: ${skipped} título(s) sem código no modo estrito — retrato não serve para reconciliar`);
      lidos += validRows.length;
    }

    if (validRows.length > 0) {
      const { error } = await db
        .from("fin_contas_receber")
        .upsert(validRows, { onConflict: "company,omie_codigo_lancamento" });
      // LANÇA (ver CP): recebível não gravado + cursor avançando = buraco permanente
      // em DSO/aging/projeção de caixa.
      if (error) throw new Error(`[Fin][${company}] Erro CR p${pagina}: ${error.message}`);
      totalSynced += validRows.length;
      // Só DEPOIS do upsert gravado: código "visto" é código que está no espelho com o retrato de agora.
      if (estrito) for (const r of validRows) estrito.codigos.add(Number(r.omie_codigo_lancamento));
    }

    console.log(`[Fin][${company}] CR p${pagina}/${totalPaginas} (+${validRows.length})`);
    pagina++;
    pagesProcessed++;
  }

  const timedOut = isTimeBudgetExhausted();
  if (timedOut) console.log(`[Fin][${company}] CR stopped: time budget exhausted`);
  if (estrito) {
    const falha = falhaVarreduraEstrita({ reachedEnd, lidos, declarados });
    if (falha) {
      throw new Error(`[Fin][${company}] CR estrito ${JSON.stringify(filtros)}: ${falha} (p${pagina}, ${timedOut ? "budget" : "laço"}, leu ${lidos} de ${String(declarados)} declarados) — incompleto não reconcilia`);
    }
  }
  return {
    totalSynced,
    complete: reachedEnd,
    nextPage: reachedEnd ? null : pagina,
    timedOut,
    paginas: pagesProcessed,
    pagto_parcial: pagtoParcial,
  };
}

// ═══════════════ CONTAS A RECEBER INCREMENTAL (plano v4, lote 15) ═══════════════
// Desenho e evidência: docs/superpowers/specs/2026-11-01-fin-cr-incremental-design.md. Por run e empresa:
//   A. conjunto ABERTO inteiro (refaz o status relativo ao dia de todo aberto);
//   B. alterados na janela [marca − 1 dia, hoje] (baixa, estorno, cancelamento, inclusão carimbam dAlt);
//   C1. fin_cr_marcar_ausentes: aberto do espelho fora de A ∪ B vira candidato (2 runs);
//   C2. prova por candidato: listagem de 1 página do cliente na janela de emissão, sem o código;
//   C3. fin_cr_excluir_confirmados: tombstone + DELETE só do que C2 provou.
// Qualquer falha em A/B/C LANÇA (fin_sync_log=error) e a marca d'água não avança.

// Liga as dependências REAIS da orquestração (cr-incremental.ts, testada com falsas).
// `pagtoParcial` acumula o atestado do pago (v1.24) das listagens A e B para o fin_sync_log do run.
function depsIncrementalCR(
  db: SupabaseClient,
  company: Company,
  t0: Date,
  pagtoParcial: ResumoPagtoParcial = novoResumoPagtoParcial(),
): DepsIncrementalCR {
  return {
    listarEstrito: async (filtros, codigos) => {
      const r = await syncContasReceber(db, company, undefined, undefined, MAX_PAGINAS_FIN, 1, filtros, { codigos }, pagtoParcial);
      return { paginas: r.paginas, totalSynced: r.totalSynced };
    },
    marcarAusentes: async (vistos) =>
      await db.rpc("fin_cr_marcar_ausentes", { p_company: company, p_vistos: vistos, p_inicio_run: t0.toISOString() }),
    listarProva: async (cliente, janela) => {
      const result = await callOmie(company, "financas/contareceber/", "ListarContasReceber", {
        pagina: 1,
        registros_por_pagina: PAGINA_PROVA,
        filtrar_cliente: cliente,
        filtrar_por_emissao_de: janela.de,
        filtrar_por_emissao_ate: janela.ate,
      });
      if (!result) throw new Error(`[Fin][${company}] CR prova cliente ${cliente}: Omie sem resposta após retries`);
      return {
        totalDePaginas: result.total_de_paginas,
        totalDeRegistros: result.total_de_registros,
        titulos: listaOmie<TituloProva>(result, ["conta_receber_cadastro", "titulosEncontrados"], `[Fin][${company}] CR prova cliente ${cliente}`),
      };
    },
    excluirConfirmados: async (confirmados) =>
      await db.rpc("fin_cr_excluir_confirmados", { p_company: company, p_confirmados: confirmados, p_inicio_run: t0.toISOString() }),
    gravarMarca: () => gravarMarcadorCR(db, company, MARCADOR_INCREMENTAL_OK, t0),
    orcamentoRestanteMs,
    agoraIso: () => new Date().toISOString(),
  };
}

// Liga as dependências REAIS da reconciliação de exclusões do CP (cp-reconciliacao.ts, testada com falsas).
function depsReconciliacaoCP(db: SupabaseClient, company: Company, inicio: Date): DepsReconciliacaoCP {
  return {
    marcarAusentes: async () =>
      await db.rpc("fin_cp_marcar_ausentes", { p_company: company, p_inicio_ciclo: inicio.toISOString() }),
    listarProva: async (fornecedor, janela) => {
      const result = await callOmie(company, "financas/contapagar/", "ListarContasPagar", {
        pagina: 1,
        registros_por_pagina: PAGINA_PROVA,
        filtrar_cliente: fornecedor,
        ...(janela ? { filtrar_por_emissao_de: janela.de, filtrar_por_emissao_ate: janela.ate } : {}),
      });
      if (!result) throw new Error(`[Fin][${company}] CP prova fornecedor ${fornecedor}: Omie sem resposta após retries`);
      return {
        totalDePaginas: result.total_de_paginas,
        totalDeRegistros: result.total_de_registros,
        titulos: listaOmie<TituloProva>(result, ["conta_pagar_cadastro", "titulosEncontrados"], `[Fin][${company}] CP prova fornecedor ${fornecedor}`),
      };
    },
    marcarConfirmados: async (confirmados) =>
      await db.rpc("fin_cp_marcar_excluidos_confirmados", { p_company: company, p_confirmados: confirmados, p_inicio_ciclo: inicio.toISOString() }),
    orcamentoRestanteMs,
    agoraIso: () => new Date().toISOString(),
  };
}

// Marcadores de cadência (`sync_state`, entity_type × account=empresa). Leitura: null = sem marcador;
// erro LANÇA (o caller decide: estado ilegível → full).
async function lerMarcadorCR(db: SupabaseClient, company: Company, marcador: string): Promise<Date | null> {
  const { data, error } = await db
    .from("sync_state")
    .select("last_sync_at")
    .eq("entity_type", marcador)
    .eq("account", company)
    .maybeSingle();
  if (error) throw new Error(`sync_state ${marcador}/${company}: ${error.message}`);
  const raw = (data as { last_sync_at?: string | null } | null)?.last_sync_at;
  if (!raw) return null;
  const d = new Date(raw);
  if (Number.isNaN(d.getTime())) throw new Error(`sync_state ${marcador}/${company}: last_sync_at ilegível (${raw})`);
  return d;
}

async function gravarMarcadorCR(db: SupabaseClient, company: Company, marcador: string, em: Date): Promise<void> {
  const { error } = await db.from("sync_state").upsert(
    { entity_type: marcador, account: company, status: "complete", last_sync_at: em.toISOString(), updated_at: new Date().toISOString() },
    { onConflict: "entity_type,account" },
  );
  if (error) throw new Error(`sync_state ${marcador}/${company}: ${error.message}`);
}

// Cursor do full de CR com erro que LANÇA (os leitores compartilhados de CP/movimentações engolem): um
// cursor pendente lido como "nenhum" faria o full recomeçar com início NOVO e, se a gravação também
// falhasse, a continuação velha publicaria esse início como full_ok sem ter lido as primeiras páginas.
async function lerCursorCR(db: SupabaseClient, company: Company): Promise<number | undefined> {
  return await lerCursorEstrito(db, company, "contas_receber");
}

async function lerCursorEstrito(db: SupabaseClient, company: Company, resource: "contas_receber" | "contas_pagar"): Promise<number | undefined> {
  const { data, error } = await db
    .from("fin_sync_cursor")
    .select("next_page")
    .eq("company", company)
    .eq("resource", resource)
    .maybeSingle();
  if (error) throw new Error(`fin_sync_cursor ${resource}/${company}: ${error.message}`);
  const np = (data as { next_page?: number | null } | null)?.next_page;
  return typeof np === "number" ? np : undefined;
}

async function gravarCursorCR(db: SupabaseClient, company: Company, r: { complete?: boolean; nextPage?: number | null }): Promise<void> {
  await gravarCursorEstrito(db, company, "contas_receber", r);
}

async function gravarCursorEstrito(
  db: SupabaseClient,
  company: Company,
  resource: "contas_receber" | "contas_pagar",
  r: { complete?: boolean; nextPage?: number | null },
): Promise<void> {
  const { error } = await db.from("fin_sync_cursor").upsert(
    { company, resource, next_page: r.complete ? null : (r.nextPage ?? null), backfill_desde: null, updated_at: new Date().toISOString() },
    { onConflict: "company,resource" },
  );
  if (error) throw new Error(`fin_sync_cursor ${resource}/${company}: ${error.message}`);
}

async function lerEstadoCR(db: SupabaseClient, company: Company): Promise<EstadoCR | null> {
  try {
    return {
      fullOkEm: await lerMarcadorCR(db, company, MARCADOR_FULL_OK),
      incrementalOkEm: await lerMarcadorCR(db, company, MARCADOR_INCREMENTAL_OK),
    };
  } catch (e) {
    console.error(`[Fin][${company}] CR estado ilegível → full: ${mensagemDeErro(e) ?? "erro sem mensagem"}`);
    return null;
  }
}

// ═══════════════ SYNC MOVIMENTAÇÕES FINANCEIRAS ═══════════════
function resolveMovementDate(detalhes: OmieMovimentoDetalhes) {
  return parseOmieDate(
    detalhes.dDtPagamento ||
      detalhes.dDtRegistro ||
      detalhes.dDtPrevisao ||
      detalhes.dDtVenc ||
      detalhes.dDtEmissao
  );
}

function resolveMovementType(detalhes: OmieMovimentoDetalhes) {
  const natureza = String(detalhes.cNatureza || "").toUpperCase();
  const grupo = String(detalhes.cGrupo || "").toUpperCase();

  if (
    natureza.startsWith("R") ||
    natureza.startsWith("E") ||
    grupo.includes("_REC") ||
    grupo.includes("RECEBER")
  ) {
    return "E";
  }

  return "S";
}

function resolveMovementDescription(detalhes: OmieMovimentoDetalhes) {
  const parts = [
    detalhes.cGrupo,
    detalhes.cNumDocFiscal || detalhes.cNumTitulo || detalhes.cNumOS,
    detalhes.cStatus,
  ].filter(Boolean);

  return parts.join(" · ") || "Movimentação financeira";
}

/**
 * Linhas gravadas ANTES da captura do nCodBaixa ficaram com chave = hash e omie_ncodbaixa NULL. Se o
 * Omie devolve a MESMA baixa (mesmo hash = mesmos ~22 campos) agora com id, a chave nova é -id e o
 * upsert inseriria uma 2ª linha. Aqui a linha legada é re-chaveada para (-id, id) antes do upsert.
 * Raro (66 baixas históricas sem id); qualquer erro LANÇA (melhor parar que dobrar caixa).
 */
async function rechavearLegadoSemId(
  db: SupabaseClient,
  company: Company,
  itens: ItemChave<MovimentoRow>[],
) {
  const porHash = new Map<string, number>();
  for (const i of itens) {
    const id = idOmie(i.nCodBaixaBruto);
    if (id !== null) porHash.set(i.hashLegado, id);
  }
  if (porHash.size === 0) return;
  const { data, error } = await db
    .from("fin_movimentacoes")
    // TEXTO: o hash legado tem até 63 bits e o número JSON arredonda acima de 2^53 — o lookup por String()
    // falhava, o legado ficava e o upsert inseria -id ao lado (dobra de caixa; Codex P1, v1.31).
    .select("omie_ncodmov_txt:omie_ncodmov::text")
    .eq("company", company)
    .is("omie_ncodbaixa", null)
    .in("omie_ncodmov", [...porHash.keys()])
    // UNIQUE(company, omie_ncodmov): no máximo 1 linha por hash ⇒ o teto é exato (≤ 100, a página).
    .limit(porHash.size);
  if (error) throw new Error(`[Fin][${company}] Mov: leitura de legado sem id falhou: ${error.message}`);
  for (const { omie_ncodmov_txt: omie_ncodmov } of (data ?? []) as { omie_ncodmov_txt: string }[]) {
    const id = porHash.get(omie_ncodmov);
    if (id === undefined) continue;
    const { error: eUp } = await db
      .from("fin_movimentacoes")
      .update({ omie_ncodmov: String(-id), omie_ncodbaixa: id })
      .eq("company", company)
      .eq("omie_ncodmov", String(omie_ncodmov))
      .is("omie_ncodbaixa", null);
    // 23505 = o `-id` JÁ existe ao lado do legado (par gravado antes da leitura em texto — 9 pares medidos em
    // 02/12/2026, mar–jun). Re-chavear colidiria em toda releitura: mantém o legado como antes e registra; a
    // reconciliação desses pares é decisão à parte, não um UPDATE às cegas (Codex 2ª rodada, P1 residual).
    if (eUp && (eUp as { code?: string }).code === "23505") {
      console.error(`[Fin][${company}] Mov: legado ${omie_ncodmov} e -${id} COEXISTEM (par duplicado) — legado mantido`);
      continue;
    }
    if (eUp) throw new Error(`[Fin][${company}] Mov: re-chavear legado ${omie_ncodmov}→-${id} falhou: ${eUp.message}`);
    console.log(`[Fin][${company}] Mov: legado sem id ${omie_ncodmov} re-chaveado para -${id}`);
  }
}

/** Linha do espelho de UM movimento do ListarMovimentos (null = sem data resolvível). Usada pelo incremental
 * e pela re-foto dirigida dos PAGTO PARCIAL (v1.26) — o mesmo formato e a mesma chave nos dois. */
function montarItemMovimento(company: Company, mov: OmieMovimento, agoraIso: string): ItemChave<MovimentoRow> | null {
  const detalhes = mov?.detalhes || {};
  const resumo = mov?.resumo || {};
  const dataMovimento = resolveMovementDate(detalhes);

  if (!dataMovimento) return null;

  const valorBase =
    resumo.nValPago ?? resumo.nValLiquido ?? detalhes.nValorTitulo ?? 0;
  const codigoLancamento = Number(detalhes.nCodTitulo || 0);
  // Chave provisória = hash legado; a final (-nCodBaixa quando há id) só é aplicada DEPOIS do
  // filtro de janela, sobre o que vai ser gravado (aplicarChaves, chave-movimento.ts).
  const hashLegado = hashLegadoMovimento(company, detalhes, resumo);

  const row: MovimentoRow = {
    company,
    omie_ncodmov: hashLegado,
    omie_ncodcc: detalhes.nCodCC || null,
    data_movimento: dataMovimento,
    tipo: resolveMovementType(detalhes),
    valor: Math.abs(Number(valorBase) || 0),
    descricao: resolveMovementDescription(detalhes),
    categoria_codigo: detalhes.cCodCateg || "",
    categoria_descricao: detalhes.cGrupo || "",
    conciliado: false,
    omie_codigo_lancamento: codigoLancamento > 0 ? codigoLancamento : null,
    natureza: detalhes.cOrigem || null,
    // metadata era {detalhes, resumo} = payload Omie BRUTO (85% da linha,
    // ~1KB) que NINGUÉM lê (todos os campos úteis já estão normalizados
    // acima). Peso morto que engordava o upsert por página. Null daqui pra
    // frente; sem backfill (~8MB nas ~8k linhas antigas é irrelevante).
    metadata: null,
    // Ausente = null (nunca `?? 0`): ver resumo-movimento.ts. `resumo_lido_em` separa
    // "o Omie não mandou" (colunas null, lido_em preenchido) de "linha nunca relida".
    ...colunasResumo(resumo, detalhes),
    resumo_lido_em: agoraIso,
    updated_at: agoraIso,
    ausente_omie_desde: null,
  };
  return { row, hashLegado, nCodBaixaBruto: detalhes.nCodBaixa };
}

/**
 * Grava itens de movimento no espelho: chave final + re-chave do legado + dedupe + upsert. Devolve as
 * linhas gravadas. O incremental e a re-foto dirigida (v1.26) passam por AQUI — um caminho de escrita só.
 */
async function gravarItensMovimento(
  db: SupabaseClient,
  company: Company,
  itens: ItemChave<MovimentoRow>[],
  sensorColapso: SensorColapso,
  rotulo: string,
  /** Recebe as linhas EFETIVAMENTE enviadas ao upsert (depois da deduplicação por chave). */
  gravadas?: MovimentoRow[],
): Promise<number> {
  // Chave final + sensor SÓ sobre o que será gravado. nCodBaixa presente e inválido LANÇA aqui
  // (antes do Map e do upsert: a página não grava, o cursor não avança).
  const filteredRows = aplicarChaves(itens, sensorColapso);
  // Linha LEGADA (hash, sem id) da MESMA baixa que agora chega com id: re-chaveia no lugar em vez
  // de inserir (-id, id) ao lado dela — senão o caixa dobra (Codex, revisão de código).
  await rechavearLegadoSemId(db, company, itens);

  const uniqueRows = Array.from(
    new Map(filteredRows.map((row) => [String(row.omie_ncodmov), row])).values()
  );
  if (uniqueRows.length === 0) return 0;

  const { error } = await db
    .from("fin_movimentacoes")
    .upsert(uniqueRows, { onConflict: "company,omie_ncodmov" });
  // LANÇA (ver CP/CR): movimento não gravado é baixa que some do v_titulo_baixas →
  // DRE-caixa e curvas de aging calibradas por um retrato furado.
  if (error) throw new Error(`[Fin][${company}] Erro mov ${rotulo}: ${error.message}`);
  gravadas?.push(...uniqueRows);
  return uniqueRows.length;
}

/**
 * Passada por DATA DE INCLUSÃO (v1.31, `inclusao-movimentos.ts`): grava as baixas LANÇADAS desde a última
 * passada, qualquer que seja a `data_movimento` — as retroativas que o incremental de 3 meses descarta.
 * Roda quando o ciclo incremental FECHA, antes da re-foto; nunca marca ausência; nunca lança.
 */
async function inclusaoMovimentosDaEmpresa(db: SupabaseClient, company: Company): Promise<ResumoInclusao> {
  const sensorColapso = new SensorColapso();
  const resumo = await varrerIncluidos<OmieMovimento>({
    lerCoberto: async () => {
      const { data, error } = await db
        .from("sync_state")
        .select("last_cursor")
        .eq("entity_type", MARCADOR_INCLUSAO_OK)
        .eq("account", company)
        .maybeSingle();
      if (error) throw new Error(`sync_state ${MARCADOR_INCLUSAO_OK}/${company}: ${error.message}`);
      return (data as { last_cursor?: string | null } | null)?.last_cursor ?? null;
    },
    gravarCoberto: async (dia) => {
      const agora = new Date().toISOString();
      const { error } = await db.from("sync_state").upsert(
        { entity_type: MARCADOR_INCLUSAO_OK, account: company, status: "complete", last_cursor: dia, last_sync_at: agora, updated_at: agora },
        { onConflict: "entity_type,account" },
      );
      if (error) throw new Error(`sync_state ${MARCADOR_INCLUSAO_OK}/${company}: ${error.message}`);
    },
    hoje: () => hojeSP(),
    listarPagina: async (janela, pagina) => {
      // Mesma regra da re-foto: nenhum fetch COMEÇA sem caber no budget (resfriamento pendente incluído).
      const pendente = resfriamentoPendenteMs(`${company}:financas/mf/:ListarMovimentos`, ultimaRespostaVaziaOmie, Date.now());
      if (orcamentoRestanteMs() - pendente < REFOTO_RESERVA_PAGINA_MS) return SEM_TEMPO;
      const r = await callOmie(
        company, "financas/mf/", "ListarMovimentos",
        { nPagina: pagina, nRegPorPagina: 100, dDtIncDe: paraDataOmie(janela.de), dDtIncAte: paraDataOmie(janela.ate) },
        { cortarTentativaAposBudget: true },
      );
      if (!r) return isTimeBudgetExhausted() ? SEM_TEMPO : null;
      return {
        movimentos: listaOmie<OmieMovimento>(r, ["movimentos"], `[Fin][${company}] Inclusão p${pagina}`),
        nPagina: r.nPagina,
        nTotPaginas: r.nTotPaginas,
        nRegistros: r.nRegistros,
        nTotRegistros: r.nTotRegistros,
      };
    },
    gravar: async (movs, pagina) => {
      const agoraIso = new Date().toISOString();
      const itens = movs.map((m) => montarItemMovimento(company, m, agoraIso))
        .filter((r): r is ItemChave<MovimentoRow> => r !== null);
      // Sem data resolvível não vira linha; a contagem volta para o módulo segurar o marcador (Codex P1).
      const linhas = await gravarItensMovimento(db, company, itens, sensorColapso, `inclusão p${pagina}`);
      return { linhas, descartados: movs.length - itens.length };
    },
    log: (msg) => console.log(`[Fin][${company}] ${msg}`),
  });
  console.log(`[Fin][${company}] Inclusão: ${JSON.stringify(resumo)}`);
  return resumo;
}

/**
 * Re-foto dirigida dos PAGTO PARCIAL (v1.26, `refoto-pagto-parcial.ts`): relê do Omie, por `nCodTitulo`,
 * os títulos CP/CR cuja foto vigente tem mais de REFOTO_APOS_DIAS dias SP — os que o incremental de 3
 * meses não alcança. v1.29: roda quando o ciclo incremental FECHA, com o budget que sobrou (a invocação
 * que fecha usa mediana de 12–44 s dos 100 s). Nunca lança: falha de seleção vira `erro` no resumo.
 */
/**
 * Não começa um título com menos que isto de budget. v1.30: um título = 2 chamadas sem espera (não pede mais
 * a vazia); o resfriamento pós-vazia (35 s, a sonda do incremental) é conferido contra o budget pela própria
 * política de chamada — que não cabe vira `null`, contado em `falhas`, e o passe para sem chamar.
 */
const REFOTO_MARGEM_MS = 10_000;
/** Semente aleatória (crypto) para a ordem da re-foto. */
function sementeAleatoria(): number {
  return crypto.getRandomValues(new Uint32Array(1))[0];
}

/** Uma página só começa se, descontado o resfriamento pendente, sobrar isto do budget (o fetch não passa dos 30 s do AbortSignal). */
const REFOTO_RESERVA_PAGINA_MS = 5_000;

/**
 * Uma página do ListarMovimentos filtrada por `nCodTitulo` — a leitura DIRIGIDA usada pela re-foto dos PAGTO
 * PARCIAL (v1.26) e pela confirmação de ausência (v1.32). Mesma política de budget nas duas.
 */
async function listarPaginaPorTitulo(
  company: Company,
  codigo: number,
  pagina: number,
  rotulo: string,
): Promise<PaginaRefoto<OmieMovimento> | null | typeof SEM_TEMPO> {
  // Nenhum fetch COMEÇA depois do budget (resfriamento pendente incluído): teto = 100 s + 30 s do
  // AbortSignal < 150 s do cron e < 300 s do lease. Conferido por PÁGINA, não só por título (Codex P1).
  const pendente = resfriamentoPendenteMs(`${company}:financas/mf/:ListarMovimentos`, ultimaRespostaVaziaOmie, Date.now());
  if (orcamentoRestanteMs() - pendente < REFOTO_RESERVA_PAGINA_MS) return SEM_TEMPO;
  const r = await callOmie(
    company, "financas/mf/", "ListarMovimentos", { nPagina: pagina, nRegPorPagina: 100, nCodTitulo: codigo },
    { cortarTentativaAposBudget: true },
  );
  // null com o budget esgotado é PAUSA (adiado), não recusa do Omie (Codex 3ª rodada, P2).
  if (!r) return isTimeBudgetExhausted() ? SEM_TEMPO : null;
  return {
    movimentos: listaOmie<OmieMovimento>(r, ["movimentos"], `[Fin][${company}] ${rotulo} ${codigo} p${pagina}`),
    // Declaração crua: `lerTitulo` para no fim declarado só se for coerente (v1.30).
    nPagina: r.nPagina,
    nTotPaginas: r.nTotPaginas,
    nRegistros: r.nRegistros,
    nTotRegistros: r.nTotRegistros,
  };
}

async function refotoPagtoParcialDaEmpresa(
  db: SupabaseClient,
  company: Company,
): Promise<{ CR: ResumoRefoto; CP: ResumoRefoto } | { erro: string }> {
  try {
    const hoje = hojeSP();
    const selecionar = async (tabela: "fin_contas_receber" | "fin_contas_pagar", tipo: TipoTitulo) => {
      const linhas = await fetchAllKeyset<Record<string, unknown>, string>((cursor, limite) => {
        const base = db.from(tabela)
          .select("id, omie_codigo_lancamento")
          .eq("company", company)
          .eq("status_titulo", STATUS_PAGTO_PARCIAL)
          .not("omie_codigo_lancamento", "is", null)
          .order("id", { ascending: true })
          .limit(limite);
        return cursor === null ? base : base.gt("id", cursor);
      }, (l) => String(l.id), `${tabela} (refoto pagto parcial)`);
      const codigos = [...new Set(linhas.map((l) => Number(l.omie_codigo_lancamento)).filter(Number.isFinite))];
      const fotos = await carregarFotosPagtoParcial(db, company, codigos);
      // Início ALEATÓRIO a cada passe: um título que encerra o passe não bloqueia a fila para sempre (relógio
      // tem aliasing com horários fixos de fechamento — Codex 2ª rodada).
      return rotacionar(codigosComFotoVencendo(codigos, fotos, tipo, hoje, REFOTO_APOS_DIAS), sementeAleatoria());
    };
    const saida = {} as { CR: ResumoRefoto; CP: ResumoRefoto };
    // Ótica que vai primeiro também é sorteada: um CR que interrompe todo passe não pode adiar os CP para sempre.
    const oticas = [["fin_contas_receber", "CR"], ["fin_contas_pagar", "CP"]] as const;
    const ordem = sementeAleatoria() % 2 === 0 ? oticas : [oticas[1], oticas[0]] as const;
    for (const [tabela, tipo] of ordem) {
      const codigos = await selecionar(tabela, tipo);
      // Uma leitura = um instante: todas as linhas de um título levam o MESMO resumo_lido_em.
      saida[tipo] = await refotografarPagtoParcial<OmieMovimento>(codigos, {
        listarPagina: (codigo, pagina) => listarPaginaPorTitulo(company, codigo, pagina, "Refoto"),
        gravar: async (codigo, movs) => {
          const agoraIso = new Date().toISOString();
          const itens = movs.map((m) => montarItemMovimento(company, m, agoraIso))
            .filter((r): r is ItemChave<MovimentoRow> => r !== null);
          const enviadas: MovimentoRow[] = [];
          const linhas = await gravarItensMovimento(db, company, itens, new SensorColapso(), `refoto ${codigo}`, enviadas);
          // Só o que FOI ao upsert (a deduplicação por chave pode descartar a linha com aberto — Codex 2ª rodada).
          return { linhas, fotoRenovada: renovouFotoDoTitulo(tipo, codigo, linhas, enviadas) };
        },
        // Ótica interrompida (recusa OU vazia do Omie) segura a outra: o método é o mesmo e a trava é da conta.
        deveParar: () => orcamentoRestanteMs() < REFOTO_MARGEM_MS || saida.CR?.interrompido === true || saida.CP?.interrompido === true,
        log: (msg) => console.log(`[Fin][${company}] ${tipo} ${msg}`),
      });
    }
    console.log(`[Fin][${company}] Refoto PAGTO PARCIAL: ${JSON.stringify(saida)}`);
    return saida;
  } catch (e) {
    const erro = mensagemDeErro(e) ?? "erro sem mensagem";
    console.error(`[Fin][${company}] Refoto PAGTO PARCIAL falhou (fotos mantidas, incremental segue): ${erro}`);
    return { erro };
  }
}

async function syncMovimentacoes(
  db: SupabaseClient,
  company: Company,
  filtroDataDe?: string,
  filtroDataAte?: string,
  maxPages = 500,
  startPage?: number,
  // Páginas vazias consecutivas que disparam o early-exit. 30 no incremental
  // (para logo após a janela de 3 meses). No backfill (janela ampla) sobe pra
  // 300 — senão buracos longos no histórico encerrariam o backfill cedo.
  maxEmptyPages = 30,
) {
  const dataInicioIso = parseOmieDate(filtroDataDe) || null;
  const dataFimIso = parseOmieDate(filtroDataAte) || null;

  let pagina = 1;
  let totalPaginas = 1;
  let totalSynced = 0;
  let pagesProcessed = 0;
  let consecutiveEmptyPages = 0;
  // Baixas que a chave ANTIGA (hash sem nCodBaixa) colapsaria nesta execução — prova do reparo.
  const sensorColapso = new SensorColapso();

  const firstPage = await callOmie(
    company,
    "financas/mf/",
    "ListarMovimentos",
    { nPagina: 1, nRegPorPagina: 100 }
  );

  if (!firstPage) {
    // complete:true aqui era a classe em miniatura: falha de transporte lida como "nada
    // a sincronizar" → cursor zerado e o ciclo seguinte partindo do começo como se a run
    // tivesse coberto tudo. Sem retrato = sem completude.
    return { totalSynced: 0, complete: false, nextPage: startPage ?? null, timedOut: isTimeBudgetExhausted(), janelaPedida: { dataInicioIso, dataFimIso } };
  }

  // Fail-fast anti-runaway na DECLARAÇÃO (nTotPaginas lixo/gigante não pode girar a edge
  // por minutos antes de um guard de contagem disparar).
  totalPaginas = validarTotalPaginas(firstPage.nTotPaginas as number | undefined, MAX_PAGINAS_FIN);
  // Start from the last page (most recent data) and go backwards.
  // Se startPage veio do cursor (resume), retoma de lá.
  pagina = startPage ?? totalPaginas;
  // Ponto de partida REAL desta invocação. O nTotPaginas do firstPage pode estar
  // SUB-reportado, e aí as páginas acima daqui — as MAIS RECENTES — nunca entrariam no
  // laço. Quem decide isso no fim é a SONDA (ver desfechoVarreduraReversa), não o número
  // declarado: com sub-reporte constante nada cresce e a run "completaria" com a cauda
  // inteira invisível (challenge Codex).
  const inicioVarredura = pagina;

  while (pagina >= 1 && pagesProcessed < maxPages && !isTimeBudgetExhausted()) {
    const result = await callOmie(
      company,
      "financas/mf/",
      "ListarMovimentos",
      { nPagina: pagina, nRegPorPagina: 100 }
    );
    // Ver CP/CR: budget estourado = pausa resumível; retries esgotados = falha que LANÇA. v1.30: resfriamento
    // pós-vazia (35 s no ListarMovimentos) que não coube no budget também é PAUSA — a política devolve null
    // sem enviar; lançar aqui transformaria espera em erro (Codex P2).
    if (!result) {
      if (isTimeBudgetExhausted() || resfriamentoPendenteMs(`${company}:financas/mf/:ListarMovimentos`, ultimaRespostaVaziaOmie, Date.now()) > 0) break;
      throw new Error(`[Fin][${company}] Mov p${pagina}: Omie sem resposta após retries (fora do estouro de budget) — falha, não fim da varredura`);
    }

    // Piso monotônico: declaração nova só MANTÉM ou CRESCE (nunca encolhe o retrato).
    totalPaginas = proximoTotalPaginas(totalPaginas, result.nTotPaginas as number | undefined, MAX_PAGINAS_FIN);

    const movs = listaOmie<OmieMovimento>(result, ["movimentos"], `[Fin][${company}] Mov p${pagina}`);
    // Página CRUA vazia DENTRO do intervalo declarado = fault transiente/rate-limit
    // disfarçado (o Omie devolve 200 com lista vazia). Distinta da página vazia por
    // FILTRO de janela (uniqueRows=0 abaixo), que é legítima e alimenta o early-exit.
    if (movs.length === 0 && avaliarPagina(0, pagina, totalPaginas) === "anomalia") {
      throw new Error(`[Fin][${company}] Mov p${pagina}/${totalPaginas}: página vazia dentro do intervalo declarado (anomalia Omie) — abortando sem completar parcial`);
    }

    const agoraIso = new Date().toISOString();
    const itens = movs
      .map((mov) => montarItemMovimento(company, mov, agoraIso))
      .filter((r): r is ItemChave<MovimentoRow> => r !== null);
    const rows = itens.map((i) => i.row);

    // P2 do challenge Codex: `uniqueRows.length === 0` NÃO prova "fora da janela". Uma
    // página crua CHEIA cujas linhas caiam todas no `return null` do map (nenhuma data
    // resolvível — mudança de schema do Omie, payload degradado) produzia streak de
    // "vazia legítima", avançava o cursor e podia completar sem gravar movimento algum.
    // Página com movimentos mas ZERO linhas aproveitáveis é malformada, não vazia.
    if (movs.length > 0 && rows.length === 0) {
      throw new Error(`[Fin][${company}] Mov p${pagina}: ${movs.length} movimentos e NENHUM com data resolvível — payload malformado, não página fora da janela`);
    }

    const itensNaJanela = itens.filter(({ row }) => {
      if (dataInicioIso && row.data_movimento < dataInicioIso) return false;
      if (dataFimIso && row.data_movimento > dataFimIso) return false;
      return true;
    });

    const gravadas = await gravarItensMovimento(db, company, itensNaJanela, sensorColapso, `p${pagina}`);
    if (gravadas > 0) {
      totalSynced += gravadas;
      consecutiveEmptyPages = 0;
    } else {
      consecutiveEmptyPages++;
    }

    console.log(
      `[Fin][${company}] Mov p${pagina}/${totalPaginas} (+${gravadas}) empty_streak=${consecutiveEmptyPages}`
    );

    // Early exit after N consecutive empty pages (N=30 incremental, 300 backfill)
    if (consecutiveEmptyPages >= maxEmptyPages) {
      console.log(`[Fin][${company}] Mov early exit: ${maxEmptyPages} páginas vazias consecutivas`);
      break;
    }

    pagina--;
    pagesProcessed++;
  }

  const timedOut = isTimeBudgetExhausted();
  if (timedOut) console.log(`[Fin][${company}] Mov stopped: time budget exhausted`);
  if (sensorColapso.baixasColapsadas() > 0) {
    console.log(`[Fin][${company}] Mov: ${sensorColapso.baixasColapsadas()} baixa(s) em ${sensorColapso.hashesComColisao()} hash(es) que a chave antiga colapsaria — agora separadas por nCodBaixa`);
  }

  // `complete = pagina < 1` bastava quando o ponto de partida era confiável. Não é: o
  // firstPage sub-reportado fazia a varredura NASCER abaixo do topo, e descer até 1
  // carimbava 'complete' com as páginas mais recentes nunca visitadas.
  //
  // SONDA (1 chamada, só quando a descida terminou): a única prova de topo é PERGUNTAR a
  // página acima dele — inferir pelo número declarado falha quando o sub-reporte é
  // constante (nada cresce e o buraco fica invisível para sempre). Sonda vazia = topo
  // provado; sonda com dado = sub-reporte, e o cursor passa a apontá-la; sonda que FALHA
  // cai no mesmo ramo do "tem dado" de propósito (ausência de sinal não é aprovação).
  const paginaSonda = Math.max(inicioVarredura, totalPaginas) + 1;
  let topoVerificadoVazio = false;
  if (pagina < 1 && !isTimeBudgetExhausted()) {
    const sonda = await callOmie(company, "financas/mf/", "ListarMovimentos", { nPagina: paginaSonda, nRegPorPagina: 100 });
    if (sonda) {
      topoVerificadoVazio = listaOmie<OmieMovimento>(sonda, ["movimentos"], `[Fin][${company}] Mov sonda p${paginaSonda}`).length === 0;
      if (!topoVerificadoVazio) {
        console.log(`[Fin][${company}] Mov: sonda p${paginaSonda} TEM dado — topo declarado (${totalPaginas}) estava sub-reportado; cursor vai para a sonda`);
      }
    } else {
      console.error(`[Fin][${company}] Mov: sonda p${paginaSonda} sem resposta — topo NÃO confirmado, não completando`);
    }
  }

  const desfecho = desfechoVarreduraReversa({
    paginaFinal: pagina,
    inicioVarredura,
    tetoDeclarado: totalPaginas,
    topoVerificadoVazio,
    paginaSonda,
  });

  // v1.32: a ausência NÃO é decidida aqui. Quem chama marca só depois que o cursor gravou o fechamento
  // (podeMarcarAusencia) e só o que a releitura por título CONFIRMAR (confirmar-ausencia.ts).
  return {
    totalSynced,
    complete: desfecho.complete,
    nextPage: desfecho.nextPage,
    timedOut,
    janelaPedida: { dataInicioIso, dataFimIso },
    baixas_colapsadas_chave_antiga: sensorColapso.baixasColapsadas(),
    hashes_com_colisao: sensorColapso.hashesComColisao(),
  };
}

// ═══════════════ Onda 3a — DRE v2 estrutural (regime-aware) ═══════════════
// Espelho VERBATIM de src/lib/financeiro/dre-helpers.ts (testado em vitest).
// Qualquer mudança aqui deve ser refletida lá e vice-versa.
type RegimeTributario = 'simples' | 'presumido';

// Regime VIGENTE por (empresa, competência): a colacor saiu do Simples para o Lucro Presumido em
// jan/2023 (DAS 2.06.99 até 2022-12; PIS desde 2023-01; IRPJ/CSLL desde 2023-04). desde = aaaamm.
const REGIMES_POR_EMPRESA: Record<string, ReadonlyArray<{ desde: number | null; regime: RegimeTributario }>> = {
  colacor: [{ desde: null, regime: 'simples' }, { desde: 202301, regime: 'presumido' }],
  oben: [{ desde: null, regime: 'presumido' }],
  colacor_sc: [{ desde: null, regime: 'simples' }],
};

function regimeVigente(company: string, ano: number, mes: number): RegimeTributario {
  const faixas = REGIMES_POR_EMPRESA[company];
  if (!faixas) return 'presumido';
  const competencia = ano * 100 + mes;
  let vigente: RegimeTributario = faixas[0].regime;
  for (const f of faixas) if (f.desde == null || competencia >= f.desde) vigente = f.regime;
  return vigente;
}

type DreLinha =
  | 'receita_bruta' | 'deducoes' | 'receitas_financeiras' | 'outras_receitas'
  | 'cmv' | 'despesas_operacionais' | 'despesas_administrativas' | 'despesas_comerciais'
  | 'despesas_financeiras' | 'outras_despesas'
  | 'ded_icms' | 'ded_iss' | 'ded_pis' | 'ded_cofins' | 'ded_ipi'
  | 'das' | 'irpj' | 'csll'
  | 'fora_dre' | 'nao_resultado';

const DRE_LINHAS_VALIDAS = new Set<string>([
  'receita_bruta', 'deducoes', 'receitas_financeiras', 'outras_receitas',
  'cmv', 'despesas_operacionais', 'despesas_administrativas', 'despesas_comerciais',
  'despesas_financeiras', 'outras_despesas',
  'ded_icms', 'ded_iss', 'ded_pis', 'ded_cofins', 'ded_ipi', 'das', 'irpj', 'csll',
  'fora_dre', 'nao_resultado',
  // baldes legados aceitos do mapping antigo:
  'impostos',
]);

// Linhas que só valem pelo código EXATO: herdar por prefixo levaria um código-filho que
// ninguém decidiu (ex.: um 2.07.88 novo) para fora do DRE ou para um imposto específico.
// Ancestral mais próximo com uma delas ⇒ o filho fica SEM mapa (heurística, mapeado:false).
const LINHAS_NAO_HERDAVEIS = new Set<string>([
  'fora_dre', 'nao_resultado', 'ded_icms', 'ded_iss', 'ded_pis', 'ded_cofins', 'ded_ipi', 'das', 'irpj', 'csll',
]);

// Mapa explícito que o motor não pode honrar. Nunca vira mapeado:true (fabricaria resultado
// com selo de mapeado) nem sobe para o ancestral: cai na heurística e rebaixa a confiança.
type MapeamentoInvalido = {
  codigo: string;          // código do mapa (o exato ou o ancestral)
  valor: string;           // dre_linha gravada
  origem: 'exato' | 'prefixo';
  motivo: 'valor_desconhecido' | 'regime';
};

type ResultadoClassificacao = {
  linha: DreLinha;
  mapeado: boolean;        // veio do mapping explícito (exato ou prefixo)
  viaFallback: boolean;    // caiu na heurística de keyword
  impostoNaoMapeado: boolean; // imposto detectado só por keyword (sinal de confiança)
  mapeamentoInvalido: MapeamentoInvalido | null;
};

function impostoPorKeyword(upper: string, regime: RegimeTributario): DreLinha | null {
  const tem = (s: string) => upper.includes(s);
  if (regime === 'simples') {
    if (tem('DAS') || tem('SIMPLES') || tem('IRPJ') || tem('CSLL') || tem('PIS') ||
        tem('COFINS') || tem('ISS') || tem('ICMS') || tem('IPI') || tem('IMPOST') || tem('TRIBUT')) {
      return 'das';
    }
    return null;
  }
  if (tem('IRPJ')) return 'irpj';
  if (tem('CSLL')) return 'csll';
  if (tem('COFINS')) return 'ded_cofins';
  if (tem('PIS')) return 'ded_pis';
  if (tem('ISS')) return 'ded_iss';
  if (tem('ICMS')) return 'ded_icms';
  if (tem('IPI')) return 'ded_ipi';
  if (tem('DAS') || tem('SIMPLES') || tem('IMPOST') || tem('TRIBUT')) return 'ded_icms';
  return null;
}

function normalizarImpostoLegado(linha: string, regime: RegimeTributario): DreLinha {
  if (linha !== 'impostos') return linha as DreLinha;
  return regime === 'simples' ? 'das' : 'ded_icms';
}

// IRPJ/CSLL no Simples: montarDRE zera imposto sobre lucro nesse regime (está dentro do DAS),
// então o valor SUMIRIA do resultado sem virar linha nenhuma.
function motivoMapeamentoInvalido(raw: string, regime: RegimeTributario): MapeamentoInvalido['motivo'] | null {
  if (!DRE_LINHAS_VALIDAS.has(raw)) return 'valor_desconhecido';
  if (regime === 'simples' && (raw === 'irpj' || raw === 'csll')) return 'regime';
  return null;
}

function classificarLinhaDRE(input: {
  categoria_codigo: string;
  categoria_descricao: string;
  isReceita: boolean;
  regime: RegimeTributario;
  mapping: Map<string, string>;
}): ResultadoClassificacao {
  const { categoria_codigo: cod, categoria_descricao: desc, isReceita, regime, mapping } = input;
  const explicito = (raw: string, codigo: string, origem: MapeamentoInvalido['origem']): ResultadoClassificacao => {
    const motivo = motivoMapeamentoInvalido(raw, regime);
    if (motivo) return { ...heuristicaDRE(desc, cod, isReceita, regime), mapeamentoInvalido: { codigo, valor: raw, origem, motivo } };
    return { linha: normalizarImpostoLegado(raw, regime), mapeado: true, viaFallback: false, impostoNaoMapeado: false, mapeamentoInvalido: null };
  };

  // 1. Match exato
  if (cod && mapping.has(cod)) return explicito(mapping.get(cod)!, cod, 'exato');
  // 2. Prefix match (só o ancestral mais próximo; linha não-herdável ⇒ sem mapa)
  if (cod) {
    const parts = cod.split('.');
    for (let i = parts.length - 1; i >= 2; i--) {
      const prefix = parts.slice(0, i).join('.');
      if (mapping.has(prefix)) {
        const raw = mapping.get(prefix)!;
        if (LINHAS_NAO_HERDAVEIS.has(raw)) break;
        return explicito(raw, prefix, 'prefixo');
      }
    }
  }
  // 3. Heurística por descrição (fallback)
  return { ...heuristicaDRE(desc, cod, isReceita, regime), mapeamentoInvalido: null };
}

// Heurística por descrição. Nunca devolve 'fora_dre': sair do DRE é só por decisão explícita.
function heuristicaDRE(desc: string, cod: string, isReceita: boolean, regime: RegimeTributario): Omit<ResultadoClassificacao, 'mapeamentoInvalido'> {
  const upper = (desc + ' ' + cod).toUpperCase();
  if (isReceita) {
    // v1.17: devolução de COMPRA (CR) reduz o CMV (linha redutora, sinal por natureza) — antes caía em
    // `deducoes` com sinal positivo e reduzia a RECEITA. Os demais CR com DEVOL/CANCEL seguem em `deducoes`,
    // mas agora com sinal por natureza: um CR em `deducoes` REDUZ as deduções (zero casos em prod em 2026-11).
    if (upper.includes('DEVOL') && upper.includes('COMPRA')) return { linha: 'cmv', mapeado: false, viaFallback: true, impostoNaoMapeado: false };
    if (upper.includes('DEVOL') || upper.includes('CANCEL')) return { linha: 'deducoes', mapeado: false, viaFallback: true, impostoNaoMapeado: false };
    if (upper.includes('FINANC') || upper.includes('REND') || upper.includes('JUROS REC')) return { linha: 'receitas_financeiras', mapeado: false, viaFallback: true, impostoNaoMapeado: false };
    return { linha: 'receita_bruta', mapeado: false, viaFallback: true, impostoNaoMapeado: false };
  }
  // despesa: imposto primeiro (regime-aware)
  const imp = impostoPorKeyword(upper, regime);
  if (imp) return { linha: imp, mapeado: false, viaFallback: true, impostoNaoMapeado: true };
  if (upper.includes('CMV') || upper.includes('CUSTO MERC') || upper.includes('CUSTO PROD') || upper.includes('MATÉRIA') || upper.includes('MATERIA')) return { linha: 'cmv', mapeado: false, viaFallback: true, impostoNaoMapeado: false };
  if (upper.includes('JUROS') || upper.includes('IOF') || upper.includes('TARIFA BANC') || upper.includes('DESC CONCED')) return { linha: 'despesas_financeiras', mapeado: false, viaFallback: true, impostoNaoMapeado: false };
  if (upper.includes('COMISS') || upper.includes('FRETE VEND') || upper.includes('MARKET') || upper.includes('PUBLICID') || upper.includes('PROPAGANDA') || upper.includes('VIAGEM') || upper.includes('REPRESENT')) return { linha: 'despesas_comerciais', mapeado: false, viaFallback: true, impostoNaoMapeado: false };
  if (upper.includes('ALUGUE') || upper.includes('CONDOM') || upper.includes('SALÁR') || upper.includes('FOLHA') || upper.includes('ENCARGO') || upper.includes('FGTS') || upper.includes('INSS PATR') || upper.includes('CONTAB') || upper.includes('CONSULTORI') || upper.includes('SOFTWARE') || upper.includes('TELEFO') || upper.includes('INTERNET') || upper.includes('ENERGIA') || upper.includes('ÁGUA')) return { linha: 'despesas_administrativas', mapeado: false, viaFallback: true, impostoNaoMapeado: false };
  return { linha: 'despesas_operacionais', mapeado: false, viaFallback: true, impostoNaoMapeado: false };
}

function resolverDataCaixa(input: {
  data_real: string | null;
  data_vencimento: string | null;
}): { data_efetiva: string | null; usou_fallback: boolean } {
  if (input.data_real) return { data_efetiva: input.data_real, usou_fallback: false };
  if (input.data_vencimento) return { data_efetiva: input.data_vencimento, usou_fallback: true };
  return { data_efetiva: null, usou_fallback: false };
}

// Espelho VERBATIM de dre-helpers.ts (Fase 3 baixa derivada no DRE-caixa).
function valorCaixaEfetivo(valorReal: number | null | undefined, valorDocumento: number | null | undefined): number {
  const real = Number(valorReal ?? 0);
  if (real > 0) return real;
  return Number(valorDocumento ?? 0);
}
function dedupePorCodigo<T extends { omie_codigo_lancamento?: number | null }>(rows: T[]): T[] {
  const byCode = new Map<number, T>();
  const semCodigo: T[] = [];
  for (const r of rows) {
    const c = r.omie_codigo_lancamento;
    if (c == null) semCodigo.push(r);
    else if (!byCode.has(Number(c))) byCode.set(Number(c), r);
  }
  return [...byCode.values(), ...semCodigo];
}

// Carrega títulos por lista de códigos, em chunks (PostgREST .in() estoura se a lista for grande).
async function fetchTitulosPorCodigos(
  db: SupabaseClient, table: string, select: string, company: string, statuses: string[], codes: number[],
): Promise<Array<Record<string, unknown>>> {
  const out: Array<Record<string, unknown>> = [];
  const CHUNK = 200;
  for (let i = 0; i < codes.length; i += CHUNK) {
    const chunk = codes.slice(i, i + CHUNK);
    const { data, error } = await db.from(table)
      .select(select).eq("company", company).in("status_titulo", statuses).in("omie_codigo_lancamento", chunk);
    if (error) throw error;
    // Mesma família: `data:null` SEM error é resposta malformada, não chunk vazio — o
    // `?? []` daqui somia com títulos do mês inteiro no DRE sem nenhum sinal.
    if (data == null) throw new Error(`${table}: data null sem error no chunk ${i}-${i + chunk.length} (resposta malformada, não é lista vazia)`);
    out.push(...(data as unknown as Array<Record<string, unknown>>));
  }
  return out;
}

type DRECalculada = {
  receita_bruta: number; deducoes: number; receita_liquida: number;
  cmv: number; lucro_bruto: number;
  despesas_operacionais: number; despesas_administrativas: number; despesas_comerciais: number;
  despesas_financeiras: number; receitas_financeiras: number;
  resultado_operacional: number; outras_receitas: number; outras_despesas: number;
  resultado_antes_impostos: number; impostos: number; resultado_liquido: number;
  detalhamento_impostos: Record<string, number>;
};

function montarDRE(input: { regime: RegimeTributario; totais: Record<string, number> }): DRECalculada {
  const t = (k: string) => input.totais[k] ?? 0;
  const indiretos = t('ded_icms') + t('ded_iss') + t('ded_pis') + t('ded_cofins') + t('ded_ipi');
  const das = t('das');
  const impostoLucro = input.regime === 'simples' ? 0 : (t('irpj') + t('csll'));
  const deducoes = t('deducoes') + indiretos + das;
  const receita_bruta = t('receita_bruta');
  const receita_liquida = receita_bruta - deducoes;
  const cmv = t('cmv');
  const lucro_bruto = receita_liquida - cmv;
  const despesas_operacionais = t('despesas_operacionais');
  const despesas_administrativas = t('despesas_administrativas');
  const despesas_comerciais = t('despesas_comerciais');
  const despesas_financeiras = t('despesas_financeiras');
  const receitas_financeiras = t('receitas_financeiras');
  const resultado_operacional = lucro_bruto - (despesas_operacionais + despesas_administrativas + despesas_comerciais) + receitas_financeiras - despesas_financeiras;
  const outras_receitas = t('outras_receitas');
  const outras_despesas = t('outras_despesas');
  const resultado_antes_impostos = resultado_operacional + outras_receitas - outras_despesas;
  const resultado_liquido = resultado_antes_impostos - impostoLucro;
  const detalhamento_impostos: Record<string, number> = {};
  for (const k of ['ded_icms', 'ded_iss', 'ded_pis', 'ded_cofins', 'ded_ipi', 'das', 'irpj', 'csll']) {
    if (t(k) !== 0) detalhamento_impostos[k] = t(k);
  }
  return {
    receita_bruta, deducoes, receita_liquida, cmv, lucro_bruto,
    despesas_operacionais, despesas_administrativas, despesas_comerciais,
    despesas_financeiras, receitas_financeiras, resultado_operacional,
    outras_receitas, outras_despesas, resultado_antes_impostos,
    impostos: impostoLucro, resultado_liquido, detalhamento_impostos,
  };
}

type Confianca = { nivel: 'alta' | 'media' | 'baixa'; motivos: string[]; pct_mapeado_valor: number; fallback_pct: number };

function scoreConfianca(input: {
  pct_mapeado_valor: number;
  fallback_pct: number;
  share_generico: number;
  tem_imposto_nao_mapeado: boolean;
}): Confianca {
  const motivos: string[] = [];
  let nivel = 3;
  const rebaixar = (para: number, motivo: string) => { if (para < nivel) nivel = para; motivos.push(motivo); };
  if (input.pct_mapeado_valor < 0.8) rebaixar(1, `Só ${(input.pct_mapeado_valor * 100).toFixed(0)}% do valor está mapeado por categoria.`);
  else if (input.pct_mapeado_valor < 0.9) rebaixar(2, `${(input.pct_mapeado_valor * 100).toFixed(0)}% do valor mapeado (ideal ≥90%).`);
  if (input.fallback_pct > 0.2) rebaixar(1, `${(input.fallback_pct * 100).toFixed(0)}% do caixa usou data de vencimento (fallback) — direcional.`);
  else if (input.fallback_pct > 0.1) rebaixar(2, `${(input.fallback_pct * 100).toFixed(0)}% do caixa usou fallback de vencimento.`);
  if (input.share_generico > 0.15) rebaixar(2, `${(input.share_generico * 100).toFixed(0)}% em categorias genéricas (outros/diversos/ajuste).`);
  if (input.tem_imposto_nao_mapeado) rebaixar(2, 'Categoria de imposto classificada por heurística (não mapeada).');
  return {
    nivel: nivel === 3 ? 'alta' : nivel === 2 ? 'media' : 'baixa',
    motivos,
    pct_mapeado_valor: input.pct_mapeado_valor,
    fallback_pct: input.fallback_pct,
  };
}

// ── Fase 2: saídas/entradas FORA do DRE (empréstimo, parcelamento, CAPEX, imobilizado) ──
// O valor NÃO entra em linha nenhuma do resultado, mas continua no detalhamento, no universo
// de confiança (valorTotal/valorMapeado/fallback) e no caixa: é desembolso real do período.
// A parcela mistura principal e juros/encargos que o Omie não separa ⇒ toda movimentação
// fora_dre ≠ 0 deixa a COMPOSIÇÃO PENDENTE e o resultado PROVISÓRIO (os juros ali dentro
// seriam despesa financeira do período e estão fora).
type ForaDRE = {
  saidas: number;
  entradas: number;
  por_codigo: Record<string, { saidas: number; entradas: number }>;
  lancamentos_nao_zero: number; // pendência = existe lançamento ≠ 0 (não soma líquida: compensação zera a soma)
  composicao_pendente: boolean;
  motivo: string | null;
};

function novoForaDRE(): ForaDRE {
  return { saidas: 0, entradas: 0, por_codigo: {}, lancamentos_nao_zero: 0, composicao_pendente: false, motivo: null };
}

function acumularForaDRE(acc: ForaDRE, codigo: string, valor: number, isReceita: boolean): void {
  const chave = codigo || '(sem código)';
  const item = acc.por_codigo[chave] ?? (acc.por_codigo[chave] = { saidas: 0, entradas: 0 });
  if (isReceita) { acc.entradas += valor; item.entradas += valor; }
  else { acc.saidas += valor; item.saidas += valor; }
  if (valor !== 0) acc.lancamentos_nao_zero += 1;
  acc.composicao_pendente = acc.lancamentos_nao_zero > 0;
}

function motivoForaDRE(acc: ForaDRE, regime: 'caixa' | 'competencia'): string | null {
  if (!acc.composicao_pendente) return null;
  const brl = (v: number) => v.toLocaleString('pt-BR', { style: 'currency', currency: 'BRL' });
  const oque = regime === 'caixa' ? 'movimentado' : 'em títulos segregados';
  return `${brl(acc.saidas)} em saídas e ${brl(acc.entradas)} em entradas ${oque} fora do DRE (empréstimo/parcelamento/investimento) com composição pendente (principal × juros) — resultado provisório.`;
}

// v1.13: movimento PATRIMONIAL definitivo (aporte, distribuição, imobilizado, empréstimo
// TOMADO, aplicação/resgate, adiantamento, transferência) — não é resultado e, ao contrário do
// fora_dre, NÃO tem composição pendente: não deixa o resultado provisório nem rebaixa a confiança.
// Sai de todo subtotal (montarDRE só lê linhas nomeadas) mas fica visível no detalhamento.
// Parcela de empréstimo/parcelamento (principal × juros não separados) continua fora_dre.
type NaoResultado = {
  saidas: number;
  entradas: number;
  por_codigo: Record<string, { saidas: number; entradas: number }>;
};

function novoNaoResultado(): NaoResultado {
  return { saidas: 0, entradas: 0, por_codigo: {} };
}

function acumularNaoResultado(acc: NaoResultado, codigo: string, valor: number, isReceita: boolean): void {
  const chave = codigo || '(sem código)';
  const item = acc.por_codigo[chave] ?? (acc.por_codigo[chave] = { saidas: 0, entradas: 0 });
  const lado = isReceita ? 'entradas' : 'saidas';
  acc[lado] += valor;
  item[lado] += valor;
}

// Rebaixa a confiança pelas pendências da fase 2. Mapa inválido também pode fabricar
// resultado (o valor caiu na heurística), por isso rebaixa mesmo sem fora_dre.
function aplicarPendenciasConfianca(confianca: Confianca, input: { foraDRE: ForaDRE; mapeamentosInvalidos: number; regime: 'caixa' | 'competencia' }): Confianca {
  const motivos = [...confianca.motivos];
  let nivel = confianca.nivel;
  const motivoFora = motivoForaDRE(input.foraDRE, input.regime);
  if (motivoFora) { nivel = 'baixa'; motivos.push(motivoFora); }
  if (input.mapeamentosInvalidos > 0) {
    nivel = 'baixa';
    motivos.push(`${input.mapeamentosInvalidos} mapeamento(s) DRE inválido(s) para este motor/regime — classificados por heurística.`);
  }
  return { ...confianca, nivel, motivos };
}

// ── Onda 3b — imposto teórico (espelho de dre-helpers.ts + dre-tabelas-tributarias.ts) ──
// Tabelas legais (LC 123/2006 c/ LC 155/2016) inlinadas verbatim de dre-tabelas-tributarias.ts.
type AnexoSimples = 'I' | 'II' | 'III' | 'IV' | 'V';
type FaixaSimples = { ate: number; aliquota: number; deduzir: number };

const ANEXOS_SIMPLES: Record<AnexoSimples, FaixaSimples[]> = {
  // Anexo I — Comércio
  I: [
    { ate: 180000, aliquota: 0.04, deduzir: 0 },
    { ate: 360000, aliquota: 0.073, deduzir: 5940 },
    { ate: 720000, aliquota: 0.095, deduzir: 13860 },
    { ate: 1800000, aliquota: 0.107, deduzir: 22500 },
    { ate: 3600000, aliquota: 0.143, deduzir: 87300 },
    { ate: 4800000, aliquota: 0.19, deduzir: 378000 },
  ],
  // Anexo II — Indústria
  II: [
    { ate: 180000, aliquota: 0.045, deduzir: 0 },
    { ate: 360000, aliquota: 0.078, deduzir: 5940 },
    { ate: 720000, aliquota: 0.10, deduzir: 13860 },
    { ate: 1800000, aliquota: 0.112, deduzir: 22500 },
    { ate: 3600000, aliquota: 0.147, deduzir: 85500 },
    { ate: 4800000, aliquota: 0.30, deduzir: 720000 },
  ],
  // Anexo III — Serviços (fator-r ≥ 28%)
  III: [
    { ate: 180000, aliquota: 0.06, deduzir: 0 },
    { ate: 360000, aliquota: 0.112, deduzir: 9360 },
    { ate: 720000, aliquota: 0.135, deduzir: 17640 },
    { ate: 1800000, aliquota: 0.16, deduzir: 35640 },
    { ate: 3600000, aliquota: 0.21, deduzir: 125640 },
    { ate: 4800000, aliquota: 0.33, deduzir: 648000 },
  ],
  // Anexo IV — Serviços (limpeza/vigilância/construção/advocacia)
  IV: [
    { ate: 180000, aliquota: 0.045, deduzir: 0 },
    { ate: 360000, aliquota: 0.09, deduzir: 8100 },
    { ate: 720000, aliquota: 0.102, deduzir: 12420 },
    { ate: 1800000, aliquota: 0.14, deduzir: 39780 },
    { ate: 3600000, aliquota: 0.22, deduzir: 183780 },
    { ate: 4800000, aliquota: 0.33, deduzir: 828000 },
  ],
  // Anexo V — Serviços (fator-r < 28%)
  V: [
    { ate: 180000, aliquota: 0.155, deduzir: 0 },
    { ate: 360000, aliquota: 0.18, deduzir: 4500 },
    { ate: 720000, aliquota: 0.195, deduzir: 9900 },
    { ate: 1800000, aliquota: 0.205, deduzir: 17100 },
    { ate: 3600000, aliquota: 0.23, deduzir: 62100 },
    { ate: 4800000, aliquota: 0.305, deduzir: 540000 },
  ],
};

const PRESUMIDO = {
  irpj_aliquota: 0.15,
  irpj_adicional_aliquota: 0.10,
  irpj_adicional_limite_trimestral: 60000,
  csll_aliquota: 0.09,
  pis_aliquota: 0.0065,
  cofins_aliquota: 0.03,
};

const FATOR_R_LIMIAR = 0.28;

type ReceitaMensal = { ano: number; mes: number; receita_bruta: number };

// RBT12 = soma da receita bruta dos 12 meses ANTERIORES ao mês de apuração (exclusivo).
function calcularRBT12(historico: ReceitaMensal[], ano: number, mes: number): number {
  const idxApuracao = ano * 12 + mes;
  const idxInicio = idxApuracao - 12;
  return historico.reduce((s, h) => {
    const idx = h.ano * 12 + h.mes;
    return (idx >= idxInicio && idx < idxApuracao) ? s + h.receita_bruta : s;
  }, 0);
}

function faixaPorRBT12(anexo: AnexoSimples, rbt12: number): FaixaSimples {
  const faixas = ANEXOS_SIMPLES[anexo];
  for (const f of faixas) {
    if (rbt12 <= f.ate) return f;
  }
  return faixas[faixas.length - 1];
}

// Alíquota efetiva do Simples: (RBT12 × nominal − parcela a deduzir) / RBT12.
function aliquotaEfetivaSimples(anexo: AnexoSimples, rbt12: number): number {
  if (rbt12 <= 0) return 0;
  const f = faixaPorRBT12(anexo, rbt12);
  const efetiva = (rbt12 * f.aliquota - f.deduzir) / rbt12;
  return Math.max(0, efetiva);
}

function anexoPorFatorR(fatorR: number): AnexoSimples {
  return fatorR >= FATOR_R_LIMIAR ? 'III' : 'V';
}

function impostoTeoricoSimples(input: {
  anexo: AnexoSimples | null;
  rbt12: number;
  receitaMes: number;
}): number | null {
  if (!input.anexo) return null;            // degrade: sem anexo configurado
  const efetiva = aliquotaEfetivaSimples(input.anexo, input.rbt12);
  return efetiva * input.receitaMes;
}

function impostoTeoricoPresumido(input: {
  receitaTrimestre: number;
  presuncaoIrpj: number;
  presuncaoCsll: number;
}): { irpj: number; csll: number; pis: number; cofins: number; total: number } {
  const baseIrpj = input.receitaTrimestre * input.presuncaoIrpj;
  const irpjBase = baseIrpj * PRESUMIDO.irpj_aliquota;
  const adicional = Math.max(0, baseIrpj - PRESUMIDO.irpj_adicional_limite_trimestral) * PRESUMIDO.irpj_adicional_aliquota;
  const irpj = irpjBase + adicional;
  const csll = input.receitaTrimestre * input.presuncaoCsll * PRESUMIDO.csll_aliquota;
  const pis = input.receitaTrimestre * PRESUMIDO.pis_aliquota;
  const cofins = input.receitaTrimestre * PRESUMIDO.cofins_aliquota;
  return { irpj, csll, pis, cofins, total: irpj + csll + pis + cofins };
}

type ConfigTributario = {
  regime: RegimeTributario;
  anexo: AnexoSimples | null;       // Simples
  fatorRHabilitado: boolean;        // Simples: alterna III/V por fator-r
  presuncaoIrpj: number;            // presumido
  presuncaoCsll: number;            // presumido
  completa: boolean;                // false → teórico parcial, confiança ≤ media
};

const PRESUNCAO_DEFAULT = { irpj: 0.08, csll: 0.12 }; // comércio/indústria

function normalizarConfigTributario(
  company: string,
  rawConfig: Record<string, unknown> | null,
  ano: number,
  mes: number,
): ConfigTributario {
  // Regime da COMPETÊNCIA; a config (1 linha por empresa) descreve o regime de hoje — se declara
  // outro regime, não vale para este mês → ausente (defaults, completa=false).
  const regime = regimeVigente(company, ano, mes);
  const raw = rawConfig != null && rawConfig.regime != null && rawConfig.regime !== regime ? null : rawConfig;
  const anexo = (raw?.anexo as AnexoSimples | undefined) ?? null;
  const presuncaoIrpj = Number(raw?.presuncao_irpj ?? PRESUNCAO_DEFAULT.irpj);
  const presuncaoCsll = Number(raw?.presuncao_csll ?? PRESUNCAO_DEFAULT.csll);
  const fatorRHabilitado = Boolean(raw?.fator_r_habilitado ?? false);
  const completa = regime === 'presumido' ? raw != null : anexo != null;
  return { regime, anexo, fatorRHabilitado, presuncaoIrpj, presuncaoCsll, completa };
}

// ═══════════════ CALCULAR DRE SNAPSHOT ═══════════════
type Regime = "caixa" | "competencia";

async function calcularDRE(
  db: SupabaseClient,
  company: Company,
  ano: number,
  mes: number,
  regime: Regime = "caixa"
) {
  // Defense-in-depth: este é o ponto money-path que compõe o filtro .or() cru
  // (1235/1249) e faz upsert em fin_dre_snapshots. Re-valida mesmo que o boundary
  // já valide — qualquer caller futuro fica protegido. Reatribui pra normalizar
  // o tipo (boundary pode entregar string "2026") e fechar o bug de dezembro.
  ano = validateAno(ano);
  mes = validateMes(mes);
  const inicioMes = `${ano}-${String(mes).padStart(2, "0")}-01`;
  const fimMes =
    mes === 12
      ? `${ano + 1}-01-01`
      : `${ano}-${String(mes + 1).padStart(2, "0")}-01`;
  const regimeTrib: RegimeTributario = regimeVigente(company, ano, mes);

  // ── Fase 3: baixa REAL derivada (só no regime caixa) ──
  // No caixa, a data de baixa derivada (v_titulo_baixas) é a data EFETIVA do título;
  // fallback p/ vencimento ("estimado") onde não houver. baixaMap throw em erro (parcial
  // reintroduz double-count). Competência não usa (bucketiza por emissão).
  const baixaMapCR = regime === "caixa" ? await carregarBaixaMap(db as unknown as ClienteRpcBaixas, company, "CR") : new Map<number, string>();
  const baixaMapCP = regime === "caixa" ? await carregarBaixaMap(db as unknown as ClienteRpcBaixas, company, "CP") : new Map<number, string>();
  const codigosNoMes = (map: Map<number, string>) =>
    [...map.entries()].filter(([, d]) => d >= inicioMes && d < fimMes).map(([c]) => c);

  // ── Buscar títulos ──
  // Competência: bucketiza por data_emissao (server-side). Caixa: a data efetiva é a BAIXA
  // derivada (ou vencimento, fallback). Carrega (venc-no-mês) ∪ (baixa-no-mês), dedupe por
  // código → cada título cai no mês da baixa quando há baixa, senão no mês do vencimento.
  // Sem o ramo baixa-no-mês, título pago atrasado (venc anterior, baixa neste mês) sumiria.
  const SEL_CR = "valor_documento, valor_recebido, data_recebimento, data_vencimento, categoria_codigo, categoria_descricao, omie_codigo_lancamento, status_titulo";
  const SEL_CP = "valor_documento, valor_pago, data_pagamento, data_vencimento, categoria_codigo, categoria_descricao, omie_codigo_lancamento, status_titulo, data_emissao";
  const ST_CR = ["RECEBIDO", "PARCIAL", "LIQUIDADO"];
  const ST_CP = ["PAGO", "PARCIAL", "LIQUIDADO"];
  // Paginadas com teto (titulos-dre.ts): o select único daqui capava em 1.000 linhas EM SILÊNCIO.
  const dbTitulos = db as unknown as BancoTitulos;
  const periodo = { company, inicioMes, fimMes };
  const planosCR = new Map<number, PlanoCaixa>();
  const planosCP = new Map<number, PlanoCaixa>();
  const baixaIntegralCP = new Set<number>();
  async function buscarCR() {
    if (regime === "competencia") {
      return await buscarTitulosCompetencia(dbTitulos, {
        ...periodo, tabela: "fin_contas_receber",
        select: "valor_documento, valor_recebido, data_recebimento, data_vencimento, categoria_codigo, categoria_descricao",
      });
    }
    const data = await buscarTitulosCaixa(dbTitulos, {
      ...periodo, tabela: "fin_contas_receber", select: SEL_CR, statuses: ST_CR, colunaBaixa: "data_recebimento",
    });
    const porBaixa = await fetchTitulosPorCodigos(db, "fin_contas_receber", SEL_CR, company, ST_CR, codigosNoMes(baixaMapCR));
    const doMes = dedupePorCodigo([...data, ...porBaixa]);
    // v1.25: plano por baixa (PAGTO PARCIAL e liquidado com ≥ 2 baixas) — caixa-por-baixa.ts.
    const cpb = await carregarCaixaPorBaixa(dbTitulos, {
      lado: "CR", ...periodo, select: SEL_CR, statuses: ST_CR, titulosDoMes: doMes, baixaDerivada: baixaMapCR,
    });
    for (const [c, pl] of cpb.planos) planosCR.set(c, pl);
    return [...doMes, ...cpb.titulosExtras];
  }
  async function buscarCP() {
    if (regime === "competencia") {
      return await buscarTitulosCompetencia(dbTitulos, {
        ...periodo, tabela: "fin_contas_pagar",
        select: "valor_documento, valor_pago, data_pagamento, data_vencimento, categoria_codigo, categoria_descricao, omie_codigo_lancamento, data_emissao",
      });
    }
    const data = await buscarTitulosCaixa(dbTitulos, {
      ...periodo, tabela: "fin_contas_pagar", select: SEL_CP, statuses: ST_CP, colunaBaixa: "data_pagamento",
    });
    const porBaixa = await fetchTitulosPorCodigos(db, "fin_contas_pagar", SEL_CP, company, ST_CP, codigosNoMes(baixaMapCP));
    const doMes = dedupePorCodigo([...data, ...porBaixa]);
    const cpb = await carregarCaixaPorBaixa(dbTitulos, {
      lado: "CP", ...periodo, select: SEL_CP, statuses: ST_CP, titulosDoMes: doMes, baixaDerivada: baixaMapCP,
    });
    for (const [c, pl] of cpb.planos) planosCP.set(c, pl);
    for (const c of cpb.baixaIntegral) baixaIntegralCP.add(c);
    return [...doMes, ...cpb.titulosExtras];
  }
  const receitas = await buscarCR();
  const despesas = await buscarCP();

  // ── Mapping ──
  const { data: mappings, error: mappingsError } = await db.from("fin_categoria_dre_mapping")
    .select("omie_codigo, dre_linha, company").in("company", [company, "_default"]);
  if (mappingsError) throw mappingsError; // categorização incompleta não deve persistir DRE
  const mapping = new Map<string, string>();
  const sorted = ((mappings ?? []) as Array<{ omie_codigo: string; dre_linha: string; company: string }>)
    .slice().sort((a, b) => (a.company === "_default" ? -1 : 1));
  for (const m of sorted) mapping.set(m.omie_codigo, m.dre_linha);

  // Onda 3b: config tributária (coluna opcional — degrade se ausente) + histórico de receita p/ RBT12
  const cfgRes = await db.from("fin_config_cashflow").select("dre_tributario").eq("company", company).maybeSingle();
  if (cfgRes.error) throw cfgRes.error; // falha de leitura não vira presunção padrão
  const configTrib = normalizarConfigTributario(company, (cfgRes.data as { dre_tributario?: Record<string, unknown> } | null)?.dre_tributario ?? null, ano, mes);
  const histRes = await db.from("fin_dre_snapshots").select("ano, mes, receita_bruta").eq("company", company).eq("regime", "competencia");
  if (histRes.error) throw histRes.error; // histórico p/ RBT12: falha de DB não vira histórico vazio
  const histReceita = ((histRes.data ?? []) as Array<{ ano: number; mes: number; receita_bruta: number }>);

  // v1.37: principal × juros das parcelas de empréstimo, pelo cadastro de Endividamento (parcelas-divida.ts).
  const aberturas: Map<number, Abertura> = await carregarAberturas(dbTitulos, company);
  const parcelasDivida = novoResumoParcelasDivida();

  // ── Classificar + bucketizar (caixa por data efetiva) ──
  const totais: Record<string, number> = {};
  const detalheReceitas: Record<string, number> = {};
  const detalheDespesas: Record<string, number> = {};
  const naoMapeadas: string[] = [];
  // Fase 2: quanto de cada chave do detalhamento foi para cada linha (mesma chave ⇒ qualquer
  // consumidor reconcilia o MESMO universo sem reclassificar), o que saiu do DRE e os mapas
  // que o motor não pôde honrar.
  const composicaoReceitas: Record<string, Record<string, number>> = {};
  const composicaoDespesas: Record<string, Record<string, number>> = {};
  const foraDRE = novoForaDRE();
  const naoResultado = novoNaoResultado();
  const mapeamentosInvalidos = new Map<string, MapeamentoInvalido & { codigo_titulo: string; valor_afetado: number }>();
  let valorTotal = 0, valorMapeado = 0, valorGenerico = 0;
  let temImpostoNaoMapeado = false;
  let fallbackValor = 0, caixaValor = 0;
  // v1.25: o que entrou por baixa e o que degradou, por lado (contrato caixa-por-baixa-v1).
  const caixaPorBaixa = { receitas: novoResumoCaixaPorBaixa(), despesas: novoResumoCaixaPorBaixa() };
  const mesChave = inicioMes.slice(0, 7);
  // Confiança do CMV (v1.14): R$ do CMV classificado pela heurística de descrição (viaFallback), inclusive
  // lançamento sem código de categoria. Vai a colunas dedicadas via `colunasCmvHeuristica`.
  let cmvHeuristicaValor = 0;
  // v1.17: composição VERSIONADA do CMV (compras − devoluções de compra), no detalhamento.
  const composicaoCmv = novaComposicaoCmv();
  const GENERICOS = ["OUTROS", "DIVERSOS", "AJUSTE", "TRANSFER"];

  function processar(rows: Array<Record<string, unknown>>, isReceita: boolean) {
    for (const row of rows) {
      const cod = (row.categoria_codigo as string) || "";
      const desc = (row.categoria_descricao as string) || cod || "Sem categoria";
      let val: number;
      let usouFallback = false;
      if (regime === "competencia") {
        val = Number(row.valor_documento ?? 0);
      } else {
        // data EFETIVA = baixa DERIVADA (v_titulo_baixas) onde houver; senão vencimento (fallback "estimado").
        // A coluna base data_recebimento/data_pagamento é sempre NULL no LIST do Omie → não serve.
        const codLanc = row.omie_codigo_lancamento as number | null;
        const plano = codLanc != null ? (isReceita ? planosCR : planosCP).get(Number(codLanc)) : undefined;
        const resumoCpb = isReceita ? caixaPorBaixa.receitas : caixaPorBaixa.despesas;
        const decisao = decidirCaixaDoTitulo(plano, row.status_titulo, mesChave);
        if (decisao.acao === "pular") {
          // PAGTO PARCIAL sem baixa datada e casada NÃO entra (nem venc, nem emissão, nem hoje), ou
          // título por baixa sem baixa neste mês.
          if (decisao.motivoFora) resumoCpb.parciais_fora[decisao.motivoFora] = (resumoCpb.parciais_fora[decisao.motivoFora] ?? 0) + 1;
          continue;
        }
        if (decisao.acao === "por_baixa") {
          // Data REAL de cada baixa (CC): no mês, só a soma das baixas dele (ou o restante na liquidação).
          val = decisao.centavos / 100;
          resumoCpb.titulos_por_baixa += 1;
          resumoCpb.valor_por_baixa = Math.round((resumoCpb.valor_por_baixa + val) * 100) / 100;
          if (row.status_titulo === "PAGTO PARCIAL") resumoCpb.parciais_por_baixa += 1;
          if (decisao.ressalva) resumoCpb.com_ressalva[decisao.ressalva] = (resumoCpb.com_ressalva[decisao.ressalva] ?? 0) + 1;
          caixaValor += val;
          acumularTitulo(val, cod, desc, isReceita, row);
          continue;
        }
        const baixaMap = isReceita ? baixaMapCR : baixaMapCP;
        const dataReal = codLanc != null ? (baixaMap.get(Number(codLanc)) ?? null) : null;
        const venc = row.data_vencimento as string | null;
        const { data_efetiva, usou_fallback } = resolverDataCaixa({ data_real: dataReal, data_vencimento: venc });
        if (!data_efetiva || data_efetiva < inicioMes || data_efetiva >= fimMes) continue;
        usouFallback = usou_fallback;
        // valorCaixaEfetivo: liquidado tem valor_recebido=0 (#396) → cai no valor_documento (face),
        // senão alocaria ZERO. Parcial real (valor_recebido>0) usa o valor recebido.
        val = isReceita ? valorCaixaEfetivo(row.valor_recebido as number | null, row.valor_documento as number | null)
                        : valorCaixaEfetivo(row.valor_pago as number | null, row.valor_documento as number | null);
        caixaValor += val;
        if (usouFallback) fallbackValor += val;
      }
      acumularTitulo(val, cod, desc, isReceita, row);
    }
  }

  // Título: parcela de empréstimo com principal × juros CONHECIDOS entra como dois valores da mesma chave
  // do detalhamento; todo o resto segue inteiro para a linha do mapa.
  function acumularTitulo(val: number, cod: string, desc: string, isReceita: boolean, row: Record<string, unknown>) {
    const c = classificarLinhaDRE({ categoria_codigo: cod, categoria_descricao: desc, isReceita, regime: regimeTrib, mapping });
    if (!isReceita && c.linha === "fora_dre" && val !== 0 && CODIGOS_PARCELA_EMPRESTIMO.has(cod)) {
      const codLanc = Number(row.omie_codigo_lancamento ?? 0);
      const partes = separarValorDoMes(aberturas.get(codLanc), {
        valor: val,
        documento: row.valor_documento,
        vencimento: row.data_vencimento,
        emissao: row.data_emissao,
        baixaConfere: regime === "competencia" || baixaIntegralCP.has(codLanc),
      }, parcelasDivida);
      if (partes) {
        if (partes.principal !== 0) acumular(partes.principal, cod, desc, isReceita, { ...c, linha: "nao_resultado" });
        if (partes.juros !== 0) acumular(partes.juros, cod, desc, isReceita, { ...c, linha: "despesas_financeiras" });
        return;
      }
    }
    acumular(val, cod, desc, isReceita, c);
  }

  // Acumula UM valor já classificado em detalhamento/composição/totais/confiança. Único caminho
  // para títulos e (v1.18) extrato sem título — o mesmo universo que o consumidor reconcilia.
  function acumular(val: number, cod: string, desc: string, isReceita: boolean, c: ReturnType<typeof classificarLinhaDRE>) {
    {
      const det = isReceita ? detalheReceitas : detalheDespesas;
      det[desc] = (det[desc] || 0) + val;
      const comp = isReceita ? composicaoReceitas : composicaoDespesas;
      const porLinha = comp[desc] ?? (comp[desc] = {});
      // fora_dre NÃO vai para totais (nenhuma linha do resultado), mas segue no detalhamento,
      // em valorTotal/valorMapeado e no caixa/fallback: o desembolso é real.
      if (c.linha === "fora_dre" || c.linha === "nao_resultado") {
        porLinha[c.linha] = (porLinha[c.linha] ?? 0) + val;
        if (c.linha === "fora_dre") acumularForaDRE(foraDRE, cod, val, isReceita);
        else acumularNaoResultado(naoResultado, cod, val, isReceita);
      } else {
        // v1.17 — sinal por NATUREZA da linha: título do lado oposto SUBTRAI (CR em cmv = devolução
        // de compra reduz o CMV). Confiança (valorTotal/valorMapeado) segue em valor absoluto.
        const assinado = valorComSinal(val, isReceita, c.linha);
        porLinha[c.linha] = (porLinha[c.linha] ?? 0) + assinado;
        totais[c.linha] = (totais[c.linha] ?? 0) + assinado;
        if (c.linha === "cmv") {
          acumularComposicaoCmv(composicaoCmv, val, isReceita);
          if (c.viaFallback) cmvHeuristicaValor += assinado;
        }
      }
      if (c.mapeamentoInvalido) {
        const k = `${isReceita ? "CR" : "CP"}|${cod}`;
        const prev = mapeamentosInvalidos.get(k);
        if (prev) prev.valor_afetado += val;
        else mapeamentosInvalidos.set(k, { ...c.mapeamentoInvalido, codigo_titulo: cod, valor_afetado: val });
      }
      valorTotal += val;
      if (c.mapeado) valorMapeado += val;
      if (c.impostoNaoMapeado) temImpostoNaoMapeado = true;
      if (!c.mapeado && cod) naoMapeadas.push(cod);
      const up = (desc + " " + cod).toUpperCase();
      if (GENERICOS.some((g) => up.includes(g))) valorGenerico += val;
    }
  }
  processar(receitas as Array<Record<string, unknown>>, true);
  processar(despesas as Array<Record<string, unknown>>, false);

  // ── v1.18 (Onda B): extrato SEM título (EXTP/EXTR) — triagem em extrato-dre.ts ──
  // Só entra com mapa EXATO (empresa ou _default), sem dobra contra título do mesmo lado e abaixo
  // do teto de tarifa/rendimento. O resto fica FORA do resultado e VISÍVEL em detalhamento.extrato.
  const resumoExtrato = novoResumoExtrato();
  {
    const extrato = (await buscarExtratoSemTitulo(dbTitulos, periodo)).map((r) => ({
      natureza: r.natureza as "EXTP" | "EXTR",
      valor: Number(r.valor),
      data_movimento: String(r.data_movimento ?? ""),
      categoria_codigo: (r.categoria_codigo as string) || "",
    }));
    const janela = janelaDobra(inicioMes, fimMes);
    const candidatos = async (natureza: "EXTP" | "EXTR") => {
      const valores = valoresParaDobra(extrato.filter((l) => l.natureza === natureza));
      if (valores.length === 0) return [] as TituloIdentidade[];
      const tabela = natureza === "EXTR" ? "fin_contas_receber" : "fin_contas_pagar";
      return (await buscarTitulosParaDobra(dbTitulos, { tabela, company, valores, ...janela })) as unknown as TituloIdentidade[];
    };
    const titulosCR = await candidatos("EXTR");
    const titulosCP = await candidatos("EXTP");
    for (const l of extrato) {
      const isReceita = l.natureza === "EXTR";
      const cod = l.categoria_codigo;
      const classificacao = cod && mapping.has(cod)
        ? classificarLinhaDRE({ categoria_codigo: cod, categoria_descricao: cod, isReceita, regime: regimeTrib, mapping })
        : null;
      const dobra = temDobra(l, isReceita ? titulosCR : titulosCP, janelaDobraDias(classificacao?.linha));
      const destino = triarLancamento(l, { dobra, classificacao });
      acumularResumoExtrato(resumoExtrato, destino, l, classificacao?.linha);
      if (destino !== "incluir" || classificacao == null) continue;
      // Data REAL do banco: conta no caixa, nunca como fallback de vencimento.
      if (regime === "caixa") caixaValor += l.valor;
      // Chave = código (como o título sem descrição): o PE soma a folha por prefixo da chave.
      acumular(l.valor, cod, cod, isReceita, classificacao);
    }
  }

  // ── Montar DRE (ladder regime-aware) ──
  const dre = montarDRE({ regime: regimeTrib, totais });

  // ── v1.19 (item 6): CMV GERENCIAL = Σ qtd faturada × CMC do mês (fin_cmv_gerencial_mes) ──
  // Referência gerencial ao lado do CMV por compras (coluna `cmv`, que NÃO muda). Mesmo valor nos
  // dois regimes (bucket = data do pedido). Falha da RPC ou resposta fora do contrato NÃO derruba a
  // DRE (é referência; o laço de calcular_dre não isola empresa/mês): vira valor NULL com motivo
  // `falha_leitura` + motivo de confiança — nunca 0. Sem snapshot/cobertura também é NULL.
  let cmvGerencial: CmvGerencial;
  {
    const res = await db.rpc("fin_cmv_gerencial_mes", { p_company: company, p_ano: ano, p_mes: mes });
    if (res.error) {
      cmvGerencial = indisponivelPorFalha(codigoDoErro(res.error));
    } else {
      try {
        cmvGerencial = interpretarCmvGerencial(res.data);
      } catch (e) {
        if (!(e instanceof ContratoCmvGerencialInvalido)) throw e;
        cmvGerencial = indisponivelPorFalha("CONTRATO");
      }
    }
    if (cmvGerencial.motivo === "falha_leitura") {
      console.error(`[Fin][${company}] CMV gerencial ${mes}/${ano}: ${cmvGerencial.erro}`);
    }
  }

  // ── Onda 3b: imposto teórico (conferência) — degrade honesto p/ null quando faltar dado ──
  let imposto_teorico: Record<string, number | null> | null = null;
  if (regimeTrib === "simples") {
    // 12 meses ou nada: RBT12 parcial baixa a faixa e fabrica a alíquota (centavos: a faixa é exata).
    const base12 = receitaDaBase(histReceita, dozeMesesAntes({ ano, mes }));
    const rbt12 = Math.round(calcularRBT12(histReceita, ano, mes) * 100) / 100;
    const anexo = configTrib.anexo; // fator-r não alterna sem folha segregada confiável (degrade documentado)
    const dasTeorico = base12 == null || (rbt12 <= 0 && dre.receita_bruta > 0)
      ? null
      : impostoTeoricoSimples({ anexo, rbt12, receitaMes: dre.receita_bruta });
    imposto_teorico = { das: dasTeorico };
  } else {
    const triIdx = Math.floor((mes - 1) / 3);
    const mesesTri = [triIdx * 3 + 1, triIdx * 3 + 2, triIdx * 3 + 3];
    // O histórico ainda tem o snapshot ANTERIOR deste mês: na competência vale a receita recém-calculada.
    const receitaTri = histReceita
      .filter((h) => h.ano === ano && mesesTri.includes(h.mes) && !(regime === "competencia" && h.mes === mes))
      .reduce((s, h) => s + h.receita_bruta, regime === "competencia" ? dre.receita_bruta : 0) || dre.receita_bruta;
    const teo = impostoTeoricoPresumido({ receitaTrimestre: receitaTri, presuncaoIrpj: configTrib.presuncaoIrpj, presuncaoCsll: configTrib.presuncaoCsll });
    // teórico mensal aproximado = trimestre / 3 (rateio linear — aproximação documentada)
    imposto_teorico = { irpj: teo.irpj / 3, csll: teo.csll / 3, pis: teo.pis / 3, cofins: teo.cofins / 3, total: teo.total / 3 };
  }

  // v1.38: confronto com o LANÇADO pelo período que a guia paga (o `imposto_teorico` segue o do próprio
  // mês). É só aviso: falha de leitura vira motivo e `sem_base`, nunca impede de gravar a DRE.
  const mesesAnteriores = periodoDaGuia(regimeTrib, ano, mes).mesesAnteriores;
  let anteriores: Array<{ mes: number; impostos: unknown }> | null = [];
  if (mesesAnteriores.length > 0) {
    try {
      const antRes = await db.from("fin_dre_snapshots").select("mes, impostos:detalhamento->impostos")
        .eq("company", company).eq("ano", ano).eq("regime", regime).in("mes", mesesAnteriores)
        .limit(mesesAnteriores.length); // 1 linha por mês (UNIQUE company,ano,mes,regime)
      if (antRes.error) throw antRes.error;
      anteriores = lerAnteriores(antRes.data);
    } catch (e) {
      console.error(`[Fin][${company}] conferência do imposto ${mes}/${ano}: ${codigoDoErro(e)}`);
      anteriores = null;
    }
  }
  const conferenciaImposto = montarConferenciaImposto({
    regime, ano, mes, anteriores,
    regimeVigente: (a, m) => regimeVigente(company, a, m),
    historico: histReceita,
    impostosDoMes: dre.detalhamento_impostos,
    esperadoSimples: (rbt12, receitaMes) => impostoTeoricoSimples({ anexo: configTrib.anexo, rbt12, receitaMes }),
    esperadoPresumido: (receitaTrimestre) => {
      const guia = impostoTeoricoPresumido({ receitaTrimestre, presuncaoIrpj: configTrib.presuncaoIrpj, presuncaoCsll: configTrib.presuncaoCsll });
      return guia.irpj + guia.csll;
    },
    mesEncerrado: hojeSP() >= fimMes,
  });

  // ── Confiança ──
  const fallback_pct = caixaValor > 0 ? fallbackValor / caixaValor : 0;
  const confianca = scoreConfianca({
    pct_mapeado_valor: valorTotal > 0 ? valorMapeado / valorTotal : 1,
    fallback_pct,
    share_generico: valorTotal > 0 ? valorGenerico / valorTotal : 0,
    tem_imposto_nao_mapeado: temImpostoNaoMapeado,
  });
  const motivoImposto = motivoConferenciaImposto(conferenciaImposto, regime);
  if (motivoImposto) confianca.motivos.push(motivoImposto);
  if (anteriores == null) confianca.motivos.push("Conferência do imposto indisponível: falha ao ler os meses anteriores do trimestre.");
  if (!configTrib.completa && confianca.nivel === "alta") {
    confianca.nivel = "media";
    confianca.motivos.push("Config tributária incompleta — teórico parcial.");
  }
  const confiancaDRE = aplicarPendenciasConfianca(confianca, { foraDRE, mapeamentosInvalidos: mapeamentosInvalidos.size, regime });
  const motivoExtrato = motivoExtratoPendente(resumoExtrato);
  if (motivoExtrato) {
    confiancaDRE.motivos.push(motivoExtrato);
    if (confiancaDRE.nivel === "alta") confiancaDRE.nivel = "media";
  }
  // v1.19: CMV gerencial indisponível vira MOTIVO (não rebaixa o nível — o CMV da DRE é o por compras).
  const motivoCmvG = motivoCmvGerencial(cmvGerencial);
  if (motivoCmvG) confiancaDRE.motivos.push(motivoCmvG);
  foraDRE.motivo = motivoForaDRE(foraDRE, regime);
  const unique = [...new Set(naoMapeadas)];
  const caixa_estimado = regime === "caixa" && fallback_pct > 0.1;
  if (unique.length > 0) {
    console.log(`[Fin][${company}] DRE ${mes}/${ano} (${regimeTrib}): ${unique.length} categorias sem mapeamento explícito: ${unique.slice(0, 10).join(", ")}`);
  }

  const snapshot = {
    company,
    ano,
    mes,
    regime,
    receita_bruta: dre.receita_bruta,
    deducoes: dre.deducoes,
    receita_liquida: dre.receita_liquida,
    cmv: dre.cmv,
    lucro_bruto: dre.lucro_bruto,
    despesas_operacionais: dre.despesas_operacionais,
    despesas_administrativas: dre.despesas_administrativas,
    despesas_comerciais: dre.despesas_comerciais,
    despesas_financeiras: dre.despesas_financeiras,
    receitas_financeiras: dre.receitas_financeiras,
    resultado_operacional: dre.resultado_operacional,
    outras_receitas: dre.outras_receitas,
    outras_despesas: dre.outras_despesas,
    resultado_antes_impostos: dre.resultado_antes_impostos,
    impostos: dre.impostos,
    resultado_liquido: dre.resultado_liquido,
    // Fase 2 (colunas dedicadas, 1 writer = este upsert). false = "sem pendência fora_dre
    // identificada nesta apuração", NUNCA "lucro validado". NULL = snapshot pré-fase 2.
    fora_dre: Math.round(foraDRE.saidas * 100) / 100,
    resultado_provisorio: foraDRE.composicao_pendente,
    qtd_categorias_sem_mapeamento: unique.length,
    // v1.14 (colunas dedicadas, 1 writer = este upsert): CMV via heurística em R$ e fração do CMV.
    // pct NULL = sem base (CMV ≤ 0); NULL nas duas = snapshot anterior à v1.14. O helper espelha o CHECK.
    ...colunasCmvHeuristica({ cmvTotal: dre.cmv, cmvHeuristica: cmvHeuristicaValor }),
    detalhamento: {
      receitas: detalheReceitas,
      despesas: detalheDespesas,
      categorias_nao_mapeadas: unique,
      impostos: dre.detalhamento_impostos,
      regime_tributario: regimeTrib,
      caixa_estimado,
      confianca: confiancaDRE,
      // v1.17 — contrato versionado: cmv (coluna) = composicao_cmv.liquido.
      composicao_cmv: composicaoCmv,
      composicao_receitas: composicaoReceitas,
      composicao_despesas: composicaoDespesas,
      fora_dre: foraDRE,
      nao_resultado: naoResultado,
      // v1.37 — parcelas de empréstimo abertas pelo Endividamento e as que seguem pendentes, por motivo.
      parcelas_divida: parcelasDivida,
      // v1.18 — extrato sem título: o que entrou (por linha) e o que ficou fora, por motivo.
      extrato: resumoExtrato,
      // v1.19 — CMV gerencial (qtd faturada × CMC do mês), contrato cmv-gerencial-v1. Ausente = snapshot pré-v1.19.
      cmv_gerencial: cmvGerencial,
      // v1.25 — caixa por baixa (PAGTO PARCIAL + liquidado com ≥ 2 baixas). Ausente = competência ou pré-v1.25.
      ...(regime === "caixa" ? { caixa_por_baixa: { contrato: CONTRATO_CAIXA_POR_BAIXA, ...caixaPorBaixa } } : {}),
      mapeamentos_invalidos: [...mapeamentosInvalidos.values()],
      // `cmv_heuristica`: o gatilho do banco anula as colunas cmv_heuristica* quando a marca falta
      // (bundle velho que não as reescreve deixaria valor de outra apuração ao lado do cmv novo).
      contrato: { versao: "dre-fora-dre-v1", motor: VERSAO, cmv_heuristica: "v1" },
      imposto_teorico,
      // Contrato antigo (mês × 1/3 do trimestre): NULL desde a v1.38 — o delta vive em conferencia_imposto.
      delta_imposto_pct: null,
      conferencia_imposto: conferenciaImposto,
      config_tributaria_completa: configTrib.completa,
    },
    calculated_at: new Date().toISOString(),
  };

  const { error } = await db
    .from("fin_dre_snapshots")
    .upsert(snapshot, { onConflict: "company,ano,mes,regime" });
  // LANÇA: engolir aqui devolvia o snapshot RECÉM-CALCULADO na resposta enquanto a
  // tabela ficava com o do mês passado — a tela mostrava sucesso e, ao recarregar,
  // o DRE velho. Falhar alto deixa o erro visível em fin_sync_log/watchdog.
  if (error && ehTravaMesFechado(error)) throw new DreMesFechado(error.message); // aprovado no meio do cálculo
  if (error) throw new Error(`[Fin][${company}] Erro ao persistir DRE ${mes}/${ano} (${regime}): ${error.message}`);

  return snapshot;
}

// ═══════════════ HELPERS ═══════════════
function parseOmieDate(dateStr: string | null | undefined): string | null {
  if (!dateStr) return null;
  // Handle DD/MM/YYYY
  if (dateStr.includes("/")) {
    const [d, m, y] = dateStr.split("/");
    if (d && m && y) return `${y}-${m.padStart(2, "0")}-${d.padStart(2, "0")}`;
  }
  // Handle YYYY-MM-DD
  if (dateStr.match(/^\d{4}-\d{2}-\d{2}/)) return dateStr.substring(0, 10);
  return null;
}

// ═══════════════ AUTH HELPER ═══════════════
async function validateCaller(
  req: Request,
  db: SupabaseClient
): Promise<{ authorized: boolean; userId?: string; error?: string }> {
  const cronSecret = req.headers.get("x-cron-secret");
  const expectedCron = Deno.env.get("CRON_SECRET");
  if (cronSecret && expectedCron && cronSecret === expectedCron) {
    return { authorized: true, userId: "cron" };
  }

  const authHeader = req.headers.get("authorization");
  if (!authHeader?.startsWith("Bearer ")) {
    return { authorized: false, error: "Token ausente" };
  }
  const token = authHeader.replace("Bearer ", "");

  // Accept service_role key (for cron calls)
  const serviceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  if (token === serviceKey) {
    return { authorized: true, userId: "service_role" };
  }

  // Validate JWT and check role
  const anonClient = createClient(
    Deno.env.get("SUPABASE_URL")!,
    Deno.env.get("SUPABASE_ANON_KEY")!,
    { global: { headers: { Authorization: `Bearer ${token}` } } }
  );
  const { data: { user }, error } = await anonClient.auth.getUser();
  if (error || !user) {
    return { authorized: false, error: "Token inválido" };
  }

  // Gate financeiro: master (user_roles) OU gestor comercial (commercial_roles).
  // omie-financeiro expõe DRE/saldos/CP-CR + sync ERP — não é p/ employee comum.
  // Matriz decidida pelo founder (2026-05-25); espelha o gate do fin-valor-cockpit.
  // `db` é service_role → lê as roles sem esbarrar em RLS.
  const { data: userRoles } = await db
    .from("user_roles")
    .select("role")
    .eq("user_id", user.id);
  const { data: commercialRoles } = await db
    .from("commercial_roles")
    .select("commercial_role")
    .eq("user_id", user.id);

  if (!hasFinanceiroAccess({ userRoles, commercialRoles })) {
    return { authorized: false, error: "Permissão negada: requer master ou gestor comercial" };
  }

  return { authorized: true, userId: user.id };
}

// ═══════════════ SYNC LOG ═══════════════

async function logSync(
  db: SupabaseClient,
  action: string,
  companies: string[],
  triggeredBy: string
): Promise<string> {
  const { data } = await db
    .from("fin_sync_log")
    .insert({
      action,
      companies,
      status: "running",
      triggered_by: triggeredBy,
      started_at: new Date().toISOString(),
    })
    .select("id")
    .single();
  return data?.id || "";
}

async function completeSync(
  db: SupabaseClient,
  logId: string,
  results: Record<string, unknown> | null,
  errorMsg?: string,
  startTime?: number,
  opts?: { skippedBusy?: boolean }
) {
  if (!logId) return;
  // skipped_busy: a invocação NÃO adquiriu o lease da conta e saiu sem tocar Omie/cursor.
  // completed_at=NULL de propósito → invisível p/ os consumidores de frescor
  // (_data_health_compute/fin_calcular_confiabilidade/fin_sync_heartbeat filtram
  // completed_at IS NOT NULL ou status='complete'), então NÃO fabrica "sync recente".
  // Erro (inclui lease_error, fail-closed) tem precedência sobre skipped_busy.
  const skipped = opts?.skippedBusy === true && !errorMsg;
  const status = errorMsg ? "error" : skipped ? "skipped_busy" : "complete";
  const completedAt = skipped ? null : new Date().toISOString();

  // Try with observability columns first (migration 200500)
  const { error } = await db
    .from("fin_sync_log")
    .update({
      status,
      results: results || {},
      error_message: errorMsg || null,
      completed_at: completedAt,
      duracao_ms: startTime ? Date.now() - startTime : null,
      api_calls: apiCallCount,
      rate_limits_hit: rateLimitHits,
      entidades_por_empresa: results || {},
    })
    .eq("id", logId);

  // Fallback: if columns don't exist yet (200500 not applied), retry with base columns only
  if (error) {
    console.log(`[Fin] completeSync fallback (extra columns may not exist): ${error.message}`);
    const { error: fbError } = await db
      .from("fin_sync_log")
      .update({
        status,
        results: results || {},
        error_message: errorMsg || null,
        completed_at: completedAt,
      })
      .eq("id", logId);
    // NÃO engolir o erro do fallback (Codex #8): se o UPDATE falhar (ex.: CHECK sem
    // 'skipped_busy' pq a migration não foi aplicada), a linha fica 'running' → o
    // watchdog varre p/ 'error' em 30min. Logar alto pra o incidente não ficar mudo.
    if (fbError) {
      console.error(`[Fin] completeSync FALHOU ao gravar status='${status}' (linha ${logId} fica running→órfã): ${fbError.message}`);
    }
  }
}

// ───────── Cursor de paginação resumível (tabela fin_sync_cursor) ─────────
// Permite que CP/CR/mov retomem de onde pararam entre invocações, pra cobrir
// empresas grandes (ex: colacor CR ~292 págs) sem estourar o time-budget de
// 130s. next_page NULL = sem resume pendente (começa do início na próxima).
// Marca ausência ao fim de um ciclo completo (RPC service_role; db/2026-12-02-fin-movimentos-ausencia-confirmada.sql).
// v1.32: a varredura só ELEGE candidatas (mesmo predicado da RPC); ausente é só o que a releitura do título
// confirma (confirmar-ausencia.ts), e a RPC recebe essa lista. Nunca lança: falha de seleção, da confirmação ou
// da RPC volta no resultado, sem marcar (os dados vistos já foram gravados).
/** Acima disto (teto do PostgREST) a seleção não é inteira: não confirma nada (ciclo suspeito de qualquer jeito). */
const AUSENCIA_MAX_CANDIDATAS = 1000;

async function marcarAusenciaMovimentos(
  db: SupabaseClient,
  company: Company,
  cicloIniciadoEm: Date | null,
  janelaPedida: { dataInicioIso: string | null; dataFimIso: string | null },
): Promise<Record<string, unknown>> {
  const janela = janelaAusencia({ cicloIniciadoEm, ...janelaPedida });
  if (!janela || !cicloIniciadoEm) return { marcou: false, motivo: "sem_ciclo_conhecido" };
  try {
    // Chave e título como TEXTO: são bigint, e o hash legado passa de 2^53 (number perderia dígitos e
    // nenhuma chave relida bateria — toda candidata pareceria ausente).
    const { data: linhas, error: eSel } = await db
      .from("fin_movimentacoes")
      .select("chave:omie_ncodmov::text, titulo:omie_codigo_lancamento::text, ncodbaixa:omie_ncodbaixa::text, grupo:categoria_descricao, ausente_omie_desde")
      .eq("company", company)
      .gte("data_movimento", janela.desde)
      .lte("data_movimento", janela.ate)
      .lt("updated_at", cicloIniciadoEm.toISOString())
      .order("id", { ascending: true })
      .limit(AUSENCIA_MAX_CANDIDATAS);
    if (eSel) return { marcou: false, motivo: "erro_candidatas", erro: mensagemDeErro(eSel), janela };
    const brutas = (linhas ?? []) as { chave: string | null; titulo: string | null; ncodbaixa: string | null; grupo: string | null; ausente_omie_desde: string | null }[];
    if (brutas.length >= AUSENCIA_MAX_CANDIDATAS) {
      return { marcou: false, motivo: "candidatas_demais", candidatas: brutas.length, janela };
    }
    const candidatas: Candidata[] = [];
    // v1.34: a foto sem nCodBaixa do título/previsão não concorre (o status entra no hash; ausencia-movimentos.ts).
    let fotosForaDaEleicao = 0;
    for (const l of brutas) {
      if (!elegivelParaAusencia(l)) {
        fotosForaDaEleicao++;
        continue;
      }
      if (typeof l.chave !== "string" || l.chave === "") continue; // sem chave legível: nunca confirma
      const t = l.titulo === null ? null : Number(l.titulo);
      candidatas.push({
        chave: l.chave,
        titulo: t !== null && Number.isSafeInteger(t) && t > 0 ? t : null,
        marcada: l.ausente_omie_desde !== null,
        grupo: l.grupo,
      });
    }

    const confirmacao = await confirmarAusencias<OmieMovimento>(candidatas, {
      lerTitulo: (codigo) => lerTitulo(codigo, { listarPagina: (c, p) => listarPaginaPorTitulo(company, c, p, "Ausência") }),
      chavesDe: (m) => chavesDoMovimentoOmie(company, m),
      semDatasDe: (m) => identidadeSemDatas(company, m),
      duvida: (m) => duvidaDoMovimento(m, montarItemMovimento(company, m, new Date().toISOString()) !== null),
      limparMarcas: async (chaves) => {
        // Só a marca: sem tocar `updated_at` (não foi "vista" pela varredura; foi PROVADA viva pela releitura).
        // Lotes de 100: 900 hashes de 19 dígitos numa URL passam dos 16 KB do gateway (Codex P2).
        let limpas = 0;
        for (let k = 0; k < chaves.length; k += 100) {
          const { data, error } = await db.from("fin_movimentacoes")
            .update({ ausente_omie_desde: null })
            .eq("company", company)
            .in("omie_ncodmov", chaves.slice(k, k + 100))
            .not("ausente_omie_desde", "is", null)
            .select("id");
          if (error) {
            // Lote que falha: devolve o que JÁ limpou (contagem honesta); o resto volta no próximo ciclo.
            console.error(`[Fin][${company}] Mov ausência: limpar marca falhou após ${limpas} — ${mensagemDeErro(error)}`);
            return limpas;
          }
          limpas += (data ?? []).length;
        }
        return limpas;
      },
      deveParar: () => orcamentoRestanteMs() < REFOTO_MARGEM_MS,
      log: (msg) => console.log(`[Fin][${company}] Mov ${msg}`),
    }, { semente: sementeAleatoria() });
    const { confirmadas, ...contagem } = confirmacao;

    const { data, error } = await db.rpc("fin_movimentacoes_marcar_ausencia", {
      p_company: company,
      p_ciclo_iniciado_em: cicloIniciadoEm.toISOString(),
      p_desde: janela.desde,
      p_ate: janela.ate,
      p_confirmadas: confirmadas,
    });
    if (error) {
      console.error(`[Fin][${company}] Mov: marcar ausência falhou — ${mensagemDeErro(error)}`);
      return { marcou: false, motivo: "erro_rpc", erro: mensagemDeErro(error), janela, confirmacao: { ...contagem, confirmadas: confirmadas.length, fotos_fora_da_eleicao: fotosForaDaEleicao } };
    }
    console.log(`[Fin][${company}] Mov: ausência ${JSON.stringify(data)} janela ${janela.desde}..${janela.ate} confirmação ${JSON.stringify({ ...contagem, confirmadas: confirmadas.length, fotos_fora_da_eleicao: fotosForaDaEleicao })}`);
    return { ...(data as Record<string, unknown>), janela, confirmacao: { ...contagem, confirmadas: confirmadas.length, fotos_fora_da_eleicao: fotosForaDaEleicao } };
  } catch (e) {
    console.error(`[Fin][${company}] Mov: ausência abortada — ${mensagemDeErro(e) ?? "erro sem mensagem"}`);
    return { marcou: false, motivo: "erro_confirmacao", erro: mensagemDeErro(e) ?? "erro sem mensagem", janela };
  }
}

async function readCursorCicloIniciadoEm(
  db: SupabaseClient,
  company: string,
  resource: string,
): Promise<Date | null> {
  try {
    const { data } = await db
      .from("fin_sync_cursor")
      .select("ciclo_iniciado_em")
      .eq("company", company)
      .eq("resource", resource)
      .maybeSingle();
    return lerCicloIniciadoEm((data as { ciclo_iniciado_em?: unknown } | null)?.ciclo_iniciado_em);
  } catch {
    return null;
  }
}

async function readCursorStartPage(
  db: SupabaseClient,
  company: string,
  resource: string,
): Promise<number | undefined> {
  try {
    const { data } = await db
      .from("fin_sync_cursor")
      .select("next_page")
      .eq("company", company)
      .eq("resource", resource)
      .maybeSingle();
    const np = (data as { next_page?: number | null } | null)?.next_page;
    return typeof np === "number" ? np : undefined;
  } catch {
    return undefined; // tabela ausente / erro → começa do início
  }
}

// Janela de backfill persistida no cursor (só movimentações usam). Faz a
// continuação `*/10` herdar a janela ampla durante o backfill. undefined =
// incremental normal. Ver migration 20260527220001.
async function readCursorBackfillDesde(
  db: SupabaseClient,
  company: string,
  resource: string,
): Promise<string | undefined> {
  try {
    const { data } = await db
      .from("fin_sync_cursor")
      .select("backfill_desde")
      .eq("company", company)
      .eq("resource", resource)
      .maybeSingle();
    const bf = (data as { backfill_desde?: string | null } | null)?.backfill_desde;
    return bf ?? undefined;
  } catch {
    return undefined;
  }
}

async function writeCursor(
  db: SupabaseClient,
  company: string,
  resource: string,
  result: { complete?: boolean; nextPage?: number | null },
  backfillDesde?: string | null,
  // Só movimentações: arranque do ciclo em curso; limpo ao completar. undefined = não toca a coluna.
  cicloIniciadoEm?: Date | null,
): Promise<boolean> {
  const nextPage = result.complete ? null : (result.nextPage ?? null);
  // Ao completar (página 1), limpa a janela de backfill → volta ao incremental.
  // Enquanto pendente, preserva a janela pra a continuação herdar.
  const bf = result.complete ? null : (backfillDesde ?? null);
  try {
    const { error } = await db
      .from("fin_sync_cursor")
      .upsert(
        {
          company,
          resource,
          next_page: nextPage,
          backfill_desde: bf,
          updated_at: new Date().toISOString(),
          ...(cicloIniciadoEm === undefined
            ? {}
            : { ciclo_iniciado_em: result.complete || !cicloIniciadoEm ? null : cicloIniciadoEm.toISOString() }),
        },
        { onConflict: "company,resource" },
      );
    // O supabase-js não lança: sem checar `error`, um cursor que não gravou some em silêncio.
    if (error) {
      console.error(`[Fin][${company}] cursor ${resource} NÃO gravado — ${mensagemDeErro(error)}`);
      return false;
    }
    return true;
  } catch {
    /* tabela ausente → ignora (degrada pro comportamento sem cursor) */
    return false;
  }
}

// ───────── Lease por company (single-flight da CONTA Omie) ─────────
// Espelha o state-machine SQL da migration 20260704150000 (fin_sync_lease_acquire/
// release — SECURITY DEFINER gated a service_role). Fecha o achado P1: syncs
// concorrentes na MESMA conta Omie → rate-limit fatal SILENCIOSO que mente
// status=complete com synced=0. Rate-limit do Omie é por CONTA (=company) → o lease
// é por company. O lease atômico TEM que ser RPC (`.or()`/predicado em UPDATE do
// PostgREST quebra 42703 — CLAUDE.md). Provado no PG17: db/test-fin-sync-lease.sh.
type LeaseOutcome =
  | { kind: "acquired"; token: string }
  | { kind: "busy" }
  | { kind: "error"; message: string };

// Tenta tomar o lease da conta ATOMICAMENTE (1 retry curto em erro de RPC). Distingue
// 3 desfechos: `acquired` (roda), `busy` (data=null sem erro → outra invocação viva →
// skip), `error` (RPC falhou após retry). ⚠️ supabase-js .rpc() NÃO lança — resolve
// {data,error}; por isso checamos `error` explicitamente.
async function acquireCompanyLease(
  db: SupabaseClient,
  company: Company,
  holder: string,
): Promise<LeaseOutcome> {
  for (let attempt = 0; attempt < 2; attempt++) {
    const { data, error } = await db.rpc("fin_sync_lease_acquire", {
      p_company: company,
      p_holder: holder,
    });
    if (!error) {
      return typeof data === "string" && data
        ? { kind: "acquired", token: data }
        : { kind: "busy" };
    }
    console.error(`[Fin][${company}] lease_acquire erro (tent ${attempt + 1}/2): ${error.message}`);
    if (attempt === 0) await new Promise((r) => setTimeout(r, 500));
    else return { kind: "error", message: error.message };
  }
  return { kind: "error", message: "lease_acquire inalcançável" };
}

// Libera o lease (token-guarded na RPC). Best-effort: uma falha de release NÃO derruba
// o sync — o TTL (300s) cobre a liberação eventual.
async function releaseCompanyLease(
  db: SupabaseClient,
  company: Company,
  token: string,
): Promise<void> {
  const { error } = await db.rpc("fin_sync_lease_release", {
    p_company: company,
    p_token: token,
  });
  if (error) console.error(`[Fin][${company}] lease_release erro (segue; TTL cobre): ${error.message}`);
}

// Roda `fn` SÓ com o lease da conta. `busy` → {skipped_busy:true} (NÃO toca Omie/cursor
// → o cursor é preservado, a continuação */10 retoma). `error` de RPC → {lease_error}
// FAIL-CLOSED: NÃO roda destravado (rodaria concorrente e mentiria complete — Codex);
// o handler agrega isso p/ status='error' → o watchdog tail-failing alerta.
async function runOmieWithLease<T>(
  db: SupabaseClient,
  company: Company,
  holder: string,
  fn: () => Promise<T>,
): Promise<T | { skipped_busy: true } | { lease_error: string }> {
  const lease = await acquireCompanyLease(db, company, holder);
  if (lease.kind === "busy") {
    console.log(`[Fin][${company}] skipped_busy: outra invocação segura o lease da conta`);
    return { skipped_busy: true };
  }
  if (lease.kind === "error") {
    return { lease_error: lease.message };
  }
  try {
    return await fn();
  } finally {
    await releaseCompanyLease(db, company, lease.token);
  }
}

// Actions que enumeram pesado na conta Omie e por isso passam pelo lease.
// (cats/cc/debug_raw/calcular_dre* NÃO — ver spec §Escopo.)
const LEASE_ACTIONS = new Set([
  "sync_all", "sync_contas_pagar", "sync_contas_receber", "sync_movimentacoes",
]);

// Canárias de deploy: dry-run puro (helpers sobre fixtures; sem Omie, sem DB) → NÃO podem abrir
// linha em fin_sync_log. Não é higiene, é money-path: DOIS consumidores de frescor leem essa
// tabela SEM filtrar `action` (conferido via psql-ro 2026-07-29) — `_data_health_compute` pega o
// último log com `completed_at IS NOT NULL` para o cartão `omie_sync_financeiro`, e
// `fin_calcular_confiabilidade` faz `MAX(completed_at) WHERE status='complete' AND company =
// ANY(companies)`. Como a probe roda sem `company` no body, `resolveCompanies` devolve as TRÊS:
// uma probe logada carimbaria "sync financeiro recente" nas 3 empresas sem ter sincronizado nada —
// exatamente a fabricação de frescor que o `skipped_busy` (completed_at NULL) existe para evitar.
// Com logId="" o `completeSync` também vira no-op (`if (!logId) return`).
// ── Conferência de saldo (item 7): leituras do ListarExtrato por conta × 1º do mês ──────────────────────
// Escritor único de fin_saldo_omie_leitura. Retomável: o que já foi lido HOJE (SP) não é relido, então uma
// invocação que estoura o orçamento é completada pela próxima (`pendentes` > 0 ⇒ chame de novo).
// Falha numa conta não derruba as outras: fica sem linha (a RPC diz "sem leitura"), nunca 0.
async function conferirSaldoOmie(
  db: SupabaseClient,
  company: Company,
  datas: string[],
  hoje: string,
): Promise<Record<string, unknown>> {
  const contas = exigirLinhas(
    await db.from("fin_contas_correntes").select("omie_ncodcc").eq("company", company).order("omie_ncodcc").limit(1000),
    `fin_contas_correntes(${company})`,
  ) as { omie_ncodcc: number }[];
  if (contas.length >= 1000) throw new Error(`[Fin][${company}] conferir_saldo_omie: 1000+ contas correntes — paginar antes de confiar`);
  const leiturasAntes = (exigirLeitura(
    await db.from("fin_saldo_omie_leitura").select("omie_ncodcc,data,lido_em").eq("company", company).in("data", datas).limit(1000),
    `fin_saldo_omie_leitura(${company})`,
  ) as { omie_ncodcc: number; data: string; lido_em: string }[] | null) ?? [];
  // Capa de 1000 do PostgREST: lista cortada faria reler o que já foi lido (custo, não erro) — mas recusa igual.
  if (leiturasAntes.length >= 1000) throw new Error(`[Fin][${company}] conferir_saldo_omie: 1000+ leituras no plano — peça menos meses`);
  const jaLidas = new Set(
    leiturasAntes.filter((l) => hojeSP(new Date(l.lido_em)) === hoje).map((l) => `${l.omie_ncodcc}|${l.data}`),
  );

  let lidas = 0;
  let puladas = 0;
  let pendentes = 0;
  const falhas: { omie_ncodcc: number; data: string; erro: string }[] = [];
  for (const c of contas) {
    for (const data of datas) {
      if (jaLidas.has(`${c.omie_ncodcc}|${data}`)) { puladas++; continue; }
      if (isTimeBudgetExhausted()) { pendentes++; continue; }
      let saldos: ReturnType<typeof lerSaldosExtrato> = null;
      try {
        const dataOmie = paraDataOmie(data);
        saldos = lerSaldosExtrato(await callOmie(company, "financas/extrato/", "ListarExtrato", {
          nCodCC: c.omie_ncodcc,
          dPeriodoInicial: dataOmie,
          dPeriodoFinal: dataOmie,
          cExibirApenasSaldo: "S",
        }));
        if (!saldos) falhas.push({ omie_ncodcc: c.omie_ncodcc, data, erro: "resposta sem nSaldoAnterior numérico" });
      } catch (e) {
        falhas.push({ omie_ncodcc: c.omie_ncodcc, data, erro: mensagemDeErro(e) });
      }
      if (!saldos) continue;
      const { error } = await db.from("fin_saldo_omie_leitura").upsert({
        company,
        omie_ncodcc: c.omie_ncodcc,
        data,
        ...saldos,
        lido_em: new Date().toISOString(),
        versao_edge: VERSAO,
      }, { onConflict: "company,omie_ncodcc,data" });
      // LANÇA: leitura que não grava some calada e a tela diria "sem leitura" por erro de transporte nosso.
      if (error) throw new Error(`[Fin][${company}] fin_saldo_omie_leitura ${c.omie_ncodcc} ${data}: ${error.message}`);
      lidas++;
    }
  }
  return { contas: contas.length, datas, lidas, ja_lidas_hoje: puladas, pendentes, falhas: falhas.length, falhas_amostra: falhas.slice(0, 5) };
}

// `reler_titulos` (v1.35) entra pelo mesmo motivo: só LÊ o Omie (nada sincronizado) — logar carimbaria frescor.
const PROBE_ACTIONS = new Set(["paginacao_probe", "reler_titulos"]);

// Roda o sync de UMA company sob o lease, com sua PRÓPRIA linha de fin_sync_log
// (companies=[co]). ⚠️ POR QUÊ por-company e não 1 linha por invocação: numa chamada
// multi-company (ex.: syncAll das 3), uma company pulada herdaria o 'complete' de
// outra via o companies[] COMPARTILHADO — os consumidores de frescor filtram
// status='complete' AND co=ANY(companies) → frescor FALSO da pulada (achado Codex).
// Cada company tem seu status honesto: complete | skipped_busy (completed_at NULL) |
// error (lease_error, fail-closed → watchdog alerta). Reseta os counters de telemetria
// por company (a linha é por-company); NÃO reseta o budget global (é da invocação).
async function runLeasedCompanySync(
  db: SupabaseClient,
  action: string,
  co: Company,
  userId: string,
  fn: () => Promise<Record<string, unknown>>,
): Promise<unknown> {
  const coStart = Date.now();
  apiCallCount = 0;
  rateLimitHits = 0;
  const coLogId = await logSync(db, action, [co], userId);
  try {
    const outcome = await runOmieWithLease(db, co, coLogId, fn);
    const leaseErr = (outcome as { lease_error?: string })?.lease_error;
    const skipped = (outcome as { skipped_busy?: boolean })?.skipped_busy === true;
    await completeSync(
      db,
      coLogId,
      { [co]: outcome },
      leaseErr ? `lease indisponível (fail-closed): ${leaseErr}` : undefined,
      coStart,
      { skippedBusy: skipped },
    );
    return outcome;
  } catch (e) {
    // Fecha a linha desta company como error (senão fica 'running' órfã) e re-lança.
    try { await completeSync(db, coLogId, null, String(e), coStart); } catch { /* best-effort */ }
    throw e;
  }
}

// ═══════════════ HANDLER PRINCIPAL ═══════════════
Deno.serve(async (req) => {
  if (req.method === "OPTIONS") {
    return new Response("ok", { headers: corsHeaders });
  }

  // Sonda de versão — ANTES do `createClient` e do `validateCaller`, com gate PRÓPRIO.
  // O gate normal desta edge aceita `x-cron-secret`, mas tem assinatura `validateCaller(req,
  // supabase)`: usá-lo aqui obrigaria a criar o client primeiro, que é justamente o que o gate
  // estrutural "a sonda responde ANTES do createClient" proíbe — a sonda deixaria de ser o único
  // caminho sem IO. Ver versao.ts / _shared/sonda-versao.ts.
  const corpoBruto = await req.json().catch(() => ({}));
  const decisaoSonda = classificarSonda(corpoBruto);
  if (decisaoSonda.tipo !== "disparo") {
    const authSonda = await authorizeCronOrStaff(req);
    if (!authSonda.ok) return authSonda.response;
    const corpo = decisaoSonda.tipo === "sonda"
      ? respostaSonda(VERSAO)
      : { error: erroSondaAmbigua(decisaoSonda.valor, EFEITO) };
    return new Response(JSON.stringify(corpo), {
      status: decisaoSonda.tipo === "sonda" ? 200 : 400,
      headers: { ...corsHeaders, "Content-Type": "application/json" },
    });
  }

  const supabase = createClient(
    Deno.env.get("SUPABASE_URL")!,
    Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!
  );

  // Içados pra fora do try: o catch precisa finalizar o log órfão (sem isto a
  // linha fica 'running' pra sempre — nunca vira 'error' — e a falha some).
  let logId = "";
  let startTime = Date.now();
  let syncFinalized = false;

  try {
    // Auth check (Ponto 6)
    const auth = await validateCaller(req, supabase);
    if (!auth.authorized) {
      return new Response(
        JSON.stringify({ success: false, error: auth.error }),
        { status: 403, headers: { ...corsHeaders, "Content-Type": "application/json" } }
      );
    }

    // Marca origem no audit log para todas as mutações desta invocação
    await setAuditOrigem(supabase, 'omie_sync');

    // Lê de `corpoBruto` (já consumido acima pela sonda): o corpo de um Request só se lê UMA vez,
    // e um segundo `req.json()` aqui lançaria "Body already consumed".
    //
    // SEM cast: `req.json()` já devolve `any`, que é exatamente o tipo que este destructuring tinha
    // antes de o parse subir. Um `as Record<string, any>` aqui seria `any` ESCRITO, que o
    // `@typescript-eslint/no-explicit-any` reprova — e reprovou (o único erro do `bun lint` nesta
    // fatia; os outros 75 são warnings pré-existentes).
    const { action, company, companies, filtro_data_de, filtro_data_ate, ano, mes, meses, maxPages, entidade, ncodcc, regime: requestedRegime } =
      corpoBruto;

    const targetCompanies = resolveCompanies({ companies, company, allowed: ALLOWED_COMPANIES }) as Company[];

    // Reset global counters per invocation
    globalStartTime = Date.now();
    startTime = globalStartTime;
    apiCallCount = 0;
    rateLimitHits = 0;
    // Lease actions logam POR COMPANY (runLeasedCompanySync) → sem linha única de
    // invocação (que teria companies[] compartilhado e mentiria frescor da company
    // pulada — achado Codex). logId="" p/ elas; o catch abaixo respeita isso.
    const usaLogPorCompany = LEASE_ACTIONS.has(action);
    // Canária (PROBE_ACTIONS) também sai com logId="" — não sincroniza nada, e logar fabricaria
    // frescor nos consumidores que não filtram action (ver PROBE_ACTIONS).
    logId = usaLogPorCompany || PROBE_ACTIONS.has(action)
      ? ""
      : await logSync(supabase, action, targetCompanies, auth.userId || "unknown");

    let result: Record<string, unknown> = {};

    // calcular_dre e calcular_dre_year: mês fechado sai como "pulado" (mes-fechado.ts), sem derrubar o resto do lote.
    const recalcular = async (anoDre: number, mesesDre: number[], regimes: Regime[]) => {
      const { porEmpresa, pulados } = await recalcularMeses({
        empresas: targetCompanies,
        ano: anoDre,
        meses: [...mesesDre].sort((a, b) => a - b), // a conferência do imposto lê os meses anteriores já refeitos
        regimes,
        travadoPor: (co, a, m) => lerTrava(supabase as unknown as ClienteTrava, co, a, m),
        calcular: (co, a, m, reg) => calcularDRE(supabase, co, a, m, reg),
      });
      Object.assign(result, porEmpresa, { meses_pulados: pulados });
    };

    switch (action) {
      case "sync_all": {
        // Ponto 2: inclui TODAS as entidades, incluindo movimentações.
        // Sob o lease da conta: o bloco inteiro de uma company roda com 1 lease;
        // outra invocação na mesma conta vira skipped_busy.
        for (const co of targetCompanies) {
          result[co] = await runLeasedCompanySync(supabase, action, co, auth.userId || "unknown", async () => {
            console.log(`[Fin] Sync completo ${co}...`);
            const cats = await syncCategorias(supabase, co);
            const ccs = await syncContasCorrentes(supabase, co);

            const dataInicio =
              filtro_data_de ||
              paraDataOmie(somarMeses(hojeSP(), -6));
            const dataFim = filtro_data_ate || paraDataOmie(hojeSP());

            const cp = await syncContasPagar(supabase, co, dataInicio, dataFim, maxPages || 500);
            const cr = await syncContasReceber(supabase, co, dataInicio, dataFim, maxPages || 500);

            // Movimentações: últimos 3 meses (mais recente, volume menor)
            const dataInicioMov =
              filtro_data_de ||
              paraDataOmie(somarMeses(hojeSP(), -3));
            // Sem cursor: começa do topo agora; só marca ausência se completar nesta invocação.
            const cicloMov = cicloDaInvocacao({ retomada: false, janelaManual: !!filtro_data_ate, cicloDoCursor: null, agora: new Date() });
            const movSync = await syncMovimentacoes(supabase, co, dataInicioMov, dataFim, maxPages || 500, undefined, 30);
            const mov = {
              ...movSync,
              ausencia: podeMarcarAusencia({ complete: movSync.complete, cursorGravado: true, ciclo: cicloMov })
                ? await marcarAusenciaMovimentos(supabase, co, cicloMov, movSync.janelaPedida)
                : null,
            };

            return {
              categorias: cats,
              contas_correntes: ccs,
              contas_pagar: cp,
              contas_receber: cr,
              movimentacoes: mov,
            };
          });
        }
        break;
      }

      case "sync_categorias": {
        for (const co of targetCompanies) {
          result[co] = await syncCategorias(supabase, co);
        }
        break;
      }

      case "sync_contas_correntes": {
        for (const co of targetCompanies) {
          result[co] = await syncContasCorrentes(supabase, co);
        }
        break;
      }

      case "sync_contas_pagar": {
        const dataInicio =
          filtro_data_de ||
          paraDataOmie(somarMeses(hojeSP(), -6));
        const dataFim = filtro_data_ate || paraDataOmie(hojeSP());
        for (const co of targetCompanies) {
          result[co] = await runLeasedCompanySync(supabase, action, co, auth.userId || "unknown", async () => {
            // Cursor ESTRITO (lança em erro, ≠ readCursorStartPage/writeCursor que engolem): uma leitura que
            // falha lida como "nenhum" recomeçaria na página 1 e regravaria o início do ciclo DEPOIS de páginas
            // que a continuação velha não relê — títulos delas pareceriam ausentes (revisão Caminho B, P2).
            const startPage = (await lerCursorEstrito(supabase, co, "contas_pagar")) ?? 1;
            // Início do ciclo full gravado ANTES da página 1: "visto no ciclo" = updated_at >= ele (o upsert
            // carimba). Falha ao gravar NÃO para o sync: o marcador velho que fica é de um ciclo ANTERIOR, e
            // início mais antigo só faz mais títulos parecerem vistos (menos candidatos) — lado conservador.
            if (startPage === 1) {
              try {
                await gravarMarcadorCR(supabase, co, MARCADOR_CP_FULL_INICIO, new Date());
              } catch (e) {
                console.error(`[Fin][${co}] CP marcador de início do ciclo: ${mensagemDeErro(e) ?? "erro sem mensagem"}`);
              }
            }
            const r = await syncContasPagar(supabase, co, dataInicio, dataFim, maxPages, startPage);
            await gravarCursorEstrito(supabase, co, "contas_pagar", r);
            if (!r.complete) return r;
            // Ciclo chegou ao FIM REAL: reconcilia exclusões (cp-reconciliacao.ts). Falha aqui LANÇA
            // (fin_sync_log=error) depois do cursor gravado — o espelho deste ciclo já está salvo.
            const inicio = await lerMarcadorCR(supabase, co, MARCADOR_CP_FULL_INICIO);
            if (!inicio) return { ...r, reconciliacao: "sem_inicio_ciclo" };
            return { ...r, reconciliacao: await executarReconciliacaoCP(inicio.toISOString(), depsReconciliacaoCP(supabase, co, inicio)) };
          });
        }
        break;
      }

      case "sync_contas_receber": {
        const dataInicio =
          filtro_data_de ||
          paraDataOmie(somarMeses(hojeSP(), -6));
        const dataFim = filtro_data_ate || paraDataOmie(hojeSP());
        for (const co of targetCompanies) {
          result[co] = await runLeasedCompanySync(supabase, action, co, auth.userId || "unknown", async () => {
            // t0 congelado ANTES de qualquer leitura: marca d'água e guardas da reconciliação usam ele.
            const t0 = new Date();
            const cursorPage = await lerCursorCR(supabase, co);
            const modo = decidirModoCR({
              cursorPendente: cursorPage !== undefined,
              estado: await lerEstadoCR(supabase, co),
              agora: t0,
            });
            if (modo.modo === "incremental") {
              const pagtoParcial = novoResumoPagtoParcial();
              const r = await executarIncrementalCR(modo, depsIncrementalCR(supabase, co, t0, pagtoParcial));
              return { modo: "incremental", ...r, pagto_parcial: pagtoParcial, complete: true, nextPage: null };
            }
            // Full (comportamento anterior ao lote, intacto) + marcadores. O início só é gravado na
            // página 1; ao chegar ao fim real, `full_ok` recebe esse início — e só se ele existir e for
            // posterior ao último ok (full herdado de bundle antigo, sem início, é refeito do zero).
            const startPage = cursorPage ?? 1;
            if (startPage === 1) {
              try { await gravarMarcadorCR(supabase, co, MARCADOR_FULL_INICIO, t0); } catch (e) {
                console.error(`[Fin][${co}] CR full_inicio não gravado (full segue, não publicará full_ok): ${mensagemDeErro(e) ?? "erro sem mensagem"}`);
              }
            }
            const r = await syncContasReceber(supabase, co, dataInicio, dataFim, maxPages, startPage);
            await gravarCursorCR(supabase, co, r);
            let fullOkPublicado = false;
            if (r.complete) {
              try {
                const inicio = await lerMarcadorCR(supabase, co, MARCADOR_FULL_INICIO);
                const okAnterior = await lerMarcadorCR(supabase, co, MARCADOR_FULL_OK);
                if (inicio && (!okAnterior || inicio > okAnterior)) {
                  await gravarMarcadorCR(supabase, co, MARCADOR_FULL_OK, inicio);
                  fullOkPublicado = true;
                }
              } catch (e) {
                console.error(`[Fin][${co}] CR full_ok não publicado (próximo run refaz o full): ${mensagemDeErro(e) ?? "erro sem mensagem"}`);
              }
            }
            return { modo: modo.modo === "continuar_full" ? "full_continuacao" : "full", motivo: "motivo" in modo ? modo.motivo : null, fullOkPublicado, ...r };
          });
        }
        break;
      }

      case "sync_movimentacoes": {
        const dataFim = filtro_data_ate || paraDataOmie(hojeSP());
        const incrementalDe = paraDataOmie(somarMeses(hojeSP(), -3));
        for (const co of targetCompanies) {
          result[co] = await runLeasedCompanySync(supabase, action, co, auth.userId || "unknown", async () => {
            // mov: undefined = fresh (começa da última página/mais recente); int = resume
            const startPage = await readCursorStartPage(supabase, co, "movimentacoes");
            const cursorBackfill = await readCursorBackfillDesde(supabase, co, "movimentacoes");
            // Backfill = janela ampla client-side. Inicia via body.filtro_data_de (só
            // quando NÃO há resume pendente, pra não reiniciar no meio); resume herda a
            // janela persistida no cursor. NULL = incremental (3 meses, early-exit 30).
            const backfillDesde =
              startPage !== undefined ? (cursorBackfill ?? null) : (filtro_data_de ?? null);
            const dataInicio = backfillDesde || incrementalDe;
            const maxEmpty = backfillDesde ? 300 : 30;
            // Ciclo novo (sem resume) começa AGORA, antes da 1ª página; resume herda o arranque do cursor.
            // `filtro_data_ate` manual em QUALQUER invocação anula o ciclo (o null vai para o cursor): o fim
            // pedido não é persistido e as páginas desta invocação filtram com janela que o fechamento não conhece.
            const ciclo = cicloDaInvocacao({
              retomada: startPage !== undefined,
              janelaManual: !!filtro_data_ate,
              cicloDoCursor: startPage === undefined ? null : await readCursorCicloIniciadoEm(supabase, co, "movimentacoes"),
              agora: new Date(),
            });
            const sincronizado = await syncMovimentacoes(supabase, co, dataInicio, dataFim, maxPages, startPage, maxEmpty);
            const cursorGravado = await writeCursor(supabase, co, "movimentacoes", sincronizado, backfillDesde, ciclo);
            // Marca só com o fechamento JÁ registrado no cursor: cursor não gravado ⇒ a próxima invocação relê a
            // p1 e fecharia o MESMO ciclo de novo (Codex P0). E só as candidatas que a releitura por título confirmar.
            const r = {
              ...sincronizado,
              ausencia: podeMarcarAusencia({ complete: sincronizado.complete, cursorGravado, ciclo })
                ? await marcarAusenciaMovimentos(supabase, co, ciclo, sincronizado.janelaPedida)
                : null,
            };
            // Re-foto dirigida dos PAGTO PARCIAL fora da janela de 3 meses: na invocação que FECHA um ciclo
            // incremental (2×/dia), DEPOIS do incremental gravado e do cursor — no início (v1.26) a trava
            // do Omie depois das páginas vazias da re-foto derrubava a 1ª chamada do incremental (v1.29).
            // Nunca lança; usa o budget que sobrou, dentro do lease.
            const fechouIncremental = r.complete === true && !backfillDesde && !filtro_data_ate;
            // v1.31: baixas INCLUÍDAS desde a última passada, qualquer data_movimento (as retroativas que a
            // janela de 3 meses descarta). Antes da re-foto: é o que falta ao caixa; nunca marca ausência.
            const inclusao = fechouIncremental ? await inclusaoMovimentosDaEmpresa(supabase, co) : null;
            const pagtoParcialRefoto = fechouIncremental ? await refotoPagtoParcialDaEmpresa(supabase, co) : null;
            return { ...r, inclusao, pagto_parcial_refoto: pagtoParcialRefoto };
          });
        }
        break;
      }

      // Ponto 8: contrato unificado — aceita `mes` (number) ou `meses` (number[])
      // Phase 3 (Fundação): calcula ambos regimes (caixa + competência) por padrão.
      // Aceita `regime` opcional ('caixa' | 'competencia' | 'ambos'). Default 'ambos'.
      case "calcular_dre": {
        const [anoDre, mesDre] = hojeSP().split("-").map(Number); // o mês de SP, não o do servidor UTC
        const { ano: targetAno, meses: targetMeses } = resolveDrePeriod({
          ano,
          mes,
          meses,
          defaultAno: anoDre,
          defaultMes: mesDre,
        });
        const regimesToRun: Regime[] = requestedRegime === "caixa"
          ? ["caixa"]
          : requestedRegime === "competencia"
            ? ["competencia"]
            : ["competencia", "caixa"];

        await recalcular(targetAno, targetMeses, regimesToRun);
        break;
      }

      // Ponto 8: calcular_dre_year = todos os meses até o mês atual
      case "calcular_dre_year": {
        // O ano e o mês de SP: na noite do último dia do mês o servidor UTC já está no seguinte, e o snapshot
        // do mês que nem começou saía zerado.
        const [anoSp, mesSp] = hojeSP().split("-").map(Number);
        const targetAno = ano == null ? anoSp : validateAno(ano);
        const currentMonth = anoSp === targetAno ? mesSp : 12;
        await recalcular(targetAno, Array.from({ length: currentMonth }, (_, i) => i + 1), ["competencia", "caixa"]);
        break;
      }

      // Debug: retorna JSON raw do Omie sem transformação (para validação Onda 1)
      case "conferir_saldo_omie": {
        // Item 7: lê o saldo do Omie no 1º de cada mês FECHADO pedido (e no 1º do seguinte). A conferência
        // contra o espelho e o banco é do banco (fin_conferencia_saldo_mes). Corpo: { companies, ano, meses }
        // ou só { companies } = os 3 meses fechados mais recentes.
        const hojeConf = hojeSP();
        const plano = planoDeLeitura(mesesDoCorpo(ano, meses, hojeConf), hojeConf);
        result.meses_fechados = plano.fechados;
        result.meses_abertos = plano.abertos;
        if (plano.datas.length > 0) {
          for (const co of targetCompanies) {
            result[co] = await conferirSaldoOmie(supabase, co, plano.datas, hojeConf);
          }
        }
        break;
      }

      case "debug_raw": {
        const _hojeBR = paraDataOmie(hojeSP());
        const endpoints: Record<string, { endpoint: string; call: string; params: Record<string, unknown> }> = {
          categorias: { endpoint: "geral/categorias/", call: "ListarCategorias", params: { pagina: 1, registros_por_pagina: 2 } },
          contas_correntes: { endpoint: "geral/contacorrente/", call: "ListarContasCorrentes", params: { pagina: 1, registros_por_pagina: 2 } },
          contas_pagar: { endpoint: "financas/contapagar/", call: "ListarContasPagar", params: { pagina: 1, registros_por_pagina: 2 } },
          contas_receber: { endpoint: "financas/contareceber/", call: "ListarContasReceber", params: { pagina: 1, registros_por_pagina: 2 } },
          movimentacoes: { endpoint: "financas/mf/", call: "ListarMovimentos", params: { nPagina: 1, nRegPorPagina: 2 } },
          // Saldo atual real de uma conta (passe ncodcc). Use pra validar o fix de saldo.
          extrato_cc: { endpoint: "financas/extrato/", call: "ListarExtrato", params: { nCodCC: Number(ncodcc) || 0, dPeriodoInicial: _hojeBR, dPeriodoFinal: _hojeBR, cExibirApenasSaldo: "S" } },
        };
        const ep = endpoints[entidade || "contas_pagar"];
        if (!ep) {
          result = { error: "Entidade inválida. Use o campo 'entidade'.", disponiveis: Object.keys(endpoints) };
        } else {
          for (const co of targetCompanies) {
            try {
              const raw = await callOmie(co, ep.endpoint, ep.call, ep.params);
              result[co] = { raw_response_keys: raw ? Object.keys(raw) : null, first_record_sample: null, total_paginas: null };
              if (raw) {
                result[co].total_paginas = raw.total_de_paginas || raw.nTotPaginas || null;
                // Find the array of records
                for (const key of Object.keys(raw)) {
                  if (Array.isArray(raw[key]) && raw[key].length > 0) {
                    result[co].first_record_sample = raw[key][0];
                    result[co].array_key = key;
                    result[co].record_count = raw[key].length;
                    break;
                  }
                }
              }
            } catch (e) { result[co] = { error: String(e) }; }
          }
        }
        break;
      }

      case "reler_titulos": {
        // v1.35 — RELEITURA DIRIGIDA, SÓ LEITURA (releitura-titulos.ts). Relê por `nCodTitulo` os títulos pedidos de UMA
        // empresa e classifica cada chave arquivada (`omie_ncodmov` de fin_movimentacoes_ausentes) como viva | apagada |
        // inconclusiva, devolvendo as linhas cruas como evidência. NÃO grava espelho, marca nem fin_sync_log
        // (PROBE_ACTIONS). Roda SOB O LEASE da conta: a releitura usa o mesmo método do incremental, e duas chamadas
        // concorrentes ao ListarMovimentos são recusadas pelo Omie (Client-1880, omie-chamada.ts) — com o lease ocupado,
        // devolve `skipped_busy` sem tocar o Omie (chame de novo). `nao_lido` = parou por tempo/trava: chame de novo
        // com os restantes.
        // Exatamente `company` (string), sem `companies`: com os dois, o resolvedor escolhe `companies` e a leitura iria
        // para OUTRA empresa que a da linha arquivada (Codex P0, 04/12).
        if (typeof company !== "string" || companies !== undefined || targetCompanies.length !== 1 || targetCompanies[0] !== company) {
          throw new OmieRequestError("reler_titulos: informe exatamente `company` (uma empresa), sem `companies`");
        }
        const pedido = validarPedidoReleitura(corpoBruto.itens);
        if (!pedido.ok) throw new OmieRequestError(`reler_titulos: ${pedido.erro}`);
        const co = targetCompanies[0];
        // Deps IDÊNTICAS às da confirmação do ciclo (marcarAusenciaMovimentos), menos `limparMarcas`, que releitura-titulos.ts
        // troca por captura em memória.
        const saida = await runOmieWithLease(supabase, co, `reler_titulos:${crypto.randomUUID()}`, () =>
          relerTitulos<OmieMovimento>(pedido.itens, {
            lerTitulo: (codigo) => lerTitulo(codigo, { listarPagina: (c, p) => listarPaginaPorTitulo(co, c, p, "Releitura") }),
            chavesDe: (m) => chavesDoMovimentoOmie(co, m),
            semDatasDe: (m) => identidadeSemDatas(co, m),
            duvida: (m) => duvidaDoMovimento(m, montarItemMovimento(co, m, new Date().toISOString()) !== null),
            deveParar: () => orcamentoRestanteMs() < REFOTO_MARGEM_MS,
            log: (msg) => console.log(`[Fin][${co}] Releitura ${msg}`),
          }));
        // Lease inalcançável: sem veredito nenhum — erro, não `success:true` (Codex P2).
        if ("lease_error" in saida) throw new Error(`reler_titulos: lease indisponível (${saida.lease_error})`);
        result = { formato: "reler-titulos-v1", somente_leitura: true, versao: VERSAO, company: co, api_calls: apiCallCount, ...saida };
        break;
      }

      case "paginacao_probe": {
        // CANÁRIA COMPORTAMENTAL dos guards de paginação do #1598 — NÃO escreve, NÃO chama o Omie,
        // NÃO toca o DB. Roda os helpers PUROS **deployados** sobre fixtures fixos e compara com o
        // esperado. Molde: `doc_ambiguo_probe` (omie-analytics-sync) / `identidade_probe`
        // (omie-vendas-sync). Gated pelo `validateCaller` como toda action; fora do `logSync`
        // (ver PROBE_ACTIONS — probe que loga fabrica frescor de sync financeiro).
        //
        // POR QUE EXISTE: neste setup não há prova de VERSÃO de edge. O Supabase é da org do
        // Lovable e o founder não tem conta com acesso ao ref — a Management API (N2) é
        // estruturalmente indisponível (docs/agent/deploy.md, #1590). Depois de deployar o #1598
        // só deu para provar N1 (existência) + rastro do commit do bot + inferência estatística
        // fraca (47 chamadas Omie na run pós-deploy do colacor_sc contra baseline de 45 travada em
        // 13 runs/7 dias — compatível com a sonda nova, mas a contagem de páginas do Omie também
        // pode ter subido). Prova DUAS coisas que o commit de deploy não prova: (1) esta action
        // RESPONDE → o bundle no ar é o desta árvore (binário velho devolve "Ação desconhecida" e
        // a lista `acoes_disponiveis` do default nem cita `paginacao_probe`); (2) a tabela-verdade
        // deployada está CERTA. Não prova que o real-path USA os helpers — isso é o gate estrutural
        // `src/__tests__/paginacao-artesanal-gate.test.ts` (G4/G5) sobre a fonte na main.
        //
        // ⚠️ `contrato` é o version marker exigido por docs/agent/deploy.md §Canárias: sem ele um
        // deploy INTEGRALMENTE velho (com a canária de uma fatia anterior) compara velho×velho e
        // responde ok:true mentindo. Bump a cada fatia que mude o contrato desta canária.
        // Igualdade estrutural ESTÁVEL (mesma mecânica do identidade_probe/doc_ambiguo_probe).
        const stableId = (o: unknown): string =>
          JSON.stringify(o, (_k, v) =>
            v && typeof v === "object" && !Array.isArray(v)
              ? Object.fromEntries(Object.entries(v as Record<string, unknown>).sort(([a], [b]) => a.localeCompare(b)))
              : v);
        const casosProbe: Array<{ caso: string; resolved: unknown; expected: unknown; ok: boolean }> = [];
        const registrar = (caso: string, resolved: unknown, expected: unknown) =>
          casosProbe.push({ caso, resolved, expected, ok: stableId(resolved) === stableId(expected) });

        // ── (1+2) CONTRATO DE PÁGINA: o piso monotônico ALIMENTANDO o veredito ──────────────────
        // Os dois helpers são deliberadamente exercitados JUNTOS, não em tabelas separadas: é o
        // acoplamento que discrimina. Um piso que encolhe (o `|| 1` histórico do #1353) só é
        // visível pelo veredito que ele produz — com teto encolhido, "página vazia ANTES do fim
        // declarado" (anomalia, aborta fail-closed) vira "fim" e o retrato PARCIAL é carimbado
        // como completo. Cada caso abaixo devolve as duas metades + o fail-fast anti-runaway.
        const contratoPagina = (atual: number, declarado: number | undefined, itens: number, pagina: number) => {
          try {
            const teto = proximoTotalPaginas(atual, declarado, MAX_PAGINAS_FIN);
            return { lancou: false, teto, veredito: avaliarPagina(itens, pagina, teto) };
          } catch {
            // Teto anti-runaway rejeita a DECLARAÇÃO (fail-fast, antes de girar a edge contra o Omie).
            return { lancou: true, teto: null, veredito: null };
          }
        };
        const fixturesPagina: Array<{
          caso: string; atual: number; declarado: number | undefined; itens: number; pagina: number;
          expected: { lancou: boolean; teto: number | null; veredito: string | null };
        }> = [
          // itens > 0 → processar (o caminho normal)
          { caso: "pagina_com_itens_processar", atual: 1, declarado: 5, itens: 10, pagina: 1, expected: { lancou: false, teto: 5, veredito: "processar" } },
          // vazia ANTES do piso → anomalia: fault transiente/rate-limit do Omie disfarçado de 200
          // com lista vazia. Completar aqui deixaria a cauda stale com 'complete' mentindo.
          { caso: "pagina_vazia_ANTES_do_piso_anomalia", atual: 1, declarado: 5, itens: 0, pagina: 3, expected: { lancou: false, teto: 5, veredito: "anomalia" } },
          // vazia NO piso → fim normal (nada a processar, inofensivo)
          { caso: "pagina_vazia_NO_piso_fim", atual: 1, declarado: 5, itens: 0, pagina: 5, expected: { lancou: false, teto: 5, veredito: "fim" } },
          // vazia ALÉM do piso → fim (semântica segura; o total declarado é PISO, não verdade)
          { caso: "pagina_vazia_ALEM_do_piso_fim", atual: 1, declarado: 5, itens: 0, pagina: 6, expected: { lancou: false, teto: 5, veredito: "fim" } },
          // declaração MAIOR cresce o teto — sem o crescimento, avaliarPagina(0,7,5) daria "fim"
          { caso: "piso_cresce_com_declaracao_maior", atual: 5, declarado: 9, itens: 0, pagina: 7, expected: { lancou: false, teto: 9, veredito: "anomalia" } },
          // ⭐ o defeito #1353 EXATO: resposta intermediária SEM o campo degradava o teto p/ 1 e a
          // run completava parcial. Com o piso, teto=5 e a p3 vazia é anomalia; sem ele seria "fim".
          { caso: "piso_NAO_encolhe_sem_declaracao", atual: 5, declarado: undefined, itens: 0, pagina: 3, expected: { lancou: false, teto: 5, veredito: "anomalia" } },
          { caso: "piso_NAO_encolhe_com_declaracao_zero", atual: 5, declarado: 0, itens: 0, pagina: 3, expected: { lancou: false, teto: 5, veredito: "anomalia" } },
          // declaração MENOR também não encolhe (teto 3 daria "fim" na p4 — o retrato pararia curto)
          { caso: "piso_NAO_encolhe_com_declaracao_menor", atual: 5, declarado: 3, itens: 0, pagina: 4, expected: { lancou: false, teto: 5, veredito: "anomalia" } },
          // teto anti-runaway do PRÓPRIO omie-financeiro (MAX_PAGINAS_FIN): declaração lixo LANÇA
          // fail-fast, em vez de ser descoberta na página 2001 depois de minutos contra o Omie.
          { caso: "teto_anti_runaway_LANCA", atual: 5, declarado: 100000, itens: 0, pagina: 3, expected: { lancou: true, teto: null, veredito: null } },
        ];
        for (const f of fixturesPagina) {
          registrar(f.caso, contratoPagina(f.atual, f.declarado, f.itens, f.pagina), f.expected);
        }

        // ── (3) DESFECHO DA VARREDURA REVERSA (ListarMovimentos vai do topo declarado até a p1) ──
        // O `complete = pagina < 1` histórico carimbava como completo um retrato que nasceu abaixo
        // do topo (sub-reporte do Omie) e zerava o cursor — a cauda MAIS RECENTE nunca mais era
        // buscada. Quem prova o topo é a SONDA (I/O no caller), não o número declarado.
        registrar(
          "reversa_desceu_tudo_e_sonda_VAZIA_completa",
          desfechoVarreduraReversa({ paginaFinal: 0, inicioVarredura: 80, tetoDeclarado: 80, topoVerificadoVazio: true, paginaSonda: 81 }),
          { complete: true, nextPage: null },
        );
        registrar(
          "reversa_sonda_COM_dado_nao_completa_cursor_na_sonda",
          desfechoVarreduraReversa({ paginaFinal: 0, inicioVarredura: 80, tetoDeclarado: 80, topoVerificadoVazio: false, paginaSonda: 81 }),
          { complete: false, nextPage: 81 },
        );
        // Parou no meio (budget/maxPages/streak) NUNCA completa, mesmo com a sonda vazia:
        // fim-por-exaustão ≠ fim-da-fonte (money-path §8). Este caso é o que reprova um helper
        // que completasse só olhando `topoVerificadoVazio`.
        registrar(
          "reversa_parou_no_meio_cursor_na_pagina_atual",
          desfechoVarreduraReversa({ paginaFinal: 37, inicioVarredura: 80, tetoDeclarado: 80, topoVerificadoVazio: true, paginaSonda: 81 }),
          { complete: false, nextPage: 37 },
        );

        // ── (4) FINGERPRINT DE PÁGINA — provar que NÃO colide ────────────────────────────────────
        // O fingerprint antigo era `${primeiroCodigo}:${count}` e COLIDIA: duas páginas CHEIAS e
        // DIFERENTES cujo 1º título não tem código produzem ambas ":100". Com repetição passando a
        // LANÇAR, colisão vira sync travado. Aqui o `expected` é a RELAÇÃO (colide/igual), não o
        // hash: o valor do FNV não é contrato — a não-colisão é.
        registrar(
          "fingerprint_NAO_colide_com_1o_codigo_ausente",
          { colide: fingerprintPagina([null, 102, 103]) === fingerprintPagina([null, 902, 903]) },
          { colide: false },
        );
        registrar(
          "fingerprint_deterministico_mesma_pagina",
          { igual: fingerprintPagina([101, 102, 103]) === fingerprintPagina([101, 102, 103]) },
          { igual: true },
        );
        registrar(
          "fingerprint_ordem_importa",
          { colide: fingerprintPagina([1, 2, 3]) === fingerprintPagina([3, 2, 1]) },
          { colide: false },
        );
        registrar(
          "fingerprint_tamanhos_diferentes_nao_colidem",
          { colide: fingerprintPagina([1, 2]) === fingerprintPagina([1, 2, 3]) },
          { colide: false },
        );

        // ── (5) listaOmie — o helper LOCAL desta edge ────────────────────────────────────────────
        // `(result.x as T[]) || []` num 200 com campo ausente/null virava "página vazia" = FIM, com
        // a cauda faltando. Só `[]` de verdade é fim; qualquer outra coisa LANÇA. Como ele lança, o
        // caso negativo captura a exceção e AFIRMA que ela veio (deixar vazar seria não testar).
        const rodarLista = (resposta: OmieGenericResponse, campos: string[]) => {
          try {
            return { lancou: false, itens: listaOmie<unknown>(resposta, campos, "[Fin][probe] listaOmie").length };
          } catch {
            return { lancou: true, itens: null };
          }
        };
        registrar("lista_array_de_verdade_passa", rodarLista({ movimentos: [{ a: 1 }, { a: 2 }] }, ["movimentos"]), { lancou: false, itens: 2 });
        // `[]` legítimo é o fim honesto — sem este caso, um helper sempre-lança passaria.
        registrar("lista_vazia_de_verdade_e_fim_legitimo", rodarLista({ movimentos: [] }, ["movimentos"]), { lancou: false, itens: 0 });
        // Sem estes dois, um helper que volte ao `|| []` passaria: é o furo que o #1598 fechou.
        registrar("lista_campo_AUSENTE_lanca", rodarLista({ nTotPaginas: 3 }, ["movimentos"]), { lancou: true, itens: null });
        registrar("lista_campo_NULL_lanca", rodarLista({ movimentos: null }, ["movimentos"]), { lancou: true, itens: null });
        // Alias: o Omie varia o nome do campo por endpoint; o 2º alias tem de ser alcançado.
        registrar("lista_alias_2o_campo_encontrado", rodarLista({ conta_corrente_cadastro: [{ a: 1 }] }, ["ListarContasCorrentes", "conta_corrente_cadastro"]), { lancou: false, itens: 1 });

        result = {
          canary: true,
          contrato: "paginacao-guards-v1",
          ok: casosProbe.every((c) => c.ok), // true = a tabela-verdade deployada bate em TODOS os fixtures
          casos: casosProbe,
        };
        break;
      }

      default:
        await completeSync(supabase, logId, null, `Ação desconhecida: ${action}`, startTime);
        syncFinalized = true;
        return new Response(
          JSON.stringify({
            error: `Ação desconhecida: ${action}`,
            acoes_disponiveis: [
              "sync_all", "sync_categorias", "sync_contas_correntes",
              "sync_contas_pagar", "sync_contas_receber", "sync_movimentacoes",
              "calcular_dre", "calcular_dre_year", "debug_raw", "paginacao_probe", "reler_titulos",
            ],
          }),
          { status: 400, headers: { ...corsHeaders, "Content-Type": "application/json" } }
        );
    }

    // Log final (Ponto 11). Lease actions já fecharam 1 linha POR COMPANY dentro do
    // loop (runLeasedCompanySync) → aqui logId="" e completeSync é no-op. Non-lease
    // actions (calcular_dre*, cats/cc, debug_raw) fecham a linha única da invocação.
    await completeSync(supabase, logId, result, undefined, startTime);
    syncFinalized = true;

    return new Response(JSON.stringify({ success: true, action, ...result }), {
      headers: { ...corsHeaders, "Content-Type": "application/json" },
    });
  } catch (error) {
    console.error("[Fin] Erro:", error);
    // Finaliza o log órfão: marca 'error' em vez de deixar 'running' pra sempre.
    // Guarda syncFinalized → não sobrescreve um completeSync('complete') já feito
    // se a exceção vier depois dele. Update do log em try/catch interno pra NUNCA
    // mascarar a resposta original (se o próprio update falhar, ainda responde).
    if (logId && !syncFinalized) {
      try {
        await completeSync(supabase, logId, null, String(error), startTime);
      } catch (logErr) {
        console.error("[Fin] Falha ao finalizar log órfão:", logErr);
      }
    }
    // Erro de contrato do cliente (período/empresa inválidos) → 400 (não 500).
    const status = error instanceof DrePeriodError || error instanceof OmieRequestError ? 400 : 500;
    return new Response(
      JSON.stringify({ success: false, error: String(error) }),
      {
        status,
        headers: { ...corsHeaders, "Content-Type": "application/json" },
      }
    );
  }
});
