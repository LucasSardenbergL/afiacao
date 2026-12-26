// Edge `telefonia-turn-creds` — credencial TURN efêmera para a ligação pelo navegador (Fase 7, F3).
// Plano: docs/superpowers/plans/2026-12-13-telefonia-fase-7-infra.md.
//
// Provedor: Cloudflare Realtime TURN. Secrets (o founder cadastra): CLOUDFLARE_TURN_KEY_ID e
// CLOUDFLARE_TURN_KEY_API_TOKEN. Sem eles → 200 `ok:false` + `turn_nao_configurado` e o front segue
// com STUN: esta edge pode estar no ar DORMENTE. É 200 de propósito: o editor do Lovable mostra "O app
// encontrou um erro" para todo não-2xx de edge, e a busca roda no boot de qualquer página.
//
// Quem recebe: staff COM ramal próprio (vendor_sip_credentials). Quem não tem ramal não liga, então
// não precisa de relay (Codex, 2026-12-13). O cron alcança só a sonda.
import { authorizeCronOrStaff, corsHeaders } from "../_shared/auth.ts";
import { expiraEm, filtrarIceServers, montarPedidoCloudflare, TTL_SEGUNDOS } from "./nucleo.ts";
import { classificarSonda, EFEITO, erroSondaAmbigua, respostaSonda, VERSAO } from "./versao.ts";

const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), {
    status,
    // A credencial é por pessoa e expira: nenhum cache intermediário guarda.
    headers: { ...corsHeaders, "Content-Type": "application/json", "Cache-Control": "no-store" },
  });

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") {
    return new Response(null, { headers: corsHeaders });
  }

  const auth = await authorizeCronOrStaff(req);
  if (!auth.ok) return auth.response;

  // SONDA DE VERSÃO — depois do gate e ANTES de qualquer leitura de ramal ou chamada à Cloudflare.
  const corpoBruto: unknown = req.method === "POST" ? await req.json().catch(() => ({})) : {};
  const decisaoSonda = classificarSonda(corpoBruto);
  if (decisaoSonda.tipo === "sonda") return json(respostaSonda(VERSAO), 200);
  if (decisaoSonda.tipo === "ambiguo") {
    return json({ ok: false, versao: VERSAO, error: erroSondaAmbigua(decisaoSonda.valor, EFEITO) }, 400);
  }

  if (!auth.userId) {
    return json({ ok: false, codigo: "sem_usuario", error: "Credencial TURN é por vendedor" }, 403);
  }

  const supabaseUrl = Deno.env.get("SUPABASE_URL");
  const serviceRole = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  if (!supabaseUrl || !serviceRole) {
    return json({ ok: false, codigo: "ambiente_incompleto", error: "Ambiente da edge incompleto" }, 500);
  }

  try {
    // Ramal próprio: mesma fonte da `nvoip-sip-creds`. Leitura falhou → 500, nunca credencial.
    const ramalRes = await fetch(
      `${supabaseUrl}/rest/v1/vendor_sip_credentials?user_id=eq.${encodeURIComponent(auth.userId)}&select=user_id&limit=1`,
      { headers: { apikey: serviceRole, Authorization: `Bearer ${serviceRole}` } },
    );
    if (!ramalRes.ok) {
      await ramalRes.body?.cancel();
      return json({ ok: false, codigo: "falha_ramal", error: "Falha ao ler o ramal SIP" }, 500);
    }
    const ramais = await ramalRes.json() as unknown[];
    if (!Array.isArray(ramais) || ramais.length === 0) {
      return json({ ok: false, codigo: "sem_ramal", error: "Sem ramal SIP próprio" }, 403);
    }

    const keyId = Deno.env.get("CLOUDFLARE_TURN_KEY_ID");
    const token = Deno.env.get("CLOUDFLARE_TURN_KEY_API_TOKEN");
    if (!keyId || !token) {
      return json({ ok: false, codigo: "turn_nao_configurado", error: "TURN ainda não configurado" });
    }

    const { url, init } = montarPedidoCloudflare(keyId, token, TTL_SEGUNDOS);
    const cfRes = await fetch(url, { ...init, signal: AbortSignal.timeout(5000) });
    if (!cfRes.ok) {
      await cfRes.body?.cancel();
      console.error("telefonia-turn-creds: Cloudflare respondeu", cfRes.status);
      return json({ ok: false, codigo: `cloudflare_${cfRes.status}`, error: "Provedor TURN recusou" }, 502);
    }
    const filtro = filtrarIceServers(await cfRes.json().catch(() => null));
    if (!filtro.ok) {
      return json({ ok: false, codigo: filtro.codigo, error: "Resposta do provedor TURN inválida" }, 502);
    }
    return json({ ok: true, iceServers: filtro.iceServers, expiraEm: expiraEm(Date.now(), TTL_SEGUNDOS) });
  } catch (err) {
    const codigo = err instanceof DOMException && err.name === "TimeoutError" ? "timeout" : "excecao";
    console.error("telefonia-turn-creds:", codigo);
    return json({ ok: false, codigo, error: "Erro ao emitir credencial TURN" }, 502);
  }
});
