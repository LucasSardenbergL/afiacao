import { createClient } from "npm:@supabase/supabase-js@2";
import { authorizeCronOrStaff } from "../_shared/auth.ts";
import { waCandidatosChave } from "../_shared/wa-inbound.ts";
import { conferirVetoParar, PRAZO_VETO_MS } from "../_shared/whatsapp-veto-parar.ts";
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

function is24hWindowOpen(lastInboundAt: string | null, now = new Date()): boolean {
  if (!lastInboundAt) return false;
  const t = new Date(lastInboundAt).getTime();
  return Number.isFinite(t) && now.getTime() - t < 24 * 60 * 60 * 1000;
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
  const { conversationId, text } = (typeof corpoBruto === "object" && corpoBruto !== null &&
    !Array.isArray(corpoBruto) ? corpoBruto : {}) as { conversationId?: string; text?: string };
  if (!conversationId || !text) return json({ error: "conversationId e text obrigatórios" }, 400);

  const supabase = createClient(SUPABASE_URL, SERVICE_KEY, { auth: { persistSession: false } });
  const { data: conv, error: cErr } = await supabase.from("whatsapp_conversations")
    .select("phone_e164, phone_key, opt_in_status, last_inbound_at").eq("id", conversationId).single();
  if (cErr || !conv) return json({ error: "conversa não encontrada" }, 404);

  // PARAR vale também para texto livre (decisão do founder, 24/12/2026): o próprio PARAR é inbound e
  // abria a janela de 24h. O consentimento é do TELEFONE: confere toda variante do número, como o template.
  const { phone_key, opt_in_status } = conv as { phone_key: string | null; opt_in_status: string | null };
  if (opt_in_status === "opt_out") return json({ error: "opt_out", detail: "cliente pediu PARAR" }, 409);
  const variantes = phone_key ? [...new Set([phone_key, ...waCandidatosChave(phone_key)])] : [];
  if (variantes.length === 0) return json({ error: "telefone da conversa ilegível" }, 400);
  const { data: bloqueios, error: bErr } = await supabase.from("whatsapp_conversations")
    .select("id").in("phone_key", variantes).eq("opt_in_status", "opt_out").limit(1);
  if (bErr) {
    console.error("[whatsapp-send] opt-out não conferido, nada enviado", bErr.code ?? "?"); // fail-closed
    return json({ error: "falha ao conferir opt-out" }, 500);
  }
  if ((bloqueios ?? []).length > 0) return json({ error: "opt_out", detail: "cliente pediu PARAR" }, 409);

  if (!is24hWindowOpen((conv as { last_inbound_at: string | null }).last_inbound_at)) {
    return json({ error: "window_closed", detail: "Janela de 24h fechada — use template (PR2)" }, 409);
  }

  const to = (conv as { phone_e164: string }).phone_e164.replace(/\D/g, "");
  // Um PARAR recebido cujo registro falhou ainda não virou opt_out, mas o banco já o conhece como pendência. Fica
  // colado no POST. O que for confirmado depois da foto desta consulta ainda pode cruzar com a mensagem (janela residual).
  const veto = await conferirVetoParar(
    supabase.rpc("whatsapp_envio_veto", { p_conversa: conversationId }).abortSignal(AbortSignal.timeout(PRAZO_VETO_MS)),
  );
  if (veto.decisao === "nao_conferido") {
    console.error("[whatsapp-send] PARAR não conferido, nada enviado", veto.erro);
    return json({ error: "falha ao conferir opt-out" }, 500);
  }
  if (veto.decisao === "vetado") {
    return veto.motivo === "opt_out"
      ? json({ error: "opt_out", detail: "cliente pediu PARAR" }, 409)
      : json({ error: "parada_pendente", motivo: veto.motivo,
        detail: "há mensagem recebida ainda não processada, e ela pode ser um pedido de PARAR — nada foi enviado" }, 409);
  }
  const resp = await fetch(`${D360_BASE}/messages`, {
    method: "POST",
    headers: { "Content-Type": "application/json", "D360-API-KEY": D360_KEY },
    body: JSON.stringify({ messaging_product: "whatsapp", to, type: "text", text: { body: text } }),
  });
  const result = await resp.json().catch(() => ({}));
  if (!resp.ok) {
    console.error("[whatsapp-send] 360dialog erro", resp.status, result);
    return json({ error: "send_failed", status: resp.status, detail: result }, 502);
  }
  const waId = (result as { messages?: Array<{ id?: string }> })?.messages?.[0]?.id ?? null;
  const nowIso = new Date().toISOString();
  // A mensagem JÁ foi enviada ao cliente. Se a persistência falhar, NÃO falhamos o request,
  // mas logamos alto e sinalizamos persisted=false (histórico pode ficar inconsistente).
  const { error: insErr } = await supabase.from("whatsapp_messages").insert({
    conversation_id: conversationId, wa_message_id: waId, direction: "out", type: "text",
    body: text, status: "sent", sender_user_id: auth.via === "staff" ? auth.userId : null, wa_timestamp: nowIso,
  });
  const { error: updErr } = await supabase.from("whatsapp_conversations")
    .update({ last_message_at: nowIso, status: "aguardando_cliente" }).eq("id", conversationId);
  if (insErr || updErr) console.error("[whatsapp-send] persistência falhou (msg já enviada)", insErr, updErr);

  return json({ ok: true, wa_message_id: waId, persisted: !insErr && !updErr });
});
