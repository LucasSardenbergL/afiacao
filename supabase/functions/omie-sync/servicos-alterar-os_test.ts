// ServicosPrestados do AlterarOS com o desconto da linha (2.2 · B2). Testa o CÓDIGO REAL no Deno.
// Roda com: deno test --no-remote --allow-read=supabase/functions supabase/functions/omie-sync/servicos-alterar-os_test.ts
import {
  DESCONTO_ALTERAR_OS_RECUSADO, descontosConferemComRecibo, pareamentoComRecibo, reciboPertenceAOs, servicosDoAlterarOs,
} from "./servicos-alterar-os.ts";

function assertEq(a: unknown, b: unknown, msg: string) {
  const ja = JSON.stringify(a), jb = JSON.stringify(b);
  if (ja !== jb) throw new Error(`FALHOU: ${msg} — esperado ${jb}, veio ${ja}`);
}
function lancaCom(f: () => unknown, marca: string, msg: string) {
  try {
    f();
  } catch (e) {
    const m = e instanceof Error ? e.message : String(e);
    if (!m.includes(marca)) throw new Error(`FALHOU: ${msg} — lançou outra coisa: ${m}`);
    return;
  }
  throw new Error(`FALHOU: ${msg} — não lançou`);
}

const L = (codigo: string | null, quantidade: number, desconto: number, descricao: string | null = null) => ({ codigo, descricao, quantidade, desconto });
const LEGADO_ESPERADO = [
  { nQtde: 1, nValUnit: 30, nCodServico: 501, cDadosAdicItem: "Marca/Modelo: X1 | Obs: n" },
  { nQtde: 2, nValUnit: 5, cCodServLC116: "14.01", cCodServMun: "01015", cDescServ: "Faca especial", cRetemISS: "N", cTribServ: "01", cTpDesconto: "V", nValorDesconto: 0, cDadosAdicItem: "só obs" },
  { nQtde: 1, nValUnit: 0, cCodServLC116: "14.01", cCodServMun: "01015", cDescServ: "A orçar", cRetemISS: "N", cTribServ: "01", cTpDesconto: "V", nValorDesconto: 0 },
];

Deno.test("B2 AlterarOS: legado sem desconto sai BYTE A BYTE como antes (cadastrado sem campo; avulso V/0)", () => {
  const out = servicosDoAlterarOs([
    { category: "Serra", quantity: 1, omie_codigo_servico: 501, unitPrice: 30, brandModel: "X1", notes: "n" },
    { category: "Faca especial", quantity: 2, unitPrice: 5, notes: "só obs" },
    { category: "A orçar", quantity: 1 },
  ], null);
  assertEq(JSON.stringify(out), JSON.stringify(LEGADO_ESPERADO), "payload legado idêntico");
});

Deno.test("B2 AlterarOS: SEM recibo o desconto do item é IGNORADO (Codex r1 P0 — o titular pode escrevê-lo)", () => {
  const out = servicosDoAlterarOs([
    { category: "Serra", quantity: 1, omie_codigo_servico: 501, unitPrice: 30, brandModel: "X1", notes: "n", desconto: 30 },
    { category: "Faca especial", quantity: 2, unitPrice: 5, notes: "só obs", desconto: 10 },
    { category: "A orçar", quantity: 1, desconto: null },
  ], null);
  assertEq(JSON.stringify(out), JSON.stringify(LEGADO_ESPERADO), "desconto injetado não chega ao Omie");
});

Deno.test("B2 AlterarOS: OS de recibo leva o desconto da linha (cadastrado E avulso; zero vai V/0)", () => {
  const out = servicosDoAlterarOs([
    { category: "Serra", quantity: 1, omie_codigo_servico: 501, unitPrice: 30, desconto: 1 },
    { category: "Faca", quantity: 2, unitPrice: 5, desconto: 2.5 },
    { category: "Serra", quantity: 1, omie_codigo_servico: 501, unitPrice: 31, desconto: 0 },
  ], [L("501", 1, 1), L(null, 2, 2.5, "Faca"), L("501", 1, 0)]);
  assertEq(out[0], { nQtde: 1, nValUnit: 30, nCodServico: 501, cTpDesconto: "V", nValorDesconto: 1 }, "cadastrado com desconto");
  assertEq(out[1].nValorDesconto, 2.5, "avulso com desconto");
  assertEq(out[2], { nQtde: 1, nValUnit: 31, nCodServico: 501, cTpDesconto: "V", nValorDesconto: 0 }, "zero explícito (repreço permitido)");
});

Deno.test("B2 AlterarOS: desconto que não confere com o recibo LANÇA antes do HTTP", () => {
  const it = [{ category: "Serra", quantity: 1, omie_codigo_servico: 501, unitPrice: 30, desconto: 25 }];
  lancaCom(() => servicosDoAlterarOs(it, [L("501", 1, 1)]), `${DESCONTO_ALTERAR_OS_RECUSADO}: os descontos do pedido não conferem com o recibo`, "25 ≠ 1");
  assertEq(descontosConferemComRecibo([{ ...it[0], desconto: 1 }], [L("501", 1, 1)]), true, "confere");
  assertEq(descontosConferemComRecibo([{ ...it[0], desconto: 1 }, { ...it[0], desconto: 1 }], [L("501", 1, 1), L("501", 1, 2)]), false, "repetido reusado");
  assertEq(descontosConferemComRecibo([{ ...it[0], desconto: 1, quantity: 2 }], [L("501", 1, 1)]), false, "quantidade ≠");
  assertEq(descontosConferemComRecibo([{ category: "Serra", quantity: 1, omie_codigo_servico: 501, unitPrice: 30 }], [L("501", 1, 0)]), true, "ausente = 0");
  assertEq(descontosConferemComRecibo([], []), false, "vazio");
});

Deno.test("B2 AlterarOS: desconto acima do BRUTO lança — inclusive por meio centavo (comparação exata)", () => {
  const rec = (d: number) => [L(null, 1, d, "F")];
  assertEq(servicosDoAlterarOs([{ category: "F", quantity: 2, unitPrice: 4, desconto: 8 }], [L(null, 2, 8, "F")])[0].nValorDesconto, 8, "= linha");
  lancaCom(() => servicosDoAlterarOs([{ category: "F", quantity: 1, unitPrice: 9.996, desconto: 10 }], rec(10)), "desconto maior que a linha", "9,996 − 10 (meio centavo)");
  lancaCom(() => servicosDoAlterarOs([{ category: "F", quantity: 1, desconto: 1 }], rec(1)), "com preço desconhecido", "a orçar com desconto");
  for (const d of [null, "1", Number.NaN, -1, Number.POSITIVE_INFINITY, undefined]) {
    lancaCom(() => servicosDoAlterarOs([{ category: "F", quantity: 1, unitPrice: 30, desconto: d }], rec(0)), `${DESCONTO_ALTERAR_OS_RECUSADO}: os descontos do pedido não conferem`, `ilegível ${String(d)}`);
  }
});

Deno.test("B2 index.ts: somente_etapa só em OS de recibo, pelo MAPA operacional, antes de montar/ler serviços e recibo", async () => {
  const fonte = await Deno.readTextFile(new URL("./index.ts", import.meta.url));
  const ini = fonte.indexOf("async function alterarOrdemServicoOmie(");
  const corpo = fonte.slice(ini, fonte.indexOf("\n}\n", ini));
  const etapa = corpo.indexOf(
    "if (order.somente_etapa === true && osData.recibo_id) {\n" +
      '    const etapa = mapearStatusEtapa(String(order.status ?? ""));\n' +
      "    if (etapa === null) return { success: true, nCodOS, cNumOS };\n" +
      "    const r = await alterarEtapaOS(nCodOS, etapa);",
  );
  assertEq(etapa > 0, true, "ramo só-etapa: recibo_id + mapearStatusEtapa + null sem HTTP");
  assertEq(etapa < corpo.indexOf("servicosDoAlterarOs(") && etapa < corpo.indexOf('from("pedido_recibo_conta")'), true, "antes dos serviços e do recibo");
  const leitura = corpo.indexOf('.select("linhas, account, os_order_id, erp_id")');
  const ident = corpo.indexOf("if (!reciboPertenceAOs(rec, orderId, nCodOS)) {");
  assertEq(leitura > 0 && ident > leitura && ident < corpo.indexOf("servicosDoAlterarOs("), true, "identidade do recibo antes dos serviços");
});

Deno.test("B2 AlterarOS (Codex r2 #5): o que sai é a LINHA pareada — código, descrição, quantidade e desconto", () => {
  // código em TEXTO no item confere como código (não como avulso) e sai o nCodServico da linha.
  const out = servicosDoAlterarOs([
    { category: "Serra", quantity: 1, omie_codigo_servico: "501" as unknown as number, unitPrice: 30, desconto: 1 },
    { category: " Faca ", quantity: 2, unitPrice: 5, desconto: 2.5 },
  ], [L(null, 2, 2.5, "Faca"), L("501", 1, 1)]);
  assertEq(out[0], { nQtde: 1, nValUnit: 30, nCodServico: 501, cTpDesconto: "V", nValorDesconto: 1 }, "texto → código da linha");
  assertEq(out[1].cDescServ, "Faca", "descrição da linha, não a category crua");
  assertEq(out[1].nQtde, 2, "quantidade da linha");
  // texto "501" NÃO confere com avulso de descrição "501" nem com outra linha sem código.
  assertEq(pareamentoComRecibo([{ category: "Serra", quantity: 1, omie_codigo_servico: "501" as unknown as number }], [L(null, 1, 0, "Serra")]), null, "código ≠ avulso");
  lancaCom(() => servicosDoAlterarOs([{ category: "X", quantity: 1, omie_codigo_servico: "abc" as unknown as number, unitPrice: 1 }], [L("abc", 1, 0)]),
    "código de serviço inválido", "código não numérico");
});

Deno.test("B2 AlterarOS (Codex r2 #3/#5): preço de TODA linha de recibo é validado — desconhecido/negativo nunca vira 0", () => {
  for (const u of [undefined, null, -1, Number.NaN, "30"]) {
    lancaCom(() => servicosDoAlterarOs([{ category: "Serra", quantity: 1, omie_codigo_servico: 501, unitPrice: u as number, desconto: 0 }], [L("501", 1, 0)]),
      "com preço desconhecido ou inválido", `unitário ${String(u)}`);
  }
  assertEq(servicosDoAlterarOs([{ category: "Serra", quantity: 1, omie_codigo_servico: 501, unitPrice: 0, desconto: 0 }], [L("501", 1, 0)])[0].nValUnit, 0, "zero EXPLÍCITO vale");
});

Deno.test("B2 reciboPertenceAOs (Codex r2 #4): o recibo tem de ser desta conta, deste pedido e desta OS do Omie", () => {
  const ok = { account: "afiacao", os_order_id: "o1", erp_id: 777 };
  assertEq(reciboPertenceAOs(ok, "o1", 777), true, "mesma OS");
  assertEq(reciboPertenceAOs({ ...ok, erp_id: "777" }, "o1", 777), true, "bigint em texto");
  assertEq(reciboPertenceAOs({ ...ok, os_order_id: "o2" }, "o1", 777), false, "outro pedido");
  assertEq(reciboPertenceAOs({ ...ok, erp_id: 778 }, "o1", 777), false, "outra OS");
  assertEq(reciboPertenceAOs({ ...ok, account: "oben" }, "o1", 777), false, "outra conta");
  assertEq(reciboPertenceAOs({ ...ok, erp_id: null }, "o1", 777), false, "sem OS");
  assertEq(reciboPertenceAOs(null, "o1", 777), false, "ausente");
});
