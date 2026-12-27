// caracterizacao_test.ts — FOTOGRAFIA do comportamento da `analyze-unified-order` (F1.3 do agente de
// pedido por WhatsApp): o que a edge SERVE e o que ela PEDE, caso a caso, por igualdade exata.
//
// Existe para o miolo da edge poder virar núcleo compartilhado (`_shared/extracao-pedido.ts`) sem a tela
// notar. Foi gravada contra o código ANTES da extração e tem de continuar verde DEPOIS, sem edição — por
// isso este arquivo não importa nenhum módulo da edge (o `index.ts` entra por URL, pelo harness).
//
// Cada caso fixa: status, cabeçalhos e corpo (bytes do JSON); TODA requisição HTTP em ordem (método, URL
// com a query, credencial usada e corpo — inclusive o gate); os argumentos INTEIROS de cada
// `messages.create`; e as linhas de log (sem tempo nem posição de código). Com resposta fixa do banco e do
// SDK, só olhar o corpo não pegaria um filtro `ativo` removido nem uma frase a mais no prompt.
//
// O esperado mora em `caracterizacao-golden_test.ts` (gerado). MUDANÇA DE COMPORTAMENTO DE PROPÓSITO:
// regrave e leia o diff do golden na revisão — ele É a mudança que o vendedor vai ver:
//   deno test --no-remote --allow-read=supabase/functions --allow-write=supabase/functions \
//     supabase/functions/analyze-unified-order/caracterizacao_test.ts -- --gravar
//
// O que NÃO prova: o SDK de verdade, o Omie de verdade, o modelo e o bundle servido.
import { ENV_TESTE, instalarHarness, USUARIOS_TESTE } from "../_shared/harness-handler_test.ts";
import {
  ENV_IA,
  importarEdgeComAnthropicFalsa,
  instalarAnthropicFalsa,
  type ParamsAnthropic,
  PNG_1X1,
} from "../_shared/harness-ia_test.ts";
import { GOLDEN } from "./caracterizacao-golden_test.ts";

type Json = Record<string, unknown>;

const ENV: Record<string, string> = { ...ENV_TESTE, ...ENV_IA, OMIE_OBEN_APP_KEY: "k-teste", OMIE_OBEN_APP_SECRET: "s-teste" };
const h = instalarHarness(ENV);
const ia = instalarAnthropicFalsa();
await importarEdgeComAnthropicFalsa(new URL("./index.ts", import.meta.url));

const b64url = (o: unknown) => btoa(JSON.stringify(o)).replace(/=+$/, "").replace(/\+/g, "-").replace(/\//g, "_");
const jwt = (sub: string) => `${b64url({ alg: "HS256", typ: "JWT" })}.${b64url({ sub, exp: 4102444800 })}.assinatura`;
const JWT_STAFF = jwt("u-employee");
const JWT_CLIENTE = jwt("u-customer");
USUARIOS_TESTE[JWT_STAFF] = { id: "u-employee", roles: ["employee"] };
USUARIOS_TESTE[JWT_CLIENTE] = { id: "u-customer", roles: ["customer"] };

// ─────────────── Mundo falso: banco, Omie e modelo ───────────────

const produto = (id: string, codigo: string, descricao: string, account: string, estoque: number | null): Json =>
  ({ id, codigo, descricao, account, valor_unitario: 10, estoque });

const LIXA_COL = produto("p1-lixa-col", "PRD03206", "FOLHA DE LIXA CA331 P120", "colacor", 0);
const LIXA_OBEN = produto("p2-lixa-oben", "PRD03206", "FOLHA DE LIXA CA331 P120", "oben", 50);
const THINNER_LT = produto("p3-thinner-lt", "PRD00326", "THINNER DR.4403LT", "oben", 5);
const THINNER_L5 = produto("p4-thinner-l5", "PRD00325", "THINNER DR.4403L5", "colacor", null);
const ESCOVA = produto("p5-escova", "PRD00701", "ESCOVA DE ACO", "oben", 7);

const PERFIL_MADEIRAS = { user_id: "u-madeiras", name: "LOHAN MADEIRAS", document: "11444777000161" };
const PERFIL_VENDEDOR = { user_id: "u-employee", name: "LOHAN VENDEDOR", document: null };
const OMIE_MOVEIS = {
  codigo_cliente_omie: 77, nome_fantasia: "BELA MOVEIS", razao_social: "JOAO DA SILVA 12345678909",
  cnpj_cpf: "11.222.333/0001-81", cidade: "Uberaba", estado: "MG",
};
const FERRAMENTA = { id: "t1", generated_name: "Serra 300mm", custom_name: null, quantity: 2, tool_categories: { name: "Serra" } };
const FERRAMENTA_CRUA = { id: "t2", generated_name: null, custom_name: null, quantity: null, tool_categories: null };

interface Mundo {
  catalogo: Json[];
  perfis: Json[];
  servicos: Json[];
  omie: Json[] | "falha";
  itensDoHistorico: unknown[];
  pedidosDoHistorico: unknown[];
  /** Caminhos do PostgREST que respondem erro. */
  falham: string[];
  /** Caminhos cujo `fetch` LANÇA (rede). */
  semRede: string[];
  transcricao: unknown;
  analise: unknown;
  /** Chamada antes de responder cada `messages.create`; pode lançar ou nunca resolver. */
  aoChamarIA: (p: ParamsAnthropic, tool: string) => unknown;
}

const VAZIA = { products: [], services: [], suggestions: [], message: "ok", customer: null };
const mundoPadrao = (): Mundo => ({
  catalogo: [LIXA_COL, LIXA_OBEN, THINNER_LT, THINNER_L5, ESCOVA],
  perfis: [PERFIL_VENDEDOR, PERFIL_MADEIRAS], // por user_id, como o keyset do banco devolve
  servicos: [{ omie_codigo_servico: 900, descricao: "Afiação de serra" }],
  omie: [OMIE_MOVEIS],
  itensDoHistorico: [],
  pedidosDoHistorico: [],
  falham: [],
  semRede: [],
  transcricao: { cliente: "Lohan Madeiras", itens: [{ descricao: "lixa CA331 120", codigo: null }, { descricao: "thinner lata", codigo: "DR.4403LT" }] },
  analise: VAZIA,
  aoChamarIA: () => undefined,
});
let mundo = mundoPadrao();

const json = (c: unknown, status = 200) =>
  new Response(JSON.stringify(c), { status, headers: { "content-type": "application/json" } });

h.responderForaDoGate((r) => {
  const url = new URL(r.url);
  if (mundo.semRede.includes(url.pathname)) throw new TypeError("rede fora (teste)");
  if (mundo.falham.includes(url.pathname)) {
    return json({ code: "XX000", message: "falha de teste", details: null, hint: null }, 400);
  }
  if (decodeURIComponent(url.search).includes("=gt.")) return json([]); // 2ª página do keyset = fim
  switch (url.pathname) {
    case "/rest/v1/omie_products": return json(mundo.catalogo);
    case "/rest/v1/profiles": return json(mundo.perfis);
    case "/rest/v1/omie_servicos": return json(mundo.servicos);
    case "/rest/v1/order_items": return json(mundo.itensDoHistorico);
    case "/rest/v1/orders": return json(mundo.pedidosDoHistorico);
    case "/api/v1/geral/clientes/":
      return mundo.omie === "falha" ? json([]) : json({ clientes_cadastro: mundo.omie, total_de_paginas: 1 });
    default: return json([]);
  }
});

const TOOL_TRANSCRICAO = "transcrever_pedido";
const comTool = (name: string, input: unknown) => ({ stop_reason: "tool_use", content: [{ type: "tool_use", id: "tu_1", name, input }], usage: {} });
ia.responder((p) => {
  const tool = (p.tool_choice as { name?: string } | undefined)?.name ?? "?";
  return mundo.aoChamarIA(p, tool) ?? comTool(tool, tool === TOOL_TRANSCRICAO ? mundo.transcricao : mundo.analise);
});

// ─────────────── A fotografia ───────────────

const CREDENCIAL: Record<string, string> = {
  [ENV_TESTE.SUPABASE_SERVICE_ROLE_KEY]: "service_role",
  [ENV_IA.SUPABASE_ANON_KEY]: "anon",
};

const semVariavel = (s: string) =>
  s.replace(/\b\d+ms\b/g, "<ms>")
    .replace(/ at .*$/s, " <onde>") // posição no arquivo muda quando o código muda de lugar
    .replace(/nesta instância: .*$/s, "nesta instância: <acumulado>"); // soma de todos os casos do processo

async function capturarLog<T>(fn: () => Promise<T>): Promise<{ valor: T; log: string[] }> {
  const metodos = ["log", "info", "warn", "error"] as const;
  const originais = metodos.map((m) => console[m]);
  const log: string[] = [];
  for (const m of metodos) {
    console[m] = (...a: unknown[]) => {
      log.push(semVariavel(`${m}: ` + a.map((x) => x instanceof Error ? `${x.name}: ${x.message}` : typeof x === "string" ? x : JSON.stringify(x)).join(" ")));
    };
  }
  try {
    return { valor: await fn(), log };
  } finally {
    metodos.forEach((m, i) => { console[m] = originais[i]; });
  }
}

/** Partes grandes e repetidas (system, tools, bloco de dados) ficam uma vez só no golden, com nome. */
const partes: Record<string, unknown> = {};
function parte(v: unknown): unknown {
  if (v === undefined) return undefined;
  const texto = JSON.stringify(v);
  const achada = Object.entries(partes).find(([, x]) => JSON.stringify(x) === texto);
  if (achada) return `→${achada[0]}`;
  const nome = `parte${Object.keys(partes).length + 1}`;
  partes[nome] = v;
  return `→${nome}`;
}

type Mensagens = Array<{ role: string; content: Array<{ type: string; text?: string }> }>;
/** Aplica `fn` ao 1º bloco de cada mensagem — o dos dados, que se repete em quase todo caso. */
const noPrimeiroBloco = (ms: unknown, fn: (t: unknown) => unknown) =>
  (ms as Mensagens).map((m) => ({ ...m, content: m.content.map((b, i) => (i === 0 && b.type === "text" ? { ...b, text: fn(b.text) } : b)) }));

interface Pedido {
  corpo?: unknown;
  corpoCru?: string;
  metodo?: string;
  auth?: string | null;
  sinal?: AbortSignal;
}

async function fotografar(p: Pedido): Promise<Json> {
  h.limpar();
  ia.limpar();
  const headers: Record<string, string> = { "content-type": "application/json" };
  if (p.auth !== null) headers.Authorization = p.auth ?? `Bearer ${JWT_STAFF}`;
  const metodo = p.metodo ?? "POST";
  const { valor: res, log } = await capturarLog(async () =>
    await h.handler()(
      new Request(`${ENV_TESTE.SUPABASE_URL}/functions/v1/analyze-unified-order`, {
        method: metodo,
        headers,
        body: metodo === "POST" ? p.corpoCru ?? JSON.stringify(p.corpo) : undefined,
        signal: p.sinal,
      }),
    )
  );
  const texto = await res.text();
  const http: string[] = [];
  for (const r of h.chamadas) {
    const chave = r.headers.get("apikey");
    const quem = chave === null ? "sem apikey" : CREDENCIAL[chave] ?? "apikey desconhecida";
    const corpo = r.method === "GET" ? "" : ` ${await r.clone().text()}`;
    http.push(`${r.method} ${decodeURIComponent(r.url.replace(ENV_TESTE.SUPABASE_URL, ""))} [${quem}]${corpo}`);
  }
  // Os objetos passam pelo JSON para o `undefined` sumir aqui como some no golden.
  return JSON.parse(JSON.stringify({
    status: res.status,
    headers: [...res.headers.entries()].sort(),
    corpo: texto === "" ? "" : JSON.parse(texto),
    http,
    ia: ia.chamadas.map((c) => ({ ...c, system: parte(c.system), tools: parte(c.tools), messages: noPrimeiroBloco(c.messages, parte) })),
    log,
  }));
}

// ─────────────── Casos ───────────────

interface Caso extends Pedido {
  nome: string;
  mundo?: Partial<Mundo>;
  /** Roda em volta do caso (relógio, env, cancelamento). Devolve o desfazer. */
  preparar?: (c: Caso) => (() => void) | void;
}

const item = (o: Json): Json => ({ quantity: 2, quantidade_explicita: true, account: "oben", ...o });
const erroHttp = (status?: number) => () => {
  throw Object.assign(new Error("erro de teste da API"), status === undefined ? {} : { status });
};
const soNa = (alvo: string, fn: () => unknown) => (_p: ParamsAnthropic, tool: string) => (tool === alvo ? fn() : undefined);
const ANALISE = "identify_order_items";
const TEXTO = "2 folhas de lixa CA331 120";
const NAO_E_IMAGEM = btoa("isto não é uma imagem");

/** O vendedor desiste durante a chamada `alvo`: o sinal aborta e o SDK nunca responde. */
const desistirNa = (alvo: string): Pick<Caso, "preparar"> => ({
  preparar: (c) => {
    const ctl = new AbortController();
    c.sinal = ctl.signal;
    mundo.aoChamarIA = soNa(alvo, () => {
      queueMicrotask(() => ctl.abort());
      return new Promise(() => {});
    });
  },
});

/** O relógio pula para além do orçamento da requisição enquanto a transcrição roda. */
const estourarRelogio = (): (() => void) => {
  const real = Date.now;
  mundo.aoChamarIA = soNa(TOOL_TRANSCRICAO, () => {
    Date.now = () => real() + 3_600_000;
    return undefined;
  });
  return () => { Date.now = real; };
};

const semEnv = (...chaves: string[]) => (): (() => void) => {
  const guardado = chaves.map((k) => ENV[k]);
  for (const k of chaves) delete ENV[k];
  return () => chaves.forEach((k, i) => { ENV[k] = guardado[i]; });
};

const CASOS: Caso[] = [
  // ── Porta de entrada (fica no handler) ──
  { nome: "OPTIONS", metodo: "OPTIONS" },
  { nome: "JSON inválido", corpoCru: "{nao" },
  { nome: "sem Authorization", auth: null, corpo: { text: TEXTO } },
  { nome: "usuário sem papel de equipe", auth: `Bearer ${JWT_CLIENTE}`, corpo: { text: TEXTO } },
  { nome: "canária de preço", corpo: { canary: true } },
  { nome: "canária ambígua", corpo: { canary: "talvez", text: TEXTO } },
  { nome: "sonda ambígua", auth: "Bearer jwt-employee", corpo: { probe: "talvez", text: TEXTO } },

  // ── Entrada vazia ou de forma estranha ──
  { nome: "entrada vazia", corpo: {} },
  { nome: "corpo null", corpo: null },
  { nome: "corpo array", corpo: [1] },
  { nome: "texto vazio sem imagem", corpo: { text: "", userTools: [FERRAMENTA] } },
  { nome: "imagesBase64 vazio vence imageBase64", corpo: { imagesBase64: [], imageBase64: PNG_1X1 } },
  { nome: "imagesBase64 não-lista cai em imageBase64", corpo: { imagesBase64: "x", imageBase64: PNG_1X1 } },
  { nome: "texto numérico", corpo: { text: 123 } },
  { nome: "userTools de tipo errado", corpo: { text: TEXTO, userTools: {} } },
  { nome: "userTools null", corpo: { text: TEXTO, userTools: null } },
  { nome: "sem chave da IA e entrada vazia", corpo: {}, preparar: semEnv("ANTHROPIC_API_KEY") },
  { nome: "sem chave da IA", corpo: { text: TEXTO }, preparar: semEnv("ANTHROPIC_API_KEY") },

  // ── Texto ──
  { nome: "texto: produto em uma conta", corpo: { text: "2 escovas de aço" },
    mundo: { analise: { ...VAZIA, products: [item({ product_id: "p5-escova", codigo: "PRD00701", descricao: "ESCOVA DE ACO", notes: "urgente" })] } } },
  { nome: "texto: mesmo código nas duas contas troca pelo estoque", corpo: { text: TEXTO },
    mundo: { analise: { ...VAZIA, products: [item({ product_id: "p1-lixa-col", codigo: "PRD03206", descricao: "FOLHA DE LIXA", account: "colacor", quantity: 10 })] } } },
  { nome: "texto: item sem quantidade", corpo: { text: "escova de aço" },
    mundo: { analise: { ...VAZIA, products: [{ product_id: "p5-escova", codigo: "PRD00701", descricao: "ESCOVA DE ACO", account: "oben" }] } } },
  { nome: "texto: item não casado", corpo: { text: "3 verniz marítimo" },
    mundo: { analise: { ...VAZIA, products: [{ product_id: "inventado", codigo: "", descricao: "verniz marítimo", quantity: 3, quantidade_explicita: true, notes: "balde" }] } } },
  { nome: "texto: código exato resgata", corpo: { text: "2 DR.4403LT" },
    mundo: { analise: { ...VAZIA, products: [item({ product_id: "inventado", codigo: "DR.4403LT", descricao: "thinner" })] } } },
  { nome: "texto: número solto oferece candidatos", corpo: { text: "2 thinner 4403" },
    mundo: { analise: { ...VAZIA, products: [item({ product_id: "inventado", codigo: "4403", descricao: "thinner 4403" })] } } },
  { nome: "texto: quantidade recusada bloqueia o item", corpo: { text: "não mandar DR.4403LT, 2 DR.4403L5" },
    mundo: { analise: { ...VAZIA, products: [item({ product_id: "p3-thinner-lt", descricao: "thinner", quantity: 0 }), item({ product_id: "p4-thinner-l5", descricao: "thinner" })] } } },
  { nome: "texto: sugestões da IA", corpo: { text: "thinner", userTools: [FERRAMENTA] },
    mundo: { analise: { ...VAZIA, message: "veja", suggestions: [
      { type: "product", product_id: "p4-thinner-l5", codigo: "PRD00325", descricao: "THINNER", quantity: 4403, quantidade_explicita: true, account: "oben", reason: "talvez", unit_price: 9 },
      { type: "product", product_id: "fantasma", descricao: "fantasma", reason: "x" },
      { type: "service", descricao: "afiar", userToolId: "t1", omie_codigo_servico: 900, servico_descricao: "Afiação de serra", reason: "histórico" },
      { type: "service", descricao: "afiar", userToolId: "t1", reason: "sem código" },
      { type: "service", descricao: "afiar", userToolId: "t9", omie_codigo_servico: 900, reason: "sem ferramenta" },
      { type: "outro", descricao: "sem tipo", reason: "x" },
    ] } } },
  { nome: "texto: preço que a IA devolve não sai", corpo: { text: "2 escovas" },
    mundo: { analise: { ...VAZIA, products: [item({ product_id: "p5-escova", unit_price: 9.9, preco: 9.9 })], preco_total: 19.8 } } },
  { nome: "serviço", corpo: { text: "afiar 3 serras", userTools: [FERRAMENTA, FERRAMENTA_CRUA] },
    mundo: { analise: { ...VAZIA, services: [
      { userToolId: "t1", omie_codigo_servico: 900, servico_descricao: "Afiação de serra", quantity: 3, quantidade_explicita: true, notes: "dente quebrado" },
      { userToolId: "t9", omie_codigo_servico: 900, servico_descricao: "Afiação de fresa", quantity: 1, quantidade_explicita: true },
    ] } } },
  { nome: "mensagem da IA vazia", corpo: { text: TEXTO }, mundo: { analise: { ...VAZIA, message: " " } } },
  { nome: "sem serviços cadastrados", corpo: { text: TEXTO }, mundo: { servicos: [] } },

  // ── Imagem ──
  { nome: "texto + foto", corpo: { text: "o da foto", imageBase64: PNG_1X1 },
    mundo: { analise: { ...VAZIA, products: [item({ product_id: "p5-escova" })] } } },
  { nome: "texto + foto rejeitada", corpo: { text: "o da foto", imagesBase64: [NAO_E_IMAGEM, PNG_1X1] } },
  { nome: "texto + todas as fotos rejeitadas", corpo: { text: TEXTO, imagesBase64: [NAO_E_IMAGEM] } },
  { nome: "só foto", corpo: { imageBase64: PNG_1X1 },
    mundo: { analise: { ...VAZIA, products: [item({ product_id: "p2-lixa-oben", codigo: "PRD03206" })] } } },
  { nome: "só foto: 6 fotos viram 5", corpo: { imagesBase64: Array(6).fill(PNG_1X1) } },
  { nome: "só foto: com cliente", corpo: { imageBase64: PNG_1X1, searchCustomer: "x" },
    mundo: { analise: { ...VAZIA, customer: { nome_fantasia: "Lohan Madeiras", confidence: "high" } } } },
  { nome: "só foto: com cliente sem nome na foto", corpo: { imageBase64: PNG_1X1, searchCustomer: true },
    mundo: { transcricao: { cliente: null, itens: [] } } },
  { nome: "só foto: imagem rejeitada", corpo: { imageBase64: NAO_E_IMAGEM } },
  { nome: "só foto: uma rejeitada, uma boa", corpo: { imagesBase64: [NAO_E_IMAGEM, PNG_1X1] } },
  { nome: "transcrição truncada", corpo: { imageBase64: PNG_1X1 },
    mundo: { aoChamarIA: soNa(TOOL_TRANSCRICAO, () => ({ ...comTool(TOOL_TRANSCRICAO, {}), stop_reason: "max_tokens" })) } },
  { nome: "transcrição malformada", corpo: { imageBase64: PNG_1X1 }, mundo: { transcricao: { cliente: "x", itens: "y" } } },
  { nome: "transcrição sem tool", corpo: { imageBase64: PNG_1X1 },
    mundo: { aoChamarIA: soNa(TOOL_TRANSCRICAO, () => ({ stop_reason: "end_turn", content: [{ type: "text", text: "oi" }], usage: {} })) } },
  { nome: "transcrição com 41 itens", corpo: { imageBase64: PNG_1X1 },
    mundo: { transcricao: { cliente: null, itens: Array.from({ length: 41 }, (_, i) => ({ descricao: `item ${i}`, codigo: null })) } } },
  { nome: "transcrição com 40 itens passa", corpo: { imageBase64: PNG_1X1 },
    mundo: { transcricao: { cliente: null, itens: Array.from({ length: 40 }, (_, i) => ({ descricao: `item ${i}`, codigo: null })) } } },

  // ── Falhas da IA ──
  ...[400, 401, 402, 403, 404, 413, 429, 500, 503, 529, 418, undefined].map((s): Caso => ({
    nome: `Anthropic ${s ?? "sem status"} na análise`, corpo: { text: TEXTO, imagesBase64: [NAO_E_IMAGEM] }, mundo: { aoChamarIA: erroHttp(s) },
  })),
  { nome: "Anthropic 429 na transcrição", corpo: { imagesBase64: [NAO_E_IMAGEM, PNG_1X1] }, mundo: { aoChamarIA: erroHttp(429) } },
  { nome: "Anthropic 418 na transcrição", corpo: { imageBase64: PNG_1X1 }, mundo: { aoChamarIA: erroHttp(418) } },
  { nome: "análise truncada por max_tokens", corpo: { text: TEXTO },
    mundo: { aoChamarIA: () => ({ ...comTool(ANALISE, VAZIA), stop_reason: "max_tokens" }) } },
  { nome: "análise em dois blocos", corpo: { text: TEXTO, imagesBase64: [NAO_E_IMAGEM] },
    mundo: { aoChamarIA: () => ({ stop_reason: "tool_use", content: [...comTool(ANALISE, VAZIA).content, ...comTool(ANALISE, VAZIA).content], usage: {} }) } },
  { nome: "análise sem tool", corpo: { text: TEXTO },
    mundo: { aoChamarIA: () => ({ stop_reason: "end_turn", content: [{ type: "text", text: "oi" }], usage: {} }) } },
  { nome: "análise sem tool com foto rejeitada", corpo: { text: TEXTO, imagesBase64: [NAO_E_IMAGEM] },
    mundo: { aoChamarIA: () => ({ stop_reason: "refusal", content: [], usage: {} }) } },
  ...[["null", null], ["texto", "oi"], ["lista", []], ["listas trocadas", { products: "x", services: { a: 1 }, suggestions: null, message: 7, customer: "y" }]]
    .map(([n, analise]): Caso => ({ nome: `saída da tool inválida: ${n}`, corpo: { text: TEXTO, searchCustomer: true }, mundo: { analise } })),
  { nome: "uso de cache informado", corpo: { text: TEXTO },
    mundo: { aoChamarIA: () => ({ ...comTool(ANALISE, VAZIA), usage: { input_tokens: 10, cache_creation_input_tokens: 0, cache_read_input_tokens: 0 } }) } },

  // ── Interrupção ──
  { nome: "abortada na análise", corpo: { text: TEXTO }, ...desistirNa(ANALISE) },
  { nome: "abortada na transcrição", corpo: { imageBase64: PNG_1X1 }, ...desistirNa(TOOL_TRANSCRICAO) },
  { nome: "prazo esgotado antes da análise", corpo: { imageBase64: PNG_1X1 }, preparar: estourarRelogio },

  // ── Cliente (`searchCustomer`) ──
  { nome: "cliente: perfil local pelo nome", corpo: { text: "2 escovas para lohan madeiras", searchCustomer: "lohan" },
    mundo: { analise: { ...VAZIA, customer: { nome_fantasia: "Lohan Madeiras", cidade: "Araxá", confidence: "high", user_id: "mentira" } } } },
  { nome: "cliente: cadastro do Omie com CPF na razão", corpo: { text: "2 escovas *** bela moveis, ltda", searchCustomer: "bela" },
    mundo: { analise: { ...VAZIA, customer: { nome_fantasia: "Bela Moveis", cnpj_cpf: "11222333000181", codigo_cliente: 77 } } } },
  { nome: "cliente: nenhum casa", corpo: { text: "2 escovas para zeca", searchCustomer: "zeca" },
    mundo: { analise: { ...VAZIA, customer: { nome_fantasia: "Zeca Importadora", confidence: "low" } } } },
  { nome: "cliente: documento ilegível", corpo: { text: "2 escovas para lohan madeiras", searchCustomer: "lohan" },
    mundo: { analise: { ...VAZIA, message: "Cliente Lohan identificado", customer: { nome_fantasia: "Lohan Madeiras", cnpj_cpf: "11.444", confidence: "high" } } } },
  { nome: "cliente: Omie não respondeu", corpo: { text: "2 escovas para zeca", searchCustomer: "zeca" }, mundo: { omie: "falha" } },
  { nome: "cliente: Omie sem rede", corpo: { text: "2 escovas para zeca", searchCustomer: "zeca" }, mundo: { semRede: ["/api/v1/geral/clientes/"] } },
  { nome: "cliente: sem credencial do Omie", corpo: { text: "2 escovas para zeca", searchCustomer: "zeca" }, preparar: semEnv("OMIE_OBEN_APP_KEY", "OMIE_OBEN_APP_SECRET") },
  { nome: "cliente: busca de perfil falha", corpo: { text: "2 escovas para zeca", searchCustomer: "zeca" }, mundo: { falham: ["/rest/v1/profiles"] } },
  { nome: "cliente: searchCustomer vazio é falso", corpo: { text: TEXTO, searchCustomer: "" },
    mundo: { analise: { ...VAZIA, customer: { nome_fantasia: "Lohan Madeiras", confidence: "high" } } } },
  { nome: "cliente: searchCustomer objeto é verdadeiro", corpo: { text: TEXTO, searchCustomer: {} } },

  // ── Histórico (`customerUserId`) ──
  { nome: "histórico: produtos e serviços", corpo: { text: TEXTO, customerUserId: "u-madeiras" },
    mundo: {
      itensDoHistorico: [
        { product_id: "p5-escova", quantity: 3, omie_products: { descricao: "ESCOVA DE ACO", codigo: "PRD00701", account: "oben" } },
        { product_id: "p4-thinner-l5", quantity: 1, omie_products: { descricao: "THINNER DR.4403L5", codigo: "PRD00325", account: "colacor" } },
        { product_id: "p4-thinner-l5", quantity: 4, omie_products: { descricao: "THINNER DR.4403L5", codigo: "PRD00325", account: "colacor" } },
        { product_id: null, quantity: null, omie_products: { descricao: null, codigo: "SEM-ID", account: null } },
        { product_id: "apagado", quantity: 9, omie_products: null },
        ...Array.from({ length: 16 }, (_, i) => ({ product_id: `x${i}`, quantity: 1, omie_products: { descricao: `OUTRO ${i}`, codigo: `C${i}`, account: "oben" } })),
      ],
      pedidosDoHistorico: [
        { items: [{ category: "Serra" }, { category: "Fresa" }, {}], service_type: "afiacao", created_at: "2026-01-02" },
        { items: null, service_type: null, created_at: "2026-01-01" },
        { items: [{ category: "Serra" }], service_type: "afiacao", created_at: "2025-12-01" },
      ],
    } },
  { nome: "histórico: só linhas de produto apagado", corpo: { text: TEXTO, customerUserId: "u-madeiras" },
    mundo: { itensDoHistorico: [{ product_id: "apagado", quantity: 9, omie_products: null }] } },
  { nome: "histórico: só serviços", corpo: { text: TEXTO, customerUserId: "u-madeiras" },
    mundo: { pedidosDoHistorico: [{ items: [], service_type: "afiacao" }] } },
  { nome: "histórico: vazio", corpo: { text: TEXTO, customerUserId: "u-madeiras" } },
  { nome: "histórico: pedido malformado derruba só o histórico", corpo: { text: TEXTO, customerUserId: "u-madeiras" },
    mundo: {
      itensDoHistorico: [{ product_id: "p5-escova", quantity: 3, omie_products: { descricao: "ESCOVA DE ACO", codigo: "PRD00701", account: "oben" } }],
      pedidosDoHistorico: [{ items: [null], service_type: "afiacao" }],
    } },
  { nome: "histórico: leitura dos itens falha", corpo: { text: TEXTO, customerUserId: "u-madeiras" },
    mundo: { falham: ["/rest/v1/order_items"], pedidosDoHistorico: [{ items: [], service_type: "afiacao" }] } },
  { nome: "histórico: na foto", corpo: { imageBase64: PNG_1X1, customerUserId: "u-madeiras" },
    mundo: { pedidosDoHistorico: [{ items: [], service_type: "afiacao" }] } },

  // ── Falha de leitura ──
  { nome: "catálogo falha no texto", corpo: { text: TEXTO }, mundo: { falham: ["/rest/v1/omie_products"] } },
  { nome: "catálogo falha na foto", corpo: { imageBase64: PNG_1X1 }, mundo: { falham: ["/rest/v1/omie_products"] } },
  { nome: "perfis falham na foto", corpo: { imageBase64: PNG_1X1, searchCustomer: true }, mundo: { falham: ["/rest/v1/profiles"] } },
  { nome: "serviços falham", corpo: { text: TEXTO }, mundo: { falham: ["/rest/v1/omie_servicos"] } },
  { nome: "catálogo vazio", corpo: { text: TEXTO }, mundo: { catalogo: [] } },
];

async function rodar(c: Caso): Promise<Json> {
  mundo = { ...mundoPadrao(), ...c.mundo };
  const desfazer = c.preparar?.(c);
  try {
    return await fotografar(c);
  } finally {
    desfazer?.();
    mundo = mundoPadrao();
  }
}

/** Onde a foto difere do golden — o JSON inteiro na mensagem esconderia a diferença. */
function diferencas(obtido: unknown, esperado: unknown, caminho = "$"): string[] {
  if (JSON.stringify(obtido) === JSON.stringify(esperado)) return [];
  const composto = (v: unknown): v is Json => typeof v === "object" && v !== null;
  if (composto(obtido) && composto(esperado) && Array.isArray(obtido) === Array.isArray(esperado)) {
    const dentro = [...new Set([...Object.keys(esperado), ...Object.keys(obtido)])]
      .flatMap((k) => diferencas(obtido[k], esperado[k], `${caminho}.${k}`));
    return dentro.length > 0 ? dentro : [`${caminho}: mesmas chaves em OUTRA ORDEM`];
  }
  return [`${caminho}\n    esperado: ${JSON.stringify(esperado)}\n    obtido:   ${JSON.stringify(obtido)}`];
}

/** Troca as referências `→parteN` pelo conteúdo: a comparação vale mesmo rodando um caso isolado. */
function expandir(foto: Json, de: Record<string, unknown>): Json {
  const abrir = (v: unknown) => (typeof v === "string" && v.startsWith("→") ? de[v.slice(1)] : v);
  return { ...foto, ia: (foto.ia as Json[]).map((c) => ({ ...c, system: abrir(c.system), tools: abrir(c.tools), messages: noPrimeiroBloco(c.messages, abrir) })) };
}

if (Deno.args.includes("--gravar")) {
  Deno.test("grava o golden", async () => {
    const casos: Record<string, Json> = {};
    for (const c of CASOS) casos[c.nome] = await rodar(c);
    await Deno.writeTextFile(
      new URL("./caracterizacao-golden_test.ts", import.meta.url),
      "// GERADO por `caracterizacao_test.ts -- --gravar`. Não edite à mão: regrave e revise o diff.\n" +
        "// Sem `Deno.test`: é o esperado da fotografia. O sufixo `_test` o deixa fora da superfície da edge.\n" +
        "export const GOLDEN: { partes: Record<string, unknown>; casos: Record<string, unknown> } = " +
        JSON.stringify({ partes, casos }, null, 1) + ";\n",
    );
  });
} else {
  Deno.test("caracterização: os casos são exatamente os do golden", () => {
    const d = diferencas(CASOS.map((c) => c.nome), Object.keys(GOLDEN.casos));
    if (d.length > 0) throw new Error(d.join("\n"));
  });
  for (const c of CASOS) {
    Deno.test(`caracterização: ${c.nome}`, async () => {
      const obtido = expandir(await rodar(c), partes);
      const d = diferencas(obtido, expandir(GOLDEN.casos[c.nome] as Json, GOLDEN.partes));
      if (d.length > 0) throw new Error(`o comportamento da edge mudou:\n${d.join("\n")}`);
    });
  }
}
