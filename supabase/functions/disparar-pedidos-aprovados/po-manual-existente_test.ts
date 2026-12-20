import { igual } from "../_shared/harness-handler_test.ts";
import { type LinhaPoEspelho, mensagemPoManual, posManuaisDoProtocolo, protocoloConsultavel } from "./po-manual-existente.ts";

const po = (o: Partial<LinhaPoEspelho>): LinhaPoEspelho => ({
  numero_pedido: "1358",
  omie_codigo_pedido: 12222206168,
  omie_codigo_integracao: null,
  numero_contrato_fornecedor: "2157050",
  status: "CRIADO",
  ...o,
});

Deno.test("po manual: o caso #4955 — PO 1358 lançado à mão com o contrato TRAVA o disparo", () => {
  igual(posManuaisDoProtocolo([po({})], "2157050", 4955).map((p) => p.numero_pedido), ["1358"], "trava");
});

Deno.test("po manual: o PO AFI-<este id> é do próprio pedido e NÃO trava (recuperação do 'já cadastrado')", () => {
  igual(posManuaisDoProtocolo([po({ omie_codigo_integracao: " AFI-4955 " })], "2157050", 4955).length, 0, "próprio");
  igual(posManuaisDoProtocolo([po({ omie_codigo_integracao: "AFI-4956" })], "2157050", 4955).length, 1, "AFI de outro trava");
});

Deno.test("po manual: PO CANCELADO não trava; status ausente conta como vivo", () => {
  igual(posManuaisDoProtocolo([po({ status: "CANCELADO" })], "2157050", 4955).length, 0, "cancelado");
  igual(posManuaisDoProtocolo([po({ status: " cancelado " })], "2157050", 4955).length, 0, "caixa/espaço");
  igual(posManuaisDoProtocolo([po({ status: null })], "2157050", 4955).length, 1, "ausente ≠ cancelado");
});

Deno.test("po manual: contrato é TOKEN exato — composto vale para os dois, substring não vale", () => {
  igual(posManuaisDoProtocolo([po({ numero_contrato_fornecedor: "2157049 / 2157050" })], "2157050", 1).length, 1, "composto");
  igual(posManuaisDoProtocolo([po({ numero_contrato_fornecedor: "21570501" })], "2157050", 1).length, 0, "prefixo");
  igual(posManuaisDoProtocolo([po({ numero_contrato_fornecedor: "12157050" })], "2157050", 1).length, 0, "sufixo");
  igual(posManuaisDoProtocolo([po({ numero_contrato_fornecedor: null })], "2157050", 1).length, 0, "sem contrato");
  igual(posManuaisDoProtocolo([po({})], "", 1).length, 0, "protocolo vazio não casa contrato vazio");
});

Deno.test("po manual: protocolo consultável é só dígitos (o filtro do espelho é montado com ele)", () => {
  igual(protocoloConsultavel(" 2157050 "), "2157050", "trim");
  for (const v of [null, undefined, "", "21570,50", "2157050%", "a/b", "1".repeat(16)]) {
    igual(protocoloConsultavel(v), null, String(v));
  }
});

Deno.test("po manual: a mensagem cita o PO e não oferece disparo", () => {
  const m = mensagemPoManual("2157050", [po({})]);
  igual(m.includes("PO 1358") && m.includes("2157050") && m.includes("Nada foi enviado") && !m.includes("fora do app") && !m.includes("não é deste pedido"), true, m);
});
