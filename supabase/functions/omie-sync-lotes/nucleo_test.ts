import { igual } from "../_shared/harness-handler_test.ts";
import {
  classificarPagina,
  decidirContas,
  desfechoRpc,
  dataOuNull,
  ListagemLotesInvalida,
  montarSnapshot,
  numeroOuNull,
  textoOuNull,
} from "./nucleo.ts";

const assertEquals = (recebido: unknown, esperado: unknown) => igual(recebido, esperado, "valor");
/** Exige que `fn` lance ESTA classe (a marca do ramo), não "qualquer erro". Devolve o erro para casar a mensagem. */
function assertThrows(fn: () => unknown, Classe: typeof ListagemLotesInvalida): ListagemLotesInvalida {
  try {
    fn();
  } catch (e) {
    if (e instanceof Classe) return e;
    throw new Error(`lançou outra coisa: ${e instanceof Error ? `${e.name}: ${e.message}` : String(e)}`);
  }
  throw new Error("devia ter lançado ListagemLotesInvalida e não lançou");
}

// Formato real re-medido em 2026-12-14 (valores sintéticos, chaves e tipos do Omie).
const FIM = (n: number) => ({
  nPagina: 0, nTotPaginas: 0, nRegistros: 0, nTotRegistros: 0, listaLotes: null,
  cCodStatus: "1010", cDesStatus: `Não existem registros para a página [${n}].`,
});
const lote = (id: number, extra: Record<string, unknown> = {}) => ({
  cCodAgregacao: "", cNumLote: "1", cObs: "", dDataFabricacao: "18/04/2026", dDataValidade: "18/04/2027",
  nIdLocal: 8686372976, nIdLote: id, nQuantDisponivel: 1, nQuantEntrada: 1, nQuantReservada: 0, nQuantSaida: 0,
  nSaldoLote: 1, ...extra,
});
const item = (cod: number, lotes: unknown[] = []) => ({
  ident: { cCodIntProd: "", cCodProduto: `SKU${cod}`, cDescrProduto: "x", nCodProd: cod }, lotes,
});
const PAGINA = (itens: unknown[], total = itens.length) => ({
  nPagina: 1, nTotPaginas: 1, nRegistros: itens.length, nTotRegistros: total, listaLotes: itens,
  cCodStatus: "0", cDesStatus: "Consulta efetuada com sucesso.",
});

Deno.test("1010 na página 1 é fim (Colacor: zero lotes é resposta válida)", () => {
  assertEquals(classificarPagina(FIM(1), 1), { tipo: "fim" });
});

Deno.test("1010 depois de uma página com dados fecha a listagem (Oben, página 2)", () => {
  assertEquals(classificarPagina(FIM(2), 2).tipo, "fim");
});

Deno.test("status 0 com lista vazia é a página vazia = fim", () => {
  assertEquals(classificarPagina(PAGINA([]), 3).tipo, "fim");
});

Deno.test("página com dados devolve os itens e o total declarado", () => {
  const v = classificarPagina(PAGINA([item(1), item(2)], 60), 1);
  assertEquals(v.tipo === "dados" ? [v.itens.length, v.totalDeclarado] : null, [2, 60]);
});

Deno.test("status fora do contrato LANÇA (nunca vira fim)", () => {
  const e = assertThrows(() => classificarPagina({ ...FIM(1), cCodStatus: "5001" }, 1), ListagemLotesInvalida);
  assertEquals(e.message.includes("cCodStatus fora do contrato (5001)"), true);
});

Deno.test("resposta sem cCodStatus (o `{}` de gateway) LANÇA", () => {
  const e = assertThrows(() => classificarPagina({}, 1), ListagemLotesInvalida);
  assertEquals(e.message.includes("cCodStatus fora do contrato (undefined)"), true);
});

Deno.test("1010 com itens é contraditório e LANÇA", () => {
  const e = assertThrows(() => classificarPagina({ ...FIM(1), listaLotes: [item(1)] }, 1), ListagemLotesInvalida);
  assertEquals(e.message.includes("status 1010 com 1 itens"), true);
});

Deno.test("1010 que DECLARA registros é contraditório e LANÇA (não apaga o snapshot)", () => {
  const e = assertThrows(() => classificarPagina({ ...FIM(1), nTotRegistros: 60 }, 1), ListagemLotesInvalida);
  assertEquals(e.message.includes("fim declarando registros (nRegistros 0, nTotRegistros 60)"), true);
});

Deno.test("status 0 com lista vazia na página 1 declarando registros LANÇA", () => {
  const e = assertThrows(() => classificarPagina(PAGINA([], 60), 1), ListagemLotesInvalida);
  assertEquals(e.message.includes("fim declarando registros (nRegistros 0, nTotRegistros 60)"), true);
});

Deno.test("produto sem a chave `lotes` LANÇA (ausente não é lista vazia)", () => {
  const e = assertThrows(() => montarSnapshot([{ itens: [{ ident: { nCodProd: 10 } }], totalDeclarado: 1 }], 2), ListagemLotesInvalida);
  assertEquals(e.message.includes("lotes ausente ou não é array"), true);
});

Deno.test("ausente ≠ zero: número, texto e data", () => {
  assertEquals([numeroOuNull(undefined), numeroOuNull(""), numeroOuNull("abc"), numeroOuNull(NaN)], [null, null, null, null]);
  assertEquals([numeroOuNull(0), numeroOuNull(1.62), numeroOuNull("0.81"), numeroOuNull(-2)], [0, 1.62, 0.81, -2]);
  assertEquals([textoOuNull(""), textoOuNull("  "), textoOuNull(null), textoOuNull(" 1 ")], [null, null, null, "1"]);
  assertEquals([dataOuNull("18/04/2026"), dataOuNull("31/02/2026"), dataOuNull(""), dataOuNull("2026-04-18")], ["2026-04-18", null, null, null]);
});

Deno.test("snapshot: produto sem lote entra na lista de produtos; lote normalizado", () => {
  const s = montarSnapshot([{ itens: [item(10, [lote(500, { nSaldoLote: 1.62, nQuantEntrada: 2.43, nQuantSaida: 0.81 })]), item(11)], totalDeclarado: 2 }], 2);
  assertEquals(s.produtos.map((p) => p.n_cod_prod), [10, 11]);
  assertEquals(s.produtos[0].c_cod_int_prod, null);
  assertEquals(s.lotes, [{
    n_id_lote: 500, n_id_local: 8686372976, n_cod_prod: 10, c_num_lote: "1", d_fabricacao: "2026-04-18",
    d_validade: "2027-04-18", n_quant_entrada: 2.43, n_quant_saida: 0.81, n_saldo_lote: 1.62, n_quant_reservada: 0,
    n_quant_disponivel: 1, c_cod_agregacao: null, c_obs: null,
  }]);
  assertEquals([s.paginas, s.datasIlegiveis], [2, 0]);
});

Deno.test("snapshot: campo ausente do lote fica null, nunca 0", () => {
  const { nSaldoLote: _s, ...semSaldo } = lote(501);
  const s = montarSnapshot([{ itens: [item(10, [semSaldo])], totalDeclarado: 1 }], 2);
  assertEquals(s.lotes[0].n_saldo_lote, null);
});

Deno.test("snapshot: data ilegível vira null e é contada", () => {
  const s = montarSnapshot([{ itens: [item(10, [lote(502, { dDataValidade: "99/99/2026" })])], totalDeclarado: 1 }], 2);
  assertEquals([s.lotes[0].d_validade, s.datasIlegiveis], [null, 1]);
});

Deno.test("snapshot: produto repetido entre páginas LANÇA (página que andou)", () => {
  const e = assertThrows(() => montarSnapshot([{ itens: [item(10)], totalDeclarado: 2 }, { itens: [item(10)], totalDeclarado: 2 }], 3), ListagemLotesInvalida);
  assertEquals(e.message.includes("produto 10 repetido"), true);
});

Deno.test("snapshot: lote repetido no mesmo local LANÇA", () => {
  const e = assertThrows(() => montarSnapshot([{ itens: [item(10, [lote(7), lote(7)])], totalDeclarado: 1 }], 2), ListagemLotesInvalida);
  assertEquals(e.message.includes("lote 7 no local 8686372976 repetido"), true);
});

Deno.test("snapshot: chave do lote ilegível LANÇA (sem nIdLocal não há chave)", () => {
  const e = assertThrows(() => montarSnapshot([{ itens: [item(10, [lote(8, { nIdLocal: null })])], totalDeclarado: 1 }], 2), ListagemLotesInvalida);
  assertEquals(e.message.includes("nIdLocal ilegível"), true);
});

Deno.test("snapshot: total declarado ≠ produtos lidos LANÇA", () => {
  const e = assertThrows(() => montarSnapshot([{ itens: [item(10), item(11)], totalDeclarado: 60 }], 2), ListagemLotesInvalida);
  assertEquals(e.message.includes("total declarado 60 ≠ 2 produtos lidos"), true);
});

Deno.test("snapshot vazio (Colacor) é válido: zero produtos, zero lotes, 1 página lida", () => {
  assertEquals(montarSnapshot([], 1), { produtos: [], lotes: [], paginas: 1, datasIlegiveis: 0 });
});

Deno.test("contas: só o corpo SEM accounts cai no padrão das duas", () => {
  assertEquals(decidirContas({}), { ok: true, contas: ["vendas", "colacor_vendas"] });
  assertEquals(decidirContas({ accounts: ["vendas", "vendas"] }), { ok: true, contas: ["vendas"] });
});

Deno.test("contas: accounts fora do contrato é recusa, nunca as duas empresas", () => {
  assertEquals(decidirContas({ accounts: "vendas" }), { ok: false, erro: "accounts precisa ser lista não vazia" });
  assertEquals(decidirContas({ accounts: [] }), { ok: false, erro: "accounts precisa ser lista não vazia" });
  assertEquals(decidirContas({ accounts: ["colacor_sc"] }), { ok: false, erro: 'accounts fora do contrato: ["colacor_sc"]' });
  assertEquals(decidirContas(null), { ok: false, erro: "corpo precisa ser um objeto JSON" });
});

const ESPERADO = { account: "oben", idCaptura: "5b1d6f0e-0000-4000-8000-000000000001", produtos: 60, lotes: 43 };
const OUTRO_ID = "5b1d6f0e-0000-4000-8000-000000000002";

Deno.test("RPC: SQLSTATE do Postgres é recusa definitiva, mesmo com o cabeçalho de OUTRA execução igual no tempo", () => {
  assertEquals(desfechoRpc({ erro: { code: "55000" }, retorno: null, esperado: ESPERADO, idNoCabecalho: OUTRO_ID }), "nao_gravado");
  assertEquals(desfechoRpc({ erro: { code: "23505" }, retorno: null, esperado: ESPERADO, idNoCabecalho: ESPERADO.idCaptura }), "nao_gravado");
});

Deno.test("RPC: retorno que confere = gravado", () => {
  const retorno = { account: "oben", id_captura: ESPERADO.idCaptura, produtos: 60, lotes: 43 };
  assertEquals(desfechoRpc({ erro: null, retorno, esperado: ESPERADO, idNoCabecalho: undefined }), "gravado");
});

Deno.test("RPC: sem erro e sem retorno (404 vazio vira data null no SDK) só é gravado se o cabeçalho tiver o NOSSO id", () => {
  assertEquals(desfechoRpc({ erro: null, retorno: null, esperado: ESPERADO, idNoCabecalho: OUTRO_ID }), "indeterminado");
  assertEquals(desfechoRpc({ erro: null, retorno: null, esperado: ESPERADO, idNoCabecalho: ESPERADO.idCaptura }), "gravado");
  const contagemErrada = { account: "oben", id_captura: ESPERADO.idCaptura, produtos: 1, lotes: 43 };
  assertEquals(desfechoRpc({ erro: null, retorno: contagemErrada, esperado: ESPERADO, idNoCabecalho: null }), "indeterminado");
});

Deno.test("RPC: erro de transporte/gateway (sem SQLSTATE) reconcilia pelo id da captura", () => {
  assertEquals(desfechoRpc({ erro: { code: "" }, retorno: null, esperado: ESPERADO, idNoCabecalho: ESPERADO.idCaptura }), "gravado");
  assertEquals(desfechoRpc({ erro: { code: "PGRST301" }, retorno: null, esperado: ESPERADO, idNoCabecalho: null }), "indeterminado");
});

Deno.test("página 2 de fim declarando total LANÇA (não só a página 1)", () => {
  const e = assertThrows(() => classificarPagina(PAGINA([], 60), 2), ListagemLotesInvalida);
  assertEquals(e.message.includes("página 2: fim declarando registros"), true);
});

Deno.test("1010 com nRegistros > 0 LANÇA", () => {
  const e = assertThrows(() => classificarPagina({ ...FIM(1), nRegistros: 60 }, 1), ListagemLotesInvalida);
  assertEquals(e.message.includes("fim declarando registros (nRegistros 60, nTotRegistros 0)"), true);
});

Deno.test("página com dados e nTotRegistros 0 LANÇA", () => {
  const e = assertThrows(() => classificarPagina(PAGINA([item(1)], 0), 1), ListagemLotesInvalida);
  assertEquals(e.message.includes("sem nTotRegistros positivo (0)"), true);
});

Deno.test("nRegistros diferente dos itens da página LANÇA", () => {
  const e = assertThrows(() => classificarPagina({ ...PAGINA([item(1), item(2)], 60), nRegistros: 3 }, 1), ListagemLotesInvalida);
  assertEquals(e.message.includes("nRegistros 3 ≠ 2 itens"), true);
});

Deno.test("contador ilegível LANÇA (não vira 0)", () => {
  const e = assertThrows(() => classificarPagina({ ...FIM(1), nTotRegistros: "abc" }, 1), ListagemLotesInvalida);
  assertEquals(e.message.includes("nTotRegistros ilegível"), true);
});

Deno.test("total declarado diferente entre páginas LANÇA (o Math.max escondia)", () => {
  const e = assertThrows(() => montarSnapshot([{ itens: [item(10)], totalDeclarado: 1 }, { itens: [item(11)], totalDeclarado: 2 }], 3), ListagemLotesInvalida);
  assertEquals(e.message.includes("nTotRegistros 2 ≠ 1 da página 1"), true);
});

Deno.test("RPC: classe 08 (08007 resolução desconhecida) NÃO é recusa definitiva — reconcilia pelo UUID", () => {
  assertEquals(desfechoRpc({ erro: { code: "08007" }, retorno: null, esperado: ESPERADO, idNoCabecalho: ESPERADO.idCaptura }), "gravado");
  assertEquals(desfechoRpc({ erro: { code: "08006" }, retorno: null, esperado: ESPERADO, idNoCabecalho: null }), "indeterminado");
  // controle: recusas inequívocas continuam definitivas mesmo com o UUID "batendo" por acaso
  assertEquals(desfechoRpc({ erro: { code: "55000" }, retorno: null, esperado: ESPERADO, idNoCabecalho: ESPERADO.idCaptura }), "nao_gravado");
  assertEquals(desfechoRpc({ erro: { code: "23505" }, retorno: null, esperado: ESPERADO, idNoCabecalho: null }), "nao_gravado");
});
