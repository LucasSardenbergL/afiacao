// deno test --no-remote --allow-read=supabase/functions supabase/functions/disparar-pedidos-aprovados/
import { igual } from "../_shared/harness-handler_test.ts";
import { classificarConsultaPo } from "./consulta-po.ts";

const corpo = async (arquivo: string) => {
  const t = await Deno.readTextFile(new URL(arquivo, import.meta.url));
  const i = t.indexOf("/** O que a consulta dirigida");
  const fim = t.indexOf("/** Linha do pedido que a edge");
  if (i < 0) throw new Error(`marca do espelho ausente em ${arquivo}`);
  return t.slice(i, fim < 0 ? undefined : fim).trimEnd();
};

Deno.test("consulta do PO: o espelho é idêntico ao da edge sayerlack-encerrar-cancelado-portal", async () => {
  igual(await corpo("./consulta-po.ts"), await corpo("../sayerlack-encerrar-cancelado-portal/decisao.ts"), "os dois textos");
});

Deno.test("consulta do PO: só a negativa que cita ESTE código é ausência", () => {
  const tipo = (f: string) => classificarConsultaPo({ status: 500, corpo: { faultstring: f }, faultstring: f }, null, "AFI-501").tipo;
  igual(
    ["ERROR: Pedido não cadastrado para o Código de Integração [AFI-501] !", "ERROR: Pedido não cadastrado", "Pedido não cadastrado [AFI-5010]", "Timeout"].map(tipo),
    ["ausente", "indeterminado", "indeterminado", "indeterminado"],
    "veredito",
  );
});
