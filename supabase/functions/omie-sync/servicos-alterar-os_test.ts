// ServicosPrestados do AlterarOS com o desconto da linha (2.2 · B2). Testa o CÓDIGO REAL no Deno.
// Roda com: deno test --no-remote --allow-read=supabase/functions supabase/functions/omie-sync/servicos-alterar-os_test.ts
import { DESCONTO_ALTERAR_OS_RECUSADO, servicosDoAlterarOs } from "./servicos-alterar-os.ts";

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

Deno.test("B2 AlterarOS: legado sem desconto sai BYTE A BYTE como antes (cadastrado sem campo; avulso V/0)", () => {
  const out = servicosDoAlterarOs([
    { category: "Serra", quantity: 1, omie_codigo_servico: 501, unitPrice: 30, brandModel: "X1", notes: "n" },
    { category: "Faca especial", quantity: 2, unitPrice: 5, notes: "só obs" },
    { category: "A orçar", quantity: 1 },
  ]);
  assertEq(JSON.stringify(out), JSON.stringify([
    { nQtde: 1, nValUnit: 30, nCodServico: 501, cDadosAdicItem: "Marca/Modelo: X1 | Obs: n" },
    { nQtde: 2, nValUnit: 5, cCodServLC116: "14.01", cCodServMun: "01015", cDescServ: "Faca especial", cRetemISS: "N", cTribServ: "01", cTpDesconto: "V", nValorDesconto: 0, cDadosAdicItem: "só obs" },
    { nQtde: 1, nValUnit: 0, cCodServLC116: "14.01", cCodServMun: "01015", cDescServ: "A orçar", cRetemISS: "N", cTribServ: "01", cTpDesconto: "V", nValorDesconto: 0 },
  ]), "payload legado idêntico");
});

Deno.test("B2 AlterarOS: o desconto da linha vai ao Omie no cadastrado E no avulso (nunca 0 fixo)", () => {
  const out = servicosDoAlterarOs([
    { category: "Serra", quantity: 1, omie_codigo_servico: 501, unitPrice: 30, desconto: 1 },
    { category: "Faca", quantity: 2, unitPrice: 5, desconto: 2.5 },
    { category: "Serra", quantity: 1, omie_codigo_servico: 501, unitPrice: 30, desconto: 0 },
  ]);
  assertEq(out[0], { nQtde: 1, nValUnit: 30, nCodServico: 501, cTpDesconto: "V", nValorDesconto: 1 }, "cadastrado com desconto");
  assertEq(out[1].nValorDesconto, 2.5, "avulso com desconto");
  assertEq(out[2], { nQtde: 1, nValUnit: 30, nCodServico: 501 }, "desconto 0 materializado = sem campo, como o legado");
});

Deno.test("B2 AlterarOS: desconto = linha passa; maior que a linha ou ilegível LANÇA antes do HTTP", () => {
  assertEq(servicosDoAlterarOs([{ category: "F", quantity: 2, unitPrice: 4, desconto: 8 }])[0].nValorDesconto, 8, "= linha");
  lancaCom(() => servicosDoAlterarOs([{ category: "F", quantity: 1, unitPrice: 4, desconto: 4.01 }]), "desconto maior que a linha", "> linha");
  lancaCom(() => servicosDoAlterarOs([{ category: "F", quantity: 1, desconto: 1 }]), "desconto maior que a linha", "a orçar com desconto");
  for (const d of [null, "1", Number.NaN, -1, Number.POSITIVE_INFINITY, undefined]) {
    lancaCom(() => servicosDoAlterarOs([{ category: "F", quantity: 1, unitPrice: 30, desconto: d }]), `${DESCONTO_ALTERAR_OS_RECUSADO}: item 1 com desconto ilegível`, `ilegível ${String(d)}`);
  }
});
