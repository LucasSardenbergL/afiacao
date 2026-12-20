// `process-nfe` — DESLIGADA no Recebimento Fase 1 · PR 1.4 (efetivação única, plano 2026-12-13, D2).
//
// Era a aba "Manual" de /admin/estoque/recebimento: concluía o recebimento NO OMIE por número de NF
// (AlterarRecebimento → AlterarEtapaRecebimento → ConcluirRecebimento) SEM o lock, a intenção no
// ledger, os gates de lote/conversão e a reconsulta da `omie-nfe-recebimento` — um 2º caminho que
// contornava qualquer gate novo (Codex challenge 2026-12-14). Uso medido em prod: 0 execuções na
// trilha (`nfe_recebimento_manual_trilha`) desde 2026-10-21.
//
// Por que 410 no SERVIDOR e não só tirar o botão: front velho em cache do service worker, aba aberta
// ou chamada direta autenticada continuariam efetivando. Daqui nada vai ao Omie. A sonda e o gate
// ficam (a sonda é como se confirma que ESTE bundle está no ar).
import { authorizeCronOrStaff } from "../_shared/auth.ts";
import { classificarSonda, EFEITO, erroSondaAmbigua, respostaSonda, VERSAO } from "./versao.ts";

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers":
    "authorization, x-client-info, apikey, content-type, x-supabase-client-platform, x-supabase-client-platform-version, x-supabase-client-runtime, x-supabase-client-runtime-version",
};

function json(corpo: unknown, status = 200): Response {
  return new Response(JSON.stringify(corpo), { status, headers: { ...corsHeaders, "Content-Type": "application/json" } });
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response(null, { headers: corsHeaders });
  const __auth = await authorizeCronOrStaff(req);
  if (!__auth.ok) return __auth.response;

  let corpoBruto: unknown = {};
  try {
    corpoBruto = await req.json();
  } catch {
    corpoBruto = {};
  }
  const decisaoSonda = classificarSonda(corpoBruto);
  if (decisaoSonda.tipo === "sonda") return json(respostaSonda(VERSAO));
  if (decisaoSonda.tipo === "ambiguo") return json({ error: erroSondaAmbigua(decisaoSonda.valor, EFEITO), versao: VERSAO }, 400);

  // `steps`/`error`/`desfecho` no formato que a tela antiga lê, para o operador com front velho ver
  // o motivo em vez de "non-2xx".
  const mensagem =
    "A aba Manual não efetiva mais NF-e direto no Omie. Atualize o app: busque a NF na aba Manual e " +
    "confira/efetive pelo fluxo de conferência (efetivação única, com lock e gates).";
  return json({
    steps: [{ step: 0, description: "Recebimento pela aba Manual desligado", status: "error", detail: mensagem }],
    error: mensagem,
    desfecho: "recusado",
    versao: VERSAO,
  }, 410);
});
