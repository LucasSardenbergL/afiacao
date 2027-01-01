import { createClient } from "npm:@supabase/supabase-js@2";
import { authorizeCronOrStaff } from "../_shared/auth.ts";
import { waChaveTelefone } from "../_shared/wa-inbound.ts";
import { conferirVetoParar, PRAZO_VETO_MS } from "../_shared/whatsapp-veto-parar.ts";
import { recusaProvada } from "./recusa.ts";
import { classificarSonda, EFEITO, erroSondaAmbigua, respostaSonda, VERSAO } from "./versao.ts";

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { ...corsHeaders, "Content-Type": "application/json" } });

const SUPABASE_URL = Deno.env.get("SUPABASE_URL")!;
const SERVICE_KEY = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
const D360_BASE = Deno.env.get("D360_BASE_URL")!;
const D360_KEY = Deno.env.get("D360_API_KEY")!;

const PRAZO_RESERVA_MS = 5_000;
const PRAZO_POST_MS = 15_000;
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

// Até 5 min no futuro é relógio do provedor adiantado; além disso o dado não prova janela nenhuma.
function is24hWindowOpen(lastInboundAt: string | null, now = Date.now()): boolean {
  if (!lastInboundAt) return false;
  const idade = now - new Date(lastInboundAt).getTime();
  return Number.isFinite(idade) && idade > -5 * 60 * 1000 && idade < 24 * 60 * 60 * 1000;
}

// O destino sai da CHAVE (a que o veto confere), nunca do phone_e164 cru: '33987654321' sem '+' é DDD 33 na chave e
// França no POST. E o phone_e164, lido como internacional, tem de dar a mesma chave: se não der, não se sabe de quem é
// o número, e completar com 55 poderia escrever a um desconhecido.
function destino(phoneKey: string | null, phoneE164: string | null): string | null {
  if (!phoneKey || !phoneE164 || !/^\+\d{8,15}$/.test(phoneE164) || waChaveTelefone(phoneE164) !== phoneKey) return null;
  if (/^\+\d{8,15}$/.test(phoneKey)) return phoneKey.slice(1);
  return /^\d{10,11}$/.test(phoneKey) ? `55${phoneKey}` : null;
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response(null, { status: 204, headers: corsHeaders });

  const auth = await authorizeCronOrStaff(req);
  if (!auth.ok) return auth.response;

  // ⚠️ SONDA DE VERSÃO — vem ANTES do gate seguinte de propósito: ela não dispara nada, e é pelo
  // `x-cron-secret` que o founder a alcança sem abrir o app (o gate de auth decide por comparação
  // de env pura ⇒ IO-free). Daqui pra frente a edge envia WhatsApp de verdade ao cliente.
  // Corpo lido UMA vez — `req.json()` não se consome duas. Ver versao.ts / _shared/sonda-versao.ts.
  const corpoBruto: unknown = req.method === "POST" ? await req.json().catch(() => ({})) : {};
  const decisaoSonda = classificarSonda(corpoBruto);
  if (decisaoSonda.tipo === "sonda") return json(respostaSonda(VERSAO), 200);
  if (decisaoSonda.tipo === "ambiguo") {
    return json({ ok: false, versao: VERSAO, error: erroSondaAmbigua(decisaoSonda.valor, EFEITO) }, 400);
  }
  // Envio de WhatsApp é ação de staff (ou automação service_role). Cron não envia texto livre.
  if (auth.via === "cron") return json({ error: "forbidden", detail: "apenas staff ou service_role" }, 403);

  // Já parseado acima (para a sonda). Normaliza não-objeto para {} — preserva o comportamento
  // antigo de `.catch(() => ({}))` sem deixar um body `null` quebrar os acessos.
  const { conversationId, text, chave } = (typeof corpoBruto === "object" && corpoBruto !== null &&
    !Array.isArray(corpoBruto) ? corpoBruto : {}) as { conversationId?: unknown; text?: unknown; chave?: unknown };
  if (typeof conversationId !== "string" || !conversationId || typeof text !== "string" || !text.trim()) {
    return json({ error: "conversationId e text obrigatórios" }, 400);
  }
  // Sem a chave da intenção não há como saber se é reenvio. Tela antiga para de enviar até atualizar.
  if (typeof chave !== "string" || !UUID.test(chave)) return json({ error: "chave_obrigatoria" }, 400);

  const supabase = createClient(SUPABASE_URL, SERVICE_KEY, { auth: { persistSession: false } });

  // 1. RESERVA, antes de qualquer recusa: o reenvio de algo que já saiu tem de ouvir "já saiu", não "janela fechada".
  // `nada_enviado: true` só vai quando se PROVA que esta intenção não saiu; sem ele a tela guarda a chave.
  const { data: linhas, error: rErr } = await supabase.rpc("whatsapp_texto_reservar", {
    p_chave: chave, p_conversa: conversationId, p_texto: text, p_usuario: auth.via === "staff" ? auth.userId : null,
  }).abortSignal(AbortSignal.timeout(PRAZO_RESERVA_MS));
  const reserva = (!rErr && Array.isArray(linhas) && linhas.length === 1 ? linhas[0] : null) as
    | { resultado?: string; envio_id?: string | null; status_existente?: string | null; wa_message_id?: string | null }
    | null;
  const envioId = reserva?.envio_id ?? null;
  if (reserva?.resultado === "conversa_inexistente") return json({ error: "conversa não encontrada", nada_enviado: true }, 404);
  if (reserva?.resultado === "conflito_payload") return json({ error: "conflito_payload" }, 409);
  if (reserva?.resultado === "duplicado") {
    const st = reserva.status_existente;
    if (st === "enviado" || st === "enviado_sem_historico") {
      return json({ ok: true, duplicado: true, wa_message_id: reserva.wa_message_id ?? null, persisted: st === "enviado" });
    }
    if (st === "recusado") return json({ error: "recusado", nada_enviado: true }, 409);
    // ainda sem desfecho: a tela guarda a chave e pergunta de novo; só o incerto é definitivo
    return json({ error: st === "em_voo" ? "em_andamento" : "send_incerto" }, 409);
  }
  if (reserva?.resultado !== "reservado" || !envioId) {
    console.error("[whatsapp-send] reserva não conferida, nada enviado", rErr?.code ?? reserva?.resultado ?? "?");
    return json({ error: "reserva_nao_conferida" }, 500);
  }

  // Se a gravação falhar, a linha fica em_voo e o texto segue bloqueado: nunca o contrário.
  const finalizar = async (status: string, waId: string | null, erro: string | null) => {
    for (let i = 0; i < 2; i++) {
      const { data, error } = await supabase.rpc("whatsapp_texto_finalizar",
        { p_envio: envioId, p_status: status, p_wa_id: waId, p_erro: erro }).abortSignal(AbortSignal.timeout(PRAZO_RESERVA_MS));
      if (!error) {
        if (data !== true && i === 0) console.error("[whatsapp-send] envio já estava finalizado", envioId, status);
        return;
      }
      console.error("[whatsapp-send] desfecho não gravado", envioId, status, error.code ?? "?");
    }
  };
  // Só antes do POST, ou com recusa provada do provedor.
  const recusar = async (corpo: { error: string; [k: string]: unknown }, status: number) => {
    await finalizar("recusado", null, corpo.error);
    return json({ ...corpo, nada_enviado: true }, status);
  };
  const incerto = async (erro: string) => {
    console.error("[whatsapp-send] envio incerto", envioId, erro);
    await finalizar("incerto", null, erro);
    return json({ error: "send_incerto" }, 502);
  };

  const { data: conv, error: cErr } = await supabase.from("whatsapp_conversations")
    .select("phone_e164, phone_key, opt_in_status, last_inbound_at").eq("id", conversationId)
    .abortSignal(AbortSignal.timeout(PRAZO_RESERVA_MS)).maybeSingle();
  if (cErr || !conv) return await recusar({ error: "falha ao ler conversa" }, 500);
  const c = conv as { phone_e164: string | null; phone_key: string | null; opt_in_status: string | null; last_inbound_at: string | null };

  // PARAR vale também para texto livre (decisão do founder, 24/12/2026): o próprio PARAR é inbound e abria a janela.
  // Aqui só a própria conversa; as outras do mesmo telefone são do veto, que conhece as variantes de verdade.
  if (c.opt_in_status === "opt_out") return await recusar({ error: "opt_out", detail: "cliente pediu PARAR" }, 409);
  const to = destino(c.phone_key, c.phone_e164);
  if (!to) return await recusar({ error: "telefone_incoerente", detail: "telefone da conversa não confere com a chave" }, 409);

  // 2. VETO colado no POST, sobre o telefone do POST. Um PARAR recebido cujo registro falhou ainda não virou opt_out, mas o
  // banco já o conhece. O que for confirmado depois da foto desta consulta ainda pode cruzar com a mensagem (janela residual).
  const veto = await conferirVetoParar(
    supabase.rpc("whatsapp_texto_veto", { p_envio: envioId, p_chave_telefone: c.phone_key })
      .abortSignal(AbortSignal.timeout(PRAZO_VETO_MS)),
  );
  if (veto.decisao === "nao_conferido") {
    console.error("[whatsapp-send] PARAR não conferido, nada enviado", veto.erro);
    return await recusar({ error: "falha ao conferir opt-out" }, 500);
  }
  if (veto.decisao === "vetado") {
    if (veto.motivo === "opt_out") return await recusar({ error: "opt_out", detail: "cliente pediu PARAR" }, 409);
    if (veto.motivo === "telefone_mudou") return await recusar({ error: "telefone_incoerente", detail: "o telefone da conversa mudou" }, 409);
    return await recusar({ error: "parada_pendente", motivo: veto.motivo,
      detail: "há mensagem recebida ainda não processada, e ela pode ser um pedido de PARAR — nada foi enviado" }, 409);
  }
  // Por último, sem IO depois: a espera da reserva e do veto pode ter atravessado as 24 h.
  if (!is24hWindowOpen(c.last_inbound_at)) {
    return await recusar({ error: "window_closed", detail: "Janela de 24h fechada — use template (PR2)" }, 409);
  }

  // 3. POST: daqui em diante só recusa PROVADA diz que não saiu.
  let resp: Response;
  let result: unknown;
  try {
    resp = await fetch(`${D360_BASE}/messages`, {
      method: "POST",
      redirect: "error",
      signal: AbortSignal.timeout(PRAZO_POST_MS),
      headers: { "Content-Type": "application/json", "D360-API-KEY": D360_KEY },
      body: JSON.stringify({ messaging_product: "whatsapp", to, type: "text", text: { body: text } }),
    });
    result = await resp.json().catch(() => null);
  } catch (e) {
    return await incerto(`rede:${(e as Error)?.name ?? "?"}`);
  }
  if (!resp.ok) {
    if (!recusaProvada(resp.status, result)) return await incerto(`http_${resp.status}`);
    console.error("[whatsapp-send] 360dialog recusou", resp.status, result);
    return await recusar({ error: "send_failed", status: resp.status, detail: result }, 502);
  }
  const idBruto = (result as { messages?: Array<{ id?: unknown }> } | null)?.messages?.[0]?.id;
  const waId = typeof idBruto === "string" ? idBruto.trim() : "";
  if (!waId) return await incerto("aceite_sem_id");

  const nowIso = new Date().toISOString();
  // A mensagem JÁ foi enviada ao cliente. Se a persistência falhar, NÃO falhamos o request,
  // mas logamos alto e sinalizamos persisted=false. É só sobre a MENSAGEM: o reenvio da mesma chave responde igual.
  const { error: insErr } = await supabase.from("whatsapp_messages").insert({
    conversation_id: conversationId, wa_message_id: waId, direction: "out", type: "text",
    body: text, status: "sent", sender_user_id: auth.via === "staff" ? auth.userId : null, wa_timestamp: nowIso,
  });
  const { error: updErr } = await supabase.from("whatsapp_conversations")
    .update({ last_message_at: nowIso, status: "aguardando_cliente" }).eq("id", conversationId);
  if (insErr || updErr) console.error("[whatsapp-send] persistência falhou (msg já enviada)", insErr, updErr);
  await finalizar(insErr ? "enviado_sem_historico" : "enviado", waId, null);

  return json({ ok: true, wa_message_id: waId, persisted: !insErr });
});
