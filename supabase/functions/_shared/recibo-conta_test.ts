// Testa o CÓDIGO REAL de recibo-conta.ts no runtime real (Deno).
// Roda com: deno test --no-remote supabase/functions/_shared/recibo-conta_test.ts
// Cada caso casa a MARCA do ramo (texto da mensagem / valor exato), nunca só "lançou".
import {
  chaveDaLinha,
  chaveOsV2,
  conferirReciboParaEnvio,
  decidirVeredito,
  decimalDeCentavos,
  decimalNormalizado,
  itensConferemComRecibo,
  itensPvDoRecibo,
  type LinhaRecibo,
  lerOsOmie,
  lerPedidoOmie,
  mesmoMulticonjunto,
  type ReciboEnvio,
  recusaSemRecibo,
  totalDoReciboCentavos,
} from "./recibo-conta.ts";

function assert(cond: unknown, msg: string): asserts cond {
  if (!cond) throw new Error(`FALHOU: ${msg}`);
}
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

const L = (codigo: string | null, quantidade: number, unitario: number | null, cor: string | null = null): LinhaRecibo => ({
  codigo, descricao: null, quantidade, unitario, desconto: 0, cor, x: {},
});

Deno.test("decimal normalizado: 7,1200 ≡ 7,12; texto e número; não finito lança", () => {
  assertEq(decimalNormalizado(7.12), "7.12", "número");
  assertEq(decimalNormalizado("7.1200"), "7.12", "texto com zeros à direita");
  assertEq(decimalNormalizado("10.00260"), "10.0026", "zeros à direita no meio");
  assertEq(decimalNormalizado(3), "3", "inteiro");
  assertEq(decimalNormalizado(null), null, "ausente ≠ zero");
  lancaCom(() => decimalNormalizado(Number.NaN), "não finito", "NaN lança");
  lancaCom(() => decimalNormalizado("7,12"), "ilegível", "vírgula decimal não é aceita (fail-closed)");
});

Deno.test("multiconjunto: [A,A,B]×[A,B,B] diverge; permutação confere; vermelho×azul diverge", () => {
  const a = L("101", 1, 5), b = L("102", 1, 5);
  const k = (ls: LinhaRecibo[]) => ls.map((l) => chaveDaLinha(l, true));
  assertEq(mesmoMulticonjunto(k([a, a, b]), k([a, b, b])), false, "[A,A,B] × [A,B,B]");
  assertEq(mesmoMulticonjunto(k([a, a, b]), k([b, a, a])), true, "permutação");
  assertEq(mesmoMulticonjunto(k([L("101", 2, 5)]), k([a, a])), false, "[1,1] ≠ [2]");
  const verm = L("301", 1, 712.49, "Cor: 10 - VERMELHO"), azul = L("301", 1, 712.49, "Cor: 20 - AZUL");
  assertEq(mesmoMulticonjunto(k([verm]), k([azul])), false, "vermelho × azul ao mesmo preço");
  assertEq(chaveDaLinha(L("7", 1, 7.12), true), chaveDaLinha({ codigo: "7", quantidade: 1, unitario: Number("7.1200") }, true), "7,1200 ≡ 7,12");
});

Deno.test("F1: 3.001 / 71.249 / 2.024 / 2.025 centavos (soma das linhas arredondadas)", () => {
  assertEq(totalDoReciboCentavos([L("1", 2, 10.0026), L("2", 1, 9.9974)]), 3001, "2×10,0026 + 1×9,9974");
  assertEq(totalDoReciboCentavos([L("1", 100, 7.1249)]), 71249, "100×7,1249");
  assertEq(totalDoReciboCentavos([L("5", 2, 10.121)]), 2024, "OS 2×10,121");
  assertEq(totalDoReciboCentavos([L("5", 2, 10.124)]), 2025, "OS 2×10,124");
  assertEq(totalDoReciboCentavos([L("5", 1, 30), L(null, 1, null)]), null, "a orçar → null, nunca soma parcial");
  assertEq(decimalDeCentavos(3001), "30.01", "centavos → numeric");
  assertEq(decimalDeCentavos(5), "0.05", "centavos < 10");
});

Deno.test("veredito: confirmada só com linhas iguais E valor ao centavo; a orçar nunca confirmada", () => {
  const recibo = { linhas: [L("101", 2, 10.0026), L("102", 1, 9.9974)], total_completo: true, total_enviado: "30.01" };
  const erp = [{ codigo: "102", quantidade: 1, unitario: 9.9974 }, { codigo: "101", quantidade: 2, unitario: 10.0026 }];
  assertEq(decidirVeredito(recibo, { linhas: erp, valorCentavos: 3001 }), "confirmada", "iguais (permutação) e 30,01");
  assertEq(decidirVeredito(recibo, { linhas: erp, valorCentavos: 3000 }), "divergente", "valor arredondado no fim (30,00)");
  assertEq(decidirVeredito(recibo, { linhas: null, valorCentavos: 3001 }), "pendente", "só PID/valor sem linhas → pendente");
  assertEq(decidirVeredito(recibo, { linhas: erp, valorCentavos: null }), "pendente", "sem valor → pendente");
  const orcar = { linhas: [L("5", 2, 10.121), { ...L(null, 1, null), descricao: "Faca" }], total_completo: false, total_enviado: null };
  assertEq(
    decidirVeredito(orcar, {
      linhas: [{ codigo: "5", quantidade: 2, unitario: 10.121 }, { codigo: null, descricao: "Faca", quantidade: 1, unitario: 0 }],
      valorCentavos: 2024,
    }),
    "pendente",
    "OS parcialmente a orçar com linhas iguais nunca é confirmada",
  );
});

Deno.test("leitura do ConsultarPedido: linhas, cor do obs_item, valor; peça ilegível = inconclusiva", () => {
  const consulta = {
    pedido_venda_produto: {
      cabecalho: { codigo_pedido: 9001, codigo_cliente: 1001 },
      det: [
        { produto: { codigo_produto: 301, quantidade: 1, valor_unitario: 712.49 }, observacao: { obs_item: "Cor: 10 - VERMELHO" },
          inf_adic: { dados_adicionais_item: "Cor: 10 - VERMELHO | OC: 55" } },
        { produto: { codigo_produto: 101, quantidade: 2, valor_unitario: 10.0026 }, inf_adic: { numero_pedido_compra: "OC1" } },
      ],
      total_pedido: { valor_total_pedido: 732.50 },
    },
  };
  const l = lerPedidoOmie(consulta);
  assertEq(l.motivo, null, "leitura completa");
  assertEq(l.valorCentavos, 73250, "valor_total_pedido em centavos");
  assertEq(l.linhas?.[0].cor, "Cor: 10 - VERMELHO", "cor do obs_item");
  assertEq(l.linhas?.[1].cor, null, "sem cor");
  const semValor = lerPedidoOmie({ pedido_venda_produto: { det: consulta.pedido_venda_produto.det } });
  assertEq([semValor.valorCentavos, semValor.motivo], [null, "ConsultarPedido sem valor_total_pedido"], "sem total → inconclusiva");
  const ruim = lerPedidoOmie({ pedido_venda_produto: { det: [{ produto: { codigo_produto: "x" } }], total_pedido: { valor_total_pedido: 1 } } });
  assertEq([ruim.linhas, ruim.motivo], [null, "item do PV ilegível"], "item ilegível → sem linhas (nunca linha inventada)");
});

Deno.test("leitura do ConsultarOS: serviço por código, avulso por descrição, nValorTotal", () => {
  const l = lerOsOmie({
    Cabecalho: { nCodOS: 1, nValorTotal: 20.24 },
    ServicosPrestados: [{ nCodServico: 501, nQtde: 2, nValUnit: 10.121 }, { cDescServ: "Faca especial", nQtde: 1, nValUnit: 0 }],
  });
  assertEq(l.valorCentavos, 2024, "nValorTotal");
  assertEq(l.linhas?.map((x) => [x.codigo, x.descricao]), [["501", null], [null, "Faca especial"]], "código × descrição");
  assertEq(lerOsOmie({ Cabecalho: { nValorTotal: 1 } }).motivo, "ConsultarOS sem ServicosPrestados", "sem serviços → inconclusiva");
});

Deno.test("itens do PV a partir do recibo: cor congelada tem de ser a do payload", () => {
  const rot = (i: { tint_cor_id?: string | null; tint_nome_cor?: string | null }) =>
    i.tint_cor_id && i.tint_nome_cor ? `Cor: ${i.tint_cor_id} - ${i.tint_nome_cor}` : null;
  const linha: LinhaRecibo = { ...L("301", 1, 712.49, "Cor: 10 - VERMELHO"), x: { tint_cor_id: "10", tint_nome_cor: "VERMELHO", descricao: "TINTA QT" } };
  assertEq(itensPvDoRecibo([linha], rot)[0], {
    omie_codigo_produto: 301, quantidade: 1, valor_unitario: 712.49, descricao: "TINTA QT", tint_cor_id: "10", tint_nome_cor: "VERMELHO",
  }, "item montado do recibo");
  lancaCom(() => itensPvDoRecibo([{ ...linha, x: { tint_cor_id: "20", tint_nome_cor: "AZUL" } }], rot), "Recibo incoerente", "cor do x ≠ cor congelada");
  lancaCom(() => itensPvDoRecibo([L("301", 1, null)], rot), "fora do que o PV aceita", "PV sem unitário");
  assertEq(itensConferemComRecibo([{ omie_codigo_produto: 301, quantidade: 1, valor_unitario: 712.49 }], [linha]), true, "revisão = recibo");
  assertEq(itensConferemComRecibo([{ omie_codigo_produto: 301, quantidade: 2, valor_unitario: 712.49 }], [linha]), false, "revisão ≠ recibo");
  const vermelho = { omie_codigo_produto: 301, quantidade: 1, valor_unitario: 712.49, tint_cor_id: "10", tint_nome_cor: "VERMELHO" };
  assertEq(itensConferemComRecibo([vermelho], [linha], rot), true, "com cor: vermelho = vermelho");
  assertEq(itensConferemComRecibo([{ ...vermelho, tint_cor_id: "20", tint_nome_cor: "AZUL" }], [linha], rot), false, "com cor: azul ≠ vermelho");
  assertEq(itensConferemComRecibo([{ ...vermelho, tint_cor_id: undefined, tint_nome_cor: undefined }], [linha], rot), false, "com cor: sem cor ≠ vermelho");
});

Deno.test("chave da OS v2: fixa por order_id, igual ao SQL (private.recibo_chave_os_v2)", async () => {
  assertEq(await chaveOsV2("00000000-0000-0000-0000-000000000001"), "OS_82d8c002791d3a6a147305", "paridade com o SQL");
  assertEq(await chaveOsV2("00000000-0000-0000-0000-000000000001".toUpperCase()), "OS_82d8c002791d3a6a147305", "caixa não muda a chave");
  let lancou = "";
  try {
    await chaveOsV2("nao-e-uuid");
  } catch (e) {
    lancou = e instanceof Error ? e.message : String(e);
  }
  assert(lancou.includes("order_id inválido"), `order_id inválido lança (${lancou})`);
});

Deno.test("recibo para envio: conta, estado e vínculo conferidos antes de qualquer efeito", () => {
  const r = { account: "oben", estado: "aberta", sales_order_id: "so1", os_order_id: null } as unknown as ReciboEnvio;
  assertEq(conferirReciboParaEnvio(r, { account: "oben", salesOrderId: "so1" }), null, "confere");
  assertEq(conferirReciboParaEnvio(r, { account: "colacor", salesOrderId: "so1" }), "recibo da conta oben, envio da conta colacor", "conta");
  assertEq(conferirReciboParaEnvio({ ...r, estado: "confirmada" }, { account: "oben", salesOrderId: "so1" }), "recibo confirmada não despacha", "terminal");
  assertEq(conferirReciboParaEnvio(r, { account: "oben", salesOrderId: "so2" }), "recibo de outro pedido", "vínculo");
});

Deno.test("leitura do ERP fail-closed: desconto percentual, cor fora do obs_item, total com fração de centavo", () => {
  const pv = (produto: Record<string, unknown>, extra: Record<string, unknown> = {}, total = 100) => ({
    pedido_venda_produto: { det: [{ produto: { codigo_produto: 101, quantidade: 1, valor_unitario: 100, ...produto }, ...extra }], total_pedido: { valor_total_pedido: total } },
  });
  assertEq(lerPedidoOmie(pv({ percentual_desconto: 10 })).motivo, "desconto do PV sem valor legível", "10% sem o valor → inconclusiva (não desconto 0)");
  assertEq(lerPedidoOmie(pv({ percentual_desconto: 10, valor_desconto: 10 })).linhas?.[0].desconto, 10, "com o valor em reais lê o valor");
  const COR_ILEGIVEL = "cor do PV ilegível ou discordante entre obs_item e dados_adicionais_item";
  assertEq(lerPedidoOmie(pv({}, { inf_adic: { dados_adicionais_item: "Cor: 20 - AZUL" } })).motivo, COR_ILEGIVEL, "cor só no dados_adicionais_item");
  assertEq(lerPedidoOmie(pv({}, { observacao: { obs_item: "Cor: Azul" }, inf_adic: { dados_adicionais_item: "Cor: Vermelho | OC: 10" } })).motivo,
    COR_ILEGIVEL, "obs azul × NF vermelho");
  assertEq(lerPedidoOmie(pv({}, { observacao: { obs_item: "Cor: Azul" } })).motivo, COR_ILEGIVEL, "cor só no obs_item (a NF sairia sem)");
  assertEq(lerPedidoOmie(pv({}, { observacao: { obs_item: "COR:Azul" }, inf_adic: { dados_adicionais_item: "COR:Azul" } })).linhas?.[0].cor,
    "COR:Azul", "gramática do importador: 'COR:' sem caixa é cor (nunca 'sem cor')");
  assertEq(lerPedidoOmie(pv({}, { observacao: { obs_item: "Cor: 10 - AZUL - QT" }, inf_adic: { dados_adicionais_item: "Cor: 10 - AZUL - QT | OC: 7" } })).linhas?.[0].cor,
    "Cor: 10 - AZUL - QT", "a embalagem fica no rótulo");
  assertEq(lerPedidoOmie(pv({}, { observacao: { obs_item: "Cor:" }, inf_adic: { dados_adicionais_item: "Cor: | OC: 3" } })).motivo,
    COR_ILEGIVEL, "'Cor:' vazio nos dois campos = ilegível (nunca conclusiva)");
  assertEq(lerPedidoOmie(pv({}, { inf_adic: { dados_adicionais_item: "OC 123" } })).motivo, null, "OC sem cor não atrapalha");
  assertEq(lerPedidoOmie(pv({}, {}, 100.004)).valorCentavos, null, "100,004 não vira 100,00");
  assertEq(lerPedidoOmie(pv({}, {}, 100.000000001)).valorCentavos, null, "100,000000001 não vira 100,00 (sem tolerância)");
  assertEq(lerPedidoOmie(pv({}, {}, 150000000.02)).valorCentavos, 15000000002, "valor grande exato em centavos é lido");
  const os = (s: Record<string, unknown>) => lerOsOmie({ Cabecalho: { nValorTotal: 30 }, ServicosPrestados: [{ nCodServico: 5, nQtde: 1, nValUnit: 30, ...s }] });
  assertEq(os({ cTpDesconto: "P", nValorDesconto: 10 }).motivo, "desconto da OS sem valor legível", "OS com desconto percentual");
  assertEq(os({ nAliqDesconto: 10 }).motivo, "desconto da OS sem valor legível", "OS com alíquota sem valor");
  assertEq(os({ cTpDesconto: "V", nValorDesconto: 0 }).motivo, null, "OS sem desconto lê");
});

Deno.test("B4a: recusaSemRecibo — só o documento de rascunho recusa; erro e resposta ilegível recusam (fail-closed)", async () => {
  const chamadas: Array<[string, Record<string, unknown>]> = [];
  const db = (data: unknown, error: { code?: string; message: string } | null = null) => ({
    rpc(nome: string, args: Record<string, unknown>) {
      chamadas.push([nome, args]);
      return Promise.resolve({ data, error });
    },
  });
  assertEq(await recusaSemRecibo(db(false), { salesOrderId: "so-1" }), null, "PV legado segue");
  assertEq(chamadas[0][0], "recibo_exigido", "pergunta ao banco");
  assertEq(JSON.stringify(chamadas[0][1]), JSON.stringify({ p_sales_order_id: "so-1" }), "PV vai como p_sales_order_id");
  assertEq(await recusaSemRecibo(db(false), { orderId: "os-1" }), null, "OS legada segue");
  assertEq(JSON.stringify(chamadas[1][1]), JSON.stringify({ p_order_id: "os-1" }), "OS vai como p_order_id");
  const pv = await recusaSemRecibo(db(true), { salesOrderId: "so-2" });
  assert(pv !== null && pv.startsWith("Envio recusado: o pedido so-2 nasceu do envio por recibo"), `PV de rascunho recusa: ${pv}`);
  const os = await recusaSemRecibo(db(true), { orderId: "os-2" });
  assert(os !== null && os.startsWith("Envio recusado: a OS os-2 nasceu do envio por recibo"), `OS de rascunho recusa: ${os}`);
  const err = await recusaSemRecibo(db(null, { code: "PGRST202", message: "nao achei" }), { salesOrderId: "so-3" });
  assert(err !== null && err.includes("não consegui conferir") && err.includes("PGRST202"), `erro recusa: ${err}`);
  for (const ilegivel of [null, "true", 1, {}]) {
    const r = await recusaSemRecibo(db(ilegivel), { salesOrderId: "so-4" });
    assert(r !== null && r.includes("resposta ilegível"), `resposta ${JSON.stringify(ilegivel)} recusa: ${r}`);
  }
});
