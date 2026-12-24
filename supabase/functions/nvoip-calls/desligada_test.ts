// A edge desligada recusa as 5 ações antigas, para qualquer papel, sem tocar Nvoip nem banco.
import { ENV_TESTE, igual, instalarHarness } from "../_shared/harness-handler_test.ts";

const h = instalarHarness({ ...ENV_TESTE });
await import("./index.ts");

for (const credencial of ["Bearer jwt-master", "Bearer jwt-employee"]) {
  for (const action of ["make_call", "check_call", "end_call", "call_history", "check_balance"]) {
    Deno.test(`${action} com ${credencial} → 410 e zero efeito`, async () => {
      h.limpar();
      const r = await h.handler()(
        new Request(`${ENV_TESTE.SUPABASE_URL}/functions/v1/nvoip-calls`, {
          method: "POST",
          headers: { "content-type": "application/json", Authorization: credencial },
          body: JSON.stringify({ action, called: "3199999999", callId: "1" }),
        }),
      );
      igual(r.status, 410, "status");
      igual((await r.text()).includes("NVOIP_CALLS_DESLIGADA"), true, "marca do ramo");
      igual(h.chamadasForaDoGate().length, 0, "zero chamada fora do gate");
    });
  }
}
