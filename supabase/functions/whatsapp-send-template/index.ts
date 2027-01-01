// Edge: whatsapp-send-template — envio de template HSM (fora da janela de 24h).
// Regras: (1) só staff/service_role (cron 403 — o motor de rota entra via service_role e a reserva exige
// a vaga dele: proposta sem autor humano só sai consumindo a vaga viva — migration 20261213120000);
// (2) opt_out NUNCA recebe template (LGPD), conferido antes da reserva, nela e de novo colado no POST; (3) reserva ATÔMICA no banco ANTES do POST
// (whatsapp_template_reservar): idempotência pela dedupe_key, retry só de recusa provada (4xx),
// teto diário. Resultado incerto (rede, 5xx) nunca reenvia sozinho.
// Espelhos de src/lib/whatsapp/template-payload.ts e inbound.ts (Deno não importa do src/).
import { createClient, type SupabaseClient } from "npm:@supabase/supabase-js@2";
import { authorizeCronOrStaff } from "../_shared/auth.ts";
import { recusaProvada as recusaProvadaDoProvedor } from "./recusa.ts";
import { classificarSonda, EFEITO, erroSondaAmbigua, respostaSonda, VERSAO } from "./versao.ts";
// A MESMA chave da conversa do inbound (espelho TS de public.whatsapp_chave_telefone; cópia byte a byte de
// src/lib/whatsapp/inbound.ts, vigiada por whatsapp-nucleo.parity.test.ts).
import { waCandidatosChave, waChaveTelefone } from "../_shared/wa-inbound.ts";
import { conferirVetoParar, PRAZO_VETO_MS } from "../_shared/whatsapp-veto-parar.ts";
import { clienteDoTelefone } from "./vinculo.ts";
import { diaDaAutorizacao, viradaAntesDoPost } from "./virada.ts";

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { ...corsHeaders, "Content-Type": "application/json" } });

// Falha nossa ANTES de chamar a reserva: 500 com `nada_reservado`, a PROVA de que nada foi reservado nem postado. Sem
// a marca, o motor lê 5xx como "talvez saiu" (cliente fora da cadência por 14 dias) e o status-pedido desiste do aviso.
// NUNCA use depois de chamar whatsapp_template_reservar (com a resposta perdida, a reserva pode ter sido gravada). A única
// exceção é o veto não conferido, e só com a liberação DESTA tentativa confirmada no banco: a reserva não existe mais.
const falhaAntesDaReserva = (error: string, detail?: string) =>
  json({ error, nada_reservado: true, ...(detail === undefined ? {} : { detail }) }, 500);

const SUPABASE_URL = Deno.env.get("SUPABASE_URL")!;
const SERVICE_KEY = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
const D360_BASE = Deno.env.get("D360_BASE_URL")!;
const D360_KEY = Deno.env.get("D360_API_KEY")!;

// --- espelho de src/lib/whatsapp/template-payload.ts ---
function sanitizeTemplateParam(raw: string): string {
  return raw.replace(/\r\n/g, "\n").replace(/[\n\r]+/g, ", ").replace(/\t/g, " ").replace(/ {2,}/g, " ").trim();
}
function validateBodyParams(params: string[], expected: number): string | null {
  if (params.length !== expected) return `template exige ${expected} parâmetro(s) de body; recebeu ${params.length}`;
  const vazio = params.findIndex((p) => sanitizeTemplateParam(p).length === 0);
  if (vazio >= 0) return `parâmetro ${vazio + 1} vazio pós-sanitize`;
  return null;
}
function buildTemplatePayload(input: { to: string; templateName: string; languageCode?: string; bodyParams: string[] }): Record<string, unknown> {
  const params = input.bodyParams.map((t) => ({ type: "text", text: sanitizeTemplateParam(t) }));
  const template: Record<string, unknown> = { name: input.templateName, language: { code: input.languageCode ?? "pt_BR" } };
  if (params.length > 0) template.components = [{ type: "body", parameters: params }];
  return { messaging_product: "whatsapp", to: input.to, type: "template", template };
}
function renderTemplatePreview(corpoReferencia: string, bodyParams: string[]): string {
  return corpoReferencia.replace(/\{\{(\d+)\}\}/g, (m, n) => {
    const idx = Number(n) - 1;
    const v = bodyParams[idx];
    return v === undefined ? m : sanitizeTemplateParam(v);
  });
}

// Destino do POST a partir da chave: BR ⇒ +55 + nacional (o `to` sem 55 iria para OUTRO país); estrangeiro ⇒
// a própria chave. As variantes conferem o opt-out do TELEFONE (com/sem o 9); estrangeiro não tem variante.
function destinoDaChave(chave: string): { e164: string; variantes: string[] } | null {
  if (/^\+\d{8,15}$/.test(chave)) return { e164: chave, variantes: [chave] };
  if (/^\d{10,11}$/.test(chave)) return { e164: `+55${chave}`, variantes: waCandidatosChave(chave) };
  return null;
}

type Supa = SupabaseClient;

// find-or-create de conversa pela MESMA chave do inbound (whatsapp_chave_telefone). Devolve a chave e o destino
// derivado dela — nunca o phone_e164 cru (uma conversa criada com '(33) 98765-4321' postaria para a França).
type Conversa = { id: string; phone_key: string; opt_in_status: string; e164: string; variantes: string[] };
async function resolveConversa(
  supabase: Supa,
  opts: { conversationId?: string; phoneE164?: string },
): Promise<Conversa | { erro: string; status: number }> {
  if (opts.conversationId) {
    const { data, error } = await supabase.from("whatsapp_conversations")
      .select("id, phone_key, opt_in_status").eq("id", opts.conversationId).maybeSingle();
    if (error) {
      console.error("[whatsapp-send-template] conversa não lida — nada reservado", error.code ?? "?");
      return { erro: "falha ao ler conversa", status: 500 };
    }
    if (!data) return { erro: "conversa não encontrada", status: 404 };
    const c = data as { id: string; phone_key: string; opt_in_status: string };
    const dest = destinoDaChave(c.phone_key);
    if (!dest) return { erro: "telefone da conversa ilegível", status: 400 };
    return { ...c, ...dest };
  }
  const phone = String(opts.phoneE164 ?? "");
  const phoneKey = waChaveTelefone(phone);
  const dest = phoneKey ? destinoDaChave(phoneKey) : null;
  if (!phoneKey || !dest) return { erro: "telefone inválido", status: 400 };
  const { data: existing, error: exErr } = await supabase.from("whatsapp_conversations")
    .select("id, phone_key, opt_in_status").eq("phone_key", phoneKey).maybeSingle();
  if (exErr) {
    console.error("[whatsapp-send-template] conversa não lida — nada reservado", exErr.code ?? "?");
    return { erro: "falha ao ler conversa", status: 500 };
  }
  if (existing) return { ...(existing as { id: string; phone_key: string; opt_in_status: string }), ...dest };
  // número estrangeiro nunca casa cadastro BR
  // vínculo só com titular ÚNICO (RPC do banco, a mesma do inbound); falha de leitura ⇒ 500 antes de reservar
  // Vínculo FIXO: decidido aqui (ou no inbound), quando a conversa nasce, e nunca reavaliado — corrigir o cadastro
  // depois não muda a conversa (decisão do founder 2026-12-23; docs/historico/programa-canal-whatsapp.md).
  const vinculo = await clienteDoTelefone(
    (chave) => supabase.rpc("whatsapp_cliente_do_telefone", { p_chave: chave }),
    phoneKey,
  );
  if ("erro" in vinculo) {
    console.error("[whatsapp-send-template] vínculo não lido — nada reservado", vinculo.erro);
    return { erro: "falha ao vincular cliente", status: 500 };
  }
  const customerUserId = vinculo.cliente;
  let operatorId: string | null = null;
  if (customerUserId) {
    const { data: ca, error: caErr } = await supabase.from("carteira_assignments")
      .select("owner_user_id").eq("customer_user_id", customerUserId).limit(1).maybeSingle();
    // O operador só é gravado na criação: erro lido como "sem carteira" deixaria a conversa órfã para sempre.
    if (caErr) {
      console.error("[whatsapp-send-template] carteira não lida — nada reservado", caErr.code ?? "?");
      return { erro: "falha ao ler carteira", status: 500 };
    }
    operatorId = (ca as { owner_user_id?: string } | null)?.owner_user_id ?? null;
  }
  const { data: created, error: cErr } = await supabase.from("whatsapp_conversations").insert({
    phone_key: phoneKey, phone_e164: dest.e164, customer_user_id: customerUserId,
    assigned_operator_id: operatorId, status: "aberta",
  }).select("id, phone_key, opt_in_status").single();
  if (!cErr && created) return { ...(created as { id: string; phone_key: string; opt_in_status: string }), ...dest };
  // corrida com o inbound criando a MESMA conversa (chave única): relê a dele
  if (cErr?.code === "23505") {
    const { data: outra, error: outraErr } = await supabase.from("whatsapp_conversations")
      .select("id, phone_key, opt_in_status").eq("phone_key", phoneKey).maybeSingle();
    if (outra) return { ...(outra as { id: string; phone_key: string; opt_in_status: string }), ...dest };
    console.error("[whatsapp-send-template] conversa duplicada não relida — nada reservado", outraErr?.code ?? "0 linhas");
    return { erro: "falha ao reler conversa", status: 500 };
  }
  console.error("[whatsapp-send-template] conversa não criada — nada reservado", cErr?.code ?? "sem linha");
  return { erro: "falha ao criar conversa", status: 500 };
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response(null, { status: 204, headers: corsHeaders });

  const auth = await authorizeCronOrStaff(req);
  if (!auth.ok) return auth.response;

  // ⚠️ SONDA DE VERSÃO — vem ANTES do gate seguinte de propósito: ela não dispara nada, e é pelo
  // `x-cron-secret` que o founder a alcança sem abrir o app (o gate de auth decide por comparação
  // de env pura ⇒ IO-free). Daqui pra frente a edge dispara template TARIFADO ao cliente.
  // Corpo lido UMA vez — `req.json()` não se consome duas. Ver versao.ts / _shared/sonda-versao.ts.
  const corpoBruto: unknown = req.method === "POST" ? await req.json().catch(() => ({})) : {};
  const decisaoSonda = classificarSonda(corpoBruto);
  if (decisaoSonda.tipo === "sonda") return json(respostaSonda(VERSAO), 200);
  if (decisaoSonda.tipo === "ambiguo") {
    return json({ ok: false, versao: VERSAO, error: erroSondaAmbigua(decisaoSonda.valor, EFEITO) }, 400);
  }
  // Cron NÃO dispara template avulso — automação entra via service_role (motor de rota, PR posterior).
  if (auth.via === "cron") return json({ error: "forbidden", detail: "apenas staff ou service_role" }, 403);

  // Já parseado acima (para a sonda). Normaliza não-objeto para {} — preserva o comportamento
  // antigo de `.catch(() => ({}))` sem deixar um body `null` quebrar os acessos.
  const body = (typeof corpoBruto === "object" && corpoBruto !== null &&
    !Array.isArray(corpoBruto) ? corpoBruto : {}) as Record<string, unknown>;
  const { templateNome, phoneE164, conversationId, dedupeKey } = body as {
    templateNome?: string; phoneE164?: string; conversationId?: string; dedupeKey?: string;
  };
  const bodyParams: string[] = Array.isArray(body.bodyParams) ? body.bodyParams.map(String) : [];
  // `String(x ?? "")` preserva o `includes` antigo: undefined/null/não-string caem em "manual".
  const origemBruta = String(body.origem ?? "");
  const origem = ["manual", "proposta", "status_pedido", "rota"].includes(origemBruta) ? origemBruta : "manual";
  if (!templateNome || !dedupeKey || (!phoneE164 && !conversationId)) {
    return json({ error: "templateNome, dedupeKey e (phoneE164 ou conversationId) obrigatórios" }, 400);
  }

  const supabase = createClient(SUPABASE_URL, SERVICE_KEY, { auth: { persistSession: false } });

  const { data: tpl, error: tErr } = await supabase.from("whatsapp_templates")
    .select("nome, categoria, idioma, corpo_referencia, num_body_params, ativo")
    .eq("nome", templateNome).maybeSingle();
  if (tErr) {
    console.error("[whatsapp-send-template] template não lido — nada reservado", tErr.code ?? "?");
    return falhaAntesDaReserva("falha ao ler template");
  }
  if (!tpl) return json({ error: "template não encontrado" }, 404);
  const t = tpl as { nome: string; idioma: string; corpo_referencia: string; num_body_params: number; ativo: boolean };
  if (!t.ativo) return json({ error: "template inativo (aguardando aprovação Meta?)" }, 409);

  const vErr = validateBodyParams(bodyParams, t.num_body_params);
  if (vErr) return json({ error: vErr }, 400);

  const conv = await resolveConversa(supabase, { conversationId, phoneE164 });
  if ("erro" in conv) return conv.status === 500 ? falhaAntesDaReserva(conv.erro) : json({ error: conv.erro }, conv.status);
  // LGPD: opt_out NUNCA recebe proativo — nem template pago. O consentimento é do TELEFONE, não
  // da linha: confere toda conversa com qualquer variante do número (com/sem o 9, com/sem 55).
  if (conv.opt_in_status === "opt_out") return json({ error: "opt_out", detail: "cliente pediu PARAR" }, 409);
  const variantes = conv.variantes;
  if (variantes.length === 0) return json({ error: "telefone inválido" }, 400);
  const { data: bloqueios, error: bErr } = await supabase.from("whatsapp_conversations")
    .select("id").in("phone_key", variantes).eq("opt_in_status", "opt_out").limit(1);
  if (bErr) return falhaAntesDaReserva("falha ao conferir opt-out", bErr.message); // fail-closed
  if ((bloqueios ?? []).length > 0) return json({ error: "opt_out", detail: "cliente pediu PARAR" }, 409);
  // O que vai na reserva é EXATAMENTE o que vai no POST (já sanitizado).
  const paramsEnviados = bodyParams.map(sanitizeTemplateParam);

  // Reserva ATÔMICA no banco (RPC whatsapp_template_reservar, migration 20261114210026): numa
  // transação só, idempotência pela dedupe_key + retry só de recusa PROVADA (compare-and-set em
  // 'failed' com retry_seguro) + teto diário. Antes eram 3 idas separadas, e dois retries
  // concorrentes postavam o mesmo template pago DUAS vezes. Uma reserva autoriza UM POST.
  // Sondagem do veto ANTES de reservar: com o banco sem responder a ele (ou a migration não aplicada), cada reserva seria
  // desfeita gastando 1 unidade do teto diário. O opt_out recusa já aqui, porque a reserva olha o aceite primeiro e diria
  // "falta de aceite"; os outros vetos ficam com ela, que tem o motivo certo.
  const sondagem = await conferirVetoParar(
    supabase.rpc("whatsapp_envio_veto", { p_conversa: conv.id }).abortSignal(AbortSignal.timeout(PRAZO_VETO_MS)),
  );
  if (sondagem.decisao === "nao_conferido") {
    console.error("[whatsapp-send-template] PARAR não conferido, nada reservado", sondagem.erro);
    return falhaAntesDaReserva("falha ao conferir PARAR");
  }
  if (sondagem.decisao === "vetado" && sondagem.motivo === "opt_out") {
    return json({ error: "opt_out", detail: "cliente pediu PARAR" }, 409);
  }
  // Dia de SP ANTES da reserva: se virar até o POST, a proposta de ontem não sai hoje (virada.ts).
  const diaAutorizado = diaDaAutorizacao(origem);
  const { data: resv, error: resvErr } = await supabase.rpc("whatsapp_template_reservar", {
    p_dedupe_key: dedupeKey, p_template_nome: t.nome, p_conversation_id: conv.id,
    p_phone_e164: conv.e164, p_body_params: paramsEnviados, p_origem: origem,
    p_disparado_por: auth.via === "staff" ? auth.userId : null,
  });
  // Erro de RPC (inclusive teto mal configurado) = nada sai (fail-closed). SEM `nada_reservado`: se só a resposta se
  // perdeu, a reserva pode ter sido gravada.
  if (resvErr) return json({ error: "falha ao reservar envio", detail: resvErr.message }, 500);
  const linhas = (Array.isArray(resv) ? resv : []) as Array<{
    resultado: string; send_id: string | null; status_existente: string | null; claim_token: string | null;
  }>;
  if (linhas.length !== 1) return json({ error: "falha ao reservar envio", detail: "reserva ambígua" }, 500);
  const r = linhas[0];
  // Virada do dia (SP) durante a decisão (migration 20261222030000): nada reservado, repetir em seguida é seguro.
  // 429 de propósito: quem ainda não conhece o motivo trata como "tente depois", nunca como enviado/terminal.
  if (r.resultado === "virada_do_dia") {
    return json({ error: "virada_do_dia", detail: "o dia virou durante a reserva — nada foi enviado; tente de novo" }, 429);
  }
  if (r.resultado === "teto_excedido") {
    return json({ error: "teto_diario", detail: "teto diário de templates atingido — tente amanhã" }, 429);
  }
  if (r.resultado === "duplicata") {
    return json({ error: "duplicate", detail: "dedupe_key já usada",
      existing: { id: r.send_id, status: r.status_existente } }, 409);
  }
  // Tier Meta (marketing): a reserva comum conta destinatários únicos em 24h com a MESMA conta do motor.
  if (r.resultado === "cap_meta") {
    return json({ error: "cap_meta", detail: "limite diário de destinatários do WhatsApp atingido — tente amanhã" }, 429);
  }
  // Proposta automática (motor de rota): a reserva comum só autoriza consumindo a vaga do motor e
  // relendo chave/piloto/consentimento/destino. Nada reservado, nada enviado.
  if (r.resultado.startsWith("vaga_recusada:")) {
    return json({ error: "vaga_recusada", motivo: r.resultado.slice("vaga_recusada:".length) }, 409);
  }
  if (r.resultado === "conflito_payload") {
    return json({ error: "conflito_payload", detail: "dedupe_key já usada para outro destinatário/template" }, 409);
  }
  if (r.resultado !== "reservado" || !r.send_id || !r.claim_token) {
    return json({ error: "falha ao reservar envio", detail: `resultado inesperado: ${r.resultado}` }, 500);
  }
  const sendId = r.send_id;
  const token = r.claim_token;
  // Finaliza só a tentativa DESTA reserva: id + token + 'queued'. Uma tentativa atrasada não
  // sobrescreve a seguinte. Conta as linhas: 0 linhas é falha de persistência, não sucesso.
  // Perder a finalização NUNCA autoriza novo envio (a linha segue 'queued', bloqueada).
  const finalizar = async (campos: Record<string, unknown>): Promise<boolean> => {
    const { data, error } = await supabase.from("whatsapp_template_sends").update(campos)
      .eq("id", sendId).eq("tentativa_id", token).eq("status", "queued").select("id");
    const ok = !error && Array.isArray(data) && data.length === 1;
    if (!ok) console.error("[whatsapp-send-template] finalização não gravou 1 linha", sendId, error?.code ?? "0 linhas");
    return ok;
  };

  // As duas finalizações falharam, mas a 1ª pode ter GRAVADO e só a resposta se perdido: relê a linha antes de dizer
  // que ficou presa. Outro token = outra tentativa já a reivindicou, o que só acontece com linha liberada.
  const jaLiberada = async (): Promise<"por_esta" | "por_outra" | null> => {
    const { data, error } = await supabase.from("whatsapp_template_sends")
      .select("status, retry_seguro, tentativa_id").eq("id", sendId).maybeSingle();
    if (error || !data) return null;
    const l = data as { status: string; retry_seguro: boolean | null; tentativa_id: string | null };
    if (l.tentativa_id !== null && l.tentativa_id !== token) return "por_outra";
    return l.status === "failed" && l.retry_seguro === true ? "por_esta" : null;
  };

  // Desistência entre a reserva e o POST. Nada foi postado: recusa PROVADA (retry_seguro). O motor lê `vaga_recusada`
  // como "nada saiu".
  const recusarSemPostar = async (motivo: string, causa: string, detail?: string): Promise<Response> => {
    // Linha que segue 'queued' não se solta sozinha: ESTA proposta (dedupe_key) fica em `duplicate/queued` até alguém
    // liberar, outras ao cliente são recusadas por 24h (proposta_incerta_em_voo) e o motor a conta na cadência. Tenta
    // liberar 2× (é compare-and-set, repetir não faz mal). Se não confirmar, continua recusa PROVADA — nada saiu —, mas quem
    // chama fica sabendo que a reserva pode ter ficado presa. A unidade do teto diário já foi gasta e não volta.
    const naoEnviado = { status: "failed", retry_seguro: true, erro: `nao_enviado: ${causa} entre a reserva e o POST` };
    const soltou = await finalizar(naoEnviado) || await finalizar(naoEnviado) ? "por_esta" : await jaLiberada();
    const liberada = soltou !== null;
    if (!liberada) console.error(`[whatsapp-send-template] reserva presa em 'queued' sem POST (${causa})`, sendId);
    // Respostas que os três chamadores (motor, aviso de pedido e tela) já tratam certo: não conferido = falha nossa,
    // repetível, que para o motor se virar sequência; opt_out = o motivo próprio. Só com a reserva desfeita por ESTA
    // tentativa: presa, ou tomada por outra (que pode ter enviado), segue como vaga_recusada.
    if (soltou === "por_esta" && motivo === "parar_nao_conferido") return falhaAntesDaReserva("falha ao conferir PARAR");
    if (soltou === "por_esta" && motivo === "opt_out") {
      return json({ error: "opt_out", motivo, reserva_liberada: true, detail: "cliente pediu PARAR" }, 409);
    }
    const detalhe = liberada
      ? detail
      : `${causa} durante o envio — nada foi enviado, mas a reserva ficou presa: avise a gestão, porque esta mensagem não pode ser reenviada até alguém liberar, e outras propostas a este cliente são recusadas por pelo menos 24 h`;
    return json({ error: "vaga_recusada", motivo, reserva_liberada: liberada,
      ...(detalhe === undefined ? {} : { detail: detalhe }) }, 409);
  };

  // PARAR que chegou DEPOIS da reserva: o banco reaplica a esta linha os vetos da própria reserva (opt_out, pendência do
  // inbound, aceite). Reduz a janela, não a zera: um PARAR confirmado depois da foto desta consulta ainda cruza com o POST.
  const veto = await conferirVetoParar(
    supabase.rpc("whatsapp_envio_veto", { p_conversa: conv.id, p_envio: sendId }).abortSignal(AbortSignal.timeout(PRAZO_VETO_MS)),
  );
  if (veto.decisao === "nao_conferido") {
    console.error("[whatsapp-send-template] PARAR não conferido, nada enviado", sendId, veto.erro);
    return await recusarSemPostar("parar_nao_conferido", "PARAR não conferido",
      "não deu para conferir se o cliente pediu PARAR — nada foi enviado; tente de novo em instantes");
  }
  if (veto.decisao === "vetado") {
    // A reserva tinha o aceite e ele deixou de valer agora: o texto da tela ("registre a autorização") mandaria registrar
    // o aceite de quem pode ter acabado de pedir PARAR. Os outros motivos já têm o texto certo na tela.
    return await recusarSemPostar(veto.motivo, veto.motivo, veto.motivo.startsWith("sem_consentimento")
      ? "a autorização do cliente deixou de valer durante o envio — ele pode ter pedido PARAR; nada foi enviado. Confira com ele antes de registrar outra"
      : undefined);
  }

  // A reserva reconferiu o dia DENTRO da transação, mas a resposta (dela ou do veto) pode chegar depois da meia-noite
  // de SP. Conferência local, sem IO: fica por último.
  if (viradaAntesDoPost(diaAutorizado)) {
    return await recusarSemPostar("data_divergente", "virada do dia SP",
      "o dia virou durante o envio — nada foi enviado; recote para a rota de hoje");
  }
  const to = conv.e164.replace(/\D/g, "");
  const payload = buildTemplatePayload({ to, templateName: t.nome, languageCode: t.idioma, bodyParams: paramsEnviados });
  let resp: Response;
  try {
    resp = await fetch(`${D360_BASE}/messages`, {
      method: "POST",
      headers: { "Content-Type": "application/json", "D360-API-KEY": D360_KEY },
      body: JSON.stringify(payload),
      // Redirect 307/308 repetiria o POST (método e corpo preservados): uma reserva = UM POST.
      redirect: "error",
      // Provedor mudo prenderia a linha em 'queued'. Menor que os 30 s do motor: sobra tempo de gravar o desfecho.
      signal: AbortSignal.timeout(15_000),
    });
  } catch (e) {
    // Rede caiu ou o tempo venceu: NÃO sabemos se a Meta aceitou. failed SEM retry_seguro — fica bloqueado para
    // conciliação, nunca reenvia sozinho (cobrar 2× é pior que não reenviar).
    await finalizar({ status: "failed", retry_seguro: false,
      erro: `incerto: ${e instanceof Error ? e.message : "falha de rede"}`.slice(0, 500) });
    return json({ error: "send_incerto", detail: "falha de rede ao enviar — confira antes de reenviar" }, 502);
  }
  const result: unknown = await resp.json().catch(() => null);
  if (!resp.ok) {
    console.error("[whatsapp-send-template] 360dialog erro", resp.status, result);
    // Recusa PROVADA = 4xx (≠ 408) sem id de mensagem e com código da ALLOWLIST de recusas síncronas da Cloud
    // API (recusa.ts). Código desconhecido, corpo ilegível, 5xx ou id presente = incerto → failed sem retry
    // (pareceres Codex 2026-11-14, 2026-12-11 e r5 2026-12-12).
    const recusaProvada = recusaProvadaDoProvedor(resp.status, result);
    await finalizar({ status: "failed", retry_seguro: recusaProvada,
      erro: `HTTP ${resp.status} ${JSON.stringify(result).slice(0, 500)}` });
    return json({ error: recusaProvada ? "send_failed" : "send_incerto", status: resp.status, detail: result }, 502);
  }

  const waIdBruto = (result as { messages?: Array<{ id?: unknown }> } | null)?.messages?.[0]?.id;
  const waId = typeof waIdBruto === "string" && waIdBruto.trim() !== "" ? waIdBruto : null;
  if (!waId) {
    // 2xx fora do contrato (sem id): não dá para afirmar 'sent' nem reenviar.
    await finalizar({ status: "failed", retry_seguro: false, erro: "incerto: 2xx sem id de mensagem" });
    return json({ error: "send_incerto", detail: "provedor respondeu sem id de mensagem — confira antes de reenviar" }, 502);
  }
  const nowIso = new Date().toISOString();
  // Mensagem JÁ saiu: falha de persistência não falha o request (logar alto), padrão do whatsapp-send.
  const finalizouSent = await finalizar({ status: "sent", wa_message_id: waId, erro: null });
  const preview = renderTemplatePreview(t.corpo_referencia, paramsEnviados);
  const { error: msgErr } = await supabase.from("whatsapp_messages").insert({
    conversation_id: conv.id, wa_message_id: waId, direction: "out", type: "template",
    body: preview, status: "sent", sender_user_id: auth.via === "staff" ? auth.userId : null, wa_timestamp: nowIso,
  });
  const { error: convErr } = await supabase.from("whatsapp_conversations")
    .update({ last_message_at: nowIso, status: "aguardando_cliente" }).eq("id", conv.id);
  if (!finalizouSent || msgErr || convErr) {
    console.error("[whatsapp-send-template] persistência falhou (msg já enviada)", finalizouSent, msgErr, convErr);
  }
  return json({ ok: true, wa_message_id: waId, conversationId: conv.id, persisted: finalizouSent && !msgErr && !convErr });
});
