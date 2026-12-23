// Segundo degrau do gate: humano só passa se for MASTER; cron e service_role seguem.
//
// Por que existe: `authorizeCronOrStaff` aceita employee, e a edge depois escreve com service_role.
// Onde o banco reserva a ação ao master (compras: `private.cap_compras_escrever`), a edge virava o
// atalho que a RLS nega (scanner Lovable, lote 8, 2026-12-22).
//
// Mora FORA do `auth.ts` de propósito: aquele arquivo é importado por ~100 edges, e mudar um byte
// dele mudaria o fingerprint de todas.
//
// Ordem de uso: authorizeCronOrStaff → sonda de versão → ESTE gate → qualquer leitura ou escrita.
import { type AuthResult, authorizeMaster, corsHeaders } from "./auth.ts";

/** `null` = pode seguir. `Response` = recusa pronta para devolver. */
export async function recusarHumanoNaoMaster(
  req: Request,
  auth: AuthResult,
  acao: string,
): Promise<Response | null> {
  if (!auth.ok) return auth.response;
  if (auth.via === "cron" || auth.via === "service_role") return null;

  const master = await authorizeMaster(req);
  // O mesmo humano nas duas leituras: papel revogado ou troca de identidade no meio = recusa.
  if (master.ok && master.via === "staff" && master.userId && master.userId === auth.userId) return null;

  const mensagem = `Só o master pode ${acao}.`;
  return new Response(JSON.stringify({ ok: false, error: mensagem, mensagem }), {
    status: 403,
    headers: { ...corsHeaders, "Content-Type": "application/json" },
  });
}
