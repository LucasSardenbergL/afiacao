// Edge: whatsapp-status-pedido — aviso transacional (utility) de status de pedido, PR-5 do programa
// Canal WhatsApp (docs/historico/programa-canal-whatsapp.md). DORMENTE e fail-closed até TRÊS
// gates ficarem verdes: whatsapp_status_pedido_config.ativo (decisão do founder), template
// colacor_status_pedido ativo (aprovação Meta) e secrets D360_BASE_URL/D360_API_KEY presentes.
//
// Fluxo (cron a cada 10 min, 07:00–19:50 BRT — migration 20261211140100):
//  1. gates → RPC whatsapp_status_pedido_reivindicar(gates_ok, limite): corte de ativação,
//     expiração (>24h ou anterior à liberação), reivindicação atômica com token e revalidação.
//  2. decisão PURA por candidato (decisao.ts): estado atual, idade do pedido, consentimento, dados.
//  3. envio pela edge whatsapp-send-template (service_role) — ela faz a reserva idempotente pela
//     dedupeKey, o veto de opt-out por todas as variantes do número e o teto diário.
//  4. desfecho gravado no ledger SÓ com o token da reivindicação (1 escritor por evento).
// Nenhum id de pedido vem do body: os candidatos saem só da RPC.
import { createClient } from "npm:@supabase/supabase-js@2";
import { authorizeCronOrStaff } from "../_shared/auth.ts";
import { recusarHumanoNaoMaster } from "../_shared/gate-master.ts";
import { classificarSonda, EDGE, EFEITO, erroSondaAmbigua, FONTE, respostaSonda, VERSAO } from "./versao.ts";
import { type Candidato, decidir, type Desfecho, desfechoDoEnvio, TEMPLATE_NOME } from "./decisao.ts";

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type, x-cron-secret",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const json = (body: Record<string, unknown>, status = 200) =>
  new Response(JSON.stringify({ ...body, versao: VERSAO, edge: EDGE, fonte: FONTE }), {
    status,
    headers: { ...corsHeaders, "Content-Type": "application/json" },
  });

const LIMITE_POR_EXECUCAO = 10;
const TIMEOUT_ENVIO_MS = 12_000;

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response(null, { status: 204, headers: corsHeaders });

  const auth = await authorizeCronOrStaff(req);
  if (!auth.ok) return auth.response;
  // Humano só master (P2 da revisão dos lotes 8 a 11, 25/12/2026): nenhuma tela chama; o cron segue passando.
  const recusaMaster = await recusarHumanoNaoMaster(req, auth, "avisar o cliente do status do pedido");
  if (recusaMaster) return recusaMaster;

  // Sonda de versão ANTES de qualquer efeito (ver versao.ts / _shared/sonda-versao.ts).
  const corpoBruto: unknown = req.method === "POST" ? await req.json().catch(() => ({})) : {};
  const decisaoSonda = classificarSonda(corpoBruto);
  if (decisaoSonda.tipo === "sonda") return json(respostaSonda(VERSAO), 200);
  if (decisaoSonda.tipo === "ambiguo") {
    return json({ ok: false, error: erroSondaAmbigua(decisaoSonda.valor, EFEITO) }, 400);
  }

  const supabaseUrl = Deno.env.get("SUPABASE_URL");
  const serviceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  if (!supabaseUrl || !serviceKey) return json({ ok: false, error: "ambiente sem SUPABASE_URL/SERVICE_ROLE" }, 500);
  const supabase = createClient(supabaseUrl, serviceKey, { auth: { persistSession: false } });

  // ---- Gates (cada leitura com erro = fail-closed: trata como vermelho) ----
  const motivos: string[] = [];
  const { data: cfg, error: cfgErr } = await supabase.from("whatsapp_status_pedido_config")
    .select("ativo").eq("id", true).maybeSingle();
  if (cfgErr) return json({ ok: false, error: "falha ao ler config", detail: cfgErr.message }, 500);
  if (!(cfg as { ativo?: boolean } | null)?.ativo) motivos.push("config_inativa");

  const { data: tpl, error: tplErr } = await supabase.from("whatsapp_templates")
    .select("ativo").eq("nome", TEMPLATE_NOME).maybeSingle();
  if (tplErr) return json({ ok: false, error: "falha ao ler template", detail: tplErr.message }, 500);
  const templateAtivo = (tpl as { ativo?: boolean } | null)?.ativo === true;
  if (!templateAtivo) motivos.push("template_inativo");

  const secretsOk = Boolean(Deno.env.get("D360_BASE_URL")) && Boolean(Deno.env.get("D360_API_KEY"));
  if (!secretsOk) motivos.push("secrets_d360_ausentes");

  // A RPC roda mesmo dormente: com gate vermelho ela só desfaz a liberação (corte da próxima ativação)
  // e devolve zero linhas.
  const { data: linhas, error: rpcErr } = await supabase.rpc("whatsapp_status_pedido_reivindicar", {
    p_gates_externos_ok: templateAtivo && secretsOk,
    p_limite: LIMITE_POR_EXECUCAO,
  });
  if (rpcErr) return json({ ok: false, error: "falha ao reivindicar", detail: rpcErr.message }, 500);
  if (motivos.length > 0) return json({ ok: true, dormente: true, motivos });

  const candidatos = (Array.isArray(linhas) ? linhas : []) as Candidato[];
  const resumo: Record<string, number> = {};
  const conta = (k: string) => {
    resumo[k] = (resumo[k] ?? 0) + 1;
  };

  // Grava o desfecho só na reivindicação DESTA execução (id + token + ainda pendente).
  const finalizar = async (c: Candidato, campos: Record<string, unknown>): Promise<boolean> => {
    const { data, error } = await supabase.from("whatsapp_status_pedido_eventos").update(campos)
      .eq("id", c.evento_id).eq("reivindicacao_token", c.reivindicacao_token).is("desfecho", null)
      .select("id");
    const ok = !error && Array.isArray(data) && data.length === 1;
    if (!ok) console.error("[whatsapp-status-pedido] desfecho não gravou 1 linha", c.evento_id, error?.code ?? "0 linhas");
    return ok;
  };
  const agoraIso = () => new Date().toISOString();

  for (const c of candidatos) {
    const d = decidir(c);
    if (d.acao === "pular") {
      conta(`pulado:${d.motivo}`);
      await finalizar(c, { desfecho: "pulado", desfecho_motivo: d.motivo, desfecho_em: agoraIso() });
      continue;
    }

    let httpStatus: number | null = null;
    let corpo: unknown = null;
    const ctrl = new AbortController();
    const timer = setTimeout(() => ctrl.abort(), TIMEOUT_ENVIO_MS);
    try {
      const resp = await fetch(`${supabaseUrl}/functions/v1/whatsapp-send-template`, {
        method: "POST",
        headers: { "Content-Type": "application/json", Authorization: `Bearer ${serviceKey}` },
        body: JSON.stringify({
          templateNome: TEMPLATE_NOME,
          phoneE164: d.telefone,
          dedupeKey: d.dedupeKey,
          bodyParams: d.bodyParams,
          origem: "status_pedido",
        }),
        signal: ctrl.signal,
        redirect: "error",
      });
      httpStatus = resp.status;
      corpo = await resp.json().catch(() => null);
    } catch (e) {
      // Sem resposta: não sei se a reserva aconteceu → não decido (desfechoDoEnvio(null) = manter).
      console.error("[whatsapp-status-pedido] envio sem resposta", c.evento_id, e instanceof Error ? e.name : "erro");
    } finally {
      clearTimeout(timer);
    }

    const r: Desfecho = desfechoDoEnvio(httpStatus, corpo);
    if ("manter" in r) {
      conta(`mantido:${r.motivo}`);
      continue;
    }
    if (r.desfecho === null) {
      conta(`liberado:${r.motivo}`);
      await finalizar(c, { reivindicado_em: null, reivindicacao_token: null });
      continue;
    }
    conta(`${r.desfecho}:${r.desfecho === "enviado" ? "ok" : r.motivo.split(":")[0]}`);
    await finalizar(c, {
      desfecho: r.desfecho,
      desfecho_motivo: r.motivo,
      desfecho_em: agoraIso(),
      wa_message_id: r.desfecho === "enviado" ? r.waMessageId : null,
      template_send_id: r.desfecho === "duplicata" ? r.templateSendId : null,
    });
  }

  return json({ ok: true, dormente: false, candidatos: candidatos.length, resumo });
});
