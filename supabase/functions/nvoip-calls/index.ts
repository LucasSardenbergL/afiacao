// DESLIGADA em 2026-12-23 (decisão do founder, scanner Lovable lote 9). Era o click-to-call da Nvoip:
// ligar, encerrar, histórico e saldo, com a credencial da central. Nenhuma tela a usa — a telefonia do
// app é o WebRTC (`src/hooks/useCallBackend.ts`; ramal em `nvoip-sip-creds`, que segue no ar).
//
// Responde 410 sem tocar Nvoip nem banco. O gate e a sonda ficam: é pela sonda que se prova que o
// desligamento está servindo. O marcador de edge aposentada (o que o /fecho lê) só entra depois dessa
// prova — antes, ele calaria o deploy que instala o próprio desligamento.
import { authorizeCronOrStaff } from "../_shared/auth.ts";
import { classificarSonda, EFEITO, erroSondaAmbigua, respostaSonda, VERSAO } from "./versao.ts";

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers":
    "authorization, x-client-info, apikey, content-type, x-supabase-client-platform, x-supabase-client-platform-version, x-supabase-client-runtime, x-supabase-client-runtime-version",
};

const json = (corpo: unknown, status: number) =>
  new Response(JSON.stringify(corpo), {
    status,
    headers: { ...corsHeaders, "Content-Type": "application/json" },
  });

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") {
    return new Response(null, { headers: corsHeaders });
  }
  const auth = await authorizeCronOrStaff(req);
  if (!auth.ok) return auth.response;

  const corpo: unknown = await req.json().catch(() => ({}));
  const decisaoSonda = classificarSonda(corpo);
  if (decisaoSonda.tipo === "sonda") return json(respostaSonda(VERSAO), 200);
  if (decisaoSonda.tipo === "ambiguo") {
    return json({ ok: false, versao: VERSAO, error: erroSondaAmbigua(decisaoSonda.valor, EFEITO) }, 400);
  }

  return json({
    ok: false,
    codigo: "NVOIP_CALLS_DESLIGADA",
    error: "Esta função foi desligada. As ligações saem pela Central de Telefonia do app.",
  }, 410);
});
