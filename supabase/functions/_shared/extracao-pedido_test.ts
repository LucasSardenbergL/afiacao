// extracao-pedido_test.ts — o CONTRATO do núcleo com quem não é a tela. O comportamento da política `tela`
// está fotografado em `../analyze-unified-order/caracterizacao_test.ts`; aqui fica o que o handler não
// mostra: o motivo (`falha`), as dependências que o chamador pode desligar e a política ainda fechada.
import { igual } from "./harness-handler_test.ts";
import { PNG_1X1 } from "./harness-ia_test.ts";
import {
  type ClienteAnthropic,
  type ClienteSupabase,
  type DepsExtracao,
  type EntradaExtracao,
  extrairPedido,
  type ItemHistorico,
} from "./extracao-pedido.ts";

const PRODUTO = { id: "p1", codigo: "PRD00701", descricao: "ESCOVA DE ACO", account: "oben", valor_unitario: 1, estoque: 5 };

/** Banco que devolve o mesmo para qualquer filtro e anota as tabelas lidas. */
function bancoFalso(lidas: string[]): ClienteSupabase {
  return {
    from(tabela: string) {
      lidas.push(tabela);
      let fim = false; // 2ª página do keyset
      const q: Record<string, unknown> = {};
      for (const m of ["select", "eq", "or", "order", "limit"]) q[m] = () => q;
      q.gt = () => { fim = true; return q; };
      q.then = (ok: (r: unknown) => unknown) =>
        Promise.resolve({ data: tabela === "omie_products" && !fim ? [PRODUTO] : [], error: null }).then(ok);
      return q;
    },
  } as unknown as ClienteSupabase;
}

type Params = Parameters<ClienteAnthropic["messages"]["create"]>[0];
const VAZIA = { products: [], services: [], suggestions: [], message: "ok", customer: null };

function montar(o: Partial<DepsExtracao> & { responder?: (p: Params) => unknown } = {}) {
  const lidas: string[] = [];
  const pedidos: Params[] = [];
  const { responder, ...resto } = o;
  const deps: DepsExtracao = {
    db: bancoFalso(lidas),
    anthropic: {
      messages: {
        create: async (p) => {
          pedidos.push(p);
          return (await responder?.(p) ?? {
            stop_reason: "tool_use",
            content: [{ type: "tool_use", id: "t", name: p.tool_choice.name, input: VAZIA }],
          }) as Awaited<ReturnType<ClienteAnthropic["messages"]["create"]>>;
        },
      },
    },
    sinal: new AbortController().signal,
    buscarClientesOmie: null,
    carregarHistorico: () => Promise.resolve([]),
    ...resto,
  };
  return { deps, lidas, pedidos };
}

const ENTRADA: EntradaExtracao = {
  texto: "2 escovas", imagensBase64: [], ferramentasDoCliente: [], clienteUserId: null, buscarCliente: false, excluirDosCandidatos: null,
};

const motivo = async (entrada: Partial<EntradaExtracao>, deps: DepsExtracao) => {
  const r = await extrairPedido({ ...ENTRADA, ...entrada }, deps, "tela");
  return r.ok ? "ok" : `${r.falha} ${r.status}`;
};

Deno.test("política agente ainda não existe: lança, sem ler banco nem chamar a IA", async () => {
  const { deps, lidas, pedidos } = montar();
  let erro = "";
  try {
    await extrairPedido(ENTRADA, deps, "agente");
  } catch (e) {
    erro = (e as Error).message;
  }
  igual(erro, "politica agente: F1.4", "a política agente respondeu alguma coisa");
  igual([lidas.length, pedidos.length], [0, 0], "gastou leitura ou IA antes de recusar");
});

Deno.test("cada ramo de recusa diz o motivo ao chamador", async () => {
  igual(await motivo({}, montar().deps), "ok", "controle");
  igual(await motivo({ texto: "" }, montar().deps), "entrada_invalida 400", "entrada vazia");
  igual(await motivo({ texto: "", imagensBase64: [btoa("nao e imagem")] }, montar().deps), "imagem_rejeitada 400", "foto ilegível");
  const lanca = (status: number) => () => { throw Object.assign(new Error("x"), { status }); };
  igual(await motivo({}, montar({ responder: lanca(529) }).deps), "anthropic 503", "IA fora");
  igual(await motivo({}, montar({ responder: () => ({ stop_reason: "max_tokens", content: [] }) }).deps), "saida_invalida 422", "truncada");
  igual(await motivo({}, montar({ responder: () => ({ stop_reason: "end_turn", content: [] }) }).deps), "saida_invalida 200", "sem tool");
  igual(await motivo({}, montar({ sinal: AbortSignal.abort() }).deps), "interrompido 499", "cancelada");
});

Deno.test("a IA só é montada depois de validar a entrada (corpo vazio não vira erro de configuração)", async () => {
  const { deps } = montar();
  const semChave = { ...deps };
  Object.defineProperty(semChave, "anthropic", { get() { throw new Error("sem chave"); } });
  igual(await motivo({ texto: "" }, semChave), "entrada_invalida 400", "leu a IA antes de validar");
});

Deno.test("buscarClientesOmie null: procura cliente sem Omie e sem fingir que o Omie falhou", async () => {
  const { deps } = montar();
  const r = await extrairPedido({ ...ENTRADA, buscarCliente: true }, deps, "tela");
  igual(r.ok && r.resposta.message, "ok", "avisou falha de uma busca que ninguém pediu");
});

Deno.test("excluirDosCandidatos null não derruba o modo só-foto", async () => {
  const responder = (p: Params) => p.tool_choice.name === "transcrever_pedido"
    ? { stop_reason: "tool_use", content: [{ type: "tool_use", name: p.tool_choice.name, input: { cliente: "Lohan", itens: [] } }] }
    : undefined;
  igual(await motivo({ texto: "", imagensBase64: [PNG_1X1], buscarCliente: true }, montar({ responder }).deps), "ok", "só foto");
});

Deno.test("o histórico vem do chamador e só é pedido quando há cliente", async () => {
  const clientes: string[] = [];
  const carregarHistorico = (_db: ClienteSupabase, id: string): Promise<ItemHistorico[]> => {
    clientes.push(id);
    return Promise.resolve([
      { tipo: "produto", chave: "p1", produto: { descricao: "ESCOVA", codigo: "PRD00701", account: "oben" }, quantidade: 2 },
      { tipo: "servico", nome: "afiacao" },
    ]);
  };
  const { deps, lidas, pedidos } = montar({ carregarHistorico });
  await extrairPedido(ENTRADA, deps, "tela");
  igual(clientes, [], "pediu histórico sem cliente");
  await extrairPedido({ ...ENTRADA, clienteUserId: "u1" }, deps, "tela");
  igual(clientes, ["u1"], "cliente do histórico");
  igual(lidas.filter((t) => t === "order_items" || t === "orders"), [], "o núcleo leu histórico por conta própria");
  const dados = JSON.stringify(pedidos[1].messages);
  if (!dados.includes("- ESCOVA (PRD00701, oben) — pedido 1x, total 2 un") || !dados.includes("Serviços já utilizados: afiacao")) {
    throw new Error("o histórico do chamador não chegou ao prompt");
  }
});

// ── Revisão adversarial da F1.3: o que o handler NÃO pode antecipar ──
// O handler monta `db`, `anthropic` e a busca do Omie sob demanda. Ler um deles antes da hora troca a
// resposta: entrada vazia viraria 500, e um 429 da transcrição viraria 500 genérico.
Deno.test("entrada vazia responde 400 sem ler dependência nenhuma", async () => {
  const deps = {
    sinal: new AbortController().signal,
    carregarHistorico: () => Promise.resolve([]),
    get db(): never { throw new Error("leu o banco"); },
    get anthropic(): never { throw new Error("leu a IA"); },
    get buscarClientesOmie(): never { throw new Error("leu o Omie"); },
  } as DepsExtracao;
  igual(await motivo({ texto: "" }, deps), "entrada_invalida 400", "antecipou uma dependência");
});

Deno.test("a busca do Omie só é montada depois da transcrição", async () => {
  const { deps } = montar({ responder: () => { throw Object.assign(new Error("x"), { status: 429 }); } });
  Object.defineProperty(deps, "buscarClientesOmie", { get() { throw new Error("leu o Omie"); } });
  igual(await motivo({ texto: "", imagensBase64: [PNG_1X1], buscarCliente: true }, deps), "anthropic 429", "antecipou o Omie");
});

Deno.test("o orçamento conta desde a chegada da requisição, não desde a entrada no núcleo", async () => {
  const controle = montar({ iniciadoEm: Date.now() });
  igual(await motivo({}, controle.deps), "ok", "controle");
  const { deps, pedidos } = montar({ iniciadoEm: Date.now() - 600_000 });
  igual(await motivo({}, deps), "interrompido 504", "o relógio recomeçou no núcleo");
  igual(pedidos.length, 0, "chamou a IA sem orçamento");
});
