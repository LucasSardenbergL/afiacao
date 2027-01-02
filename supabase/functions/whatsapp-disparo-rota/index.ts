// whatsapp-disparo-rota — Canal WhatsApp PR-6: motor de disparo da proposta de recompra na véspera da rota.
//
// Por invocação (cron 09:00/12:00 BRT, ou staff "rodar agora" — `{ "simular": true }` força simulação):
//   1. rota de amanhã (resolvePrepForWorkday) — sem rota real amanhã ⇒ fim, nada sai;
//   2. a MESMA fila de /rota/propostas: candidatos das cidades → buildContactList → whatsappQueue
//      (fila-rota.ts é o código da tela, espelhado em _shared/wa-*.ts);
//   3. piloto (modo_geral ou piloto_clientes) → RPC de elegibilidade (compra recente, cadência, opt-out,
//      janela de 24h com humano);
//   4. por cliente: cesta (composição do usePropostaPreview) → RPC get_whatsapp_proposta_cotacao (PR-4)
//      → travas de avaliarCotacaoProposta → portão SQL whatsapp_disparo_rota_reservar → edge
//      whatsapp-send-template (caminho ÚNICO de envio, mesma dedupe_key do 1-toque) → orçamento com o elo.
// Dormente (chave desligada / template inativo / sem secret / fora da janela): avalia tudo e grava
// 'simulado' com o motivo. Toda decisão vai ao ledger whatsapp_disparo_rota_log. Lógica pura: plano.ts.
import { createClient, type SupabaseClient } from "npm:@supabase/supabase-js@2";
import { authorizeCronOrStaff, corsHeaders } from "../_shared/auth.ts";
import { recusarHumanoNaoMaster } from "../_shared/gate-master.ts";
import { FalhaLeituraCritica, exigirLeitura } from "../_shared/leitura-critica.ts";
import { fetchAll } from "../_shared/paginate.ts";
import { somarDias } from "../_shared/hoje-sp.ts";
import { comRegistro, type DbRegistro } from "../_shared/registro-execucao.ts";
import { STATUS_NAO_VENDA, STATUS_NAO_VENDA_POSTGREST } from "../_shared/universo-pedidos.ts";
import { resolvePrepForWorkday, type RouteOverrideRow, type RouteScheduleRow } from "../_shared/wa-route-schedule.ts";
import { buildContactList } from "../_shared/wa-contact-list.ts";
import { selectDisparoBatch } from "../_shared/wa-disparo.ts";
import { derivarSinaisContato, type SinaisContato } from "../_shared/wa-route-outcome.ts";
import {
  configDaLista, filtrarCandidatosPorCidade, logsDeContatoPorCliente, montarCandidatosRota,
  type ContactLogRow, type MetricRow, type RouteConfigRow, type VisitScoreRow,
} from "../_shared/wa-fila-rota.ts";
import { hojeSP } from "../_shared/wa-sp-day.ts";
import { montarCestaRecompra } from "../_shared/wa-cesta-recompra.ts";
import { filtrarCestaPorAtivos } from "../_shared/wa-cesta-ativos.ts";
import { selecionarCrossSell, type CrossSellCand } from "../_shared/wa-cross-sell.ts";
import {
  assembleLinesEContexto, buildCrossSellCandidatos,
  type PreviewItem, type PreviewOrder, type PreviewProdById, type PreviewRec,
} from "../_shared/wa-proposta-preview-core.ts";
import {
  avaliarCotacaoProposta, formatarPrazoEntrega, lerCotacao, montarParamsProposta, nomeParaSaudacao,
  type CotacaoProposta, type MotivoTravaGeral,
} from "../_shared/wa-proposta-cotacao.ts";
import {
  agruparPorCarteira, bloqueiosDeEnvio, classificarRespostaEnvio, dedupeKeyProposta, detalheDaCotacao, FALHAS_SEGUIDAS_PARAM,
  falhaTiraAVez, hhmmDeTime,
  hhmmSP, indexarElegibilidade, itensDoOrcamento, lerComando, MOTIVO_PRE_SEM_ACEITE, motivoInelegivel, motivosTrava, ORCAMENTO_LACO_MS,
  ordemDoLaco,
  reservaParaTudo, rotaDoCliente, telefoneDestino, TEMPLATE_PROPOSTA, violacaoInvariantes, type LinhaElegibilidade, type Parar,
} from "./plano.ts";
import { classificarSonda, EFEITO, erroSondaAmbigua, respostaSonda, VERSAO } from "./versao.ts";

const ACAO_REGISTRO = "whatsapp.disparo_rota";
const SUPABASE_URL = Deno.env.get("SUPABASE_URL")!;
const SERVICE_KEY = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
const IN_CHUNK = 200;
const LEDGER_CHUNK = 500;
const JANELA_HISTORICO_DIAS = 365;
const MAX_CROSS_SELL = 2;
const MAX_SECUNDARIOS = 3;
const STATUS_NAO_VENDA_CAIXA_ALTA = new Set(STATUS_NAO_VENDA.map((s) => s.toUpperCase()));

type Db = SupabaseClient;

function json(body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), { status, headers: { ...corsHeaders, "Content-Type": "application/json" } });
}
/** Lista lida de fonte crítica: erro LANÇA (exigirLeitura) e data nula sem erro também — nunca vira [] (fail-closed). */
function exigirLinhas<T>(res: { data: T[] | null; error: unknown }, fonte: string): T[] {
  const d = exigirLeitura(res as Parameters<typeof exigirLeitura<T[]>>[0], fonte);
  if (d == null) throw new Error(`${fonte}: data nula sem erro (fail-closed)`);
  return d;
}
/** Cliente sem log de ligação = sem sinal de contato (fato, não falha: a leitura já foi fail-closed acima). */
const SEM_LOGS: never[] = [];
function lotes<T>(xs: T[], n: number): T[][] {
  const out: T[][] = [];
  for (let i = 0; i < xs.length; i += n) out.push(xs.slice(i, i + n));
  return out;
}

interface ConfigMotor {
  envio_ativo: boolean; modo_geral: boolean; piloto_clientes: string[]; max_envios_dia: number;
  supressao_compra_dias: number; cadencia_proposta_dias: number;
}
interface Contexto {
  db: Db; execucaoId: string; dataRota: string; hoje: string;
  prazo: { iso: string; label: string }; corpoTemplate: string;
}
interface Resumo {
  motivo: string; data_rota: string | null; fila_rota: number; fora_do_piloto: number; avaliados: number;
  por_decisao: Record<string, number>; bloqueios: string[]; parou_por: string | null;
  sem_dono_carteira?: number; simulados_no_teto_do_dia?: number;
}

// ── ledger (writer único) ──────────────────────────────────────────────────────────────────
/** Bem acima da vida de uma execução (laço de 110 s): vaga mais velha que isto não tem dono. */
const VAGA_VELHA_MS = 15 * 60_000;

async function registrar(
  ctx: Contexto, customerUserId: string, decisao: string, motivo: string, detalhe: Record<string, unknown> = {},
): Promise<void> {
  const { error } = await ctx.db.from("whatsapp_disparo_rota_log").insert({
    execucao_id: ctx.execucaoId, data_rota: ctx.dataRota, customer_user_id: customerUserId,
    decisao, motivo: motivo.slice(0, 500), detalhe,
  });
  // sem o porquê gravado, a execução não segue (o ledger é o sensor do motor)
  if (error) throw new Error(`ledger: falha ao gravar decisão (${error.code ?? "?"})`);
}
/** Muitas decisões sem detalhe de uma vez: uma ida ao banco por cliente estouraria a vida da edge numa rota de 2 mil. */
async function registrarLote(ctx: Contexto, linhas: { customerUserId: string; decisao: string; motivo: string }[]): Promise<void> {
  for (const lote of lotes(linhas, LEDGER_CHUNK)) {
    const { error } = await ctx.db.from("whatsapp_disparo_rota_log").insert(lote.map((l) => ({
      execucao_id: ctx.execucaoId, data_rota: ctx.dataRota, customer_user_id: l.customerUserId,
      decisao: l.decisao, motivo: l.motivo.slice(0, 500), detalhe: {},
    })));
    if (error) throw new Error(`ledger: falha ao gravar decisões em lote (${error.code ?? "?"})`);
  }
}
/** Fecha a vaga reservada (só a linha 'reservado' DESTA vaga). 0 linhas = falha visível. */
async function fecharVaga(ctx: Contexto, logId: string, campos: Record<string, unknown>): Promise<boolean> {
  const { data, error } = await ctx.db.from("whatsapp_disparo_rota_log")
    .update({ ...campos, atualizado_em: new Date().toISOString() })
    .eq("id", logId).eq("decisao", "reservado").select("id");
  const ok = !error && Array.isArray(data) && data.length === 1;
  if (!ok) console.error("[whatsapp-disparo-rota] vaga não fechou", logId, error?.code ?? "0 linhas");
  return ok;
}

// ── fila da rota (a mesma da tela) ───────────────────────────────────────────────────────────
async function lerFila(db: Db, cidades: { city: string; uf: string }[], hoje: string, dataRota: string, rcfg: RouteConfigRow | null) {
  const cityNorms = [...new Set(cidades.map((c) => c.city))];
  const scores = await fetchAll<VisitScoreRow>(
    (de, ate) => db.from("customer_visit_scores").select("customer_user_id, farmer_id, city, visit_score")
      // desempate IGUAL ao da tela (useRouteContactList ordena por customer_user_id): a ordenação por valor
      // preserva a ordem de entrada nos empates — ordem diferente poria na fila automática quem a
      // vendedora vai ligar. `id` só estabiliza a paginação.
      .in("city_norm", cityNorms).order("customer_user_id", { ascending: true }).order("id", { ascending: true }).range(de, ate),
    "customer_visit_scores/disparo-rota",
  );
  const cands = filtrarCandidatosPorCidade(scores, cidades);
  if (cands.length === 0) return { fila: [], candidatos: 0, semDono: 0, rotaDe: new Map<string, { city: string; uf: string } | null>() };
  // a linha da agenda de cada cliente (a vaga a leva; a reserva final reconfere a cidade — Codex r6 P1-8)
  const rotaDe = new Map(cands.map((c) => [c.customer_user_id, rotaDoCliente(c.city, cidades)] as const));
  const ids = cands.map((c) => c.customer_user_id);

  const metricas: MetricRow[] = [];
  const logs: ContactLogRow[] = [];
  const corte90 = new Date(Date.now() - 90 * 86_400_000).toISOString();
  for (const lote of lotes(ids, IN_CHUNK)) {
    const m = exigirLeitura(await db.from("customer_metrics_mv")
      .select("customer_user_id, ticket_medio_90d, intervalo_medio_dias, dias_desde_ultima_compra, is_cold_start")
      .in("customer_user_id", lote), "customer_metrics_mv/disparo-rota");
    if (m == null) throw new Error("customer_metrics_mv/disparo-rota: data nula sem erro (fail-closed)");
    metricas.push(...(m as MetricRow[]));
    // Sinais de LIGAÇÃO (a tela faz fail-open aqui; o motor NÃO: sem cadência conhecida, não dispara).
    logs.push(...await fetchAll<ContactLogRow>(
      (de, ate) => db.from("route_contact_log").select("customer_user_id, status, created_at, data_rota")
        .eq("canal", "ligacao").in("customer_user_id", lote).eq("status", "opt_out")
        .order("created_at", { ascending: true }).order("id", { ascending: true }).range(de, ate),
      "route_contact_log/disparo-opt-out",
    ));
    logs.push(...await fetchAll<ContactLogRow>(
      (de, ate) => db.from("route_contact_log").select("customer_user_id, status, created_at, data_rota")
        .eq("canal", "ligacao").in("customer_user_id", lote).gte("created_at", corte90)
        .order("created_at", { ascending: true }).order("id", { ascending: true }).range(de, ate),
      "route_contact_log/disparo-cadencia",
    ));
  }
  const porCliente = logsDeContatoPorCliente(logs);
  const sinais = new Map<string, SinaisContato>();
  for (const id of ids) sinais.set(id, derivarSinaisContato(porCliente.get(id) || SEM_LOGS, hoje, dataRota));
  // fila POR CARTEIRA (a tela corta pela capacidade de CADA vendedora; corte global roubaria a fila dela)
  const { grupos, semDono } = agruparPorCarteira(cands);
  const fila = grupos.flatMap(([, grupo]) =>
    buildContactList(montarCandidatosRota(grupo, metricas, sinais), configDaLista(rcfg)).whatsappQueue);
  return { fila, candidatos: cands.length, semDono, rotaDe };
}

// ── proposta de UM cliente (composição do usePropostaPreview + cotarProposta da tela) ─────────
type Proposta =
  | { tipo: "vazia"; motivo: string }
  | { tipo: "travada"; motivo: string }
  | { tipo: "cotada"; cotacao: CotacaoProposta; account: string; phone: string | null; primeiroNome: string | null;
      documento: string | null; destino: { e164: string; keys: string[] } | null };

async function montarProposta(ctx: Contexto, customerUserId: string): Promise<Proposta> {
  const { db, hoje } = ctx;
  const desde = somarDias(hoje, -JANELA_HISTORICO_DIAS);
  const orders = await fetchAll<PreviewOrder>(
    (de, ate) => db.from("sales_orders").select("id, account, order_date_kpi, created_at, status")
      .eq("customer_user_id", customerUserId)
      // universo de VENDA canônico — o mesmo do preço que a cota
      .not("status", "in", STATUS_NAO_VENDA_POSTGREST)
      .is("deleted_at", null)
      .gte("created_at", desde)
      .order("id", { ascending: true }).range(de, ate),
    "sales_orders/disparo-rota",
  );
  if (orders.length === 0) return { tipo: "vazia", motivo: "sem_historico" };
  const itens = await fetchAll<PreviewItem>(
    (de, ate) => db.from("order_items").select("omie_codigo_produto, quantity, unit_price, sales_order_id")
      .eq("customer_user_id", customerUserId).order("id", { ascending: true }).range(de, ate),
    "order_items/disparo-rota",
  );
  const ctxLinhas = assembleLinesEContexto(orders, itens, STATUS_NAO_VENDA_CAIXA_ALTA);
  if (!ctxLinhas.account) return { tipo: "vazia", motivo: "sem_conta" };
  const account = ctxLinhas.account;
  const cesta = montarCestaRecompra(ctxLinhas.lines, { account, hoje, statusValidos: ctxLinhas.statusValidos });
  const skus = [...new Set([...cesta.principal, ...cesta.secundarios].map((i) => i.omie_codigo_produto))];
  if (skus.length === 0) return { tipo: "vazia", motivo: "cesta_vazia" };

  const nomesPorSku: Record<number, string> = {};
  const ativos = new Set<number>();
  const prods = exigirLinhas(await db.from("omie_products").select("omie_codigo_produto, descricao, ativo")
    .eq("account", account).in("omie_codigo_produto", skus), "omie_products/disparo-rota");
  for (const p of prods as Array<{ omie_codigo_produto: number; descricao: string; ativo: boolean }>) {
    nomesPorSku[p.omie_codigo_produto] = p.descricao;
    if (p.ativo) ativos.add(p.omie_codigo_produto);
  }
  // SKU que o catálogo NÃO devolveu ≠ SKU inativo: ausente trava a proposta inteira (a tela só filtraria;
  // o motor é automático — sem a linha, a proposta mudaria de forma sem ninguém olhar).
  const foraDoCatalogo = skus.filter((sku) => !(sku in nomesPorSku));
  if (foraDoCatalogo.length > 0) return { tipo: "travada", motivo: `sku_fora_do_catalogo:${foraDoCatalogo.join(",")}`.slice(0, 500) };
  const { cesta: cestaFiltrada } = filtrarCestaPorAtivos(cesta, ativos);
  // igual à tela (formatarPropostaRecompra): sem item PRINCIPAL não há proposta
  if (cestaFiltrada.principal.length === 0) return { tipo: "vazia", motivo: "sem_item_principal" };

  let crossSell: CrossSellCand[] = [];
  if (cestaFiltrada.principal.length > 0) {
    const cestaSkus = new Set([...cestaFiltrada.principal, ...cestaFiltrada.secundarios].map((i) => i.omie_codigo_produto));
    const recs = (exigirLinhas(await db.from("farmer_recommendations")
      .select("product_id, affinity_score, status, recommendation_type")
      .eq("customer_user_id", customerUserId).eq("status", "pendente").eq("recommendation_type", "cross_sell"),
    "farmer_recommendations/disparo-rota")) as PreviewRec[];
    const recIds = [...new Set(recs.map((r) => r.product_id).filter((x): x is string => !!x))];
    if (recIds.length > 0) {
      const prodById = (exigirLinhas(await db.from("omie_products").select("id, omie_codigo_produto, descricao, ativo")
        .eq("account", account).in("id", recIds), "omie_products-id/disparo-rota")) as PreviewProdById[];
      crossSell = selecionarCrossSell(cestaSkus, buildCrossSellCandidatos(recs, prodById), MAX_CROSS_SELL);
    }
  }

  const perfil = exigirLeitura(await db.from("profiles").select("name, razao_social, phone, cnpj, document")
    .eq("user_id", customerUserId).maybeSingle(), "profiles/disparo-rota") as
    { name: string | null; razao_social: string | null; phone: string | null; cnpj: string | null; document: string | null } | null;
  const nomeCliente = perfil?.razao_social || perfil?.name || null;
  const primeiroNome = nomeParaSaudacao(nomeCliente);
  const phone = perfil?.phone ?? null;
  const destino = telefoneDestino(phone);
  const documento = perfil?.cnpj || perfil?.document || null;

  const enviaveis = [...cestaFiltrada.principal, ...cestaFiltrada.secundarios.slice(0, MAX_SECUNDARIOS)];
  const skusCotar = [...new Set([...enviaveis.map((i) => i.omie_codigo_produto), ...crossSell.map((c) => c.omie_codigo_produto)])];
  const cot = exigirLinhas(await db.rpc("get_whatsapp_proposta_cotacao", {
    p_customer_user_id: customerUserId, p_account: account, p_skus: skusCotar,
  }), "get_whatsapp_proposta_cotacao/disparo-rota");

  // o elo não pode apontar conversa de OUTRO cliente (telefone compartilhado/reutilizado); erro ≠ ausência
  const travasExtras: MotivoTravaGeral[] = [];
  if (destino) {
    // todas as variantes do número (com/sem o 9): o dono tem de ser inequívoco (o portão SQL confere de novo)
    const convs = exigirLinhas(await db.from("whatsapp_conversations").select("customer_user_id")
      .in("phone_key", destino.keys), "whatsapp_conversations/disparo-rota") as Array<{ customer_user_id: string | null }>;
    if (convs.some((c) => c.customer_user_id && c.customer_user_id !== customerUserId)) travasExtras.push("conversa_de_outro_cliente");
  }

  const cotacao = avaliarCotacaoProposta({
    cesta: cestaFiltrada,
    maxSecundarios: MAX_SECUNDARIOS,
    crossSell,
    cotacao: lerCotacao(cot as Parameters<typeof lerCotacao>[0]),
    nomesPorSku,
    prazoEntrega: ctx.prazo,
    primeiroNome,
    telefone: phone,
    // template ATIVO de propósito: a cesta é julgada como se fosse sair; "template inativo" é BLOQUEIO
    // de envio (bloqueiosDeEnvio + portão SQL), e a simulação mede o que travaria por conteúdo.
    template: { corpoReferencia: ctx.corpoTemplate, ativo: true },
    travasExtras,
  });
  return { tipo: "cotada", cotacao, account, phone, primeiroNome, documento, destino };
}

// ── envio pelo caminho único + orçamento com o elo ─────────────────────────────────────────
async function enviarEGravar(
  ctx: Contexto, c: { customerUserId: string; farmerId: string | null },
  p: Extract<Proposta, { tipo: "cotada" }>, destinoE164: string, logId: string, dedupeKey: string,
): Promise<{ decisao: string; parar: Parar }> {
  const bodyParams = montarParamsProposta({
    primeiroNome: p.primeiroNome!, prazoLabel: ctx.prazo.label, linhas: p.cotacao.linhas, crossSellOk: p.cotacao.crossSellOk,
  });
  const itens = itensDoOrcamento(p.cotacao.linhas);
  // Cotação IMUTÁVEL na vaga ANTES do POST: se a edge cair entre o envio e o orçamento, a conciliação
  // reconstrói o orçamento daqui (sem novo POST) — por isso leva TUDO que o insert do orçamento usa
  // (itens, conta, autor, destino). Todo fechamento da vaga PRESERVA este conteúdo (só acrescenta).
  // Sem gravar isto, não envia.
  const cotada: Record<string, unknown> = {
    ...detalheDaCotacao(p.cotacao), itens, body_params: bodyParams, destino: destinoE164,
    account: p.account, created_by: c.farmerId, customer_document: p.documento, prazo_entrega: ctx.prazo.label,
  };
  {
    const { data, error } = await ctx.db.from("whatsapp_disparo_rota_log")
      .update({ detalhe: cotada, atualizado_em: new Date().toISOString() })
      .eq("id", logId).eq("decisao", "reservado").select("id");
    if (error || !Array.isArray(data) || data.length !== 1) {
      await fecharVaga(ctx, logId, { decisao: "falhou", motivo: "cotacao_nao_gravada_antes_do_envio" });
      return { decisao: "falhou", parar: true };
    }
  }
  let status = 0;
  let corpo: unknown = null;
  try {
    const resp = await fetch(`${SUPABASE_URL}/functions/v1/whatsapp-send-template`, {
      method: "POST",
      headers: { "Content-Type": "application/json", Authorization: `Bearer ${SERVICE_KEY}`, apikey: SERVICE_KEY },
      // origem 'proposta' (a MESMA do 1-toque): a reserva comum compara origem na mesma dedupe — com
      // 'rota' a vendedora levaria conflito_payload e perderia a recuperação. A autoria fica no ledger.
      body: JSON.stringify({ templateNome: TEMPLATE_PROPOSTA, phoneE164: destinoE164, dedupeKey, bodyParams, origem: "proposta" }),
      redirect: "error",
      signal: AbortSignal.timeout(30_000),
    });
    status = resp.status;
    corpo = await resp.json().catch(() => null);
  } catch (e) {
    // não sabemos se a edge de envio postou na 360dialog ⇒ incerto, para a execução, nunca reenvia
    await fecharVaga(ctx, logId, { decisao: "incerto", motivo: "chamada_edge_envio_falhou",
      detalhe: { ...cotada, erro: e instanceof Error ? e.name : "erro" } });
    return { decisao: "incerto", parar: true };
  }
  const d = classificarRespostaEnvio(status, corpo);
  if (d.decisao !== "enviado") {
    const fechou = await fecharVaga(ctx, logId, { decisao: d.decisao, motivo: d.motivo, detalhe: { ...cotada, http: status } });
    return { decisao: d.decisao, parar: fechou ? d.parar : true };
  }

  // A mensagem JÁ saiu. Orçamento com os preços RECOTADOS; falha aqui é VISÍVEL no ledger, não desfaz o envio.
  let orcamentoId: string | null = null;
  let orcamentoErro: string | null = null;
  let orcamentoPreexistente = false;
  if (!d.conversationId) orcamentoErro = "edge não devolveu conversationId — orçamento sem elo não gravado";
  else if (!itens || p.cotacao.total === null) orcamentoErro = "invariante violada — orçamento não gravado";
  else {
    const { data, error } = await ctx.db.from("sales_orders").insert({
      customer_user_id: c.customerUserId, created_by: c.farmerId, items: itens,
      subtotal: p.cotacao.total, total: p.cotacao.total, status: "orcamento", account: p.account,
      customer_document: p.documento, customer_phone: destinoE164,
      notes: `Proposta WhatsApp (motor de rota) — entrega ${ctx.prazo.label}`,
      whatsapp_conversation_id: d.conversationId, whatsapp_proposta_dedupe: dedupeKey,
    }).select("id").single();
    if (!error && data) orcamentoId = (data as { id: string }).id;
    else if (error?.code === "23505") {
      const { data: ex } = await ctx.db.from("sales_orders")
        .select("id, customer_user_id, whatsapp_conversation_id").eq("whatsapp_proposta_dedupe", dedupeKey).maybeSingle();
      const pre = ex as { id: string; customer_user_id: string | null; whatsapp_conversation_id: string | null } | null;
      // o orçamento desta dedupe já existia (ex.: o 1-toque gravou): o elo aponta para ELE só se for do MESMO
      // cliente e da MESMA conversa; divergente fica PENDENTE de conciliação (sem elo), nunca vira "enviado"
      // apontando para o orçamento de outro. A cotação deste envio fica preservada em `detalhe`.
      if (!pre) orcamentoErro = "orçamento duplicado mas ilegível";
      else if (pre.customer_user_id !== c.customerUserId || pre.whatsapp_conversation_id !== d.conversationId) {
        orcamentoErro = "orçamento preexistente divergente (cliente/conversa) — conciliar";
      } else {
        orcamentoId = pre.id;
        orcamentoPreexistente = true;
      }
    } else orcamentoErro = `insert do orçamento falhou (${error?.code ?? "?"})`;
  }
  const fechou = await fecharVaga(ctx, logId, {
    decisao: "enviado", motivo: orcamentoErro ? "enviado_sem_orcamento" : "enviado",
    conversation_id: d.conversationId, orcamento_id: orcamentoId,
    detalhe: { ...cotada, wa_message_id: d.waMessageId, log_de_envio_persistido: d.persistido,
               orcamento_erro: orcamentoErro, orcamento_preexistente: orcamentoPreexistente },
  });
  // envio sem orçamento é PENDÊNCIA visível (contada à parte) e para o lote: costuma ser sistêmico
  if (orcamentoErro) return { decisao: "enviado_sem_orcamento", parar: true };
  return { decisao: "enviado", parar: !fechou };
}

// ── execução ───────────────────────────────────────────────────────────────────────────────
async function executar(db: Db, modoSimular: boolean): Promise<Resumo> {
  const agora = new Date();
  const hoje = hojeSP(agora);
  const vazio = (motivo: string, dataRota: string | null): Resumo => ({
    motivo, data_rota: dataRota, fila_rota: 0, fora_do_piloto: 0, avaliados: 0, por_decisao: {}, bloqueios: [], parou_por: null,
  });

  const [sched, ovr, rcfg, mcfg, tpl] = await Promise.all([
    db.from("route_schedule").select("weekday, city, uf, is_daily, ativo"),
    // exceções numa janela LIMITADA de datas (a tabela inteira poderia passar do teto de 1.000 do PostgREST)
    db.from("route_calendar_override").select("data, cancela_rota").gte("data", hoje).lte("data", somarDias(hoje, 21))
      .order("data", { ascending: true }),
    db.from("route_disparo_config")
      .select("win_back_reserva_pct, cold_start_piso_dia, capacidade_ligacoes_dia, cadencia_min_dias, disparo_inicio, disparo_corte")
      .eq("id", true).maybeSingle(),
    db.from("whatsapp_disparo_rota_config")
      .select("envio_ativo, modo_geral, piloto_clientes, max_envios_dia, supressao_compra_dias, cadencia_proposta_dias")
      .eq("id", true).maybeSingle(),
    db.from("whatsapp_templates").select("corpo_referencia, ativo").eq("nome", TEMPLATE_PROPOSTA).maybeSingle(),
  ]);
  const schedule = (exigirLinhas(sched, "route_schedule/disparo-rota")) as RouteScheduleRow[];
  const overrides = (exigirLinhas(ovr, "route_calendar_override/disparo-rota")) as RouteOverrideRow[];
  const rota = exigirLeitura(rcfg, "route_disparo_config/disparo-rota") as
    (RouteConfigRow & { disparo_inicio: string; disparo_corte: string }) | null;
  const cfg = exigirLeitura(mcfg, "whatsapp_disparo_rota_config/disparo-rota") as ConfigMotor | null;
  const template = exigirLeitura(tpl, "whatsapp_templates/disparo-rota") as { corpo_referencia: string | null; ativo: boolean } | null;
  // config/template ausentes = migration não aplicada ou seed apagado: falha ALTA, nunca "nada a fazer"
  if (!cfg) throw new Error("whatsapp_disparo_rota_config sem linha — migration do PR-6 aplicada?");
  if (!template || !template.corpo_referencia) throw new Error(`template ${TEMPLATE_PROPOSTA} ausente ou sem corpo`);

  const prep = resolvePrepForWorkday(hoje, schedule, overrides);
  if (!prep.routeDate) return vazio("sem_rota_amanha", null);
  const dataRota = prep.routeDate;
  const prazo = formatarPrazoEntrega(hoje, dataRota, false);
  if (!prazo) throw new Error("prazo de entrega não derivável com rota amanhã — invariante");

  const { fila, semDono, rotaDe } = await lerFila(db, prep.cities, hoje, dataRota, rota);
  const piloto = new Set(cfg.piloto_clientes ?? []);
  const doPiloto = fila.filter((c) => cfg.modo_geral || piloto.has(c.customerUserId));
  const base = { ...vazio("ok", dataRota), fila_rota: fila.length, fora_do_piloto: fila.length - doPiloto.length, sem_dono_carteira: semDono };
  if (doPiloto.length === 0) return { ...base, motivo: fila.length === 0 ? "fila_vazia" : "ninguem_no_piloto" };

  const ctx: Contexto = { db, execucaoId: crypto.randomUUID(), dataRota, hoje, prazo, corpoTemplate: template.corpo_referencia };
  const por: Record<string, number> = {};
  const conta = (dec: string) => { por[dec] = (por[dec] ?? 0) + 1; };

  // Vaga velha sem envio: a reserva gravou DEPOIS da conferência do laço, ou a execução morreu antes do envio. A
  // send-template grava `send_id` na vaga antes de qualquer POST, então sem ele nada saiu, e a execução dona já acabou.
  const { data: soltas, error: soltasErr } = await db.from("whatsapp_disparo_rota_log")
    .update({ decisao: "falhou", motivo: "vaga sem envio liberada", atualizado_em: new Date().toISOString() })
    .eq("decisao", "reservado").is("send_id", null).lt("criado_em", new Date(agora.getTime() - VAGA_VELHA_MS).toISOString())
    .select("id");
  // sem conseguir liberar, elas só continuam segurando o cliente: não derruba o lote
  if (soltasErr) console.error("[whatsapp-disparo-rota] vagas sem envio não liberadas", soltasErr.code ?? "?");
  else if (soltas?.length) console.warn("[whatsapp-disparo-rota] vagas sem envio liberadas", soltas.length);

  // elegibilidade (1 linha por cliente — ausente LANÇA)
  const ids = doPiloto.map((c) => c.customerUserId);
  const linhasEleg: LinhaElegibilidade[] = [];
  for (const lote of lotes(ids, IN_CHUNK)) {
    const r = exigirLeitura(await db.rpc("whatsapp_disparo_rota_elegibilidade", {
      p_customer_ids: lote, p_agora: agora.toISOString(),
      p_supressao_dias: cfg.supressao_compra_dias, p_cadencia_dias: cfg.cadencia_proposta_dias,
    }), "whatsapp_disparo_rota_elegibilidade");
    if (r == null) throw new Error("whatsapp_disparo_rota_elegibilidade: data nula sem erro (fail-closed)");
    linhasEleg.push(...(r as LinhaElegibilidade[]));
  }
  const eleg = indexarElegibilidade(ids, linhasEleg);
  const elegiveis = [];
  const inelegiveis: Parameters<typeof registrarLote>[1] = [];
  for (const c of doPiloto) {
    const motivo = motivoInelegivel(eleg.get(c.customerUserId)!);
    if (motivo) { inelegiveis.push({ customerUserId: c.customerUserId, decisao: "pulado", motivo }); conta("pulado"); }
    else elegiveis.push(c);
  }
  await registrarLote(ctx, inelegiveis);

  // janela de disparo (selectDisparoBatch: a mesma regra HH:MM do blueprint) + portão de envio
  const inicioJ = hhmmDeTime(rota?.disparo_inicio);
  const corteJ = hhmmDeTime(rota?.disparo_corte);
  const janela = inicioJ && corteJ
    ? selectDisparoBatch([], { metaTierCap: 0, disparoInicio: inicioJ, disparoCorte: corteJ, jaEnviadosHoje: 0 }, hhmmSP(agora))
    : { motivoPausa: "fora_da_janela" as const };
  const bloqueios = bloqueiosDeEnvio({
    modoSimular,
    envioAtivo: cfg.envio_ativo === true,
    templateAtivo: template.ativo === true,
    secretsOk: !!Deno.env.get("D360_BASE_URL") && !!Deno.env.get("D360_API_KEY"),
    dentroDaJanela: janela.motivoPausa !== "fora_da_janela",
  });

  // quem já falhou NESTA rota (09:00), por causa que pode ser dele, vai para o fim às 12:00; erro de leitura lança, como as demais
  const falharam = new Set<string>();
  for (const lote of lotes(elegiveis.map((c) => c.customerUserId), IN_CHUNK)) {
    const linhas = await fetchAll<{ customer_user_id: string; motivo: string | null; simulacao: string | null }>(
      (de, ate) => db.from("whatsapp_disparo_rota_log").select("customer_user_id, motivo, simulacao:detalhe->>simulacao")
        .eq("data_rota", dataRota).eq("decisao", "falhou").in("customer_user_id", lote)
        .order("id", { ascending: true }).range(de, ate),
      "whatsapp_disparo_rota_log/falhas-da-rota",
    );
    for (const l of linhas) if (falhaTiraAVez(l, bloqueios.length === 0)) falharam.add(l.customer_user_id);
  }

  // Aceite de ofertas ANTES de cotar (revisão do Fable, 24/12). Sem linha não revogada DESTE cliente a reserva sempre
  // recusa, então cotar é tempo perdido. É condição necessária, nunca autorização: quem decide segue sendo o banco, na
  // reserva. Só por cliente: comparar telefone aqui barraria quem aceitou pelo formato sem o 9.
  const comAceite = new Set<string>();
  for (const lote of lotes(elegiveis.map((c) => c.customerUserId), IN_CHUNK)) {
    const linhas = await fetchAll<{ customer_user_id: string }>(
      (de, ate) => db.from("whatsapp_consentimentos").select("customer_user_id")
        .eq("finalidade", "ofertas").is("revogado_em", null).in("customer_user_id", lote)
        .order("id", { ascending: true }).range(de, ate),
      "whatsapp_consentimentos/disparo-rota",
    );
    for (const l of linhas) comAceite.add(l.customer_user_id);
  }
  const ordem = ordemDoLaco(elegiveis, dataRota, falharam, comAceite);
  const envioReal = bloqueios.length === 0;
  // a simulação cota todos: é ela que mede preço e estoque enquanto quase ninguém aceitou
  if (envioReal) {
    await registrarLote(ctx, ordem.semAceite.map((c) => ({ customerUserId: c.customerUserId, decisao: "pulado", motivo: MOTIVO_PRE_SEM_ACEITE })));
    ordem.semAceite.forEach(() => conta("pulado"));
  }

  const adiados: Parameters<typeof registrarLote>[1] = [];
  let parouPor: string | null = null;
  let simuladosQueCabem = 0;
  // Falhas provadas (nada saiu), contadas POR ETAPA: cada conta zera quando a etapa dela funciona para alguém. Cliente
  // pulado ou travado prova que a leitura funciona, mas não diz nada do envio.
  const seguidas = { leitura: 0, reserva: 0, envio: 0 };
  for (const c of envioReal ? ordem.comAceite : [...ordem.comAceite, ...ordem.semAceite]) {
    // desde o início da execução: a fila e as leituras em lote também gastam a vida da edge
    if (!parouPor && Date.now() - agora.getTime() > ORCAMENTO_LACO_MS) parouPor = "orcamento_de_tempo";
    // a janela vale para CADA envio, não só para a entrada do lote (lote longo não atravessa o corte)
    if (!parouPor && bloqueios.length === 0 && corteJ && hhmmSP(new Date()) >= corteJ) parouPor = "fora_da_janela";
    // o lote é do dia SP `hoje` (rota de amanhã DESTE dia): virou a meia-noite, o resto do lote está vencido
    if (!parouPor && hojeSP(new Date()) !== hoje) parouPor = "data_divergente";
    if (parouPor) { adiados.push({ customerUserId: c.customerUserId, decisao: "adiado", motivo: parouPor }); conta("adiado"); continue; }

    let p: Proposta;
    try {
      p = await montarProposta(ctx, c.customerUserId);
      seguidas.leitura = 0;
    } catch (e) {
      // leitura que falha não vira "sem histórico": registra e segue; se repetir, parece geral e PARA
      const fonte = e instanceof FalhaLeituraCritica ? e.message : (e instanceof Error ? e.name : "erro");
      await registrar(ctx, c.customerUserId, "falhou", `leitura: ${fonte}`, bloqueios.length > 0 ? { simulacao: true } : {}); conta("falhou");
      if (++seguidas.leitura >= FALHAS_SEGUIDAS_PARAM) parouPor = "falha_de_leitura";
      continue;
    }
    if (p.tipo === "vazia") { await registrar(ctx, c.customerUserId, "pulado", p.motivo); conta("pulado"); continue; }
    if (p.tipo === "travada") { await registrar(ctx, c.customerUserId, "travado", p.motivo); conta("travado"); continue; }
    if (p.cotacao.travada) {
      await registrar(ctx, c.customerUserId, "travado", motivosTrava(p.cotacao), detalheDaCotacao(p.cotacao)); conta("travado");
      continue;
    }
    const violacao = violacaoInvariantes(p.cotacao);
    if (violacao || !p.destino || !p.primeiroNome) {
      const motivo = violacao ?? (!p.destino ? "telefone_invalido_ou_ausente" : "sem_nome");
      await registrar(ctx, c.customerUserId, "travado", motivo, detalheDaCotacao(p.cotacao)); conta("travado");
      continue;
    }
    if (bloqueios.length > 0) {
      // a simulação mede também o TETO do dia: quantas destas caberiam de verdade
      const cabe = simuladosQueCabem < cfg.max_envios_dia;
      if (cabe) simuladosQueCabem++;
      await registrar(ctx, c.customerUserId, "simulado", bloqueios.join(","), { ...detalheDaCotacao(p.cotacao), cabe_no_teto_do_dia: cabe,
        tem_aceite_ofertas: comAceite.has(c.customerUserId) });
      conta("simulado");
      continue;
    }

    // a cotação leva segundos: o corte da janela é conferido de novo AGORA, antes de reservar
    if (corteJ && hhmmSP(new Date()) >= corteJ) {
      parouPor = "fora_da_janela";
      await registrar(ctx, c.customerUserId, "adiado", parouPor, detalheDaCotacao(p.cotacao)); conta("adiado");
      continue;
    }
    if (hojeSP(new Date()) !== hoje) {
      parouPor = "data_divergente";
      await registrar(ctx, c.customerUserId, "adiado", parouPor, detalheDaCotacao(p.cotacao)); conta("adiado");
      continue;
    }
    const dedupeKey = dedupeKeyProposta(c.customerUserId, dataRota);
    const { data: resv, error: resvErr } = await db.rpc("whatsapp_disparo_rota_reservar", {
      p_execucao_id: ctx.execucaoId, p_data_rota: dataRota, p_customer_user_id: c.customerUserId, p_dedupe_key: dedupeKey,
      p_phone_keys: p.destino.keys,
    });
    const r = !resvErr && Array.isArray(resv) && resv.length === 1
      ? resv[0] as { resultado: string; log_id: string | null } : null;
    if (!r) {
      // Sem reserva confirmada nada sai. Se só a resposta se perdeu, a vaga ficou gravada e sem dono: seguraria o cliente
      // por 14 dias e uma unidade do teto. Fechar é seguro: esta execução não chama o envio para ele depois daqui, e outra
      // só recebe `ja_reservado`. Os filtros de execução e decisão impedem de encostar na vaga de quem está enviando.
      const motivo = resvErr ? `reserva: erro ${resvErr.code || "?"}` : "reserva: resposta ambígua";
      const { data: orfa, error: orfaErr } = await db.from("whatsapp_disparo_rota_log")
        .update({ decisao: "falhou", motivo, detalhe: detalheDaCotacao(p.cotacao), atualizado_em: new Date().toISOString() })
        .eq("execucao_id", ctx.execucaoId).eq("customer_user_id", c.customerUserId).eq("dedupe_key", dedupeKey)
        .eq("decisao", "reservado").select("id");
      if (orfaErr || !orfa?.length) {
        await registrar(ctx, c.customerUserId, "falhou", orfaErr ? `${motivo} (vaga não conferida)` : motivo, detalheDaCotacao(p.cotacao));
      }
      conta("falhou");
      if (++seguidas.reserva >= FALHAS_SEGUIDAS_PARAM) parouPor = "falha_na_reserva";
      continue;
    }
    seguidas.reserva = 0;
    if (r.resultado !== "reservado" || !r.log_id) {
      await registrar(ctx, c.customerUserId, "pulado", r.resultado, detalheDaCotacao(p.cotacao)); conta("pulado");
      if (reservaParaTudo(r.resultado)) parouPor = r.resultado;
      continue;
    }
    // a cidade da agenda vai na vaga ANTES do POST (1 escritor: este motor); sem ela a reserva final recusa
    const rotaC = rotaDe.get(c.customerUserId) ?? null;
    const { data: rotaOk, error: rotaErr } = rotaC
      ? await db.from("whatsapp_disparo_rota_log").update({ rota_cidade: rotaC.city, rota_uf: rotaC.uf })
          .eq("id", r.log_id).eq("decisao", "reservado").select("id")
      : { data: null, error: null };
    if (!rotaC || rotaErr || !Array.isArray(rotaOk) || rotaOk.length !== 1) {
      const fechou = await fecharVaga(ctx, r.log_id, { decisao: "falhou", motivo: rotaC ? "cidade_nao_gravada" : "cidade_fora_da_agenda" });
      conta("falhou");
      // o ledger não gravou: é do banco, não do cliente (como a cotação que não grava). Vaga que não fecha também para.
      if (rotaC || !fechou) parouPor = "cidade_nao_gravada";
      continue;
    }
    const out = await enviarEGravar(ctx, c, p, p.destino.e164, r.log_id, dedupeKey);
    conta(out.decisao);
    if (out.decisao === "enviado") seguidas.envio = 0;
    if (out.parar === "se_repetir") seguidas.envio++;
    if (out.parar === true || seguidas.envio >= FALHAS_SEGUIDAS_PARAM) parouPor = `envio_${out.decisao}`;
  }
  await registrarLote(ctx, adiados);

  return { ...base, avaliados: doPiloto.length, por_decisao: por, bloqueios, parou_por: parouPor,
           simulados_no_teto_do_dia: simuladosQueCabem };
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response(null, { status: 204, headers: corsHeaders });
  const auth = await authorizeCronOrStaff(req);
  if (!auth.ok) return auth.response;
  // Humano só master (P2 da revisão dos lotes 8 a 11, 25/12/2026): nenhuma tela chama; o cron segue passando.
  const recusaMaster = await recusarHumanoNaoMaster(req, auth, "disparar o WhatsApp da rota");
  if (recusaMaster) return recusaMaster;

  // ⚠️ SONDA ANTES de qualquer efeito: corpo lido UMA vez (ver versao.ts / _shared/sonda-versao.ts).
  // JSON ilegível vira `undefined` (não `{}`): um comando ilegível é RECUSADO, nunca vira lote real.
  const corpoBruto: unknown = req.method === "POST" ? await req.json().catch(() => undefined) : undefined;
  const sonda = classificarSonda(corpoBruto);
  if (sonda.tipo === "sonda") return json(respostaSonda(VERSAO), 200);
  if (sonda.tipo === "ambiguo") return json({ ok: false, versao: VERSAO, error: erroSondaAmbigua(sonda.valor, EFEITO) }, 400);

  const cmd = lerComando(req.method, corpoBruto);
  if (!cmd.ok) return json({ ok: false, versao: VERSAO, error: cmd.erro }, cmd.status);
  const modoSimular = cmd.simular;
  const db = createClient(SUPABASE_URL, SERVICE_KEY, { auth: { persistSession: false } });
  try {
    const resumo = await comRegistro(db as unknown as DbRegistro, ACAO_REGISTRO, auth, () => executar(db, modoSimular),
      (r) => ({ ...r }));
    return json({ ok: true, versao: VERSAO, ...resumo });
  } catch (e) {
    // mensagem em domínio fechado (FalhaLeituraCritica já sanitiza); o resto vai só para o log
    console.error("[whatsapp-disparo-rota] execução falhou", e);
    const msg = e instanceof FalhaLeituraCritica ? e.message : "execução falhou — ver logs da edge";
    return json({ ok: false, versao: VERSAO, error: msg }, 500);
  }
});
