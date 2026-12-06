// Troca de preço de OS de recibo por intenção (2.2 · B4-pré). Testa o CÓDIGO REAL no Deno.
// Roda com: deno test --no-remote --allow-read=supabase/functions supabase/functions/omie-sync/alteracao-os_test.ts
import {
  ALTERACAO_OS_RECUSADA, type AlteracaoPendente, CARENCIA_RECONCILIACAO_MS, type ClienteAlteracao, decidirReconciliacao,
  depsAlteracaoOs, type DepsAlteracaoOs, falhaPermanenteDoOmie, liberarPendente, linhasEsperadas, reconciliarAlteracao,
} from "./alteracao-os.ts";

function assertEq(a: unknown, b: unknown, msg: string) {
  const ja = JSON.stringify(a), jb = JSON.stringify(b);
  if (ja !== jb) throw new Error(`FALHOU: ${msg} — esperado ${jb}, veio ${ja}`);
}
async function rejeitaCom(f: () => Promise<unknown>, marca: string, msg: string) {
  try {
    await f();
  } catch (e) {
    const m = e instanceof Error ? e.message : String(e);
    if (!m.includes(marca)) throw new Error(`FALHOU: ${msg} — lançou outra coisa: ${m}`);
    return;
  }
  throw new Error(`FALHOU: ${msg} — não lançou`);
}

// Recibo: serviço 502, 2 un, desconto 1 (o unitário congelado é 15).
const LINHAS = [{ codigo: "502", descricao: null, quantidade: 2, unitario: 15, desconto: 1, cor: null }];
const BASE = [{ category: "faca", omie_codigo_servico: 502, quantity: 2, unitPrice: 15, desconto: 1 }];
const NOVO = [{ category: "faca", omie_codigo_servico: 502, quantity: 2, unitPrice: 20, desconto: 1 }];
const consulta = (u: number, d = 1) => ({
  Cabecalho: { nValorTotal: 2 * u - d },
  ServicosPrestados: [{ nCodServico: 502, nQtde: 2, nValUnit: u, nValorDesconto: d, cTpDesconto: "V" }],
});
const PEND: AlteracaoPendente = { id: "alt-1", itens: NOVO, itens_base: BASE, criada_em: "2026-12-06T10:00:00Z" };
const T0 = Date.parse(PEND.criada_em);

function depsFalsos(o: { pend?: AlteracaoPendente | null; consulta?: unknown; agora?: number }) {
  const resolvidas: unknown[] = [];
  const consultas: number[] = [];
  const deps: DepsAlteracaoOs = {
    lerPendente: () => Promise.resolve(o.pend ?? null),
    preparar: () => Promise.reject(new Error("preparar não devia ser chamado")),
    resolver: (id, desfecho, rec) => { resolvidas.push([id, desfecho, rec]); return Promise.resolve(); },
    consultarOS: (pid) => { consultas.push(pid); return Promise.resolve(o.consulta); },
    agora: () => o.agora ?? T0,
  };
  return { deps, resolvidas, consultas };
}

Deno.test("linhasEsperadas: linha pareada com o unitário do item; não pareia = null", () => {
  assertEq(linhasEsperadas(NOVO, LINHAS), [{ codigo: "502", descricao: null, quantidade: 2, unitario: 20, desconto: 1 }], "pareia");
  assertEq(linhasEsperadas([{ ...NOVO[0], quantity: 3 }], LINHAS), null, "quantidade diferente não pareia");
  assertEq(linhasEsperadas([{ ...NOVO[0], unitPrice: "20" as unknown as number }], LINHAS), null, "unitário texto = null (nunca 0)");
});

Deno.test("decidirReconciliacao: = intenção aplica; = base só descarta quando o desfecho é conhecido; o resto diverge", () => {
  const ler = (u: number, d = 1) => ({ linhas: [{ codigo: "502", descricao: null, quantidade: 2, unitario: u, desconto: d }], valorCentavos: null, motivo: null });
  assertEq(decidirReconciliacao(ler(20), NOVO, BASE, LINHAS, false), "aplicada", "Omie com o preço novo");
  assertEq(decidirReconciliacao(ler(15), NOVO, BASE, LINHAS, true), "descartada", "Omie com o preço antigo, desfecho conhecido");
  assertEq(decidirReconciliacao(ler(15), NOVO, BASE, LINHAS, false), "divergente", "preço antigo com desfecho indeterminado NÃO descarta");
  assertEq(decidirReconciliacao(ler(17), NOVO, BASE, LINHAS, true), "divergente", "nem novo nem antigo");
  assertEq(decidirReconciliacao(ler(20, 0), NOVO, BASE, LINHAS, true), "divergente", "desconto diferente não é a intenção");
  assertEq(decidirReconciliacao({ linhas: null, valorCentavos: null, motivo: "x" }, NOVO, BASE, LINHAS, true), "divergente", "ilegível");
});

Deno.test("falhaPermanenteDoOmie: só a recusa PERMANENTE que o Omie respondeu", () => {
  assertEq(falhaPermanenteDoOmie(new Error("Erro Omie: Acesso negado para este aplicativo")), true, "permanente");
  assertEq(falhaPermanenteDoOmie(new Error("Erro Omie: SOAP-ERROR: Broken response from Application Server")), false, "transitória");
  assertEq(falhaPermanenteDoOmie(new Error("Erro Omie: HTTP 500 acesso negado")), false, "HTTP = indeterminada");
  assertEq(falhaPermanenteDoOmie(new Error("Erro Omie: faultcode acesso negado")), false, "faultcode cru = indeterminada");
  assertEq(falhaPermanenteDoOmie(new Error("timeout acesso negado")), false, "sem o prefixo do Omie = indeterminada");
  assertEq(falhaPermanenteDoOmie("Erro Omie: Acesso negado"), true, "string também");
  assertEq(falhaPermanenteDoOmie(null), false, "nada = indeterminada");
});

Deno.test("reconciliarAlteracao: resolve com o desfecho e a flag de reconciliação; divergente não resolve", async () => {
  const a = depsFalsos({ consulta: consulta(20) });
  assertEq(await reconciliarAlteracao(a.deps, PEND, LINHAS, 77, "falha_indeterminada"), "aplicada", "aplica");
  assertEq(a.resolvidas, [["alt-1", "aplicada", false]], "na própria requisição p_reconciliacao=false");
  assertEq(a.consultas, [77], "consulta pelo PID");
  const b = depsFalsos({ consulta: consulta(15) });
  assertEq(await reconciliarAlteracao(b.deps, PEND, LINHAS, 77, "outra_requisicao"), "descartada", "descarta");
  assertEq(b.resolvidas, [["alt-1", "descartada", true]], "outra requisição p_reconciliacao=true");
  const c = depsFalsos({ consulta: consulta(15) });
  assertEq(await reconciliarAlteracao(c.deps, PEND, LINHAS, 77, "falha_indeterminada"), "divergente", "indeterminada não descarta");
  assertEq(c.resolvidas, [], "nada resolvido");
  const d = depsFalsos({ consulta: consulta(15) });
  assertEq(await reconciliarAlteracao(d.deps, PEND, LINHAS, 77, "falha_permanente"), "descartada", "permanente descarta");
  assertEq(d.resolvidas, [["alt-1", "descartada", false]], "permanente: p_reconciliacao=false");
});

Deno.test("liberarPendente: sem pendente segue; recente recusa SEM consultar; vencida reconcilia", async () => {
  const sem = depsFalsos({ pend: null });
  assertEq(await liberarPendente(sem.deps, "o1", LINHAS, 77, "123"), null, "sem pendente");
  const recente = depsFalsos({ pend: PEND, consulta: consulta(20), agora: T0 + CARENCIA_RECONCILIACAO_MS - 1 });
  const r1 = await liberarPendente(recente.deps, "o1", LINHAS, 77, "123");
  assertEq(r1?.startsWith(`${ALTERACAO_OS_RECUSADA}: a troca de preço anterior da OS 123 ainda está em andamento`), true, "em voo");
  assertEq(recente.consultas, [], "em voo não consulta o Omie");
  const ilegivel = depsFalsos({ pend: { ...PEND, criada_em: "ontem" }, agora: T0 + 10 * CARENCIA_RECONCILIACAO_MS });
  assertEq((await liberarPendente(ilegivel.deps, "o1", LINHAS, 77, "123"))?.includes("em andamento"), true, "data ilegível = em voo");
  const vencida = depsFalsos({ pend: PEND, consulta: consulta(15), agora: T0 + CARENCIA_RECONCILIACAO_MS });
  assertEq(await liberarPendente(vencida.deps, "o1", LINHAS, 77, "123"), null, "vencida e = base: segue");
  assertEq(vencida.resolvidas, [["alt-1", "descartada", true]], "descartada por reconciliação");
  const diverge = depsFalsos({ pend: PEND, consulta: consulta(17), agora: T0 + CARENCIA_RECONCILIACAO_MS });
  const r2 = await liberarPendente(diverge.deps, "o1", LINHAS, 77, "123");
  assertEq(r2?.startsWith(`${ALTERACAO_OS_RECUSADA}: a troca de preço anterior da OS 123 não confere com o Omie`), true, "divergente recusa");
  assertEq(diverge.resolvidas, [], "divergente não resolve");
});

function clienteFalso(o: { linha?: unknown; erroSelect?: boolean; rpc?: Record<string, { data?: unknown; error?: { code: string; message: string } }> }) {
  const chamadas: unknown[] = [];
  const cli: ClienteAlteracao = {
    rpc: (fn, args) => { chamadas.push(["rpc", fn, args]); return Promise.resolve({ data: o.rpc?.[fn]?.data ?? null, error: o.rpc?.[fn]?.error ?? null }); },
    from: (t) => ({
      select: (c) => ({
        eq: (c1, v1) => ({
          eq: (c2, v2) => ({
            maybeSingle: () => {
              chamadas.push(["from", t, c, c1, v1, c2, v2]);
              return Promise.resolve(o.erroSelect ? { data: null, error: { code: "42501", message: "negado" } } : { data: o.linha ?? null, error: null });
            },
          }),
        }),
      }),
    }),
  };
  return { cli, chamadas };
}

Deno.test("depsAlteracaoOs: lê a pendente certa, manda os argumentos certos e lança no erro", async () => {
  const f = clienteFalso({
    linha: PEND,
    rpc: { os_recibo_preparar_alteracao: { data: { alteracao_id: "alt-9", itens: NOVO, subtotal: 39, total: 39 } } },
  });
  const deps = depsAlteracaoOs(f.cli, () => Promise.resolve(null), () => 5);
  assertEq(await deps.lerPendente("o1"), PEND, "pendente lida");
  assertEq(await deps.preparar({ orderId: "o1", itensBase: BASE, itens: NOVO, total: 39 }), { alteracao_id: "alt-9", itens: NOVO }, "preparada");
  await deps.resolver("alt-9", "aplicada", false);
  assertEq(deps.agora(), 5, "relógio injetado");
  assertEq(f.chamadas, [
    ["from", "os_recibo_alteracao", "id, itens, itens_base, criada_em", "order_id", "o1", "estado", "preparada"],
    ["rpc", "os_recibo_preparar_alteracao", { p_order_id: "o1", p_itens_base: BASE, p_itens: NOVO, p_total: 39 }],
    ["rpc", "os_recibo_resolver_alteracao", { p_alteracao_id: "alt-9", p_desfecho: "aplicada", p_reconciliacao: false }],
  ], "argumentos");
  assertEq(await depsAlteracaoOs(clienteFalso({}).cli, () => Promise.resolve(null)).lerPendente("o1"), null, "sem linha = null");
  const semBase = clienteFalso({ rpc: { os_recibo_preparar_alteracao: { data: { alteracao_id: "a", itens: NOVO } } } });
  await depsAlteracaoOs(semBase.cli, () => Promise.resolve(null)).preparar({ orderId: "o1", itensBase: undefined, itens: NOVO, total: 1 });
  assertEq((semBase.chamadas[0] as unknown[])[2], { p_order_id: "o1", p_itens_base: null, p_itens: NOVO, p_total: 1 }, "base ausente vai null (a RPC recusa)");
  await rejeitaCom(() => depsAlteracaoOs(clienteFalso({ erroSelect: true }).cli, () => Promise.resolve(null)).lerPendente("o1"),
    "não consegui ler a troca de preço pendente (42501", "erro de leitura lança");
  await rejeitaCom(() => depsAlteracaoOs(clienteFalso({ linha: { ...PEND, itens: "x" } }).cli, () => Promise.resolve(null)).lerPendente("o1"),
    "troca de preço pendente ilegível", "linha ilegível lança");
  await rejeitaCom(() => depsAlteracaoOs(clienteFalso({ rpc: { os_recibo_preparar_alteracao: { error: { code: "40001", message: "ALTERACAO_BASE_MUDOU: mudaram" } } } }).cli,
    () => Promise.resolve(null)).preparar({ orderId: "o1", itensBase: BASE, itens: NOVO, total: 39 }),
    "os_recibo_preparar_alteracao recusou (40001: ALTERACAO_BASE_MUDOU", "recusa do preparar lança com a SQLSTATE");
  await rejeitaCom(() => depsAlteracaoOs(clienteFalso({ rpc: { os_recibo_preparar_alteracao: { data: { itens: NOVO } } } }).cli,
    () => Promise.resolve(null)).preparar({ orderId: "o1", itensBase: BASE, itens: NOVO, total: 39 }),
    "não devolveu a intenção", "resposta sem alteracao_id lança");
  await rejeitaCom(() => depsAlteracaoOs(clienteFalso({ rpc: { os_recibo_resolver_alteracao: { error: { code: "55000", message: "ALTERACAO_JA_RESOLVIDA: ja foi" } } } }).cli,
    () => Promise.resolve(null)).resolver("a", "descartada", true),
    "os_recibo_resolver_alteracao recusou (55000: ALTERACAO_JA_RESOLVIDA", "recusa do resolver lança");
});
