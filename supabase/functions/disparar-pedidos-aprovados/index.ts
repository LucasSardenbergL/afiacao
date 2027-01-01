// Edge function: disparar-pedidos-aprovados
// Às 10:00 BRT (cron 0 13 * * *), processa pedidos aprovados do ciclo do dia.
// - DRY-RUN: cria pedido no Omie via IncluirPedidoCompra, NÃO envia ao fornecedor
// - PRODUÇÃO: cria no Omie + dispara notificação ao fornecedor pelo canal configurado
// E-mail p/ o founder: só "pedido implantado na Sayerlack" (com o nº da fábrica) e, como exceção,
// o resumo quando algo exige ação — a régua mora em ./email-politica.ts.
import { createClient, type SupabaseClient } from "npm:@supabase/supabase-js@2";
import { mensagemDeErro } from "../_shared/erro-mensagem.ts";
import { chamarOmie } from "../_shared/omie-cliente.ts";
import { hojeSP } from "../_shared/hoje-sp.ts";
import { colunasRecebimentoCalendario, previsaoComCalendario } from "./previsao.ts";
import { abririaEnvioNovoAoPortal, ehRecusaDefinitivaPortal, MENSAGEM_FIM_DE_SEMANA, MENSAGEM_PORTAL_FECHADO, mensagemRecusaDefinitiva, outrosFornecedoresFechados, portalSayerlackFechado } from "./janela-portal.ts";
import { classificarConsultaPo } from "./consulta-po.ts";
import { lerRecompra, listarPedidos, mensagemRecomprado, type VereditoRecompra } from "./falha-recomprada.ts";
import { montarProdutosIncluir } from "./produto-po.ts";
import { esperaPermitidaMs } from "./espera-split.ts";
import { montarObservacaoPo, transportadoraDosItensBrutos } from "./transportadora-portal.ts";
import { type LinhaPoEspelho, mensagemPoManual, posManuaisDoProtocolo, protocoloConsultavel } from "./po-manual-existente.ts";
import { classificarSonda, EFEITO, erroSondaAmbigua, respostaSonda, VERSAO } from "./versao.ts";
import {
  assuntoImplantado,
  assuntoProblema,
  escapeHtml,
  htmlImplantado,
  motivoSemEmail,
  planejarEmailsDoDisparo,
  STATUS_FINAL_PROBLEMA,
  STATUS_FINAL_SUCESSO,
} from "./email-politica.ts";
import { authorizeCronOrStaff } from "../_shared/auth.ts";
import { recusarHumanoNaoMaster } from "../_shared/gate-master.ts";
import { fetchAll } from "../_shared/paginate.ts";

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers":
    "authorization, x-client-info, apikey, content-type",
};

const RESEND_URL = "https://api.resend.com/emails";
const FROM_EMAIL = "Reposicao OBEN <onboarding@resend.dev>";
const APP_URL = Deno.env.get("APP_URL") ?? "https://steu.lovable.app";
const OMIE_PEDIDO_COMPRA_URL =
  "https://app.omie.com.br/api/v1/produtos/pedidocompra/";
const OMIE_CLIENTES_URL = "https://app.omie.com.br/api/v1/geral/clientes/";

interface PedidoRow {
  id: number;
  empresa: string;
  fornecedor_nome: string;
  grupo_codigo: string | null;
  data_ciclo: string;
  valor_total: number;
  num_skus: number;
  status: string;
  condicao_pagamento_codigo?: string | null;
  /** Origem da condição (default_a_vista = padrão do motor, nunca confirmado). */
  condicao_origem?: string | null;
  /** Texto da condição que o portal Sayerlack mostrou (D-1). */
  condicao_portal_lida?: string | null;
  condicao_pagamento_descricao?: string | null;
  num_parcelas?: number | null;
  canal_pedido?: string | null;
  email_pedido?: string | null;
  whatsapp_pedido?: string | null;
  observacoes_pedido?: string | null;
  nome_contato?: string | null;
  // PR4: data de entrega confirmada pelo portal Sayerlack (ISO YYYY-MM-DD).
  // Quando presente em pedido Sayerlack/OBEN, vira base do dDtPrevisao do
  // Omie (+ 2 dias úteis). Quando ausente, cai no fallback de lead time.
  portal_data_entrega?: string | null;
  // PR5: split de pedidos grandes em filhos com <= 4 itens cada.
  // Preenchidos só nos filhos (e split_total também no pai). Quando um filho
  // chega no fluxo, é tratado como pedido independente — segue caminho normal.
  split_parent_id?: number | null;
  split_lote?: number | null;
  split_total?: number | null;
  // [GATE-MIN-FATURAMENTO] usados pra isentar pedido que já tocou o fornecedor via portal
  // (barrar depois do portal criaria órfão pior — PO no fornecedor sem Omie).
  portal_protocolo?: string | null;
  status_envio_portal?: string | null;
  // Marcado no gate quando o disparo individual passou por OVERRIDE consciente (gestor/master
  // mandou ignorar_minimo). Flui pro resposta_canal + ProcessResult (auditoria), com o user.id
  // do autorizador. Propagado aos filhos no split (senão o override do pai some na auditoria).
  override_minimo?: boolean;
  override_minimo_por?: string | null;
}

// PR5: tamanho máximo de cada chunk no split. Calibração:
//   Free (60s sessão):       4 itens  — split agressivo
//   Prototyping (15min):    20 itens  — split só pra pedidos absurdamente grandes
//
// PR9: subimos pra 20 com upgrade pro Prototyping. Pedidos de até ~30 SKUs
// cabem em uma sessão única (login 12s + 30×7.5s + submit 14s ≈ 251s,
// abaixo do HARD_CEILING_MS=280s). Acima de 20, split ainda atua como
// proteção (ex: pedido de 40 SKUs vira 2 filhos de 20).
const SPLIT_CHUNK_SIZE = 20;

interface ItemRow {
  sku_codigo_omie: string;
  sku_descricao: string | null;
  qtde_final: number;
  preco_unitario: number;
  valor_linha?: number | string | null;
  // Decomposição do preço provado pelo portal (RPC sayerlack_aplicar_custo_portal): ausente fora do Sayerlack, em
  // captura cega e antes da migration 20261006120000. O PO só a usa com o pedido inteiro decomposto e coerente com
  // valor_linha (./produto-po.ts).
  preco_unitario_sem_ipi_portal?: number | string | null;
  valor_ipi_portal?: number | string | null;
}

interface OmieGenericResponse {
  faultstring?: string;
  // IncluirPedCompra
  nCodPed?: number | string;
  codigo_pedido?: number | string;
  cCodIntPed?: string;
  cNumero?: string;
  numero_pedido?: string;
  // ListarClientes
  clientes_cadastro?: OmieClienteCadastro[];
  [key: string]: unknown;
}

interface OmieClienteCadastro {
  codigo_cliente_omie?: number | string;
  razao_social?: string;
  cnpj_cpf?: string;
  [key: string]: unknown;
}

interface PortalAsyncResponseBody {
  accepted?: boolean;
  /** Quem a edge do portal RESERVOU neste pedido; ausente ou sem o id = nada foi enviado. */
  pedido_ids?: unknown;
  [key: string]: unknown;
}

function fmtBRL(v: number): string {
  return new Intl.NumberFormat("pt-BR", {
    style: "currency",
    currency: "BRL",
  }).format(v ?? 0);
}

function getOmieCreds(empresa: string): { app_key: string; app_secret: string } {
  const up = empresa.toUpperCase();
  const app_key = Deno.env.get(`OMIE_${up}_APP_KEY`);
  const app_secret = Deno.env.get(`OMIE_${up}_APP_SECRET`);
  if (!app_key || !app_secret) {
    throw new Error(`Credenciais Omie ausentes para empresa ${empresa}`);
  }
  return { app_key, app_secret };
}

// Email do aprovador p/ o cEmailAprovador do IncluirPedCompra (auto-aprovação no Omie).
// Por empresa (OMIE_<EMPRESA>_EMAIL_APROVADOR) com fallback global (OMIE_EMAIL_APROVADOR).
// Sem env var setada → null (degradação honesta: o campo não é enviado e o pedido entra pendente,
// como hoje). Espelha o padrão por-empresa de getOmieCreds.
function getEmailAprovador(empresa: string): string | null {
  const up = empresa.toUpperCase();
  const email = Deno.env.get(`OMIE_${up}_EMAIL_APROVADOR`) ??
    Deno.env.get("OMIE_EMAIL_APROVADOR");
  const trimmed = email?.trim();
  return trimmed ? trimmed : null;
}

// Transporte e teto de relógio: núcleo compartilhado (_shared/omie-cliente.ts, M-48). Uma tentativa
// só, como antes. `IncluirPedCompra` que cai no transporte, recebe 5xx sem faultstring ou fault
// transitória sai `OmieEscritaIndeterminada` (vocabulário fixo, que o `isOmiePedidoJaCadastrado`
// NÃO casa): o PO pode existir no Omie — o próximo disparo reusa o `cCodIntPed` AFI-<id> e cai
// no "já cadastrado" → reconciliação por ConsultarPedCompra.
async function chamadaOmie(
  url: string,
  call: string,
  param: unknown,
  creds: { app_key: string; app_secret: string },
): Promise<OmieGenericResponse> {
  const r = await chamarOmie(
    { url, metodo: call, param, credenciais: { appKey: creds.app_key, appSecret: creds.app_secret } },
    { conta: "compras", maxTentativas: 1 },
  );
  if (r.corpo === null) {
    throw new Error(`Omie ${call} resposta não-JSON: ${r.texto.slice(0, 300)}`);
  }
  const json = r.corpo as OmieGenericResponse;
  if (!r.ok || json?.faultstring) {
    throw new Error(
      `Omie ${call} erro [${r.status}]: ${
        json?.faultstring ?? r.texto.slice(0, 300)
      }`,
    );
  }
  return json;
}

// ⚠️ ESPELHADO VERBATIM de src/lib/reposicao/omie-disparo-helpers.ts — mudou lá? Copie aqui.
function isOmiePedidoJaCadastrado(msg: string | null | undefined): boolean {
  if (!msg) return false;
  const m = msg.toLowerCase();
  if (/j[áa]\s+(foi\s+)?cadastrad/.test(m)) return true;
  if (/c[óo]digo\s+de\s+integra\w*/.test(m) && /cadastrad/.test(m)) return true;
  if (/already\s+(registered|exists)/.test(m)) return true;
  return false;
}
function extrairPedidoOmie(resp: unknown): { id: string; numero: string } | null {
  if (!resp || typeof resp !== "object") return null;
  const r = resp as Record<string, unknown>;
  const cab = (r.pedido_compra_cabecalho ?? r.cabecalho ?? r.cabecalho_consulta ?? r) as Record<string, unknown>;
  const idRaw = cab?.nCodPed ?? r.nCodPed;
  if (idRaw == null) return null;
  const numeroRaw = cab?.cNumero ?? r.cNumero;
  return { id: String(idRaw), numero: numeroRaw != null ? String(numeroRaw) : "" };
}

async function resolveCodigoFornecedor(
  db: SupabaseClient,
  empresa: string,
  fornecedorNome: string,
  creds: { app_key: string; app_secret: string },
): Promise<{ codigo: number; razao_social?: string; cnpj?: string }> {
  // 1. Cache
  const { data: cached } = await db
    .from("fornecedor_omie_cache")
    .select("omie_codigo_cliente_fornecedor, razao_social_omie, cnpj")
    .eq("empresa", empresa)
    .eq("fornecedor_nome", fornecedorNome)
    .maybeSingle();
  if (cached?.omie_codigo_cliente_fornecedor) {
    return {
      codigo: Number(cached.omie_codigo_cliente_fornecedor),
      razao_social: cached.razao_social_omie ?? undefined,
      cnpj: cached.cnpj ?? undefined,
    };
  }

  // 2. Busca no Omie por razão social parcial
  const resp = await chamadaOmie(
    OMIE_CLIENTES_URL,
    "ListarClientes",
    {
      pagina: 1,
      registros_por_pagina: 50,
      apenas_importado_api: "N",
      clientesFiltro: { razao_social: fornecedorNome },
    },
    creds,
  );
  const lista: OmieClienteCadastro[] = resp?.clientes_cadastro ?? [];
  if (lista.length === 0) {
    throw new Error(
      `Fornecedor não encontrado no Omie pelo nome: "${fornecedorNome}"`,
    );
  }
  // Match exato preferido, senão primeiro resultado
  const exato = lista.find(
    (c) =>
      (c.razao_social ?? "").trim().toLowerCase() ===
        fornecedorNome.trim().toLowerCase(),
  );
  const escolhido = exato ?? lista[0];
  const codigo = Number(escolhido.codigo_cliente_omie);
  if (!codigo) {
    throw new Error(`Omie retornou cliente sem codigo: ${JSON.stringify(escolhido).slice(0, 200)}`);
  }

  // 3. Persiste cache
  await db
    .from("fornecedor_omie_cache")
    .upsert({
      empresa,
      fornecedor_nome: fornecedorNome,
      omie_codigo_cliente_fornecedor: codigo,
      razao_social_omie: escolhido.razao_social ?? null,
      cnpj: escolhido.cnpj_cpf ?? null,
      cached_at: new Date().toISOString(),
    });

  return {
    codigo,
    razao_social: escolhido.razao_social,
    cnpj: escolhido.cnpj_cpf,
  };
}

interface ProcessResult {
  pedido_id: number;
  fornecedor: string;
  status_final: string;
  omie_id?: string;
  omie_numero?: string;
  valor: number;
  canal: string;
  erro?: string;
  // Reconciliado = o PV já existia no Omie ("já cadastrado"); marcamos disparado
  // sem re-criar. O caller NÃO deve re-notificar o fornecedor (evita e-mail duplicado).
  reconciliado?: boolean;
  // Disparo individual liberado por override do mínimo de faturamento (gestor/master).
  // Persistido em sync_reprocess_log.metadata.resultados[] = trilha de auditoria durável,
  // com o user.id do autorizador.
  override_minimo?: boolean;
  override_minimo_por?: string | null;
  // Nº do pedido no sistema da Sayerlack (protocolo do portal), quando o portal JÁ aceitou o pedido
  // antes deste run ir ao Omie. É o que o e-mail de "implantado" mostra (ver email-politica.ts).
  protocolo_portal?: string | null;
  /** 7.3: transportadora que o portal mostrou (null = sem evidência legível; nunca inventada). */
  transportadora_portal?: string | null;
  portal_data_entrega?: string | null;
  split_parent_id?: number | null;
  split_lote?: number | null;
  split_total?: number | null;
  // Barrado pelo gate de mínimo de faturamento — benigno, não dispara o e-mail de problema.
  gate_minimo?: boolean;
  // Pedidos mais novos com os mesmos SKUs (trava da compra em dobro, ver ./falha-recomprada.ts).
  pedidos_novos?: number[];
  // Recomprado E com disparo anterior sem desfecho: só consultou o Omie, nunca criou PO.
  recompra_com_disparo_pendente?: boolean;
  // Idem, e o Omie NEGOU o PO: falta só o prazo para a pendência poder ser encerrada.
  recompra_aguarda_prazo?: boolean;
  // Idem, o Omie NEGOU o PO, mas a RPC que encerra a pendência deu erro.
  recompra_liberacao_falhou?: boolean;
  // v1.29: disparo anterior sem desfecho e item NÃO recomprado: o "Conferir no Omie" só consultou, e a pendência segue aberta.
  disparo_sem_desfecho?: boolean;
  // Pedido veio do "Conferir no Omie": quem clicou já lê o desfecho na tela (ver email-politica.ts).
  so_consulta?: boolean;
  // Desfecho benigno explicado (ex.: portal Sayerlack fora do ar no fim de semana).
  aviso?: string;
}

// STATUS_FINAL_SUCESSO (allowlist do que foi ao Omie e ficou REGISTRADO) e STATUS_FINAL_PROBLEMA
// (o que o operador precisa VER como problema) moram em ./email-politica.ts, junto da régua de
// quando cada e-mail sai — uma fonte só para a contagem do `sync_reprocess_log` e para o e-mail.
// Allowlist, não denylist: contar como sucesso "tudo que não é falha_envio" deixava qualquer
// `status_final` novo (como `nao_disparado`) entrar calado na coluna de sucesso (achado Codex).

/**
 * Os dois status que a edge seleciona — e, por isso, os únicos que ela pode reescrever. Toda
 * escrita de `status` desta edge que NÃO seja o desfecho de um disparo reivindicado carrega esta
 * allowlist no `.in("status", …)`, para não gravar por cima de um cancelamento que venceu antes
 * de a linha ser reivindicada.
 */
const STATUS_DISPARAVEIS = ["aprovado_aguardando_disparo", "falha_envio"];

// ── [GATE-MIN-FATURAMENTO] espelho VERBATIM de src/lib/reposicao/disparo-gate-helpers.ts ──
// (Deno não importa de src/ — mudou lá, mudou aqui.) R$3.000 é o mínimo de faturamento da
// Sayerlack: pedido abaixo não fatura (fica parado no fornecedor). Régua = company_config
// (reposicao_alerta_pedido_valor_minimo + reposicao_alerta_pedido_fornecedor_ilike) — a MESMA
// do alerta R$3k. O gate roda ANTES do split (um pai ≥ régua vira filhos menores; e pedido
// <régua com >4 itens não pode escapar via filhos isentos).

interface PedidoParaGate {
  fornecedor_nome: string | null;
  valor_total: number | string | null;
  split_parent_id?: number | null;
  portal_protocolo?: string | null;
  status_envio_portal?: string | null;
}

interface GateConfig {
  valorMinimo: number | null;
  fornecedorPattern: string | null;
}

const PORTAL_JA_TOCADO = new Set([
  "sucesso_portal",
  "enviado_portal",
  "aceito_portal_sem_protocolo",
  "indeterminado_requer_conciliacao",
]);

function fornecedorCasaPattern(nome: string, pattern: string): boolean {
  const alvo = pattern.replace(/%/g, "").trim().toUpperCase();
  if (!alvo) return false;
  return nome.toUpperCase().includes(alvo);
}

// `ignorarMinimo` = override consciente por pedido (re-disparo individual por gestor/master).
// O helper só DECIDE; quem garante "só modo individual + gestor/master" é o handler abaixo.
interface GateOpts {
  ignorarMinimo?: boolean;
}

interface GateResult {
  bloquear: boolean;
  motivo?: string;
  // true só quando o gate IA barrar e `ignorarMinimo` liberou (sinaliza o caller a logar).
  overridden?: boolean;
}

// Decisão-base do gate, SEM override — a regra pura de barrar (ou não) um pedido.
function decisaoBaseMinimoFaturamento(
  pedido: PedidoParaGate,
  cfg: GateConfig,
): { bloquear: boolean; motivo?: string } {
  const minimo = Number(cfg.valorMinimo);
  if (!Number.isFinite(minimo) || minimo <= 0) return { bloquear: false };
  if (!cfg.fornecedorPattern || !cfg.fornecedorPattern.replace(/%/g, "").trim()) {
    return { bloquear: false };
  }
  if (pedido.split_parent_id != null) return { bloquear: false };
  if (
    !pedido.fornecedor_nome ||
    !fornecedorCasaPattern(pedido.fornecedor_nome, cfg.fornecedorPattern)
  ) {
    return { bloquear: false };
  }
  if (pedido.portal_protocolo != null && pedido.portal_protocolo !== "") {
    return { bloquear: false };
  }
  if (
    pedido.status_envio_portal &&
    PORTAL_JA_TOCADO.has(pedido.status_envio_portal)
  ) {
    return { bloquear: false };
  }
  const valor = Number(pedido.valor_total);
  if (Number.isFinite(valor) && valor >= minimo) return { bloquear: false };
  return {
    bloquear: true,
    motivo:
      `Pedido R$ ${Math.round(Number.isFinite(valor) ? valor : 0)} abaixo do mínimo de ` +
      `faturamento (R$ ${Math.round(minimo)}) — aguarde o ciclo acumular mais itens ou ` +
      `cancele o pedido.`,
  };
}

function deveBloquearPorMinimoFaturamento(
  pedido: PedidoParaGate,
  cfg: GateConfig,
  opts?: GateOpts,
): GateResult {
  const base = decisaoBaseMinimoFaturamento(pedido, cfg);
  // Override só importa quando o gate IA barrar. Se já passava (split/portal/fora-do-pattern/
  // ≥régua/gate-off), a flag é no-op — não marca `overridden` (não houve nada a liberar).
  if (base.bloquear && opts?.ignorarMinimo === true) {
    return { bloquear: false, overridden: true };
  }
  return base;
}

// O override do mínimo só pode valer no disparo INDIVIDUAL (pedido_id de um pedido REAL =
// positivo). O ternário da query (`pedidoId ? individual : lote`) trata pedido_id=0 como LOTE —
// então pedido_id ausente/0/negativo/NaN é modo lote/cron e o override NUNCA se aplica (senão
// `{pedido_id:0, ignorar_minimo:true}` viraria override no LOTE inteiro do dia). Não autoriza.
function overridePermitidoNoModo(pedidoId: number | null | undefined): boolean {
  return pedidoId != null && Number.isFinite(pedidoId) && pedidoId > 0;
}

type PortalDispatchResult =
  | { state: "already_sent"; protocolo: string }
  | { state: "queued"; accepted: boolean }
  | { state: "needs_reconciliation"; status: string }
  | { state: "portal_fechado" }
  | { state: "em_voo" }
  | { state: "nao_reservado" }
  | { state: "recusa_definitiva"; erro: string | null };

function isSayerlackOben(pedido: PedidoRow): boolean {
  return (
    (pedido.empresa ?? "").toUpperCase() === "OBEN" &&
    /sayerlack/i.test(pedido.fornecedor_nome ?? "")
  );
}

/**
 * PR8: aguarda um pedido sair do estado `enviando_portal` (background task
 * de enviar-pedido-portal-sayerlack terminou). Usado pra serializar disparos
 * de filhos Sayerlack/OBEN do mesmo split — evita burst de chamadas
 * concorrentes no Browserless, que rejeita por concorrência e devolve
 * "200 sem envelope" → indeterminado_requer_conciliacao indevido.
 *
 * Faz polling no banco. Retorna o status final encontrado ou null se
 * estourou o timeout (caso em que seguimos pro próximo mesmo assim,
 * pra não travar o loop).
 *
 * Estados que consideramos "terminou":
 *   sucesso_portal, enviado_portal (legado), aceito_portal_sem_protocolo,
 *   indeterminado_requer_conciliacao, erro_retentavel, erro_nao_retentavel,
 *   falha_envio_portal (legado).
 * Estado que ainda está rodando: enviando_portal.
 */
async function aguardarPortalTerminar(
  db: SupabaseClient,
  pedidoId: number,
  timeoutMs: number,
): Promise<string | null> {
  const POLL_INTERVAL_MS = 3000;
  const ESTADOS_FINAIS = new Set([
    "sucesso_portal",
    "enviado_portal",
    "aceito_portal_sem_protocolo",
    "indeterminado_requer_conciliacao",
    "erro_retentavel",
    "erro_nao_retentavel",
    "falha_envio_portal",
  ]);
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    const { data } = await db
      .from("pedido_compra_sugerido")
      .select("status_envio_portal")
      .eq("id", pedidoId)
      .maybeSingle();
    const s = (data?.status_envio_portal ?? null) as string | null;
    if (s && ESTADOS_FINAIS.has(s)) return s;
    await new Promise((r) => setTimeout(r, POLL_INTERVAL_MS));
  }
  return null;
}

/**
 * PR5: divide pedidos Sayerlack/OBEN com mais de SPLIT_CHUNK_SIZE itens em
 * filhos menores. Cada filho cabe na janela de 60s do Browserless.
 *
 * Só atua em modo "producao" — em dry_run ESTA FUNÇÃO não toca o banco (devolve a lista intacta).
 * ⚠️ Não leia isso como "dry_run não escreve": dry_run NÃO é dry-run do disparo. Ele chama
 * `IncluirPedCompra` incondicionalmente (§e de processarPedido) e CRIA PEDIDO DE COMPRA REAL no
 * Omie — só muda cObs/cObsInt e grava status `disparado_simulado`. Para diagnóstico sem efeito
 * colateral existe a SONDA (`{"probe":true}`), não o dry_run. Ver versao.ts.
 * Só atua em pedidos Sayerlack/OBEN, e nunca em pedidos que já são filhos de um split anterior.
 *
 * Retorna a lista expandida: pedidos não-Sayerlack ou pequenos passam direto;
 * pedidos grandes são substituídos pelos seus filhos.
 * v1.30: divisão que falha NÃO deixa o pai seguir inteiro: ele pode já ter PO no Omie (os filhos usam outros códigos AFI-<id>) e
 * enviá-lo de novo à fábrica seria a segunda compra. Sai em `barrados`. Disparo anterior sem desfecho (SA011) vira consulta ao Omie.
 */
async function dividirPedidosGrandesSayerlack(
  db: SupabaseClient,
  aprovados: PedidoRow[],
  modo: "dry_run" | "producao",
): Promise<{ pedidos: PedidoRow[]; barrados: ProcessResult[] }> {
  if (modo !== "producao") return { pedidos: aprovados, barrados: [] };

  const expandido: PedidoRow[] = [];
  const barrados: ProcessResult[] = [];
  const barrar = (p: PedidoRow, motivo: string) => {
    console.error(`[disparar-pedidos] Pedido ${p.id} não dividido e não enviado: ${motivo}`);
    barrados.push({
      pedido_id: p.id, fornecedor: p.fornecedor_nome, status_final: "nao_disparado", valor: p.valor_total,
      canal: p.canal_pedido ?? "—", erro: `Pedido #${p.id} não enviado: ${motivo}`,
    });
  };
  for (const pedido of aprovados) {
    if (pedido.split_parent_id) {
      // Já é filho — não redivide.
      expandido.push(pedido);
      continue;
    }
    if (!isSayerlackOben(pedido)) {
      expandido.push(pedido);
      continue;
    }
    // Já tem protocolo do portal (ex.: pedido digitado direto no portal e importado pelo número): ele EXISTE
    // inteiro na Sayerlack como UM pedido — dividir em lotes criaria filhos sem protocolo que reabririam envio
    // ao portal (pedido duplicado no fornecedor). Vai inteiro para o Omie.
    if (pedido.portal_protocolo != null && String(pedido.portal_protocolo).trim() !== "") {
      expandido.push(pedido);
      continue;
    }

    // O split só aceita aprovado; o re-disparo de falha_envio sempre foi inteiro, com a trava da recompra antes.
    if (pedido.status !== "aprovado_aguardando_disparo") {
      expandido.push(pedido);
      continue;
    }

    const { count: itensCount, error: countErr } = await db
      .from("pedido_compra_item")
      .select("id", { count: "exact", head: true })
      .eq("pedido_id", pedido.id);

    if (countErr || itensCount == null) {
      barrar(pedido, `não consegui contar os itens (${countErr?.message || "sem contagem"}). Dispare de novo em alguns minutos.`);
      continue;
    }
    if (itensCount <= SPLIT_CHUNK_SIZE) {
      expandido.push(pedido);
      continue;
    }

    console.log(`[disparar-pedidos] Pedido ${pedido.id} tem ${itensCount} itens — dividindo em chunks de ${SPLIT_CHUNK_SIZE}`);

    const { data: filhos, error: splitErr } = await db.rpc("pedido_compra_split", {
      p_pedido_id: pedido.id,
      p_chunk_size: SPLIT_CHUNK_SIZE,
    });

    if (splitErr) {
      if (splitErr.code === "SA009") {
        // O portal já foi tocado: `iniciarEnvioPortalSayerlack` relê o estado e decide (em voo, conciliação, retentativa).
        console.warn(`[disparar-pedidos] Pedido ${pedido.id} não dividido (portal já tocado): ${splitErr.message}`);
        expandido.push(pedido);
      } else if (splitErr.code === "SA011") {
        barrados.push(await conferirAntesDeDividir(db, pedido, modo));
      } else if (splitErr.code === "SA012") {
        barrar(pedido, "ele já tem pedido no Omie ou protocolo da fábrica. Atualize a tela e confira antes de disparar de novo.");
      } else if (splitErr.code === "SA013") {
        // A mesma pergunta que o banco acabou de fazer, para a resposta levar o número do pedido mais novo.
        const recomprado = await barrarRecomprado(db, pedido, modo);
        if (recomprado) barrados.push(recomprado);
        else barrar(pedido, "os itens estavam em pedido mais novo e isso mudou agora. Dispare de novo em alguns minutos.");
      } else {
        barrar(pedido, `a divisão em lotes falhou (${splitErr.message}).`);
      }
      continue;
    }

    const filhoIds = ((filhos ?? []) as Array<{ filho_id: number }>).map((f) => Number(f.filho_id));
    const total = Number(((filhos ?? []) as Array<{ total?: number }>)[0]?.total);
    if (filhoIds.length === 0) {
      barrar(pedido, "a divisão em lotes não devolveu nenhum lote. Atualize a tela e confira antes de disparar de novo.");
      continue;
    }

    const { data: filhoRows, error: fetchErr } = await db
      .from("pedido_compra_sugerido")
      .select("id, empresa, fornecedor_nome, grupo_codigo, data_ciclo, valor_total, num_skus, status, condicao_pagamento_codigo, condicao_pagamento_descricao, condicao_origem, condicao_portal_lida, num_parcelas, portal_data_entrega, split_parent_id, split_lote, split_total")
      .in("id", filhoIds)
      .order("split_lote", { ascending: true });

    // Lote que não veio na leitura não pode sumir calado: ou todos seguem, ou nenhum.
    if (fetchErr || filhoIds.length !== total || (filhoRows?.length ?? 0) !== total) {
      barrar(pedido, `foi dividido em lotes, mas não consegui carregá-los (${fetchErr?.message ?? `vieram ${filhoRows?.length ?? 0} de ${total}`}). Atualize a tela e dispare os lotes.`);
      continue;
    }

    // Replica enrichment de fornecedor que o caller faz nos aprovados originais.
    for (const fr of filhoRows as PedidoRow[]) {
      const { data: fh } = await db
        .from("fornecedor_habilitado_reposicao")
        .select("canal_pedido, email_pedido, whatsapp_pedido, observacoes_pedido, nome_contato")
        .eq("empresa", fr.empresa)
        .eq("fornecedor_nome", fr.fornecedor_nome)
        .maybeSingle();
      if (fh) Object.assign(fr, fh);
      // Propaga a marca de override do PAI pros filhos (Codex P2): o pai virou split_em_filhos e
      // sai da lista; sem isto, o disparo dos filhos (que SÓ aconteceu graças ao override) não
      // ficaria registrado em lugar nenhum (resposta_canal nem sync_reprocess_log).
      if (pedido.override_minimo) {
        fr.override_minimo = true;
        fr.override_minimo_por = pedido.override_minimo_por ?? null;
      }
    }

    console.log(`[disparar-pedidos] Pedido ${pedido.id} → ${filhoIds.length} filhos: [${filhoIds.join(", ")}]`);
    expandido.push(...(filhoRows as PedidoRow[]));
  }
  return { pedidos: expandido, barrados };
}

/**
 * Para pedidos Sayerlack/OBEN: garante que o pedido foi enviado ao portal
 * Sayerlack ANTES de criar o pedido de compra no Omie. Retorna o protocolo
 * para ser usado como cContrato no IncluirPedCompra.
 *
 * Lança erro se o portal falhou (impede criação no Omie sem protocolo).
 */
async function iniciarEnvioPortalSayerlack(
  db: SupabaseClient,
  pedidoId: number,
): Promise<PortalDispatchResult> {
  // Já enviado em execução anterior?
  const { data: pre, error: preErr } = await db
    .from("pedido_compra_sugerido")
    .select("status_envio_portal, portal_protocolo, portal_erro")
    .eq("id", pedidoId)
    .maybeSingle();
  // Sem a linha não se sabe se a fábrica já tem o pedido: não envia.
  // E não lança: o tratamento de falha gravaria a linha e renovaria `atualizado_em`, o relógio do watchdog.
  if (preErr || !pre) {
    console.warn(`[disparar-pedidos] Pedido ${pedidoId}: não reli antes do portal (${preErr?.message ?? "linha ausente"}) — nada enviado`);
    return { state: "nao_reservado" };
  }
  const statusPortalAtual: string = pre?.status_envio_portal ?? "";
  if (
    (statusPortalAtual === "enviado_portal" || statusPortalAtual === "sucesso_portal") &&
    pre?.portal_protocolo
  ) {
    console.log(`[disparar-pedidos] Pedido ${pedidoId}: portal já enviado (protocolo=${pre.portal_protocolo})`);
    return { state: "already_sent", protocolo: String(pre.portal_protocolo) };
  }

  // Blindagem contra duplicidade (PR1): se o portal pode ter recebido o pedido
  // (aceito sem protocolo) ou o resultado é ambíguo, NÃO reenvia — resetar para
  // pendente aqui geraria pedido duplicado no portal. Exige conciliação.
  if (
    statusPortalAtual === "aceito_portal_sem_protocolo" ||
    statusPortalAtual === "indeterminado_requer_conciliacao"
  ) {
    console.warn(`[disparar-pedidos] Pedido ${pedidoId}: status_envio_portal=${statusPortalAtual} — requer conciliacao, NÃO reenviado`);
    return { state: "needs_reconciliation", status: statusPortalAtual };
  }

  // Recusa DEFINITIVA do portal (#3169): reenviar repete a recusa ou — se o cadastro mudou —
  // compra de novo itens que o ciclo seguinte já recomprou (o motor exclui este pedido do
  // em_transito; nada deduplica entre pedidos). Antes, o pré-claim rebaixava para pendente e a
  // edge respondia "envio iniciado". Agora a RPC também recusa (migration 20261011150000) e a
  // resposta diz a verdade. A saída consciente é o "Forçar reenvio" do drawer (grava pendente
  // ANTES de disparar) ou cancelar; o encerramento automático fecha o pedido após 3 dias.
  if (ehRecusaDefinitivaPortal(statusPortalAtual)) {
    console.warn(`[disparar-pedidos] Pedido ${pedidoId}: recusa definitiva do portal — NÃO reenviado`);
    return { state: "recusa_definitiva", erro: pre?.portal_erro ?? null };
  }

  // Já em voo no portal? NÃO re-enfileirar — evita 2ª sessão Browserless e o
  // rebaixamento enviando_portal → pendente. O claim atômico do envio (envio_portal_claim_ids)
  // cobre o Browserless; aqui evitamos tocar a coluna de um envio concorrente.
  if (statusPortalAtual === "enviando_portal") {
    console.warn(`[disparar-pedidos] Pedido ${pedidoId}: já enviando_portal — não re-enfileirado`);
    return { state: "em_voo" };
  }

  // Protocolo preenchido: a fábrica JÁ tem o pedido, com qualquer estado do portal (ele diverge, ex.: "Forçar reenvio"), e enviar de
  // novo seria outra encomenda. NÃO depende de `disparo_claim_em`: a conferência no Omie limpa essa marca no meio de um re-disparo.
  // Fecha o estado, senão o reenvio automático mandaria mais tarde, e segue só para o Omie, onde o claim recusa o já disparado e o
  // cancelado no portal. Condicional: se outro mexeu no meio, não envia nem registra.
  if (pre.portal_protocolo) {
    const fecho = db.from("pedido_compra_sugerido")
      .update({ status_envio_portal: "sucesso_portal", portal_erro: null, portal_proximo_retry_em: null })
      .eq("id", pedidoId)
      .eq("portal_protocolo", pre.portal_protocolo);
    const { data: fechou, error: fechoErr } = await (pre.status_envio_portal == null
      ? fecho.is("status_envio_portal", null)
      : fecho.eq("status_envio_portal", pre.status_envio_portal)
    ).select("id");
    if (fechoErr || (fechou?.length ?? 0) === 0) {
      console.warn(`[disparar-pedidos] Pedido ${pedidoId}: protocolo ${pre.portal_protocolo} com estado '${statusPortalAtual}' não fechado (${fechoErr?.message ?? "a linha mudou"}) — nada enviado`);
      return { state: "nao_reservado" };
    }
    console.warn(`[disparar-pedidos] Pedido ${pedidoId}: estado '${statusPortalAtual}' com protocolo ${pre.portal_protocolo} — não reenviado à fábrica, só registro no Omie`);
    return { state: "already_sent", protocolo: String(pre.portal_protocolo) };
  }

  // Portal fora do ar (sábado 12h → segunda 6h, SP): não toca na linha — nem pré-claim, nem
  // tentativa. Toda origem passa por aqui (botão, retry-órfãos */15, conciliação); o retry
  // repega sozinho a partir de segunda 06:00, o pedido manual o founder dispara de novo.
  if (portalSayerlackFechado(new Date())) {
    console.warn(`[disparar-pedidos] Pedido ${pedidoId}: portal Sayerlack fora do ar — não enviado`);
    return { state: "portal_fechado" };
  }

  // Pré-claim do portal via RPC SQL pura — NÃO via PostgREST .update().select():
  // o #592/§7 mostrou que filtrar status_envio_portal num UPDATE pela API REST quebra
  // (42703 "column does not exist"; incidente de 324 pedidos presos). Todos os claims
  // dessa coluna são RPC SQL. A RPC seta 'pendente_envio_portal' SÓ se o pedido não
  // estiver 'enviando_portal' (CONDICIONAL: não rebaixa um envio concorrente em voo),
  // cobre NULL via COALESCE, e grava o relógio de stale ESTÁVEL (+15min) p/ o lote-retry.
  // Retorna false se o claim foi perdido (concorrência) → não re-enfileira.
  const { data: claimed, error: claimErr } = await db.rpc(
    "iniciar_envio_portal_pre_claim",
    { p_pedido_id: pedidoId },
  );
  if (claimErr) {
    throw new Error(`Pré-claim do portal falhou: ${claimErr.message}`);
  }
  if (!claimed) {
    console.warn(`[disparar-pedidos] Pedido ${pedidoId}: pré-claim do portal perdido (concorrência/estado) — não re-enfileirado`);
    return { state: "nao_reservado" };
  }

  const SUPA_URL = Deno.env.get("SUPABASE_URL")!;
  const SVC_KEY = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
  const url = `${SUPA_URL}/functions/v1/enviar-pedido-portal-sayerlack`;

  console.log(`[disparar-pedidos] Pedido ${pedidoId}: enfileirando portal Sayerlack em background...`);
  const ctrl = new AbortController();
  const timeout = setTimeout(() => ctrl.abort(), 15_000);
  let resp: Response;
  try {
    resp = await fetch(url, {
      method: "POST",
      headers: {
        "Content-Type": "application/json",
        Authorization: `Bearer ${SVC_KEY}`,
      },
        body: JSON.stringify({ pedido_id: pedidoId, async_mode: true }),
      signal: ctrl.signal,
    });
  } finally {
    clearTimeout(timeout);
  }

  const body = (await resp.json().catch(() => ({}))) as PortalAsyncResponseBody;
  if (!resp.ok) {
    throw new Error(
      `Portal Sayerlack retornou ${resp.status}: ${JSON.stringify(body).slice(0, 300)}`,
    );
  }

  if (resp.status !== 202 && !body?.accepted) {
    throw new Error(
      `Portal Sayerlack não aceitou processamento assíncrono (${resp.status}): ${JSON.stringify(body).slice(0, 300)}`,
    );
  }

  // 202 não basta: a reserva recusa quem já está em voo ou foi recomprado depois da última pergunta, e responde 202 com a lista vazia.
  if (!Array.isArray(body.pedido_ids) || !body.pedido_ids.some((id) => Number(id) === pedidoId)) {
    console.warn(`[disparar-pedidos] Pedido ${pedidoId}: o portal não reservou o pedido, nada foi enviado por este run`);
    return { state: "nao_reservado" };
  }

  console.log(`[disparar-pedidos] Pedido ${pedidoId}: portal aceito em background`);
  return { state: "queued", accepted: true };
}

// ── Gate de produto ATIVO no disparo (money-path) ── ESPELHO VERBATIM de
// src/lib/reposicao/disparo-gate-helpers.ts (codigosInativosOmie/itensDoPedidoInativos/
// itensInativosMessage; Deno não importa de src/ — mudou lá, mudou aqui). Produto desativado no
// Omie NUNCA pode ir num pedido de compra ao fornecedor (par do guard de custo/qtde 0). Cruza
// DUAS fontes (Codex 2026-07-04): o espelho `omie_products.ativo` é best-effort e pode ficar
// stale se o UPDATE falhar sem falhar a edge omie-sync-status-produtos; `sku_status_omie.
// ativo_no_omie` é a saída DIRETA da sync de status. SÓ `false` explícito bloqueia (null/ausente/
// true libera — espelho ~50-75% inativo; travar por ausência barraria pedido legítimo).
// Fail-closed em ERRO de query E em empresa fora da allowlist (sem confirmar status, não dispara:
// PO de produto desativado não é recuperável; disparo atrasado é). Roda ANTES do portal/Omie.
const ACCOUNT_POR_EMPRESA: Record<string, string> = {
  OBEN: "oben",
  COLACOR: "colacor",
  COLACOR_SC: "colacor_sc",
};

async function assertItensAtivosNoOmie(
  db: SupabaseClient,
  empresa: string,
  items: ItemRow[],
): Promise<void> {
  // Códigos positivos únicos (código Omie é bigint > 0; NaN/<=0 é payload inválido — outra val trata).
  const codigos = Array.from(
    new Set(
      (items ?? [])
        .map((it) => Number(it?.sku_codigo_omie))
        .filter((c) => Number.isFinite(c) && c > 0),
    ),
  );
  if (codigos.length === 0) return;

  // Account allowlist — fail-closed. omie_products.account = lower(empresa) no ecossistema de
  // reposição. Empresa fora da allowlist ⇒ não sei validar ⇒ não disparo (senão a query com
  // account errado acha "ausente" e liberaria tudo — gate inerte).
  const account = ACCOUNT_POR_EMPRESA[empresa];
  if (!account) {
    throw new Error(
      `Pedido rejeitado: empresa '${empresa}' sem mapeamento de conta para validar produtos ativos.`,
    );
  }

  // Fonte 1: espelho omie_products.ativo (por account + omie_codigo_produto bigint).
  const { data: opRows, error: opErr } = await db
    .from("omie_products")
    .select("omie_codigo_produto, ativo")
    .eq("account", account)
    .in("omie_codigo_produto", codigos);
  if (opErr) {
    throw new Error(
      `Pedido rejeitado: falha ao validar produtos ativos no Omie (${opErr.message}). Tente novamente.`,
    );
  }

  // Fonte 2: sku_status_omie.ativo_no_omie (saída direta da sync; por empresa + sku_codigo_omie
  // text). Pega inativação fresca que o espelho omie_products possa ter perdido.
  const { data: ssRows, error: ssErr } = await db
    .from("sku_status_omie")
    .select("sku_codigo_omie, ativo_no_omie")
    .eq("empresa", empresa)
    .in("sku_codigo_omie", codigos.map(String));
  if (ssErr) {
    throw new Error(
      `Pedido rejeitado: falha ao validar status de produtos no Omie (${ssErr.message}). Tente novamente.`,
    );
  }

  // União: SÓ false explícito marca inativo.
  const inativos = new Set<number>();
  for (const r of (opRows ?? []) as Array<{ omie_codigo_produto: number | string; ativo: boolean | null }>) {
    if (r.ativo === false) {
      const c = Number(r.omie_codigo_produto);
      if (Number.isFinite(c) && c > 0) inativos.add(c);
    }
  }
  for (const r of (ssRows ?? []) as Array<{ sku_codigo_omie: number | string; ativo_no_omie: boolean | null }>) {
    if (r.ativo_no_omie === false) {
      const c = Number(r.sku_codigo_omie);
      if (Number.isFinite(c) && c > 0) inativos.add(c);
    }
  }
  if (inativos.size === 0) return;

  // Itens do pedido barrados (dedupe, ordem preservada).
  const vistos = new Set<number>();
  const bloqueados: string[] = [];
  for (const it of items) {
    const cod = Number(it?.sku_codigo_omie);
    if (!Number.isFinite(cod) || cod <= 0 || vistos.has(cod) || !inativos.has(cod)) continue;
    vistos.add(cod);
    bloqueados.push(it.sku_descricao || String(cod));
  }
  if (bloqueados.length > 0) {
    throw new Error(
      `Pedido rejeitado (produto desativado no Omie): ${bloqueados.join(", ")}. Reative o produto no Omie ou remova-o do pedido.`,
    );
  }
}

/**
 * Marco CAUSAL de existência do PO, lido do relógio do BANCO.
 *
 * Tem de ser chamada IMEDIATAMENTE ANTES de `IncluirPedCompra`, e o valor só pode ser persistido em
 * `pedido_compra_sugerido.omie_po_inexistente_antes_de` se o Omie CONFIRMAR a criação — aí o instante
 * devolvido aqui é, por construção, anterior ao nascimento do PO, que é o que o guard temporal de
 * `reposicao_pos_candidatos` precisa para deduzir "o run terminou antes de este PO existir".
 *
 * ⚠️ NÃO trocar por `new Date().toISOString()`. É esse o defeito que a migration 20260814022626
 * corrige: o relógio da EDGE, lido DEPOIS da resposta, é POSTERIOR ao nascimento do PO — comparado
 * com `finalizado_em` (relógio do BANCO) ele suprimia alerta VERDADEIRO (caso 281/286, ~R$3.060
 * comprados em dobro). Dois relógios diferentes E o instante errado.
 *
 * ⚠️ NÃO chamar no caminho de RECONCILIAÇÃO: lá o PO já existia antes da chamada, então o marco seria
 * um limite inferior inválido.
 *
 * Falha aqui NÃO derruba o disparo: devolve `null`, a coluna fica NULL e o pedido segue candidato no
 * card (fail-closed). Perder o `omie_pedido_compra_id` de um PO que já existe no Omie seria muito pior
 * que ficar sem o marco.
 */
async function lerMarcoPreOmie(
  db: SupabaseClient,
  pedidoId: number,
): Promise<string | null> {
  try {
    const { data, error } = await db.rpc("reposicao_marco_pre_omie");
    if (error) {
      // `mensagemDeErro`, não `String(error)`: o `error` do supabase-js é objeto PLANO e String() nele
      // rende "[object Object]" — o motivo da recusa (RLS, grant faltando) morreria no log, que é a
      // única pista de que a coluna ficou NULL (money-path.md §12).
      console.warn(
        `[disparar-pedidos] Pedido ${pedidoId}: marco pré-Omie indisponível (${mensagemDeErro(error) ?? "sem mensagem"}) → sem limite causal; pedido segue candidato no card`,
      );
      return null;
    }
    if (typeof data !== "string" || data === "") {
      console.warn(
        `[disparar-pedidos] Pedido ${pedidoId}: marco pré-Omie com formato inesperado (${typeof data}) → sem limite causal`,
      );
      return null;
    }
    return data;
  } catch (e) {
    console.warn(
      `[disparar-pedidos] Pedido ${pedidoId}: marco pré-Omie falhou (${mensagemDeErro(e) ?? "sem mensagem"}) → sem limite causal`,
    );
    return null;
  }
}

/**
 * Reivindica o disparo do pedido IMEDIATAMENTE ANTES de `IncluirPedCompra` (RPC
 * `reposicao_claim_disparo`, migration 20260906190615). É o lado da edge do fecho do Cenário B.
 *
 * O QUE ELA IMPEDE. A edge seleciona a linha e só volta a tocá-la depois da chamada HTTP ao Omie —
 * round-trips PostgREST separados, cada um a sua própria transação, com segundos de janela no meio.
 * Nessa janela um cancelamento pode commitar. O claim reverifica o status DENTRO do `UPDATE` que
 * grava: se o cancelamento venceu, ele pega ZERO linhas e nós NÃO chamamos o Omie. E, uma vez
 * reivindicada, a linha recusa cancelamento até o desfecho registrado.
 *
 * ⚠️ FAIL-CLOSED. Erro na RPC (rede, RLS, coluna ausente porque a migration ainda não foi colada)
 * NÃO libera o disparo: sem conseguir reivindicar, não compramos. Ausente ≠ autorizado. Consequência
 * operacional declarada: a migration tem de ser aplicada ANTES do deploy desta edge, senão nenhum
 * pedido dispara — o que é ruidoso e reversível, ao contrário de comprar sem proteção.
 *
 * ⚠️ NÃO é um mutex de execução, é uma PENDÊNCIA da linha: o claim é idempotente (dois runs podem
 * reivindicar a mesma linha; o carimbo preserva o PRIMEIRO) e nenhuma falha o limpa. Só o desfecho
 * registrado limpa, na mesma instrução que grava o status. Ver o cabeçalho da migration.
 */
async function reivindicarDisparo(
  db: SupabaseClient,
  pedidoId: number,
  origem: string,
): Promise<{ claimed: boolean; motivo: string; desde: string | null; bloqueio?: string | null; pendente_desde?: string | null }> {
  const { data, error } = await db.rpc("reposicao_claim_disparo", {
    p_pedido_id: pedidoId,
    p_origem: origem,
  });
  if (error) {
    // `mensagemDeErro`, não `String(error)`: o `error` do supabase-js é objeto PLANO e String()
    // nele rende "[object Object]" — o motivo morreria no log (money-path.md §12).
    return {
      claimed: false,
      motivo: `claim indisponível (${mensagemDeErro(error) ?? "sem mensagem"}) — disparo não autorizado`,
      desde: null,
    };
  }
  const r = (data ?? null) as
    | { claimed?: boolean; motivo?: string; desde?: string | null; bloqueio?: string | null; pendente_desde?: string | null }
    | null;
  if (!r || typeof r.claimed !== "boolean") {
    return {
      claimed: false,
      motivo: `claim com resposta inesperada (${JSON.stringify(data)?.slice(0, 200) ?? "sem corpo"}) — disparo não autorizado`,
      desde: null,
    };
  }
  return {
    claimed: r.claimed,
    motivo: r.motivo ?? (r.claimed ? "reivindicado" : "claim negado sem motivo"),
    desde: r.desde ?? null,
    bloqueio: r.bloqueio ?? null,
    pendente_desde: r.pendente_desde ?? null,
  };
}

/**
 * Onda 5A (2026-11-08): pedido CANCELADO no portal Sayerlack com pendência de disparo ABERTA (uma tentativa anterior
 * reivindicou e não chegou ao desfecho — pode existir PO no Omie com a resposta perdida). O claim agora recusa o 6, e a
 * recuperação de sempre (repetir IncluirPedCompra e cair no "já cadastrado") compraria o cancelado se a 1ª tentativa
 * NÃO tivesse criado nada. Então aqui é SÓ CONSULTA (Codex 5A rodada 2, ponto 6):
 *   · ConsultarPedCompra por `AFI-<id>` confirma o PO ⇒ registra o vínculo (o desfecho de sempre, que limpa a
 *     pendência) e devolve que o PO existe com o pedido cancelado no portal — o humano cancela/ajusta o PO;
 *   · não achou / erro ⇒ NADA muda: consulta negativa isolada não limpa pendência (pode haver execução em voo).
 * Nunca chama IncluirPedCompra.
 * 5.2 (revisão 2, fatia 1): o mesmo vale para o pedido ALTERADO no portal (divergência portal × app aberta) com
 * pendência: repetir o IncluirPedCompra mandaria ao Omie o pedido antigo — só consulta, com a mesma régua.
 * v1.22: idem para o pedido em falha_envio RECOMPRADO em outro mais novo, de qualquer fornecedor.
 * v1.23: só no recomprado, se o Omie NEGA este AFI-<id>, a RPC `reposicao_encerrar_disparo_sem_po` fecha a pendência (é ela que
 * exige que nenhuma execução possa estar em voo) e o cancelamento passa a ser aceito. Consulta sem veredito continua sem mudar nada.
 * v1.29: idem para a falha sem desfecho que NÃO foi recomprada ("Conferir no Omie"): o banco segura a compra do item até aqui.
 * v1.30: `a_dividir` = pedido grande que o banco recusou dividir (SA011). Negou ⇒ encerra, e o próximo disparo divide. Achou o PO ⇒ NÃO
 * marca `disparado`: sem protocolo no app, não há prova de que a fábrica recebeu, e marcar esconderia uma compra que não chegou.
 */
async function conciliarCanceladoNoPortalPorConsulta(
  db: SupabaseClient,
  pedidoId: number,
  modo: "dry_run" | "producao",
  creds: { app_key: string; app_secret: string },
  result: ProcessResult,
  overrideTag: Record<string, unknown>,
  pendenteDesde: string | null,
  causa: "cancelado_no_portal" | "alterado_no_portal" | "recomprado" | "sem_desfecho" | "a_dividir" = "cancelado_no_portal",
): Promise<ProcessResult> {
  const oQue = causa === "recomprado"
    ? `já recomprado (${listarPedidos(result.pedidos_novos ?? [])})`
    : causa === "sem_desfecho" ? "em falha"
    : causa === "a_dividir" ? "grande, que sairia em lotes,"
    : causa === "alterado_no_portal" ? "alterado no portal Sayerlack (divergência com o app)" : "cancelado no portal Sayerlack";
  const base = `pedido ${oQue} com pendência de disparo aberta desde ${pendenteDesde ?? "?"}`;
  if (modo !== "producao") {
    result.status_final = "nao_disparado";
    result.erro = `${base} — dry_run não concilia.`;
    return result;
  }
  let existente: { id: string; numero: string } | null = null;
  let consultaErro: string | null = null;
  let negativa: string | null = null;
  try {
    if (causa === "recomprado" || causa === "sem_desfecho" || causa === "a_dividir") {
      const codigo = `AFI-${pedidoId}`;
      const c = classificarConsultaPo(
        await chamarOmie(
          { url: OMIE_PEDIDO_COMPRA_URL, metodo: "ConsultarPedCompra", param: { cCodIntPed: codigo }, credenciais: { appKey: creds.app_key, appSecret: creds.app_secret } },
          { conta: "compras", maxTentativas: 1 },
        ),
        null,
        codigo,
      );
      if (c.tipo === "existe") existente = { id: c.id, numero: c.numero };
      else if (c.tipo === "ausente") negativa = c.fault;
      else consultaErro = c.detalhe;
    } else {
      existente = extrairPedidoOmie(
        await chamadaOmie(OMIE_PEDIDO_COMPRA_URL, "ConsultarPedCompra", { cCodIntPed: `AFI-${pedidoId}` }, creds),
      );
    }
  } catch (e) {
    consultaErro = mensagemDeErro(e) ?? "erro sem mensagem";
  }
  if (negativa) {
    const { data: encerrou, error: encErr } = await db.rpc("reposicao_encerrar_disparo_sem_po", {
      p_pedido_id: pedidoId, p_pendente_desde: pendenteDesde, p_fault: negativa,
    });
    if (!encErr && encerrou === true && causa === "sem_desfecho") {
      result.status_final = "disparo_encerrado_sem_po";
      result.disparo_sem_desfecho = false;
      result.aviso = `${base}: o Omie negou o PO (${negativa}) e a pendência foi encerrada. Nada foi criado; o item volta a poder ser comprado.`;
      return result;
    }
    if (!encErr && encerrou === true && causa === "a_dividir") {
      // `nao_disparado`, não `disparo_encerrado_sem_po`: no run automático só ele vai no e-mail, e este pedido ainda precisa sair.
      result.status_final = "nao_disparado";
      // Em `erro`, que é o campo que o e-mail mostra.
      result.erro = `Pedido #${pedidoId}: o Omie confirmou que a tentativa anterior não criou o pedido. Nada foi enviado agora. Dispare de novo para enviar em lotes.`;
      return result;
    }
    if (!encErr && encerrou === true) {
      result.status_final = "recomprado_em_outro_pedido";
      result.recompra_com_disparo_pendente = false;
      result.aviso = `${base}: o Omie negou o PO (${negativa}) e a pendência foi encerrada. Nada foi criado; cancele este pedido.`;
      return result;
    }
    const recusou = !encErr && encerrou === false;
    if (recusou) result.recompra_aguarda_prazo = true;
    else result.recompra_liberacao_falhou = true;
    result.status_final = "nao_disparado";
    result.erro = `${base}: o Omie negou o PO (${negativa}), mas a pendência não foi encerrada (${
      recusou ? "houve atividade nos últimos 15 minutos ou o pedido mudou" : mensagemDeErro(encErr) ?? "resposta sem veredito"
    }). ${causa === "a_dividir" ? "Dispare" : "Confira"} de novo em 15 minutos.`;
    return result;
  }
  if (!existente) {
    result.status_final = "nao_disparado";
    result.erro = `${base}: a consulta ao Omie não confirmou PO (${consultaErro ?? "não encontrado"}). ` +
      `Nenhum PO foi criado; a pendência continua aberta para conciliação.`;
    return result;
  }
  if (causa === "a_dividir") {
    result.status_final = "nao_disparado";
    result.erro = `Pedido #${pedidoId}: o Omie já tem o pedido de compra ${existente.numero || existente.id} de uma tentativa anterior, sem protocolo ` +
      `da fábrica aqui. Nada foi enviado. Confira na Sayerlack: se ela não recebeu, exclua esse pedido no Omie e dispare de novo.`;
    return result;
  }
  const desfecho = await persistirDesfechoDoOmie(
    db,
    pedidoId,
    {
      omie_pedido_compra_id: existente.id,
      omie_pedido_compra_numero: existente.numero,
      omie_registrado_em: new Date().toISOString(),
      // Sem `omie_po_inexistente_antes_de`: o PO nasceu numa tentativa anterior (mesma razão da reconciliação
      // por "já cadastrado").
      status: "disparado",
      resposta_canal: {
        ...overrideTag,
        reconciliado: true,
        motivo: `conciliado_por_consulta_${causa}`,
        pendente_desde: pendenteDesde,
        ts: new Date().toISOString(),
      },
      atualizado_em: new Date().toISOString(),
    },
    existente.id,
    // Só sobre a pendência LIDA: enquanto a consulta andava, um re-disparo pode ter registrado este mesmo PO e avisado o
    // fornecedor. Gravar por cima apagaria a prova do aviso, e a tela mandaria avisar outra vez.
    pendenteDesde,
  );
  result.omie_id = existente.id;
  result.omie_numero = existente.numero;
  result.reconciliado = true;
  if (!desfecho.persistido) {
    result.status_final = "disparado_sem_registro";
    result.erro = `PO ${existente.id} existe no Omie e não foi gravado (${desfecho.detalhe}); ${base}.`;
    return result;
  }
  result.status_final = "disparado";
  result.disparo_sem_desfecho = false;
  result.erro = causa === "recomprado"
    ? `ATENÇÃO: o PO ${existente.numero || existente.id} já existia no Omie e foi registrado agora, mas os itens também estão ` +
      `no pedido ${listarPedidos(result.pedidos_novos ?? [])} — os dois juntos são compra em dobro: cancele ou ajuste um deles.`
    : causa === "sem_desfecho"
    ? undefined
    : causa === "alterado_no_portal"
    ? `ATENÇÃO: o PO ${existente.numero || existente.id} existe no Omie com o pedido ANTIGO do app, mas o pedido foi ` +
      `ALTERADO no portal Sayerlack — confira com o fornecedor e ajuste o PO.`
    : `ATENÇÃO: o PO ${existente.numero || existente.id} existe no Omie, mas o pedido está CANCELADO no portal ` +
      `Sayerlack — confira com o fornecedor e cancele/ajuste o PO.`;
  return result;
}

/**
 * Grava o desfecho de um disparo que JÁ criou (ou já tinha) o pedido de compra no Omie.
 *
 * Três coisas que este helper existe para não deixar acontecer, todas medidas nesta edge:
 *
 * 1. **A escrita era `await db.from(…).update(…)` com o `{error}` IGNORADO.** O supabase-js não
 *    lança em erro de banco — resolve com `error` preenchido. A edge devolvia `status_final:
 *    "disparado"` mesmo quando a gravação falhava, e o banco ficava sem `omie_pedido_compra_id`
 *    para um PO que existe: órfão invisível.
 * 2. **Zero linhas não é erro SQL.** Um `UPDATE` que não casa a linha volta `error: null`. Por isso
 *    pedimos `.select("id")` e exigimos a linha PERSISTIDA — não a ausência de erro.
 * 3. **Falhar aqui não pode virar `falha_envio`.** Lançar cairia no `catch` de `processarPedido`,
 *    que gravaria `falha_envio` por cima de uma compra que existe. Este helper NUNCA lança: ele
 *    releva a dúvida relendo a linha e devolve o veredito para o chamador decidir.
 *
 * O `WHERE` de quem CRIOU o PO é só `id` (incondicional), e isso é desenho (quem só consultou passa `soSeClaimFor`: zero linhas
 * com o mesmo PO já gravado conta como registrado, sem tocar no que o outro gravou): os identificadores do Omie são fato
 * consumado e têm de entrar mesmo que algo tenha mudado. O claim é limpo aqui — e SÓ aqui — porque
 * é este o ponto em que a compra passa a estar registrada e o próprio `status` já veta cancelamento.
 */
async function persistirDesfechoDoOmie(
  db: SupabaseClient,
  pedidoId: number,
  campos: Record<string, unknown>,
  omieId: string,
  soSeClaimFor: string | null = null,
): Promise<{ persistido: boolean; detalhe: string }> {
  const patch = { ...campos, disparo_claim_em: null, disparo_claim_por: null };
  try {
    const gravacao = db.from("pedido_compra_sugerido").update(patch).eq("id", pedidoId);
    const { data, error } = await (soSeClaimFor === null ? gravacao : gravacao.eq("disparo_claim_em", soSeClaimFor)).select("id");
    if (!error && (data?.length ?? 0) > 0) return { persistido: true, detalhe: "ok" };

    const motivo = error
      ? `erro ${mensagemDeErro(error) ?? "sem mensagem"}`
      : "0 linhas atualizadas";
    // A resposta pode ter se perdido DEPOIS do commit. Relê antes de afirmar qualquer coisa.
    const { data: relido } = await db
      .from("pedido_compra_sugerido")
      .select("omie_pedido_compra_id, status, disparo_claim_em")
      .eq("id", pedidoId)
      .maybeSingle();
    if (relido?.omie_pedido_compra_id === omieId && relido?.disparo_claim_em === null) {
      return { persistido: true, detalhe: `${motivo}, mas a releitura confirma a gravação` };
    }
    return {
      persistido: false,
      detalhe: `${motivo}; releitura: status=${relido?.status ?? "?"} omie_id=${relido?.omie_pedido_compra_id ?? "<null>"}`,
    };
  } catch (e) {
    return {
      persistido: false,
      detalhe: `exceção na persistência (${mensagemDeErro(e) ?? "sem mensagem"})`,
    };
  }
}

/**
 * v1.29: "Conferir no Omie" de pedido em falha_envio que NÃO foi recomprado. `null` = não há disparo sem desfecho.
 * Só consulta. Releitura que falha não consulta nem encerra.
 */
async function conferirSemDesfecho(db: SupabaseClient, p: PedidoRow, modo: "dry_run" | "producao"): Promise<ProcessResult | null> {
  const base: ProcessResult = {
    pedido_id: p.id, fornecedor: p.fornecedor_nome, valor: p.valor_total, canal: p.canal_pedido ?? "—", status_final: "",
    so_consulta: true,
  };
  const { data: pend, error } = await db
    .from("pedido_compra_sugerido").select("disparo_claim_em").eq("id", p.id).maybeSingle();
  if (error || !pend) {
    return { ...base, status_final: "nao_disparado", erro: `Não consultado: não reli o pedido (${error?.message ?? "linha ausente"}).` };
  }
  if (!pend.disparo_claim_em) return null;
  return await conciliarCanceladoNoPortalPorConsulta(
    db, p.id, modo, getOmieCreds(p.empresa), { ...base, disparo_sem_desfecho: true },
    p.override_minimo ? { override_minimo: true, override_minimo_por: p.override_minimo_por ?? null } : {},
    String(pend.disparo_claim_em), "sem_desfecho",
  );
}

/** v1.30: o banco recusou dividir o pedido porque há disparo anterior sem desfecho. Só consulta o Omie; nunca envia. */
async function conferirAntesDeDividir(db: SupabaseClient, p: PedidoRow, modo: "dry_run" | "producao"): Promise<ProcessResult> {
  const base: ProcessResult = {
    pedido_id: p.id, fornecedor: p.fornecedor_nome, valor: p.valor_total, canal: p.canal_pedido ?? "—", status_final: "nao_disparado",
  };
  const { data: pend, error } = await db
    .from("pedido_compra_sugerido").select("disparo_claim_em").eq("id", p.id).maybeSingle();
  if (error || !pend?.disparo_claim_em) {
    return { ...base, erro: `Pedido #${p.id} não enviado: há um disparo anterior sem resposta e não consegui relê-lo (${error?.message ?? "a pendência mudou"}). Dispare de novo em alguns minutos.` };
  }
  const r = await conciliarCanceladoNoPortalPorConsulta(
    db, p.id, modo, getOmieCreds(p.empresa), base, {}, String(pend.disparo_claim_em), "a_dividir",
  );
  console.warn(`[disparar-pedidos] Pedido ${p.id}: ${r.aviso ?? r.erro}`);
  return r;
}

/**
 * Trava da compra em dobro: pedido em falha_envio cujos itens já estão em pedido mais novo não volta a ser enviado.
 * `null` = pode seguir. Fail-CLOSED: sem resposta clara do banco, não envia.
 * v1.24: roda no início do run e de novo colada em cada efeito irreversível que o run alcança (envio ao portal, IncluirPedCompra).
 * Entre a primeira e o efeito cabem minutos (pedidos anteriores do run, espera do portal), e a recompra pode nascer ali.
 * v1.25: quem sabe se o pedido ainda é falha_envio é o BANCO (a RPC só bloqueia nesse status). `p.status` é do início do run:
 * outro disparo do mesmo pedido pode tê-lo levado a falha_envio depois. O atalho por ele fica só no laço inicial, onde é fresco.
 * O que sobra: o envio ao portal roda em background por dezenas de segundos depois da pergunta, e lá ninguém pergunta de novo.
 * Pedido que o portal já aceitou volta livre da RPC, de propósito: a compra já existe na fábrica e o PO tem de ser criado.
 */
async function barrarRecomprado(
  db: SupabaseClient,
  p: PedidoRow,
  modo: "dry_run" | "producao",
  parcial: Partial<ProcessResult> = {},
): Promise<ProcessResult | null> {
  const base = {
    ...parcial, pedido_id: p.id, fornecedor: p.fornecedor_nome, valor: p.valor_total,
    canal: parcial.canal ?? p.canal_pedido ?? "—",
  };
  const { data: linhas, error: recErr } = await db.rpc("reposicao_falha_recomprada", { p_pedido_ids: [p.id] });
  let v: VereditoRecompra = recErr
    ? { tipo: "nao_conferido", motivo: mensagemDeErro(recErr) ?? "sem mensagem" }
    : lerRecompra(p.id, linhas);
  if (v.tipo === "livre") return null;
  if (v.tipo === "recomprado") {
    // Disparo anterior sem desfecho: o Omie pode já ter este PO. Só CONSULTA — achou, registra; não achou, não cria.
    const { data: pend, error: pendErr } = await db
      .from("pedido_compra_sugerido").select("disparo_claim_em").eq("id", p.id).maybeSingle();
    if (pendErr || !pend) {
      v = { tipo: "nao_conferido", motivo: `não reli o pedido: ${pendErr?.message ?? "linha ausente"}` };
    } else if (pend.disparo_claim_em) {
      const r = await conciliarCanceladoNoPortalPorConsulta(
        db, p.id, modo, getOmieCreds(p.empresa),
        { ...base, status_final: "", pedidos_novos: v.pedidosNovos, recompra_com_disparo_pendente: true },
        p.override_minimo ? { override_minimo: true, override_minimo_por: p.override_minimo_por ?? null } : {},
        String(pend.disparo_claim_em), "recomprado",
      );
      console.warn(`[disparar-pedidos] Pedido ${p.id}: ${r.erro ?? r.aviso}`);
      return r;
    }
  }
  const aviso = v.tipo === "recomprado"
    ? mensagemRecomprado(v.pedidosNovos, v.skus)
    : `Não disparado: não consegui conferir se os itens já estão em pedido mais novo (${v.motivo}). Tente de novo em alguns minutos.`;
  console.warn(`[disparar-pedidos] Pedido ${p.id}: ${aviso}`);
  return {
    ...base,
    status_final: v.tipo === "recomprado" ? "recomprado_em_outro_pedido" : "nao_disparado",
    aviso,
    ...(v.tipo === "recomprado" ? { pedidos_novos: v.pedidosNovos } : {}),
  };
}

async function processarPedido(
  db: SupabaseClient,
  pedido: PedidoRow,
  modo: "dry_run" | "producao",
  creds: { app_key: string; app_secret: string },
  origemRun: string,
): Promise<ProcessResult> {
  const result: ProcessResult = {
    pedido_id: pedido.id,
    fornecedor: pedido.fornecedor_nome,
    status_final: "",
    valor: pedido.valor_total,
    canal: modo === "dry_run"
      ? "DRY_RUN_OMIE_APENAS"
      : (pedido.canal_pedido ?? "—"),
  };
  if (pedido.split_parent_id != null) {
    result.split_parent_id = pedido.split_parent_id;
    result.split_lote = pedido.split_lote ?? null;
    result.split_total = pedido.split_total ?? null;
  }
  // Auditoria do override (disparo individual que ignorou o mínimo de faturamento, gestor/master):
  // - DURÁVEL: `result.override_minimo` → sync_reprocess_log.metadata.resultados[] (append-only,
  //   NUNCA sobrescrito) = a trilha de auditoria autoritativa.
  // - BEST-EFFORT: `overrideTag` no resposta_canal dos writes terminais — visível na linha do
  //   pedido, mas TRANSITÓRIO: o portal async / conciliação podem reescrever resposta_canal e
  //   apagar a marca (por isso o sync_reprocess_log é a fonte de verdade). Ausente em pedido
  //   normal (sem ruído de `false`).
  if (pedido.override_minimo) {
    result.override_minimo = true;
    result.override_minimo_por = pedido.override_minimo_por ?? null;
  }
  const overrideTag = pedido.override_minimo
    ? { override_minimo: true, override_minimo_por: pedido.override_minimo_por ?? null }
    : {};

  // Protocolo cuja trava de PO manual já rodou neste processamento (a.0b) — a d.2 não relê o mesmo.
  let protocoloJaConferido: string | null = null;
  /** A pendência que ESTE run reivindicou: a reconciliação por duplicata só grava se ela ainda for a mesma. */
  let pendenteDesde: string | null = null;
  try {
    // a.0 Onda 5A: cancelado no portal + pendência de disparo aberta ⇒ conciliação SÓ por consulta, ANTES das
    // validações de CRIAÇÃO (produto desativado, itens, pagamento) — elas valem para criar compra, não para descobrir
    // se uma compra anterior existe (Codex 5A v3, P1 #2). Retrato não decide criação: se ele estiver velho, o claim
    // abaixo recusa sozinho, no WHERE que grava. Erro na leitura ⇒ segue o fluxo normal (o claim continua decidindo).
    if (isSayerlackOben(pedido)) {
      const { data: pend, error: pendErr } = await db
        .from("pedido_compra_sugerido")
        .select("disparo_claim_em, portal_situacao_codigo, portal_protocolo")
        .eq("id", pedido.id)
        .maybeSingle();
      if (!pendErr && pend?.disparo_claim_em && pend?.portal_situacao_codigo === "6") {
        console.warn(`[disparar-pedidos] Pedido ${pedido.id}: cancelado no portal com pendência de disparo aberta — conciliação SÓ por consulta.`);
        return await conciliarCanceladoNoPortalPorConsulta(db, pedido.id, modo, creds, result, overrideTag, String(pend.disparo_claim_em));
      }

      // a.0b PO no Omie com o contrato deste protocolo que NÃO é deste pedido (#4955): criar outro seria a mesma
      // compra duas vezes. Roda em QUALQUER modo (o dry_run também chama IncluirPedCompra — Codex P1) e ANTES das
      // validações/mutações de criação (produto desativado barraria antes e o operador nunca veria o motivo real —
      // Codex P2). Sem write. Leitura falhou ou espelho velho ⇒ lança (fail-closed).
      // Sem a linha relida não há como saber o protocolo ATUAL (o portal pode tê-lo gravado depois da seleção) ⇒
      // não segue para criação (Codex 2ª rodada, P1).
      if (pendErr || !pend) {
        return recusarSemConferencia(result, pedido.id, pedido.portal_protocolo ?? null,
          `não consegui reler o pedido (${pendErr?.message ?? "linha ausente"}) para conferir o protocolo do portal`);
      }
      const protoGravado = String(pend.portal_protocolo ?? pedido.portal_protocolo ?? "").trim();
      if (protoGravado) {
        protocoloJaConferido = protoGravado;
        const conf = await conferirPosManuais(db, pedido.id, protoGravado);
        if (!conf.ok) return recusarSemConferencia(result, pedido.id, protoGravado, conf.motivo);
        if (conf.pos.length > 0) return recusarPorPoManual(result, pedido.id, protoGravado, conf.pos);
      }
    }

    // a. Items
    // `*` de propósito: as colunas da decomposição (preço exato do PO) nascem na migration 20261006120000. Listá-las
    // explicitamente faria o disparo de TODO fornecedor falhar se a edge subisse antes do banco; com `*`, sem a
    // migration elas só não vêm, e o PO sai como sempre (./produto-po.ts).
    const { data: items, error: itErr } = await db
      .from("pedido_compra_item")
      .select("*")
      .eq("pedido_id", pedido.id);
    if (itErr) throw new Error(`Items: ${itErr.message}`);
    if (!items || items.length === 0) {
      throw new Error("Pedido sem itens");
    }

    // a.1 Guard de payload (money-path): nunca enviar item inválido (preço ou
    // quantidade <= 0) ao Omie. Roda ANTES do portal Sayerlack — senão o
    // fornecedor recebe o pedido e o Omie falha depois (pedido fica em
    // falha_envio sem registro, e a engine re-sugere os mesmos SKUs no ciclo
    // seguinte). Falha cedo, com motivo claro.
    const itensSemCusto = (items as ItemRow[]).filter(
      (it) => !(Number(it.preco_unitario) > 0),
    );
    if (itensSemCusto.length > 0) {
      const lista = itensSemCusto
        .map((it) => `${it.sku_codigo_omie} (${it.sku_descricao ?? "sem descrição"})`)
        .join("; ");
      throw new Error(
        `SKU(s) sem custo (preço unitário 0): ${lista}. Defina o custo antes de disparar.`,
      );
    }
    // nQtde <= 0 quebra o Omie com "O preenchimento da tag [nQtde] é obrigatório".
    // [QTDE-INTEIRA P3] Number.isFinite rejeita Infinity/NaN também — senão Infinity passa
    // o `> 0` e vira null no JSON.stringify do payload (Codex).
    const itensSemQtde = (items as ItemRow[]).filter(
      (it) => {
        const q = Number(it.qtde_final);
        return !(Number.isFinite(q) && q > 0);
      },
    );
    if (itensSemQtde.length > 0) {
      const lista = itensSemQtde
        .map((it) => `${it.sku_codigo_omie} (${it.sku_descricao ?? "sem descrição"})`)
        .join("; ");
      throw new Error(
        `SKU(s) com quantidade 0: ${lista}. Ajuste a quantidade ou remova o item antes de disparar.`,
      );
    }

    // a.3 Guard de produto ATIVO (money-path): produto desativado no Omie não pode ir ao
    // fornecedor. Roda ANTES do portal Sayerlack — senão o fornecedor recebe o PO antes de o
    // Omie rejeitar o item (Codex 2026-07-04). Fail-closed (lança) em item inativo, erro de
    // query ou empresa desconhecida.
    await assertItensAtivosNoOmie(db, pedido.empresa, items as ItemRow[]);

    // a.2 [QTDE-INTEIRA] Persiste a quantidade INTEIRA (ceil) no banco ANTES do portal/Omie.
    // É a fonte da verdade: o portal Sayerlack deriva o custo de qtde_final, e em_transito/
    // valor_total/embalagem leem qtde_final. Persistir aqui cobre QUALQUER origem de fração
    // (RPC, promoção, edição humana, legado) num único ponto, no momento do dinheiro.
    // Idempotente (ceil de inteiro = no-op). Só em produção (dry_run não muta).
    if (modo === "producao") {
      const { error: ceilErr } = await db.rpc("reposicao_persistir_qtde_inteira", {
        p_pedido_id: pedido.id,
      });
      if (ceilErr) throw new Error(`Persistir qtde inteira: ${ceilErr.message}`);
    }

    // b. Resolver código do fornecedor
    const fornecedor = await resolveCodigoFornecedor(
      db,
      pedido.empresa,
      pedido.fornecedor_nome,
      creds,
    );

    // c. Lead time logístico (do fornecedor habilitado)
    const { data: fhRow } = await db
      .from("fornecedor_habilitado_reposicao")
      .select("lt_logistica_dias")
      .eq("empresa", pedido.empresa)
      .eq("fornecedor_nome", pedido.fornecedor_nome)
      .maybeSingle();
    const ltDias = Number(fhRow?.lt_logistica_dias ?? 7);

    // d. Numero pedido (max 15 chars Omie) — yymmdd do dia de SP (o toISOString dava o dia UTC às 21h+)
    const ts = hojeSP().slice(2).replace(/-/g, "");
    const numeroPedido = `AFI${ts}${String(pedido.id).slice(-4)}`.slice(0, 15);

    // d.1 Sayerlack/OBEN: o portal é lento e precisa rodar em background.
    // Se já houver protocolo de execução anterior, cria o Omie normalmente.
    // Caso contrário, apenas enfileira o portal e finaliza sem marcar falha.
    let cContratoFinal = numeroPedido;
    let protocoloPortal: string | null = null;
    let transportadoraPortal: string | null = null;
    if (isSayerlackOben(pedido) && modo === "producao") {
      const recompradoAntesDoPortal = await barrarRecomprado(db, pedido, modo, result);
      if (recompradoAntesDoPortal) return recompradoAntesDoPortal;
      const portal = await iniciarEnvioPortalSayerlack(db, pedido.id);
      if (portal.state === "queued") {
        await db
          .from("pedido_compra_sugerido")
          .update({
            canal_usado: "portal_sayerlack",
            resposta_canal: {
              ...overrideTag,
              modo,
              portal_async: true,
              fornecedor_notificado: false,
              mensagem: "Envio ao portal Sayerlack iniciado em background; Omie será registrado após confirmação manual/reprocessamento com protocolo.",
            },
            atualizado_em: new Date().toISOString(),
          })
          .eq("id", pedido.id);
        result.status_final = "aguardando_portal_sayerlack";
        result.canal = "portal_sayerlack";
        return result;
      }
      if (portal.state === "em_voo") {
        // Sem write: regravar a linha aqui renovaria `atualizado_em`, que é o relógio do watchdog, e o item ficaria bloqueado por mais tempo a cada clique.
        result.status_final = "aguardando_portal_sayerlack";
        result.canal = "portal_sayerlack";
        return result;
      }
      if (portal.state === "nao_reservado") {
        // Recomprado entre a trava acima e a reserva? A resposta é a mesma da trava. Senão, outro envio deste pedido está em
        // curso. Nos dois casos sem write: o estado é de quem reservou.
        const recompradoNaReserva = await barrarRecomprado(db, pedido, modo, result);
        if (recompradoNaReserva) return recompradoNaReserva;
        result.canal = "portal_sayerlack";
        // Outro disparo reservou primeiro: o envio está em curso, não é problema a avisar por e-mail. Leitura que falha não prova isso.
        const { data: agora } = await db.from("pedido_compra_sugerido").select("status_envio_portal").eq("id", pedido.id).maybeSingle();
        if (agora?.status_envio_portal === "enviando_portal") {
          result.status_final = "aguardando_portal_sayerlack";
          return result;
        }
        result.status_final = "nao_disparado";
        result.aviso = "O portal não reservou este pedido: o sistema estava gerando pedidos ou lendo preços no portal, ou o estado dele mudou. Ele não foi enviado; confira a linha do pedido e tente de novo em alguns minutos.";
        return result;
      }
      if (portal.state === "recusa_definitiva") {
        // Sem write: o pedido segue exatamente como estava (status, status_envio_portal, portal_erro).
        result.status_final = "portal_recusa_definitiva";
        result.canal = "portal_sayerlack";
        result.aviso = mensagemRecusaDefinitiva(portal.erro);
        return result;
      }
      if (portal.state === "portal_fechado") {
        // Sem write: a linha fica exatamente como estava (status, status_envio_portal, tentativas).
        result.status_final = "portal_fechado";
        result.canal = "portal_sayerlack";
        result.aviso = MENSAGEM_PORTAL_FECHADO;
        return result;
      }
      if (portal.state === "needs_reconciliation") {
        // Portal pode ter recebido o pedido — NÃO cria o Omie nem reenvia.
        await db
          .from("pedido_compra_sugerido")
          .update({
            canal_usado: "portal_sayerlack",
            resposta_canal: {
              ...overrideTag,
              modo,
              portal_async: false,
              fornecedor_notificado: false,
              mensagem: `Envio ao portal Sayerlack em estado '${portal.status}' — requer conciliacao manual antes de registrar no Omie.`,
            },
            // Sem `atualizado_em`: é o relógio dos 15 min de "a fábrica não recebeu", e quem mexeu aqui não foi o robô.
          })
          .eq("id", pedido.id);
        result.status_final = "portal_requer_conciliacao";
        result.canal = "portal_sayerlack";
        return result;
      }
      protocoloPortal = portal.protocolo;
      // cContrato Omie aceita até 15 chars; protocolo é só dígitos
      cContratoFinal = String(protocoloPortal).slice(0, 15);
      result.canal = "portal_sayerlack";
      // Vai no resultado ANTES da chamada ao Omie: se o Omie falhar, o e-mail de problema ainda diz
      // que o pedido já está na fábrica (e com que número) — reenviar ao portal duplicaria a compra.
      result.protocolo_portal = protocoloPortal;
      result.portal_data_entrega = pedido.portal_data_entrega ?? null;
      // 7.3: transportadora que o portal mostrou (evidência da leitura); ausente = a linha não entra no cObs.
      transportadoraPortal = await lerTransportadoraPortal(db, protocoloPortal);
      result.transportadora_portal = transportadoraPortal;

      // d.2 Mesma trava da a.0b, para o protocolo que só apareceu agora (portal respondeu neste run).
      if (String(protocoloPortal ?? "").trim() !== protocoloJaConferido) {
        const conf = await conferirPosManuais(db, pedido.id, protocoloPortal);
        if (!conf.ok) return recusarSemConferencia(result, pedido.id, protocoloPortal, conf.motivo);
        if (conf.pos.length > 0) return recusarPorPoManual(result, pedido.id, String(protocoloPortal), conf.pos);
      }
    }

    // Preço exato (spec 2026-10-05): com o pedido inteiro decomposto pelo portal e coerente, nValUnit sem IPI +
    // nValorIpi; senão nValUnit = preco_unitario como sempre, para todos os itens. A regra mora em ./produto-po.ts.
    const { produtos: produtos_incluir, decomposicao } = montarProdutosIncluir(items as ItemRow[]);
    if (decomposicao === "parcial" || decomposicao === "incoerente") {
      console.warn(`[disparar-pedidos] Pedido ${pedido.id}: decomposição do portal ${decomposicao} — o PO sai com o preco_unitario de todos os itens, sem nValorIpi`);
    }

    // Condição de pagamento (do pedido sugerido)
    // OBS: no Omie o campo é cCodParc (string3). Código "000" = "À Vista".
    const condRaw = pedido.condicao_pagamento_codigo;
    if (condRaw === null || condRaw === undefined || String(condRaw).trim() === "") {
      throw new Error(
        `Pedido sem condição de pagamento. Selecione uma condição antes de disparar.`,
      );
    }
    // D-1 (pontos cegos Onda 2, 2026-11-07): pedido do app que foi ao portal Sayerlack leva a condição REAL que o portal
    // aplicou (a edge de envio grava antes do sucesso_portal). Se ela não resolveu, o pedido segue no padrão do motor
    // ("000 À Vista", nunca confirmado) — e PO à vista sem prova é fabricar condição: recusa (Codex P1). O pedido JÁ está
    // no portal; o caminho é escolher a condição no pedido (vira manual_humano) e disparar de novo, nunca reenviar.
    if (protocoloPortal && pedido.condicao_origem === "default_a_vista") {
      throw new Error(
        `Condição de pagamento do portal não resolvida (o portal mostrou "${pedido.condicao_portal_lida ?? "nada legível"}"). ` +
          `O pedido JÁ está no portal Sayerlack com o protocolo ${protocoloPortal} — não reenvie: escolha a condição de ` +
          `pagamento no pedido e dispare de novo.`,
      );
    }
    // Normaliza para string de até 3 chars, mantendo zeros à esquerda (ex: "000")
    const cCodParc = String(condRaw).trim().slice(0, 3);
    const nQtdeParc = Math.max(1, Number(pedido.num_parcelas ?? 1) || 1);

    // PR4: para Sayerlack/OBEN, usa a data de entrega confirmada pelo portal
    // + 2 dias ÚTEIS como dDtPrevisao do Omie (pula sábado/domingo). Cai no
    // fallback de lead time logístico se não capturamos a data do portal
    // (ex.: caminho PR1.5 do recorder fallback, ou pedidos antigos antes da
    // coluna existir). O fallback conta a partir de HOJE em SP (`./previsao.ts`).
    // Calendário de operação (spec 2026-11-18): os dias úteis são os do FORNECEDOR (feriado nacional,
    // recesso) e a data em que NÓS recebemos (1º dia aberto da empresa ≥ promessa) vai para
    // `data_recebimento_prevista` no MESMO update do desfecho (f). RPC com erro → o helper volta INTEIRO ao
    // legado (`dataPrevisaoOmie`, colunas null) — o calendário nunca impede a compra.
    const previsao = await previsaoComCalendario({
      portalDataEntrega: pedido.portal_data_entrega,
      ltDias,
      agora: new Date(),
      somarFornecedor: async (de, n) => {
        const { data, error } = await db.rpc("calendario_somar_dias_uteis_fornecedor", {
          p_empresa: pedido.empresa,
          p_fornecedor: pedido.fornecedor_nome,
          p_de: de,
          p_n: n,
        });
        if (error) throw new Error(`calendario_somar_dias_uteis_fornecedor: ${mensagemDeErro(error) ?? "sem mensagem"}`);
        return typeof data === "string" ? data : null;
      },
      proximoRecebimento: async (d) => {
        const { data, error } = await db.rpc("calendario_proximo_dia_recebimento", {
          p_empresa: pedido.empresa,
          p_data: d,
        });
        if (error) throw new Error(`calendario_proximo_dia_recebimento: ${mensagemDeErro(error) ?? "sem mensagem"}`);
        return typeof data === "string" ? data : null;
      },
    });
    const dDtPrevisao = previsao.dDtPrevisao;

    const cabecalho_incluir: Record<string, unknown> = {
      cCodIntPed: `AFI-${pedido.id}`,
      dDtPrevisao,
      nCodFor: Number(fornecedor.codigo),
      // cNumPedido (Nº do Pedido do Fornecedor) deixado em branco — preenchido pelo
      // fornecedor quando confirmar. Para Sayerlack, usamos o protocolo do portal
      // como cContrato (Nº do Contrato); para os demais, número interno AFI...
      cContrato: cContratoFinal,
      cCodParc,
      nQtdeParc,
      cObs: montarObservacaoPo(
        `Pedido gerado automaticamente pelo Afiação em ${new Date().toISOString()}${
          modo === "dry_run" ? " [DRY-RUN]" : ""
        }`,
        transportadoraPortal,
      ),
      cObsInt: modo === "dry_run" ? "DRY-RUN Afiação" : "Disparo Afiação",
    };

    // Auto-aprovação no Omie: cEmailAprovador faz o PC entrar JÁ na etapa "aprovado" do kanban
    // do Omie (em nome do aprovador), sem o clique manual de "Aprovar Pedido" lá dentro. Doc Omie:
    // preenchido → "o pedido de compra será atribuído a etapa de aprovação com o status de aprovado".
    // Vale p/ qualquer fornecedor. Sem env var → campo omitido, pedido entra pendente (como hoje).
    const emailAprovador = getEmailAprovador(pedido.empresa);
    if (emailAprovador) {
      cabecalho_incluir.cEmailAprovador = emailAprovador;
    }

    const param = { cabecalho_incluir, produtos_incluir };

    // Última conferência da recompra, ANTES do claim: barrado aqui, não sobra pendência aberta para ninguém conciliar.
    const recompradoAntesDoOmie = await barrarRecomprado(db, pedido, modo, result);
    if (recompradoAntesDoOmie) return recompradoAntesDoOmie;

    // e.0 REIVINDICA o disparo (Cenário B). Daqui para frente a linha recusa cancelamento até o
    // desfecho registrado. Se o claim falhar, NADA vai ao Omie — é o único ponto do fluxo em que
    // ainda dá para desistir de graça, porque a chamada abaixo cria compra REAL (inclusive em
    // dry_run, que só troca cObs/cObsInt e grava `disparado_simulado`).
    const claim = await reivindicarDisparo(db, pedido.id, origemRun);
    pendenteDesde = claim.desde;
    if (!claim.claimed) {
      if ((claim.bloqueio === "cancelado_no_portal" || claim.bloqueio === "alterado_no_portal") && claim.pendente_desde) {
        console.warn(`[disparar-pedidos] Pedido ${pedido.id}: ${claim.motivo} — pendência aberta: conciliação SÓ por consulta.`);
        return await conciliarCanceladoNoPortalPorConsulta(
          db, pedido.id, modo, creds, result, overrideTag, claim.pendente_desde, claim.bloqueio,
        );
      }
      console.warn(
        `[disparar-pedidos] Pedido ${pedido.id}: NÃO disparado — ${claim.motivo}. Nenhuma chamada ao Omie foi feita.`,
      );
      result.status_final = "nao_disparado";
      result.erro = claim.motivo;
      return result;
    }
    if (claim.desde && Date.now() - Date.parse(claim.desde) > 60_000) {
      // Pendência retomada: a marca é de uma tentativa anterior que não chegou ao desfecho. Pode
      // existir PO no Omie sem registro local — seguimos (o `cCodIntPed` estável faz o Omie recusar
      // duplicata e caímos na reconciliação), mas o log tem de dizer que este não é o 1º claim.
      console.warn(
        `[disparar-pedidos] Pedido ${pedido.id}: RETOMANDO pendência de disparo aberta em ${claim.desde} — a tentativa anterior não chegou ao desfecho.`,
      );
    }

    // e. Chama Omie (método correto conforme doc: IncluirPedCompra)
    // ⚠️ O marco vem ANTES da chamada e do relógio do BANCO — é o que torna a supressão do card
    // dedutível ("o PO não existia antes deste instante"). Ler depois, ou do relógio da edge, é o
    // defeito que a migration 20260814022626 corrige. Ver lerMarcoPreOmie().
    const marcoPreOmie = await lerMarcoPreOmie(db, pedido.id);
    const resp = await chamadaOmie(
      OMIE_PEDIDO_COMPRA_URL,
      "IncluirPedCompra",
      param,
      creds,
    );

    const omieId = String(
      resp?.nCodPed ?? resp?.codigo_pedido ?? resp?.cCodIntPed ?? "",
    );
    const omieNumero = String(resp?.cNumero ?? resp?.numero_pedido ?? numeroPedido);

    // f. Update pedido
    const novoStatus = modo === "dry_run" ? "disparado_simulado" : "disparado";
    const desfecho = await persistirDesfechoDoOmie(
      db,
      pedido.id,
      {
        omie_pedido_compra_id: omieId,
        omie_pedido_compra_numero: omieNumero,
        omie_registrado_em: new Date().toISOString(),
        // Só AQUI o marco é persistido: o Omie confirmou a criação, então o instante lido antes da
        // chamada é comprovadamente anterior ao nascimento deste PO. `null` (RPC indisponível) deixa a
        // coluna intacta — o trigger usa GREATEST, que ignora NULL.
        omie_po_inexistente_antes_de: marcoPreOmie,
        horario_disparo_real: new Date().toISOString(),
        // Calendário de operação: recebimento ajustado do nosso lado (o dDtPrevisao do Omie é a promessa).
        // No legado (calendário indisponível) as duas chaves NÃO entram — ficam NULL, nunca "sem ajuste" — e
        // um bundle publicado antes da migration 20261119100000 não manda coluna desconhecida ao PostgREST
        // (que recusaria o update e deixaria o PO `disparado_sem_registro`). Testado em previsao_test.ts.
        ...colunasRecebimentoCalendario(previsao),
        canal_usado: result.canal,
        resposta_canal: {
          ...overrideTag,
          modo,
          omie_resposta: resp,
          fornecedor_notificado: modo === "producao",
          fornecedor_omie: fornecedor,
          portal_protocolo: protocoloPortal,
          cContrato_usado: cContratoFinal,
        },
        status: novoStatus,
        atualizado_em: new Date().toISOString(),
      },
      omieId,
    );

    // Os identificadores vão para o resultado MESMO se a gravação falhar: o PO existe no Omie e
    // essa é a única cópia que sobra dele (o `sync_reprocess_log` do fim do run é append-only).
    result.omie_id = omieId;
    result.omie_numero = omieNumero;
    if (!desfecho.persistido) {
      // NÃO afirmamos "disparado": a compra existe no Omie e o banco não a registrou. Também não
      // lançamos — o `catch` gravaria `falha_envio` por cima de uma compra real. A pendência de
      // disparo (`disparo_claim_em`) FICA, que é o que torna esta linha achável depois.
      console.error(
        `[disparar-pedidos] Pedido ${pedido.id}: PO ${omieId} criado no Omie mas NÃO registrado no banco (${desfecho.detalhe}) — pendência de disparo mantida para conciliação.`,
      );
      result.status_final = "disparado_sem_registro";
      result.erro = `PO ${omieId} existe no Omie e não foi gravado: ${desfecho.detalhe}`;
      return result;
    }
    result.status_final = novoStatus;
    return result;
  } catch (e) {
    const msg = e instanceof Error ? e.message : String(e);
    // Idempotência Omie: cCodIntPed=AFI-<id> é estável; o Omie REJEITA duplicado
    // ("já cadastrado"). Isso significa que o PV pode JÁ existir (corrida disparo×cron
    // ou retry pós-crash) → reconciliar, NÃO falhar. Só em produção (dry_run não cria
    // PV persistente que queiramos reconciliar como disparado real).
    // Sem pendência reivindicada NESTE run o Omie nem foi chamado: "já cadastrado" veio de outro erro (ex.: descrição de item), e
    // reconciliar gravaria sem condição por cima de quem registrou.
    if (modo === "producao" && pendenteDesde !== null && isOmiePedidoJaCadastrado(msg)) {
      let existente: { id: string; numero: string } | null = null;
      let consultaErro: string | null = null;
      try {
        const consulta = await chamadaOmie(
          OMIE_PEDIDO_COMPRA_URL,
          "ConsultarPedCompra",
          { cCodIntPed: `AFI-${pedido.id}` },
          creds,
        );
        existente = extrairPedidoOmie(consulta);
      } catch (e2) {
        consultaErro = e2 instanceof Error ? e2.message : String(e2);
      }
      // SALVAGUARDA: só reconcilia como 'disparado' se ConsultarPedCompra CONFIRMAR
      // que o PV existe. Consulta vazia (false-positive do matcher) ou erro → NÃO
      // marcar disparado; cair em falha_envio re-tentável. Nunca marca um disparo
      // falho como sucesso.
      if (existente) {
        const desfechoRec = await persistirDesfechoDoOmie(
          db,
          pedido.id,
          {
            omie_pedido_compra_id: existente.id,
            omie_pedido_compra_numero: existente.numero,
            omie_registrado_em: new Date().toISOString(),
            // ⚠️ `omie_po_inexistente_antes_de` NÃO é carimbado aqui, e isso é desenho. O Omie acabou de
            // recusar por "já cadastrado": este PO nasceu ANTES desta chamada, numa tentativa anterior.
            // Um marco lido agora seria POSTERIOR ao nascimento — limite inferior INVÁLIDO, e gravá-lo
            // suprimiria o card para um PO que o run pode legitimamente ter deixado de ver. Sem marco a
            // coluna fica NULL e o pedido segue candidato (fail-closed). Ver migration 20260814022626.
            status: "disparado",
            resposta_canal: {
              ...overrideTag,
              reconciliado: true,
              motivo: "ja_cadastrado_omie",
              erro_original: msg,
              ts: new Date().toISOString(),
            },
            atualizado_em: new Date().toISOString(),
          },
          existente.id,
          // Quem criou o PO pode já ter registrado e avisado o fornecedor: gravar por cima apagaria essa prova.
          pendenteDesde,
        );
        result.omie_id = existente.id;
        result.omie_numero = existente.numero;
        result.reconciliado = true;
        if (!desfechoRec.persistido) {
          console.error(
            `[disparar-pedidos] Pedido ${pedido.id}: PO ${existente.id} confirmado no Omie mas NÃO registrado no banco (${desfechoRec.detalhe}) — pendência de disparo mantida para conciliação.`,
          );
          result.status_final = "disparado_sem_registro";
          result.erro = `PO ${existente.id} existe no Omie e não foi gravado: ${desfechoRec.detalhe}`;
          return result;
        }
        console.warn(
          `[disparar-pedidos] Pedido ${pedido.id}: confirmado no Omie (cCodIntPed) → reconciliado como disparado (id=${existente.id})`,
        );
        result.status_final = "disparado";
        return result;
      }
      console.warn(
        `[disparar-pedidos] Pedido ${pedido.id}: "já cadastrado" NÃO confirmado (consulta ${consultaErro ? "falhou: " + consultaErro : "vazia"}) → falha_envio re-tentável`,
      );
    }
    console.error(`[disparar-pedidos] Falha pedido ${pedido.id}:`, msg);
    // ⚠️ DUAS coisas que este UPDATE deliberadamente NÃO faz, e as duas vêm de contraexemplos do
    // parecer Codex desta fatia:
    //
    // 1. Ele NÃO limpa `disparo_claim_em`. Falha nunca encerra a pendência. Se a chamada ao Omie
    //    falhou de modo ambíguo (timeout, resposta perdida, duplicata não confirmada), a compra
    //    pode existir — liberar aqui deixaria o cancelamento ser aceito sobre um PO real. E com
    //    dois runs concorrentes, o `catch` de um limparia a marca do OUTRO, que ainda pode comprar.
    //    Quem limpa é só o desfecho REGISTRADO (`persistirDesfechoDoOmie`).
    // 2. Ele NÃO grava incondicionalmente: a allowlist `.in("status", STATUS_DISPARAVEIS)` impede
    //    `cancelado_humano → falha_envio` quando o cancelamento venceu ANTES do claim (a falha, aí,
    //    é a de uma tentativa que nem chegou a reivindicar a linha).
    const { data: linhasFalha, error: falhaErr } = await db
      .from("pedido_compra_sugerido")
      .update({
        status: "falha_envio",
        resposta_canal: { ...overrideTag, erro: msg, modo, ts: new Date().toISOString() },
        atualizado_em: new Date().toISOString(),
      })
      .eq("id", pedido.id)
      .in("status", STATUS_DISPARAVEIS)
      .select("id");
    if (falhaErr) {
      console.error(
        `[disparar-pedidos] Pedido ${pedido.id}: não consegui gravar falha_envio (${mensagemDeErro(falhaErr) ?? "sem mensagem"})`,
      );
    } else if ((linhasFalha?.length ?? 0) === 0) {
      console.warn(
        `[disparar-pedidos] Pedido ${pedido.id}: falha_envio NÃO gravada — a linha saiu da allowlist de disparo (cancelada/disparada em paralelo). O estado dela foi preservado.`,
      );
    }
    result.status_final = "falha_envio";
    result.erro = msg;
    return result;
  }
}

async function notificarFornecedor(
  pedido: PedidoRow,
  items: ItemRow[],
  omieNumero: string,
  resendKey: string,
  staffEmail: string,
): Promise<{ enviado: boolean; detalhe: string }> {
  const canal = (pedido.canal_pedido ?? "").toLowerCase();
  const linhas = items
    .map(
      (it) =>
        `${it.sku_codigo_omie} — ${it.sku_descricao ?? ""} — Qtde: ${Math.ceil(Number(it.qtde_final))} — ${
          fmtBRL(it.preco_unitario)
        }/un`,
    )
    .join("\n");
  const subject =
    `[Pedido ${omieNumero}] ${pedido.fornecedor_nome} — ${fmtBRL(pedido.valor_total)}`;

  if (canal === "email" && pedido.email_pedido) {
    const r = await fetch(RESEND_URL, {
      method: "POST",
      headers: {
        "Content-Type": "application/json",
        Authorization: `Bearer ${resendKey}`,
      },
      body: JSON.stringify({
        from: FROM_EMAIL,
        to: [pedido.email_pedido],
        reply_to: staffEmail,
        subject,
        text: `Olá ${pedido.nome_contato ?? ""},\n\nSegue pedido de compra ${omieNumero}:\n\n${linhas}\n\nTotal: ${
          fmtBRL(pedido.valor_total)
        }\n\n${pedido.observacoes_pedido ?? ""}\n\nResponda este email para qualquer dúvida.`,
      }),
    });
    const txt = await r.text();
    return { enviado: r.ok, detalhe: `email→${pedido.email_pedido}: [${r.status}] ${txt.slice(0,150)}` };
  }

  if (canal === "whatsapp" && pedido.whatsapp_pedido) {
    const phone = pedido.whatsapp_pedido.replace(/\D/g, "");
    const msg = encodeURIComponent(
      `Olá ${pedido.nome_contato ?? ""}, segue pedido ${omieNumero}:\n\n${linhas}\n\nTotal: ${
        fmtBRL(pedido.valor_total)
      }`,
    );
    const link = `https://wa.me/${phone}?text=${msg}`;
    const r = await fetch(RESEND_URL, {
      method: "POST",
      headers: {
        "Content-Type": "application/json",
        Authorization: `Bearer ${resendKey}`,
      },
      body: JSON.stringify({
        from: FROM_EMAIL,
        to: [staffEmail],
        subject: `[Disparar WhatsApp] ${pedido.fornecedor_nome} — ${omieNumero}`,
        html:
          `<p>Pedido <strong>${omieNumero}</strong> pronto para envio via WhatsApp.</p>
           <p><a href="${link}" style="background:#25d366;color:#fff;padding:12px 20px;border-radius:6px;text-decoration:none;display:inline-block;">Abrir WhatsApp</a></p>
           <pre style="background:#f3f4f6;padding:12px;border-radius:6px;font-size:12px;white-space:pre-wrap;">${linhas}\n\nTotal: ${
            fmtBRL(pedido.valor_total)
          }</pre>`,
      }),
    });
    const txt = await r.text();
    return {
      enviado: r.ok,
      detalhe: `whatsapp link→staff (${staffEmail}): [${r.status}] ${txt.slice(0,150)}`,
    };
  }

  if (canal === "portal_b2b") {
    // Sayerlack/OBEN é colado no portal pela automação (Browserless) → o e-mail
    // "[Portal B2B] pronto para colar no portal" é ruído enganoso: o pedido JÁ foi
    // enviado (aparece como "✓ Enviado") e o e-mail-resumo do ciclo já confirma o
    // sucesso. Mantemos o aviso só p/ um eventual fornecedor portal_b2b SEM automação.
    // ⚠️ Espelha deveEnviarEmailPortalManual()/isSayerlackOben (a regra é idêntica) —
    // ver src/lib/reposicao/omie-disparo-helpers.ts.
    if (isSayerlackOben(pedido)) {
      return { enviado: false, detalhe: "portal Sayerlack automatizado — e-mail manual suprimido" };
    }
    const r = await fetch(RESEND_URL, {
      method: "POST",
      headers: {
        "Content-Type": "application/json",
        Authorization: `Bearer ${resendKey}`,
      },
      body: JSON.stringify({
        from: FROM_EMAIL,
        to: [staffEmail],
        subject: `[Portal B2B] ${pedido.fornecedor_nome} — ${omieNumero}`,
        html:
          `<p>Pedido <strong>${omieNumero}</strong> pronto para colar no portal B2B do fornecedor <strong>${pedido.fornecedor_nome}</strong>.</p>
           <p>Contato: ${pedido.nome_contato ?? "—"}</p>
           <p>Observações: ${pedido.observacoes_pedido ?? "—"}</p>
           <pre style="background:#f3f4f6;padding:12px;border-radius:6px;font-size:12px;white-space:pre-wrap;">${linhas}\n\nTotal: ${
            fmtBRL(pedido.valor_total)
          }</pre>`,
      }),
    });
    const txt = await r.text();
    return { enviado: r.ok, detalhe: `portal_b2b→staff: [${r.status}] ${txt.slice(0,150)}` };
  }

  return { enviado: false, detalhe: `canal '${canal}' não suportado ou contato ausente` };
}

function buildResumoEmail(
  empresa: string,
  modo: "dry_run" | "producao",
  resultados: ProcessResult[],
  expirados: number,
): { subject: string; html: string } {
  // Allowlist, não `!== "falha_envio"`: com a denylist antiga, `nao_disparado` e
  // `disparado_sem_registro` entravam na contagem de "pedidos disparados" e no valor total do
  // assunto do e-mail — o operador leria compra concluída onde não houve (achado Codex).
  const sucesso = resultados.filter((r) => STATUS_FINAL_SUCESSO.has(r.status_final));
  // `aguardando_portal_sayerlack` fica FORA das duas contagens de propósito: não é compra
  // registrada nem problema — é um estado intermediário legítimo, e contá-lo como falha assustaria
  // o operador todo dia.
  const falhas = resultados.filter((r) => STATUS_FINAL_PROBLEMA.has(r.status_final));
  const valorTotal = sucesso.reduce((s, r) => s + (r.valor || 0), 0);
  const ehDry = modo === "dry_run";

  const subject = ehDry
    ? `[DRY-RUN] ${sucesso.length} pedidos criados no Omie às 10:00`
    : `Pedidos disparados: ${sucesso.length} pedidos, ${fmtBRL(valorTotal)}`;

  const linhas = resultados
    .map((r) => {
      const url = `${APP_URL}/admin/reposicao/pedidos?id=${r.pedido_id}`;
      const omieLink = r.omie_id
        ? `<a href="https://app.omie.com.br/" target="_blank" style="color:#3b82f6;">${r.omie_numero ?? r.omie_id}</a>`
        : "—";
      const statusColor = STATUS_FINAL_PROBLEMA.has(r.status_final)
        ? "#ef4444"
        : ehDry
        ? "#8b5cf6"
        : "#10b981";
      // Pedido que o portal Sayerlack JÁ aceitou: o nº da fábrica aparece mesmo quando o Omie falhou —
      // é o que impede alguém de reenviar ao portal (compra em dobro) para "consertar" a falha.
      const protocolo = r.protocolo_portal
        ? `<div style="font-size:11px;color:#374151;margin-top:2px;">Sayerlack nº ${escapeHtml(r.protocolo_portal)}</div>`
        : "";
      return `
<tr>
  <td style="padding:10px 8px;border-bottom:1px solid #e5e7eb;font-size:13px;">
    <a href="${url}" style="color:#111827;text-decoration:none;font-weight:600;">${r.fornecedor}</a>${protocolo}
  </td>
  <td style="padding:10px 8px;border-bottom:1px solid #e5e7eb;font-size:12px;">${omieLink}</td>
  <td style="padding:10px 8px;border-bottom:1px solid #e5e7eb;font-size:13px;text-align:right;font-weight:600;">${fmtBRL(r.valor)}</td>
  <td style="padding:10px 8px;border-bottom:1px solid #e5e7eb;font-size:11px;color:#6b7280;">${r.canal}</td>
  <td style="padding:10px 8px;border-bottom:1px solid #e5e7eb;font-size:11px;">
    <span style="background:${statusColor};color:#fff;padding:2px 8px;border-radius:4px;">${r.status_final}</span>
    ${r.erro ? `<div style="color:#991b1b;font-size:10px;margin-top:4px;">${r.erro}</div>` : ""}
  </td>
</tr>`;
    })
    .join("");

  const html = `
<!DOCTYPE html><html><body style="font-family:-apple-system,BlinkMacSystemFont,'Segoe UI',Arial,sans-serif;background:#f3f4f6;margin:0;padding:16px;color:#111827;">
<div style="max-width:720px;margin:0 auto;background:#fff;border-radius:12px;padding:24px;">
  ${ehDry ? '<div style="background:#ede9fe;color:#5b21b6;padding:8px 12px;border-radius:6px;font-size:12px;font-weight:600;margin-bottom:16px;">MODO DRY-RUN — pedidos criados no Omie mas fornecedores NÃO notificados</div>' : ''}
  <h1 style="margin:0 0 4px;font-size:20px;">${ehDry ? "Disparo simulado" : "Disparo de pedidos"} — ${empresa}</h1>
  <p style="margin:0 0 20px;color:#6b7280;font-size:13px;">${new Date().toLocaleString("pt-BR", { timeZone: "America/Sao_Paulo" })}</p>

  <table role="presentation" cellpadding="0" cellspacing="0" border="0" style="width:100%;margin-bottom:20px;border-spacing:6px 0;">
    <tr>
      <td style="background:#f3f4f6;padding:12px;border-radius:8px;text-align:center;">
        <div style="font-size:22px;font-weight:700;">${sucesso.length}</div>
        <div style="font-size:10px;color:#6b7280;text-transform:uppercase;">Disparados</div>
      </td>
      <td style="background:${falhas.length > 0 ? '#fee2e2' : '#f3f4f6'};padding:12px;border-radius:8px;text-align:center;">
        <div style="font-size:22px;font-weight:700;color:${falhas.length > 0 ? '#991b1b' : '#111827'};">${falhas.length}</div>
        <div style="font-size:10px;color:#6b7280;text-transform:uppercase;">Falhas</div>
      </td>
      <td style="background:#f3f4f6;padding:12px;border-radius:8px;text-align:center;">
        <div style="font-size:22px;font-weight:700;">${expirados}</div>
        <div style="font-size:10px;color:#6b7280;text-transform:uppercase;">Expirados</div>
      </td>
      <td style="background:#f3f4f6;padding:12px;border-radius:8px;text-align:center;">
        <div style="font-size:14px;font-weight:700;">${fmtBRL(valorTotal)}</div>
        <div style="font-size:10px;color:#6b7280;text-transform:uppercase;">Valor total</div>
      </td>
    </tr>
  </table>

  <table role="presentation" cellpadding="0" cellspacing="0" border="0" style="width:100%;border-collapse:collapse;">
    <thead>
      <tr style="background:#f9fafb;">
        <th style="padding:8px;text-align:left;font-size:11px;text-transform:uppercase;color:#6b7280;border-bottom:2px solid #e5e7eb;">Fornecedor</th>
        <th style="padding:8px;text-align:left;font-size:11px;text-transform:uppercase;color:#6b7280;border-bottom:2px solid #e5e7eb;">Omie</th>
        <th style="padding:8px;text-align:right;font-size:11px;text-transform:uppercase;color:#6b7280;border-bottom:2px solid #e5e7eb;">Valor</th>
        <th style="padding:8px;text-align:left;font-size:11px;text-transform:uppercase;color:#6b7280;border-bottom:2px solid #e5e7eb;">Canal</th>
        <th style="padding:8px;text-align:left;font-size:11px;text-transform:uppercase;color:#6b7280;border-bottom:2px solid #e5e7eb;">Status</th>
      </tr>
    </thead>
    <tbody>${linhas || '<tr><td colspan="5" style="padding:24px;text-align:center;color:#6b7280;">Nenhum pedido aprovado neste ciclo.</td></tr>'}</tbody>
  </table>

  <div style="margin-top:24px;text-align:center;">
    <a href="${APP_URL}/admin/reposicao/pedidos" style="display:inline-block;background:#111827;color:#fff;padding:12px 28px;border-radius:8px;text-decoration:none;font-size:14px;font-weight:600;">Ver todos no app</a>
  </div>

  ${expirados > 0 ? `<p style="margin-top:20px;font-size:11px;color:#9ca3af;text-align:center;">${expirados} pedido(s) de OPORTUNIDADE não aprovado(s) até as 10:00 foram marcados como expirado_sem_aprovacao. Pedidos normais pendentes seguem vivos (o ciclo intra-day os atualiza ao longo do dia).</p>` : ""}
</div>
</body></html>`;

  return { subject, html };
}

// Override do gate de mínimo de faturamento = decisão HUMANA privilegiada (money-path).
// Exige token de USUÁRIO que seja master (user_roles) OU gestor comercial (commercial_roles
// ∈ gerencial/estrategico/super_admin) — o gate é reforçado no SERVIDOR, não só na UI: a tela
// de pedidos é RequireStaff (employee|master), então um employee a enxerga e poderia chamar o
// edge direto. Cron/service_role NÃO overridam (o motor/cron nunca manda a flag; o service_role
// é barrado por garantia — override é ato humano).
const GESTOR_COMERCIAL_ROLES = new Set(["gerencial", "estrategico", "super_admin"]);
// Retorna o user.id do autorizador (string) quando o caller PODE overridar (master OU gestor
// comercial), ou null caso contrário. O id vai pra auditoria (override_minimo_por) — registrar
// QUEM bypassou o mínimo de faturamento, não só QUE houve bypass.
async function callerPodeIgnorarMinimo(req: Request): Promise<string | null> {
  const SUPA_URL = Deno.env.get("SUPABASE_URL")!;
  const SVC_KEY = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
  const authHeader = req.headers.get("Authorization");
  if (!authHeader?.startsWith("Bearer ")) return null;
  const token = authHeader.slice(7);
  if (token === SVC_KEY) return null; // service_role não é humano → sem override
  try {
    const userRes = await fetch(`${SUPA_URL}/auth/v1/user`, {
      headers: { Authorization: authHeader, apikey: SVC_KEY },
    });
    if (!userRes.ok) return null;
    const user = await userRes.json();
    const userId = typeof user?.id === "string" ? user.id : null;
    if (!userId) return null;
    const svcHeaders = { apikey: SVC_KEY, Authorization: `Bearer ${SVC_KEY}` };
    const roleRes = await fetch(
      `${SUPA_URL}/rest/v1/user_roles?user_id=eq.${userId}&select=role`,
      { headers: svcHeaders },
    );
    if (roleRes.ok) {
      const roles = (await roleRes.json()) as Array<{ role: string }>;
      if (roles.some((r) => r.role === "master")) return userId;
    }
    const crRes = await fetch(
      `${SUPA_URL}/rest/v1/commercial_roles?user_id=eq.${userId}&select=commercial_role`,
      { headers: svcHeaders },
    );
    if (crRes.ok) {
      const crs = (await crRes.json()) as Array<{ commercial_role: string }>;
      if (crs.some((c) => GESTOR_COMERCIAL_ROLES.has(c.commercial_role))) return userId;
    }
    return null;
  } catch { return null; }
}

/** Corpo aceito no POST. `probe` é tratado antes de tudo (ver versao.ts), os demais são o disparo. */
type CorpoDisparo = {
  empresa?: string;
  data_ciclo?: string;
  pedido_id?: number | string | null;
  ignorar_minimo?: boolean;
  so_consulta?: boolean;
};

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") {
    return new Response("ok", { headers: corsHeaders });
  }

  const auth = await authorizeCronOrStaff(req);
  if (!auth.ok) {
    return new Response(JSON.stringify({ error: "Unauthorized" }), {
      status: 401,
      headers: { ...corsHeaders, "Content-Type": "application/json" },
    });
  }

  // ⚠️ SONDA DE VERSÃO — o ÚNICO caminho desta edge SEM efeito colateral, e por isso ele vem
  // ANTES de tudo: antes do createClient, de qualquer query e de qualquer chamada ao Omie.
  // `dry_run` NÃO serve de sonda (cria PO real no Omie), e nem o caminho "zero aprovados" serve
  // (expira oportunidades + grava sync_reprocess_log). Sem isto, "está no ar?" só se responde
  // esperando um pedido ser disparado de verdade. Ver versao.ts.
  // Corpo lido UMA vez (req.json() não pode ser chamado duas) e reaproveitado pelo fluxo real.
  const corpoBruto: unknown = req.method === "POST"
    ? await req.json().catch(() => ({}))
    : {};
  const decisaoSonda = classificarSonda(corpoBruto);
  if (decisaoSonda.tipo === "sonda") {
    return new Response(JSON.stringify(respostaSonda(VERSAO)), {
      status: 200,
      headers: { ...corsHeaders, "Content-Type": "application/json" },
    });
  }
  if (decisaoSonda.tipo === "ambiguo") {
    // Recusa explícita em vez de disparar por omissão: quem mandou `probe` QUIS sondar e errou a
    // grafia — seguir para o fluxo real criaria pedido de compra no ERP (sync.md §"o default de um
    // classificador cai no lado CARO").
    return new Response(
      JSON.stringify({
        ok: false,
        versao: VERSAO,
        error: erroSondaAmbigua(decisaoSonda.valor, EFEITO),
      }),
      { status: 400, headers: { ...corsHeaders, "Content-Type": "application/json" } },
    );
  }
  // Compras e recálculo são do MASTER (scanner lote 8): cron e service_role seguem, employee para aqui.
  const recusaMaster = await recusarHumanoNaoMaster(req, auth, "disparar pedido de compra");
  if (recusaMaster) return recusaMaster;

  const supabaseUrl = Deno.env.get("SUPABASE_URL")!;
  const serviceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
  const resendKey = Deno.env.get("RESEND_API_KEY");
  const db = createClient(supabaseUrl, serviceKey);
  const startedAt = Date.now();
  const windowStart = new Date().toISOString();

  let empresa = "OBEN";
  let dataCiclo = hojeSP(); // sem data_ciclo no corpo, HOJE em SP (o modo lote, sem pedido_id, é o cron das 13:00 UTC)
  let pedidoId: number | null = null;
  let ignorarMinimo = false;
  let soConsulta = false; // "Conferir no Omie": nunca chega ao IncluirPedCompra

  try {
    if (req.method === "POST") {
      // Já parseado acima (para a sonda) — req.json() só pode ser consumido uma vez.
      // Normaliza corpo não-objeto (null/array/escalar) para {} e preserva o comportamento antigo.
      const body: CorpoDisparo =
        typeof corpoBruto === "object" && corpoBruto !== null && !Array.isArray(corpoBruto)
          ? corpoBruto as CorpoDisparo
          : {};
      if (body.empresa) empresa = body.empresa;
      if (body.data_ciclo) dataCiclo = body.data_ciclo;
      if (body.pedido_id != null) {
        const parsedPedidoId = Number(body.pedido_id);
        if (Number.isFinite(parsedPedidoId)) pedidoId = parsedPedidoId;
      }
      if (body.ignorar_minimo === true) ignorarMinimo = true;
      if (body.so_consulta === true) soConsulta = true;
    }

    // Sem pedido, `so_consulta` cairia no LOTE e dispararia o dia inteiro.
    if (soConsulta && !(pedidoId !== null && pedidoId > 0)) {
      return new Response(JSON.stringify({ error: "so_consulta exige pedido_id." }), {
        status: 400,
        headers: { ...corsHeaders, "Content-Type": "application/json" },
      });
    }

    // Override do gate de mínimo de faturamento: SÓ vale no disparo individual (pedido_id POSITIVO
    // de um pedido real) E por gestor/master. Nunca no corte em lote/cron nem pro motor de retry
    // (sayerlack-retry-orfaos manda só {empresa, pedido_id}, sem a flag → ignorarMinimoEfetivo
    // fica false). ⚠️ overridePermitidoNoModo exige pedido_id>0: pedido_id=0 cai no LOTE pelo
    // ternário da query (`pedidoId ?`) — sem essa checagem, {pedido_id:0, ignorar_minimo:true}
    // viraria override no lote inteiro (Codex P1). Pedido a mais: barrar service_role/cron
    // (callerPodeIgnorarMinimo exige token de USER gestor/master).
    let ignorarMinimoEfetivo = false;
    let overrideMinimoPor: string | null = null; // user.id do autorizador (auditoria)
    if (ignorarMinimo) {
      if (!overridePermitidoNoModo(pedidoId)) {
        console.warn("[disparar-pedidos] ignorar_minimo IGNORADO: só vale no disparo individual (sem pedido_id positivo = modo lote/cron)");
      } else {
        const autorizadorId = await callerPodeIgnorarMinimo(req);
        if (!autorizadorId) {
          console.warn(`[disparar-pedidos] ignorar_minimo NEGADO p/ pedido=${pedidoId}: caller não é gestor comercial/master`);
          return new Response(
            JSON.stringify({ error: "Override do mínimo de faturamento requer gestor comercial ou master." }),
            { status: 403, headers: { ...corsHeaders, "Content-Type": "application/json" } },
          );
        }
        ignorarMinimoEfetivo = true;
        overrideMinimoPor = autorizadorId;
        console.warn(`[disparar-pedidos] OVERRIDE de mínimo de faturamento AUTORIZADO p/ pedido=${pedidoId} por user=${autorizadorId}`);
      }
    }

    console.log(`[disparar-pedidos] Início ${empresa} ${dataCiclo}${pedidoId ? ` pedido=${pedidoId}` : ""}${ignorarMinimoEfetivo ? " [OVERRIDE-MIN]" : ""}`);

    // 1. Config (modo + email)
    const { data: cfg, error: cfgErr } = await db
      .from("empresa_configuracao_custos")
      .select("modo_disparo_pedidos, email_notificacoes")
      .eq("empresa", empresa)
      .maybeSingle();
    if (cfgErr) throw new Error(`Config: ${cfgErr.message}`);
    const modo: "dry_run" | "producao" =
      (cfg?.modo_disparo_pedidos === "producao") ? "producao" : "dry_run";
    const staffEmail = cfg?.email_notificacoes ?? "";
    console.log(`[disparar-pedidos] modo=${modo} staffEmail=${staffEmail ? "configurado" : "vazio"}`);

    // 2. Pedidos aprovados (com dados do fornecedor)
    let aprovadosQuery = db
      .from("pedido_compra_sugerido")
      .select("id, empresa, fornecedor_nome, grupo_codigo, data_ciclo, valor_total, num_skus, status, condicao_pagamento_codigo, condicao_pagamento_descricao, condicao_origem, condicao_portal_lida, num_parcelas, portal_data_entrega, split_parent_id, split_lote, split_total, portal_protocolo, status_envio_portal")
      .eq("empresa", empresa);

    aprovadosQuery = pedidoId
      ? aprovadosQuery.eq("id", pedidoId).in("status", ["aprovado_aguardando_disparo", "falha_envio"])
      : aprovadosQuery.eq("data_ciclo", dataCiclo).eq("status", "aprovado_aguardando_disparo");

    const { data: aprovadosRaw, error: aprErr } = await aprovadosQuery;
    if (aprErr) throw new Error(`Aprovados: ${aprErr.message}`);
    let aprovados = (aprovadosRaw ?? []) as PedidoRow[];
    if (pedidoId && aprovados[0]?.data_ciclo) dataCiclo = aprovados[0].data_ciclo;

    // [BACKLOG-AUTO-V2] A auto-aprovação Sayerlack v2 (sem janela de horário) aprova à tarde,
    // depois do corte do dia → o pedido fica com data_ciclo=hoje e o corte de AMANHÃ procura
    // data_ciclo=amanhã (.eq acima) → órfão. 2ª query (Codex consult 2026-06-15, opção A) traz o
    // backlog SÓ de auto-aprovados, com guards apertados, e concatena dedupado. Não altera o
    // comportamento dos pedidos humanos (seguem só pelo lote do dia). Só no modo lote.
    if (!pedidoId) {
      const cutoff72h = new Date(Date.now() - 72 * 3600 * 1000).toISOString();
      const { data: backlogRaw, error: backErr } = await db
        .from("pedido_compra_sugerido")
        .select("id, empresa, fornecedor_nome, grupo_codigo, data_ciclo, valor_total, num_skus, status, condicao_pagamento_codigo, condicao_pagamento_descricao, condicao_origem, condicao_portal_lida, num_parcelas, portal_data_entrega, split_parent_id, split_lote, split_total, portal_protocolo, status_envio_portal")
        .eq("empresa", empresa)
        .eq("status", "aprovado_aguardando_disparo")
        .lt("data_ciclo", dataCiclo)            // < hoje (não <=): o lote do dia já foi pego acima
        .gte("aprovado_em", cutoff72h)          // 72h cobre fim de semana / falha de cron/deploy
        .like("aprovado_por", "auto:sayerlack%") // só a automação Sayerlack; humano segue pelo lote
        .eq("status_envio_portal", "nao_aplicavel") // Codex P2.1: SÓ órfão que NUNCA tocou o portal.
        .is("cancelado_em", null);                  // erro_nao_retentavel etc. têm o retry-órfãos
        // próprio — sem o filtro, o pré-claim rebaixaria 'erro_nao_retentavel'→'pendente' (retry
        // indevido de estado terminal). status_envio_portal nunca é NULL (default 'nao_aplicavel').
      if (backErr) throw new Error(`Backlog auto: ${backErr.message}`);
      const seen = new Set(aprovados.map((p) => p.id));
      for (const p of (backlogRaw ?? []) as PedidoRow[]) {
        if (!seen.has(p.id)) { aprovados.push(p); seen.add(p.id); }
      }
    }

    // Enrich com dados do fornecedor
    for (const p of aprovados) {
      const { data: fh } = await db
        .from("fornecedor_habilitado_reposicao")
        .select("canal_pedido, email_pedido, whatsapp_pedido, observacoes_pedido, nome_contato")
        .eq("empresa", p.empresa)
        .eq("fornecedor_nome", p.fornecedor_nome)
        .maybeSingle();
      if (fh) Object.assign(p, fh);
    }

    // [GATE-MIN-FATURAMENTO] barra pedido Sayerlack abaixo do mínimo de faturamento (R$3k)
    // ANTES do split e de qualquer envio. Pré-split de propósito: (a) pai ≥ régua vira filhos
    // menores que NÃO podem ser barrados (split_parent_id isenta no re-disparo individual);
    // (b) pedido < régua com >4 itens não escapa via filhos. Cobre todos os caminhos de
    // disparo (corte em lote, aprovar-e-disparar, re-disparo individual, motor de retry).
    // Recusa DEFINITIVA do portal (#3169) sai ANTES do gate de mínimo e da janela do portal — o
    // gate a converteria em falha_envio (tirando-a do encerramento automático) e a janela a
    // esconderia como "portal fechado". Sem write. A checagem em iniciarEnvioPortalSayerlack fica
    // como 2ª camada (run que relê a linha), e a RPC de pré-claim como 3ª.
    const barradosRecusa: ProcessResult[] = [];
    {
      const seguem: PedidoRow[] = [];
      for (const p of aprovados) {
        // `so_consulta` passa: o laço da recompra, logo abaixo, só consulta e nunca deixa seguir.
        if (!soConsulta && isSayerlackOben(p) && ehRecusaDefinitivaPortal(p.status_envio_portal)) {
          console.warn(`[disparar-pedidos] Pedido ${p.id}: recusa definitiva do portal — NÃO reenviado`);
          barradosRecusa.push({
            pedido_id: p.id,
            fornecedor: p.fornecedor_nome,
            status_final: "portal_recusa_definitiva",
            valor: p.valor_total,
            canal: "portal_sayerlack",
            aviso: mensagemRecusaDefinitiva(null),
          });
        } else {
          seguem.push(p);
        }
      }
      aprovados = seguem;
    }

    // Reenvio de falha_envio cujos itens já estão em pedido mais novo = compra em dobro (o motor não conta
    // falha_envio como a caminho). ANTES do mínimo, que regravaria a linha, do split e do portal. Sem write.
    const barradosRecompra: ProcessResult[] = [];
    {
      const seguem: PedidoRow[] = [];
      const seguir = (p: PedidoRow) => {
        if (!soConsulta) return seguem.push(p);
        barradosRecompra.push({
          pedido_id: p.id, fornecedor: p.fornecedor_nome, status_final: "consulta_sem_recompra", valor: p.valor_total,
          canal: p.canal_pedido ?? "—", aviso: "Só consulta: os itens não estão mais em outro pedido. Nada foi consultado nem enviado.",
        });
      };
      for (const p of aprovados) {
        if (p.status !== "falha_envio") {
          seguir(p);
          continue;
        }
        const barrado = await barrarRecomprado(db, p, modo, soConsulta ? { so_consulta: true } : {});
        if (barrado) barradosRecompra.push(barrado);
        else {
          const conferido = soConsulta ? await conferirSemDesfecho(db, p, modo) : null;
          if (conferido) barradosRecompra.push(conferido);
          else seguir(p);
        }
      }
      aprovados = seguem;
    }

    const barradosGate: ProcessResult[] = [];
    {
      const { data: gateCfgRows, error: gateCfgErr } = await db
        .from("company_config")
        .select("key, value")
        .in("key", [
          "reposicao_alerta_pedido_valor_minimo",
          "reposicao_alerta_pedido_fornecedor_ilike",
        ]);
      // Fail-CLOSED em erro de LEITURA (Codex P1.3): erro de rede/RLS aqui não pode virar
      // "config ausente" (que desliga o gate e deixa pedido <R$3k disparar). Aborta o run
      // inteiro ANTES de qualquer envio — o retry/cron seguinte tenta de novo. Config
      // genuinamente ausente (query ok, 0 linhas) continua = gate desligado, por design.
      if (gateCfgErr) {
        throw new Error(`Config do gate de mínimo de faturamento: ${gateCfgErr.message}`);
      }
      const cfgMap = new Map((gateCfgRows ?? []).map((r) => [r.key, r.value]));
      const gateCfg: GateConfig = {
        valorMinimo: Number(cfgMap.get("reposicao_alerta_pedido_valor_minimo") ?? NaN),
        fornecedorPattern: cfgMap.get("reposicao_alerta_pedido_fornecedor_ilike") ?? null,
      };

      const liberados: PedidoRow[] = [];
      for (const p of aprovados) {
        const gate = deveBloquearPorMinimoFaturamento(p, gateCfg, { ignorarMinimo: ignorarMinimoEfetivo });
        if (!gate.bloquear) {
          if (gate.overridden) {
            // O gate IA barrar e o override liberou — marca p/ auditoria (resposta_canal +
            // ProcessResult), incl. QUEM autorizou. NÃO escreve falha_envio; segue pro disparo.
            p.override_minimo = true;
            p.override_minimo_por = overrideMinimoPor;
            console.warn(`[disparar-pedidos] OVERRIDE mínimo de faturamento APLICADO em #${p.id} (${p.fornecedor_nome}, R$ ${p.valor_total}) por user=${overrideMinimoPor}`);
          }
          liberados.push(p);
          continue;
        }
        console.warn(`[disparar-pedidos] GATE mínimo de faturamento barrou #${p.id} (${p.fornecedor_nome}, R$ ${p.valor_total}): ${gate.motivo}`);
        if (modo === "producao") {
          // `.in("status", …)`: sem a allowlist este UPDATE gravava incondicionalmente e podia
          // levar `cancelado_humano → falha_envio` (achado Codex) — reabrindo a linha para um
          // claim posterior e apagando o cancelamento da tela. O gate roda ANTES do claim, então
          // a corrida com o cancelamento é real aqui.
          const { data: gateLinhas, error: gateErr } = await db
            .from("pedido_compra_sugerido")
            .update({
              status: "falha_envio",
              resposta_canal: { erro: gate.motivo, modo, ts: new Date().toISOString(), gate: "minimo_faturamento" },
              atualizado_em: new Date().toISOString(),
            })
            .eq("id", p.id)
            .in("status", STATUS_DISPARAVEIS)
            .select("id");
          if (gateErr) console.error(`[disparar-pedidos] gate update erro #${p.id}: ${gateErr.message}`);
          else if ((gateLinhas?.length ?? 0) === 0) {
            console.warn(`[disparar-pedidos] gate #${p.id}: falha_envio NÃO gravada — a linha saiu da allowlist de disparo (cancelada em paralelo).`);
          }
        }
        barradosGate.push({
          pedido_id: p.id,
          fornecedor: p.fornecedor_nome,
          status_final: "falha_envio",
          valor: p.valor_total,
          canal: modo === "dry_run" ? "DRY_RUN_OMIE_APENAS" : (p.canal_pedido ?? "—"),
          erro: gate.motivo,
          gate_minimo: true,
        });
      }
      aprovados = liberados;
    }

    // Portal Sayerlack fora do ar (sáb 12h → seg 6h): barra ANTES do split e de qualquer write — o
    // split transformaria o pai em filhos `nao_aplicavel` que o retry não repega. Só barra quem abriria
    // envio NOVO; protocolo em mãos/conciliação/em voo seguem (o Omie funciona no fim de semana).
    // A checagem dentro de iniciarEnvioPortalSayerlack fica como 2ª camada (run que cruza o meio-dia).
    const barradosJanela: ProcessResult[] = [];
    if (modo === "producao" && portalSayerlackFechado(new Date())) {
      const seguem: PedidoRow[] = [];
      for (const p of aprovados) {
        if (isSayerlackOben(p) && abririaEnvioNovoAoPortal(p.status_envio_portal, p.portal_protocolo)) {
          console.warn(`[disparar-pedidos] Pedido ${p.id}: portal Sayerlack fora do ar — não enviado`);
          barradosJanela.push({
            pedido_id: p.id,
            fornecedor: p.fornecedor_nome,
            status_final: "portal_fechado",
            valor: p.valor_total,
            canal: "portal_sayerlack",
            aviso: MENSAGEM_PORTAL_FECHADO,
          });
        } else {
          seguem.push(p);
        }
      }
      aprovados = seguem;
    }

    // Os outros fornecedores não atendem no fim de semana: nada de PO nem mensagem até segunda. Sem write, como acima; não há
    // reenvio automático deles, então quem dispara de novo é o founder. Vale em qualquer modo: o dry_run também cria PO real.
    if (outrosFornecedoresFechados(new Date())) {
      const seguem: PedidoRow[] = [];
      for (const p of aprovados) {
        if ((p.empresa ?? "").toUpperCase() !== "OBEN" || isSayerlackOben(p)) {
          seguem.push(p);
          continue;
        }
        console.warn(`[disparar-pedidos] Pedido ${p.id}: fim de semana, fornecedor não atende — não enviado`);
        barradosJanela.push({
          pedido_id: p.id,
          fornecedor: p.fornecedor_nome,
          status_final: "fim_de_semana",
          valor: p.valor_total,
          canal: p.canal_pedido ?? "—",
          aviso: MENSAGEM_FIM_DE_SEMANA,
        });
      }
      aprovados = seguem;
    }

    // PR5: divide pedidos Sayerlack/OBEN com >4 itens em filhos menores que
    // caibam na janela de 60s do Browserless. Cada filho vira um pedido
    // independente no banco e segue o caminho normal (portal → Omie).
    const divisao = await dividirPedidosGrandesSayerlack(db, aprovados, modo);
    aprovados = divisao.pedidos;

    // 3. Expirar OPORTUNIDADES não aprovadas (Codex P1.1 pós-intra-day).
    // Antes expirava TODOS os pendentes do dia — no mundo intra-day isso virou contraproducente:
    // a rodada das 12h15 UTC gerava pendentes que o corte expirava 45min depois e a rodada das
    // 14h15 regenerava (churn + o alerta R$3k re-armava = e-mail duplicado no mesmo dia).
    // Pendentes NORMAIS agora vivem o dia todo (a RPC os regenera a cada rodada e expira os de
    // data_ciclo < hoje na 1ª rodada de amanhã). A oportunidade mantém a vida curta original
    // (decisão na janela da manhã) — e NÃO pode virar zumbi: pendente eterno de oportunidade
    // bloquearia o SKU pra sempre no NOT EXISTS da RPC normal. O .lte é backstop pra
    // oportunidades de dias anteriores (ex.: corte que falhou).
    let expirados = 0;
    if (!pedidoId) {
      const { data: expRows, error: expErr } = await db
        .from("pedido_compra_sugerido")
        .update({
          status: "expirado_sem_aprovacao",
          atualizado_em: new Date().toISOString(),
        })
        .eq("empresa", empresa)
        .lte("data_ciclo", dataCiclo)
        .eq("status", "pendente_aprovacao")
        .like("tipo_ciclo", "oportunidade_%")
        .select("id");
      if (expErr) console.error("[disparar-pedidos] expirar erro:", expErr.message);
      expirados = expRows?.length ?? 0;
    }
    console.log(`[disparar-pedidos] ${expirados} pedidos expirados`);

    // 4. Processar cada aprovado
    const creds = getOmieCreds(empresa);
    // Identidade deste run, gravada em `disparo_claim_por` quando a linha é reivindicada. É
    // diagnóstico (nenhuma decisão a lê): responde "qual execução abriu esta pendência" quando um
    // claim aparecer preso. `windowStart` já é o instante de início do run.
    const origemRun = `${modo}@${windowStart}`;
    const resultados: ProcessResult[] = [...barradosRecusa, ...barradosRecompra, ...barradosGate, ...barradosJanela, ...divisao.barrados];
    for (const p of aprovados) {
      const r = await processarPedido(db, p, modo, creds, origemRun);

      // PR8 (revisado em PR10): serializa apenas FILHOS de split. Pedidos
      // únicos Sayerlack não precisam esperar — disparam async e seguimos.
      //
      // Por quê: o objetivo original do PR8 era evitar que N filhos de um
      // mesmo split chamassem Browserless em paralelo (free plan só aceitava
      // 1 concorrente). Com upgrade pro Prototyping (10 concorrentes), pedido
      // único não tem competição. E o await de 90s + overhead empurrava o
      // disparar pro limite de 150s do Supabase Edge Function (IDLE_TIMEOUT).
      //
      // Resultado: pedido único Sayerlack passa direto (~1s no loop, fast);
      // split filhos ainda esperam ~90s entre si pra evitar concorrência caso
      // o usuário volte pro free no futuro.
      if (
        r.status_final === "aguardando_portal_sayerlack" &&
        isSayerlackOben(p) &&
        p.split_parent_id
      ) {
        const splitTag = `Lote ${p.split_lote ?? "?"}/${p.split_total ?? "?"} de #${p.split_parent_id}`;
        // Orçamento SOMADO das esperas (./espera-split.ts): 2 filhos × 90 s estouravam os 150 s
        // da edge (504 em 2026-11-16, split #4421). Esgotado, segue sem esperar.
        const tWait = Date.now();
        const esperaMs = esperaPermitidaMs(startedAt, tWait);
        if (esperaMs === 0) {
          console.log(`[disparar-pedidos] PR8/PR10: orçamento de espera esgotado — #${p.id} (${splitTag}) segue sem esperar o portal`);
        } else {
          const finalStatus = await aguardarPortalTerminar(db, p.id, esperaMs);
          const waitMs = Date.now() - tWait;
          console.log(`[disparar-pedidos] PR8/PR10: #${p.id} portal terminou em ${waitMs}ms com status_envio_portal=${finalStatus ?? "TIMEOUT"}`);
        }
      }

      // 5. Se produção e Omie OK: notificar fornecedor
      if (
        modo === "producao" &&
        r.status_final === "disparado" &&
        !r.reconciliado &&
        resendKey &&
        staffEmail
      ) {
        const { data: items } = await db
          .from("pedido_compra_item")
          .select("sku_codigo_omie, sku_descricao, qtde_final, preco_unitario")
          .eq("pedido_id", p.id);
        const notif = await notificarFornecedor(
          p,
          (items ?? []) as ItemRow[],
          r.omie_numero ?? "",
          resendKey,
          staffEmail,
        );
        await db
          .from("pedido_compra_sugerido")
          .update({
            resposta_canal: {
              modo,
              omie_numero: r.omie_numero,
              fornecedor_notificado: notif.enviado,
              notificacao_detalhe: notif.detalhe,
            },
          })
          .eq("id", p.id);
      }

      resultados.push(r);
    }

    // 6. E-mail p/ Lucas — SÓ o que ele pediu para receber (ver ./email-politica.ts): o pedido
    // implantado na Sayerlack, com o nº da fábrica; e, como exceção, o resumo quando algo exige ação.
    // Run sem nada disso (corte sem aprovados, portal só enfileirado) não manda e-mail nenhum.
    const plano = planejarEmailsDoDisparo(modo, resultados);
    const emails: Array<{ tipo: string; subject: string; html: string }> = [];
    if (plano.resumoDryRun) {
      emails.push({ tipo: "resumo_dry_run", ...buildResumoEmail(empresa, modo, resultados, expirados) });
    }
    if (plano.implantados.length > 0) {
      const geradoEm = new Date().toLocaleString("pt-BR", { timeZone: "America/Sao_Paulo" });
      emails.push({
        tipo: "implantado",
        subject: assuntoImplantado(plano.implantados),
        html: htmlImplantado(empresa, plano.implantados, APP_URL, geradoEm),
      });
    }
    if (plano.problemas.length > 0) {
      const { html } = buildResumoEmail(empresa, modo, resultados, expirados);
      emails.push({ tipo: "problema", subject: assuntoProblema(empresa, plano.problemas.length), html });
    }

    let emailStatus: "sent" | "skipped" | "failed" = "skipped";
    let emailDetail: string | null = null;
    if (emails.length === 0) {
      emailDetail = motivoSemEmail(resultados);
    } else if (resendKey && staffEmail) {
      const detalhes: string[] = [];
      let algumFalhou = false;
      for (const email of emails) {
        // try/catch: um throw do fetch (rede) NÃO pode propagar pro catch externo — senão a
        // gravação do sync_reprocess_log abaixo (a auditoria durável, incl. override_minimo) seria
        // pulada e o catch só logaria {data_ciclo}. O e-mail é secundário; a auditoria é o que importa.
        try {
          const r = await fetch(RESEND_URL, {
            method: "POST",
            headers: {
              "Content-Type": "application/json",
              Authorization: `Bearer ${resendKey}`,
            },
            body: JSON.stringify({
              from: FROM_EMAIL,
              to: [staffEmail],
              subject: email.subject,
              html: email.html,
            }),
          });
          const txt = await r.text();
          if (!r.ok) algumFalhou = true;
          detalhes.push(`${email.tipo}: [${r.status}] ${txt.slice(0, 200)}`);
        } catch (e) {
          algumFalhou = true;
          detalhes.push(`${email.tipo}: fetch erro: ${mensagemDeErro(e) ?? "sem mensagem"}`);
        }
      }
      emailStatus = algumFalhou ? "failed" : "sent";
      emailDetail = detalhes.join(" | ");
    } else {
      emailDetail = !staffEmail
        ? "Sem email_notificacoes"
        : "RESEND_API_KEY ausente";
    }

    const falhas = resultados.filter((r) => r.status_final === "falha_envio").length;
    const aguardandoPortal = resultados.filter((r) => r.status_final === "aguardando_portal_sayerlack").length;
    const portalFechado = resultados.filter((r) => r.status_final === "portal_fechado").length;
    const fimDeSemana = resultados.filter((r) => r.status_final === "fim_de_semana").length;
    const portalRecusaDefinitiva = resultados.filter((r) => r.status_final === "portal_recusa_definitiva").length;
    const poManualNoOmie = resultados.filter((r) => r.status_final === "po_manual_no_omie").length;
    const recomprados = resultados.filter((r) => r.status_final === "recomprado_em_outro_pedido");
    const recompradosPendentes = resultados.filter((r) => r.recompra_com_disparo_pendente);
    const disparadosOk = resultados.filter((r) => STATUS_FINAL_SUCESSO.has(r.status_final)).length;
    // Desfechos que NÃO são falha de envio e também NÃO são compra registrada. Contados à parte
    // porque `upserts_count` os somava como sucesso (achado Codex): `nao_disparado` (o claim
    // recusou — cancelamento venceu) e `disparado_sem_registro` (o PO existe no Omie e o banco
    // não gravou — o mais caro dos três, e o que precisa de conciliação).
    const naoDisparados = resultados.filter((r) => r.status_final === "nao_disparado").length;
    const semRegistro = resultados.filter((r) => r.status_final === "disparado_sem_registro").length;
    const duration = Date.now() - startedAt;

    const { error: logErr } = await db.from("sync_reprocess_log").insert({
      entity_type: "pedidos_compra_disparo",
      account: empresa,
      reprocess_type: "disparo_diario",
      window_start: windowStart,
      window_end: new Date().toISOString(),
      // `disparado_sem_registro` é o desfecho mais caro que esta edge produz (PO real no Omie sem
      // registro local) — ele NÃO pode sair num run marcado "ok". `nao_disparado` também conta como
      // divergência: o pedido estava no lote e não foi disparado.
      status: (falhas + naoDisparados + semRegistro + poManualNoOmie) > 0 ? "partial" : "ok",
      upserts_count: disparadosOk + aguardandoPortal,
      divergences_found: falhas + naoDisparados + semRegistro + poManualNoOmie,
      duration_ms: duration,
      metadata: {
        data_ciclo: dataCiclo,
        modo,
        aprovados: aprovados.length,
        expirados,
        falhas,
        nao_disparados: naoDisparados,
        disparados_sem_registro: semRegistro,
        po_manual_no_omie: poManualNoOmie,
        recomprado_em_outro_pedido: recomprados.length,
        email_status: emailStatus,
        email_detail: emailDetail,
        resultados,
      },
    });
    // Insert da auditoria não pode falhar em silêncio (sucesso HTTP sem trilha persistida).
    if (logErr) console.error(`[disparar-pedidos] FALHA ao gravar sync_reprocess_log (auditoria): ${logErr.message}`);

    return new Response(
      JSON.stringify({
        ok: true,
        versao: VERSAO,
        empresa,
        modo,
        data_ciclo: dataCiclo,
        aprovados: aprovados.length,
        disparados: disparadosOk,
        aguardando_portal_sayerlack: aguardandoPortal,
        portal_fechado: portalFechado,
        fim_de_semana: fimDeSemana, // v1.28
        portal_recusa_definitiva: portalRecusaDefinitiva,
        falhas,
        // v1.18: os dois desfechos que o log já separava agora saem também na RESPOSTA. Sem eles,
        // `disparado_sem_registro` (PO real no Omie sem registro local) chegava ao caller como
        // disparados=0/falhas=0 → "nada a disparar", e o lote contava como disparado.
        // v1.28: soma os segurados no fim de semana — a tela que não conhece `fim_de_semana` ainda avisa que não saiu.
        nao_disparados: naoDisparados + fimDeSemana,
        // v1.27: por que não saíram, sem repetir (as partes de um pedido dividido costumam ter o mesmo motivo).
        motivos_nao_disparados: [...new Set(resultados.filter((r) => r.status_final === "nao_disparado").map((r) => r.aviso ?? r.erro).filter((m) => !!m))],
        // v1.27: o portal pode ter recebido; sem isto a tela dizia "nada a disparar".
        portal_requer_conciliacao: resultados.filter((r) => r.status_final === "portal_requer_conciliacao").length,
        disparados_sem_registro: semRegistro,
        // v1.19: PO lançado à mão no Omie com o contrato do portal — o disparo NÃO criou outro.
        po_manual_no_omie: poManualNoOmie,
        // v1.21: reenvio recusado porque os itens já estão em pedido mais novo (os ids vão junto, para a tela dizer qual).
        recomprado_em_outro_pedido: recomprados.length,
        // v1.22: recomprado com disparo anterior sem desfecho; `disparados` diz se a consulta achou e registrou o PO.
        recompra_com_disparo_pendente: recompradosPendentes.length,
        // v1.29: "Conferir no Omie" sem recompra: pendência ainda aberta, ou encerrada porque o Omie negou o PO.
        disparo_sem_desfecho: resultados.filter((r) => r.disparo_sem_desfecho).length,
        disparo_encerrado_sem_po: resultados.filter((r) => r.status_final === "disparo_encerrado_sem_po").length,
        // v1.23: dos pendentes, os que o Omie negou e ainda estão no prazo; e o "Conferir" que não achou mais recompra.
        recompra_aguarda_prazo: resultados.filter((r) => r.recompra_aguarda_prazo).length,
        recompra_liberacao_falhou: resultados.filter((r) => r.recompra_liberacao_falhou).length,
        consulta_sem_recompra: resultados.filter((r) => r.status_final === "consulta_sem_recompra").length,
        pedidos_novos: [...recomprados, ...recompradosPendentes].flatMap((r) => r.pedidos_novos ?? []),
        expirados,
        email_status: emailStatus,
        duration_ms: duration,
      }),
      {
        headers: { ...corsHeaders, "Content-Type": "application/json" },
        status: 200,
      },
    );
  } catch (e) {
    const msg = e instanceof Error ? e.message : String(e);
    console.error(`[disparar-pedidos] ERRO FATAL:`, msg);
    await db.from("sync_reprocess_log").insert({
      entity_type: "pedidos_compra_disparo",
      account: empresa,
      reprocess_type: "disparo_diario",
      window_start: windowStart,
      window_end: new Date().toISOString(),
      status: "error",
      duration_ms: Date.now() - startedAt,
      error_message: msg,
      metadata: { data_ciclo: dataCiclo },
    });
    return new Response(JSON.stringify({ ok: false, versao: VERSAO, error: msg }), {
      status: 500,
      headers: { ...corsHeaders, "Content-Type": "application/json" },
    });
  }
});

/**
 * 7.3: a transportadora da leitura mais recente e legível do protocolo na evidência do portal (7.2). Fail-open com
 * prazo: é observação do PO, nunca segura nem muda o disparo; qualquer falha = null (a linha não entra no cObs).
 */
/** Desfecho da trava: sem write, sem PO. */
function recusarPorPoManual(
  result: ProcessResult,
  pedidoId: number,
  protocolo: string,
  pos: LinhaPoEspelho[],
): ProcessResult {
  console.warn(`[disparar-pedidos] Pedido ${pedidoId}: já há PO no Omie com o contrato ${protocolo} — não disparado`);
  result.status_final = "po_manual_no_omie";
  result.aviso = mensagemPoManual(protocolo, pos);
  return result;
}

/**
 * Não deu para PROVAR que não há PO com o contrato (espelho velho, leitura falhou, protocolo ilegível): recusa
 * TRANSITÓRIA, sem write — o pedido fica como estava e o protocolo segue no resultado (o e-mail ainda diz que a
 * fábrica já recebeu). `nao_disparado` é o desfecho existente de "não saiu nesta tentativa" (Codex 2ª rodada, P2).
 */
function recusarSemConferencia(
  result: ProcessResult,
  pedidoId: number,
  protocolo: string | null,
  motivo: string,
): ProcessResult {
  console.warn(`[disparar-pedidos] Pedido ${pedidoId}: PO com o contrato do portal não conferido (${motivo}) — não disparado`);
  if (protocolo) result.protocolo_portal = protocolo;
  result.status_final = "nao_disparado";
  result.aviso = `Não disparado: ${motivo}. Nada foi enviado ao Omie — sem essa conferência um novo PO poderia duplicar a compra. Tente de novo em alguns minutos.`;
  return result;
}

/** Envolve a leitura: qualquer falha de prova vira `{ok:false}` (nunca "não há PO"). */
async function conferirPosManuais(
  db: SupabaseClient,
  pedidoId: number,
  protocolo: string | null,
): Promise<{ ok: true; pos: LinhaPoEspelho[] } | { ok: false; motivo: string }> {
  try {
    return { ok: true, pos: await lerPosManuaisDoProtocolo(db, pedidoId, protocolo) };
  } catch (e) {
    return { ok: false, motivo: mensagemDeErro(e) ?? "erro desconhecido na conferência do espelho do Omie" };
  }
}

/**
 * POs do espelho do Omie que já são a compra deste protocolo (ver ./po-manual-existente.ts). LANÇA se não conseguiu
 * provar a resposta: protocolo fora do formato, espelho parado (régua da RPC sayerlack_vincular_po_manual: sync
 * `complete` há < 2 h — Codex P1) ou leitura incompleta (`fetchAll` pagina até o fim e lança na falha — Codex P2).
 * Resíduo conhecido: PO lançado à mão nos minutos entre dois syncs não é visto.
 */
async function lerPosManuaisDoProtocolo(
  db: SupabaseClient,
  pedidoId: number,
  protocolo: string | null,
): Promise<LinhaPoEspelho[]> {
  const proto = protocoloConsultavel(protocolo);
  if (!proto) {
    throw new Error(`Protocolo do portal fora do formato (${JSON.stringify(protocolo)}) — não consigo conferir PO no Omie com esse contrato; nada foi enviado.`);
  }
  const { data: sync, error: syncErr } = await db.from("sync_state")
    .select("status, last_sync_at")
    .eq("entity_type", "pedidos_compra").eq("account", "oben")
    .maybeSingle();
  const syncEm = sync?.last_sync_at ? Date.parse(String(sync.last_sync_at)) : NaN;
  if (syncErr || sync?.status !== "complete" || !Number.isFinite(syncEm) || Date.now() - syncEm > 2 * 3600_000) {
    throw new Error(
      `Espelho de pedidos de compra do Omie desatualizado (${syncErr?.message ?? `${sync?.status ?? "sem estado"} em ${sync?.last_sync_at ?? "—"}`}) — ` +
        `não consigo provar que não há PO com o contrato ${proto}; nada foi enviado. Tente de novo depois do próximo sync.`,
    );
  }
  // `like` pré-filtra (proto é só dígitos, conferido acima); o token EXATO é decidido no módulo puro. Sem filtro de
  // status no banco: `neq` é NULL-blind e esconderia PO com status ausente — o módulo trata.
  const linhas = await fetchAll<LinhaPoEspelho>(
    (de, ate) =>
      db.from("purchase_orders_tracking")
        .select("numero_pedido, omie_codigo_pedido, omie_codigo_integracao, numero_contrato_fornecedor, status")
        .eq("empresa", "OBEN")
        .like("numero_contrato_fornecedor", `%${proto}%`)
        .order("id", { ascending: true })
        .range(de, ate),
    "purchase_orders_tracking/po-manual-do-protocolo",
  );
  return posManuaisDoProtocolo(linhas, proto, pedidoId);
}

async function lerTransportadoraPortal(db: SupabaseClient, protocolo: string | null): Promise<string | null> {
  if (!protocolo) return null;
  try {
    const { data, error } = await db.from("sayerlack_portal_evidencia")
      .select("itens_brutos")
      .eq("protocolo", protocolo).eq("leitura_ok", true).not("itens_brutos", "is", null)
      .order("lido_ate", { ascending: false }).limit(1)
      .abortSignal(AbortSignal.timeout(3_000));
    if (error) {
      console.warn(`[disparar-pedidos] transportadora do portal ${protocolo} não lida (fail-open): ${error.message}`);
      return null;
    }
    return transportadoraDosItensBrutos((data as { itens_brutos: unknown }[] | null)?.[0]?.itens_brutos);
  } catch (e) {
    console.warn(`[disparar-pedidos] transportadora do portal ${protocolo} não lida (fail-open): ${mensagemDeErro(e) ?? "erro"}`);
    return null;
  }
}
