// O gate `recusarHumanoNaoMaster` provado no HANDLER de cada edge que o usa, não só na função:
// employee recebe 403 com ZERO efeito fora do gate; master, cron e service_role NÃO são barrados
// por ele (o controle: sem isso, um gate sempre-fechado passaria no teste).
// Roda com: deno test --no-remote --allow-read=supabase/functions supabase/functions/_shared/gate-master_test.ts
import { ENV_TESTE, igual, instalarHarness } from "./harness-handler_test.ts";
import { ENV_IA, importarEdgeComAnthropicFalsa, instalarAnthropicFalsa } from "./harness-ia_test.ts";

const h = instalarHarness({ ...ENV_TESTE, ...ENV_IA });
instalarAnthropicFalsa();

/** Corpo inválido de propósito onde dá: o controle precisa passar do gate e parar logo depois dele. */
const EDGES: { nome: string; acao: string; corpo: unknown; ia?: boolean; cronBarrado?: boolean }[] = [
  { nome: "enviar-pedido-portal-sayerlack", acao: "enviar", corpo: { pedido_id: 1, async_mode: true } },
  { nome: "disparar-pedidos-aprovados", acao: "disparar", corpo: { empresa: "OBEN", pedido_id: 1 } },
  { nome: "conciliar-pedido-portal", acao: "conciliar", corpo: { pedido_id: 1, protocolo: "x" } },
  { nome: "promocao-extrair-via-vision", acao: "importar", corpo: {}, ia: true },
  { nome: "gerar-pedidos-diario", acao: "gerar", corpo: { empresa: "OBEN" } },
  { nome: "sayerlack-importar-pedido-portal", acao: "importar", corpo: { protocolo: "x" }, cronBarrado: true },
  { nome: "sayerlack-varrer-pedidos-portal", acao: "varrer", corpo: { modo: "x" } },
  { nome: "sayerlack-rotacionar-senha", acao: "trocar", corpo: { acao: "x" } },
  { nome: "sayerlack-captura-precos", acao: "capturar", corpo: {} },
  { nome: "visit-score-recalc-client", acao: "recalcular", corpo: {} },
  { nome: "scoring-recalc-client", acao: "recalcular", corpo: {} },
  { nome: "visit-score-recalc-batch", acao: "recalcular", corpo: {} },
  { nome: "scoring-recalc-batch", acao: "recalcular", corpo: {} },
  { nome: "omie-desconto-backfill", acao: "rodar", corpo: {} },
  { nome: "carteira-rebuild", acao: "reconstruir", corpo: {} },
  // Lote 10. Empresa fora da lista: o controle passa do gate e para no 400, sem disparar as filhas.
  { nome: "omie-cron-diario", acao: "rodar o ciclo", corpo: { empresa: "OUTRA" } },
  { nome: "omie-sonda-recebimento", acao: "rodar a sonda", corpo: {} },
  { nome: "omie-sync-nfes-recebidas", acao: "sincronizar as notas", corpo: { empresa: "OBEN", dias: 1 } },
  { nome: "omie-sync-ctes-recebidos", acao: "sincronizar os fretes", corpo: { empresa: "OBEN", dias: 1 } },
  { nome: "omie-sync-pedidos-compra", acao: "sincronizar os pedidos de compra", corpo: { empresa: "OBEN", dias: 1 } },
  { nome: "omie-sync-vendas-items", acao: "sincronizar os itens de venda", corpo: { empresa: "OBEN", dias: 1 } },
  { nome: "omie-sync-sku-items", acao: "sincronizar os itens por SKU", corpo: { empresa: "OBEN", dias: 1 } },
  // Lote 11 do scanner (24/12/2026): escrita ou processamento em massa que nenhuma tela chama.
  { nome: "cmc-snapshot-backfill", acao: "regravar o histórico de custo", corpo: { modo: "grade", account: "vendas" } },
  { nome: "reposicao-depara-sayerlack-auto", acao: "gravar o de-para", corpo: {} },
  { nome: "sinais-batch", acao: "analisar as ligações", corpo: {} },
  { nome: "carteira-positivacao-snapshot", acao: "regravar o retrato mensal", corpo: { mes: "2026-01-01" } },
  // Os dois abaixo só têm gate no ramo que escreve; o corpo é o do ramo (no monthly-report, por omissão).
  { nome: "monthly-report", acao: "enviar", corpo: {} },
  { nome: "fin-cashflow-engine", acao: "salvar", corpo: { company: "oben", save_snapshot: true } },
  // P2 da revisão dos lotes 8 a 11 (25/12/2026): sem tela, só o cron chama.
  { nome: "omie-malha-sync", acao: "sincronizar a malha de produção", corpo: {action: "x"} },
  { nome: "omie-nfe-reconcile", acao: "reconciliar as notas de entrada", corpo: {} },
  { nome: "omie-pv-exclusao-reconciliar", acao: "reconciliar os pedidos excluídos", corpo: {} },
  { nome: "picking-fila-omie", acao: "sincronizar a fila de separação", corpo: {modo: "sincronizar", conta: "x"} },
  { nome: "analytics-outbox-drain", acao: "escoar a fila de eventos", corpo: {} },
  { nome: "email-crs-ajuste-lote", acao: "enviar o e-mail ao fornecedor", corpo: {} },
  { nome: "whatsapp-disparo-rota", acao: "disparar o WhatsApp da rota", corpo: {x: 1} },
  { nome: "whatsapp-status-pedido", acao: "avisar o cliente do status do pedido", corpo: {} },
];

const handlers = new Map<string, (r: Request) => Response | Promise<Response>>();
for (const e of EDGES) {
  const alvo = new URL(`../${e.nome}/index.ts`, import.meta.url);
  if (e.ia) await importarEdgeComAnthropicFalsa(alvo);
  else await import(alvo.href);
  handlers.set(e.nome, h.handler());
}

const chamar = (nome: string, headers: Record<string, string>, corpo: unknown) =>
  handlers.get(nome)!(
    new Request(`${ENV_TESTE.SUPABASE_URL}/functions/v1/${nome}`, {
      method: "POST",
      headers: { "content-type": "application/json", ...headers },
      body: JSON.stringify(corpo),
    }),
  );
const ehRecusaDoGate = (status: number, texto: string) => status === 403 && texto.includes("Só o master pode");

Deno.test("cada edge registrou o PRÓPRIO handler", () => {
  igual(new Set(handlers.values()).size, EDGES.length, "handlers distintos");
});

for (const e of EDGES) {
  Deno.test(`${e.nome}: employee → 403 do gate e zero efeito`, async () => {
    h.limpar();
    const r = await chamar(e.nome, { Authorization: "Bearer jwt-employee" }, e.corpo);
    const texto = await r.text();
    igual(r.status, 403, "status");
    igual(texto.includes(`Só o master pode ${e.acao}`), true, `marca do ramo em: ${texto.slice(0, 120)}`);
    igual(h.chamadasForaDoGate().length, 0, "nenhuma leitura ou escrita fora do gate");
  });

  Deno.test({
    name: `${e.nome}: master, cron e service_role não param no gate`,
    sanitizeOps: false,
    sanitizeResources: false,
    fn: async () => {
      const credenciais: [string, Record<string, string>][] = [
        ["master", { Authorization: "Bearer jwt-master" }],
        ["service_role", { Authorization: `Bearer ${ENV_TESTE.SUPABASE_SERVICE_ROLE_KEY}` }],
        ["cron", { "x-cron-secret": ENV_TESTE.CRON_SECRET }],
      ];
      for (const [quem, headers] of credenciais) {
        h.limpar();
        const r = await chamar(e.nome, headers, e.corpo);
        const texto = await r.text();
        igual(r.status === 401, false, `${quem} parou antes do gate, na autenticação`);
        igual(ehRecusaDoGate(r.status, texto), false, `${quem} barrado pelo gate: ${texto.slice(0, 120)}`);
        if (quem === "cron" && e.cronBarrado) igual(r.status, 403, "a importadora segue recusando cron por regra própria");
      }
    },
  });
}

// O gate condicional não pode fechar o que o funcionário usa: a prévia do relatório e a projeção na tela.
for (const [nome, corpo] of [
  ["monthly-report", { preview_only: true }],
  ["monthly-report", { send_email: false }],
  ["fin-cashflow-engine", { company: "oben" }],
] as [string, unknown][]) {
  Deno.test({
    name: `${nome} ${JSON.stringify(corpo)}: employee segue sem envio nem gravação`,
    sanitizeOps: false,
    sanitizeResources: false,
    fn: async () => {
      h.limpar();
      const r = await chamar(nome, { Authorization: "Bearer jwt-employee" }, corpo);
      igual(ehRecusaDoGate(r.status, await r.text()), false, "não é recusa do gate");
      igual(h.chamadasForaDoGate().length > 0, true, "passou do gate e leu");
    },
  });
}

Deno.test("fin-cashflow-engine: horizonte fora de 1..52 → 400 antes de ler", async () => {
  for (const horizon_weeks of [0, 53, 1.5, "13"]) {
    h.limpar();
    const r = await chamar("fin-cashflow-engine", { Authorization: "Bearer jwt-master" }, { company: "oben", horizon_weeks });
    igual(r.status, 400, `horizon_weeks=${horizon_weeks}`);
    igual((await r.text()).includes("horizon_weeks inválido"), true, "marca do ramo");
    igual(h.chamadasForaDoGate().length, 0, "zero leitura");
  }
});
