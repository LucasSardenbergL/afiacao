// A conciliação grava só se o pedido está no estado que ela leu: noutra aba, o master pode tê-lo cancelado.
// Roda com: deno test --no-remote --allow-read=supabase/functions supabase/functions/conciliar-pedido-portal/
import { igual, instalarHarness } from "../_shared/harness-handler_test.ts";

const h = instalarHarness();
await import("./index.ts");

const LIDO = {
  id: 9, empresa: "OBEN", fornecedor_nome: "RENNER SAYERLACK S/A", status: "falha_envio",
  status_envio_portal: "indeterminado_requer_conciliacao", portal_protocolo: null, omie_pedido_compra_id: "55",
};

/** Banco falso: devolve o pedido lido e, no PATCH, as linhas que ainda estavam naquele estado. */
async function conciliar(linhasGravadas: unknown[]) {
  h.limpar();
  h.responderForaDoGate((r) => {
    const objeto = (r.headers.get("Accept") ?? "").includes("vnd.pgrst.object");
    const corpo = r.method === "PATCH" ? linhasGravadas : r.method === "GET" ? (objeto ? LIDO : [LIDO]) : [];
    return new Response(JSON.stringify(corpo), { status: 200, headers: { "Content-Type": "application/json" } });
  });
  const resp = await h.handler()(
    new Request("https://ref-de-teste.supabase.co/functions/v1/conciliar-pedido-portal", {
      method: "POST",
      headers: { Authorization: "Bearer jwt-master", "Content-Type": "application/json" },
      body: JSON.stringify({ pedido_id: 9, protocolo: "123456" }),
    }),
  );
  const patch = h.chamadasForaDoGate().find((r) => r.method === "PATCH");
  return {
    status: resp.status,
    texto: await resp.text(),
    protocoloLido: patch ? new URL(patch.url).searchParams.get("portal_protocolo") : null,
    filtro: patch ? new URL(patch.url).searchParams.get("status_envio_portal") : null,
    auditou: h.chamadasForaDoGate().some((r) => r.method === "POST" && r.url.includes("pedidos_portal_tentativas")),
  };
}

const opcoes = { sanitizeOps: false, sanitizeResources: false };

Deno.test({ ...opcoes, name: "pedido mudou durante a conciliação: 409, sem auditoria de sucesso", fn: async () => {
  const r = await conciliar([]);
  igual(r.filtro, "eq.indeterminado_requer_conciliacao", "grava só no estado lido");
  igual(r.protocoloLido, "is.null", "não sobrescreve protocolo gravado no meio");
  igual(r.status, 409, r.texto);
  igual(r.texto.includes("mudou de estado durante a conciliação"), true, "marca do ramo");
  igual(r.auditou, false, "nada de sucesso registrado");
} });

Deno.test({ ...opcoes, name: "controle: pedido no estado lido concilia e registra", fn: async () => {
  const r = await conciliar([{ id: 9 }]);
  igual(r.status, 200, r.texto);
  igual(r.auditou, true, "auditoria gravada");
} });
