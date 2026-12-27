import { createClient } from "npm:@supabase/supabase-js@2";
import { criarClienteAnthropic } from "../_shared/anthropic-cliente.ts";
import { canariaSemPreco } from "../_shared/extracao-pedido-saida-ia.ts";
import { type ClienteSupabase, type DepsExtracao, erroSemDado, extrairPedido, type ItemHistorico } from "../_shared/extracao-pedido.ts";
import { classificarFlag, erroFlagAmbigua } from "../_shared/sonda-versao.ts";
import { authorizeCronOrStaff } from "../_shared/auth.ts";
import { classificarSonda, EFEITO, erroSondaAmbigua, respostaSonda, VERSAO } from "./versao.ts";
import { buscarClientesOmie } from "./clientes-omie.ts";

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type, x-supabase-client-platform, x-supabase-client-platform-version, x-supabase-client-runtime, x-supabase-client-runtime-version",
};

/**
 * Corpo da requisição — o CONTRATO que o chamador manda, não uma validação dele.
 *
 * `req.json()` devolve `any`, e enquanto o corpo ficou sem anotação todo o destructuring do fluxo
 * real herdava `any`: o TypeScript ficava CEGO a defeito de tipo neste caminho inteiro. Dois já
 * moraram nessa cegueira — `montarSystemBlocks(searchCustomer)` declarado `boolean` recebendo a
 * string do termo de busca (#1938), e o `push({ type: "text", text })` com `text` possivelmente
 * `undefined`. Anotar não conserta os dois (o primeiro já está consertado, o segundo é inerte);
 * conserta o TERCEIRO, o que ainda não aconteceu.
 *
 * ⚠️ Anotação NÃO é validação: o corpo chega de fora e ninguém garante que os campos venham com
 * estes tipos. Quem protege contra corpo não-objeto é o guard de runtime no `const body` abaixo, e
 * contra corpo vazio é o `if (!text && allImages.length === 0)`. O tipo descreve o que o
 * `useUnifiedAIAssistant` envia; o runtime continua defendendo o resto.
 *
 * `searchCustomer` é `unknown` de PROPÓSITO — o código só o consome por truthiness (`!!`, `if`,
 * ternário), e `unknown` é o único tipo que deixa isso passar E faz o TS RECUSAR a passagem do
 * valor cru para um parâmetro `boolean`. Ou seja: o defeito #1938 vira erro de compilação em vez
 * de mentira silenciosa. Trocar por `boolean` faria o `!!` do call-site parecer sobra e convidaria
 * a removê-lo.
 */
type CorpoRequisicao = {
  text?: string;
  imageBase64?: string;
  imagesBase64?: string[];
  // Sem `products` desde a v1.17 (PR 3.3): o catálogo é lido e ranqueado AQUI (`_shared/extracao-pedido-busca-candidatos.ts`).
  // O front antigo (antes do Publish) ainda o manda; a edge o ignora — por isso a ordem é edge
  // primeiro, Publish depois, e as duas metades convivem nos dois sentidos.
  userTools?: unknown[];
  customerUserId?: string;
  searchCustomer?: unknown;
};

/** O histórico que a TELA usa: as duas leituras juntas. Leitura que falha entra como vazia. */
async function carregarHistorico(db: ClienteSupabase, customerUserId: string): Promise<ItemHistorico[]> {
  type LinhaItem = {
    product_id: string | null;
    quantity: number;
    omie_products: { descricao?: string; codigo?: string; account?: string } | null;
  };
  type LinhaPedido = { items: unknown; service_type: string | null };
  const [{ data: recentItems }, { data: recentOrders }] = await Promise.all([
    db
      .from("order_items")
      .select("product_id, quantity, omie_products(descricao, codigo, account)")
      .eq("customer_user_id", customerUserId)
      .order("created_at", { ascending: false })
      .limit(50),
    db
      .from("orders")
      .select("items, service_type, created_at")
      .eq("user_id", customerUserId)
      .order("created_at", { ascending: false })
      .limit(20),
  ]);
  const historico: ItemHistorico[] = [];
  // `length > 0`, e não `?? []`: resposta fora do contrato (objeto em vez de lista) não pode derrubar a outra leitura.
  const itens = recentItems as LinhaItem[] | null;
  for (const item of itens && itens.length > 0 ? itens : []) {
    const prod = item.omie_products;
    historico.push({
      tipo: "produto",
      chave: item.product_id || prod?.codigo || '',
      produto: prod ? { descricao: prod.descricao ?? '', codigo: prod.codigo ?? '', account: prod.account || 'oben' } : null,
      quantidade: item.quantity,
    });
  }
  const pedidos = recentOrders as LinhaPedido[] | null;
  for (const order of pedidos && pedidos.length > 0 ? pedidos : []) {
    if (order.service_type) historico.push({ tipo: "servico", nome: order.service_type });
    if (order.items && Array.isArray(order.items)) {
      for (const item of order.items as Array<{ category?: string }>) {
        if (item.category) historico.push({ tipo: "servico", nome: item.category });
      }
    }
  }
  return historico;
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") {
    return new Response(null, { headers: corsHeaders });
  }

  // ⚠️ SONDA DE VERSÃO — ANTES do gate de `Bearer ` do handler e ANTES do createClient. Ver
  // versao.ts / _shared/sonda-versao.ts. A ordem não é estética: o gate abaixo é JWT de usuário e
  // NÃO conhece `x-cron-secret`, então uma sonda colocada depois dele seria inalcançável pelo
  // caminho documentado (SQL Editor via net.http_post) — exatamente o defeito que o #1882 corrigiu
  // na `recommend`. É também o que separa esta sonda da CANÁRIA de preço logo abaixo: aquela vive
  // depois do gate de staff, então só o app logado a alcança, e o `contrato` dela nomeia o
  // contrato de PREÇO (hoje: a IA não precifica), não a fatia do prompt.
  //
  // O parse subiu para cá porque `req.json()` é one-shot: o corpo lido aqui é reaproveitado como
  // `body` pelo fluxo real. JSON inválido passa a responder 400 em vez de 500 pelo catch geral
  // (erro do cliente contado como falha nossa), e corpo `null` — que estourava TypeError no
  // destructuring — vira `{}` e cai na validação de "texto ou imagem é obrigatório", que é o que
  // ele sempre foi.
  //
  // ANOTADO (`CorpoRequisicao`, no topo do arquivo): sem isto `req.json()` devolvia `any` e o
  // destructuring do fluxo real herdava `any` — o TS ficava cego a defeito de tipo no caminho
  // inteiro. `| null` porque o guard de runtime logo abaixo existe para o corpo `null`, e a
  // anotação não pode apagar da vista do TS o caso que o guard trata.
  //
  // ⚠️ O CONTADOR do `deno check` não é o sensor desta classe: `any` é atribuível a qualquer coisa,
  // então enquanto o corpo foi `any` os defeitos de tipo daqui simplesmente NÃO existiam para o
  // compilador — consertá-los não movia o número, e anotar não o abaixa. O sensor é o TESTE; o
  // número serve só para provar que a anotação não INTRODUZIU erro (baseline 15, medido antes e
  // depois). `Record<string, unknown>` levaria a 24 (medido) porque cada campo viraria `unknown`
  // e estouraria nos consumidores — por isso o tipo nomeia os campos reais.
  let corpoBruto: CorpoRequisicao | null;
  try {
    corpoBruto = await req.json();
  } catch {
    return new Response(JSON.stringify({ error: "invalid JSON" }), {
      status: 400, headers: { ...corsHeaders, "Content-Type": "application/json" },
    });
  }
  const decisaoSonda = classificarSonda(corpoBruto);
  if (decisaoSonda.tipo !== "disparo") {
    const auth = await authorizeCronOrStaff(req);
    if (!auth.ok) return auth.response;
    if (decisaoSonda.tipo === "sonda") {
      return new Response(JSON.stringify(respostaSonda(VERSAO)), {
        status: 200, headers: { ...corsHeaders, "Content-Type": "application/json" },
      });
    }
    return new Response(JSON.stringify({ error: erroSondaAmbigua(decisaoSonda.valor, EFEITO) }), {
      status: 400, headers: { ...corsHeaders, "Content-Type": "application/json" },
    });
  }

  try {
    const authHeader = req.headers.get("Authorization");
    if (!authHeader?.startsWith("Bearer ")) {
      return new Response(JSON.stringify({ error: "Não autorizado" }), {
        status: 401, headers: { ...corsHeaders, "Content-Type": "application/json" },
      });
    }

    const supabaseUrl = Deno.env.get("SUPABASE_URL")!;
    const supabaseAnonKey = Deno.env.get("SUPABASE_ANON_KEY")!;
    const supabaseAuth = createClient(supabaseUrl, supabaseAnonKey, {
      global: { headers: { Authorization: authHeader } },
    });

    const token = authHeader.replace("Bearer ", "");
    const { data, error: authError } = await supabaseAuth.auth.getClaims(token);
    if (authError || !data?.claims) {
      return new Response(JSON.stringify({ error: "Token inválido" }), {
        status: 401, headers: { ...corsHeaders, "Content-Type": "application/json" },
      });
    }
    const loggedInUserId = (data.claims as { sub?: string }).sub || "";

    // SECURITY: staff-only — prevents customer PII enumeration via
    // searchCustomer + service_role profile bulk-fetch.
    {
      const supabaseKeyForRoles = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
      const supabaseRoles = createClient(supabaseUrl, supabaseKeyForRoles);
      const { data: callerRoles } = await supabaseRoles
        .from("user_roles")
        .select("role")
        .eq("user_id", loggedInUserId);
      const allowed = new Set(["employee", "master"]);
      if (!(callerRoles ?? []).some((r: { role: string }) => allowed.has(r.role))) {
        return new Response(JSON.stringify({ error: "Forbidden" }), {
          status: 403, headers: { ...corsHeaders, "Content-Type": "application/json" },
        });
      }
    }

    // Corpo já consumido pela sonda acima (`req.json()` é one-shot). Não-objeto vira {} — cai na
    // validação de "texto ou imagem é obrigatório" logo abaixo, exatamente como antes.
    const body: CorpoRequisicao = (typeof corpoBruto === "object" && corpoBruto !== null ? corpoBruto : {});
    const { text, imageBase64, imagesBase64, userTools, customerUserId, searchCustomer } = body;
    // O orçamento de tempo da análise (extracao-pedido-prazo-ia.ts) vale para a requisição INTEIRA.
    const iniciadoEm = Date.now();

    // CANÁRIA COMPORTAMENTAL (staff-gated — já passou pelo gate de auth+staff acima). Prova que a
    // edge REALMENTE DEPLOYADA não precifica: roda a MESMA `montarRespostaAnalise` do fluxo real
    // sobre uma fixture cujos itens trazem preço (o `unit_price` que o LLM devolvia e um `preco`
    // alucinado) e exige que nenhum saia — e que o item SAIA (uma fronteira que devolvesse lista
    // vazia teria "zero preços" e seria sempre-verde). Probe HTTP = única evidência de que o deploy
    // do Lovable não reverteu a lógica. Não toca LLM/Omie/DB. Ver edge-money-path-invariants.
    //
    // HISTÓRICO: até `v1.3` esta canária atestava o merge "praticado vence Omie" (contrato
    // `praticado-vence-omie-v1`, #1089). O merge saiu da edge junto com o enriquecimento de preço
    // — o objeto que ela atestava deixou de existir, então o contrato MUDA (não é bump de fatia).
    //
    // CLASSIFICADOR ROBUSTO (não `canary === true` cru): quem invoca é o founder pelo SQL Editor, e
    // `jsonb_build_object('canary', true)` vira a STRING "true" com facilidade. Sob a comparação
    // crua isso caía no FLUXO REAL — uma análise de pedido com LLM, que gasta token E devolve uma
    // resposta INDISTINGUÍVEL de "bundle velho ignorou o parâmetro" (armadilha 1 de
    // docs/agent/deploy.md §Canárias). Valor presente mas não reconhecido é AMBÍGUO → recusa 400,
    // nunca execução por omissão. Chave AUSENTE segue direto para o fluxo real (o chamador normal).
    const decisaoCanaria = classificarFlag(body, "canary");
    if (decisaoCanaria.tipo === "ambiguo") {
      return new Response(
        JSON.stringify({
          error: erroFlagAmbigua(
            "canary",
            decisaoCanaria.valor,
            "esta edge analisa o pedido com LLM (token gasto) e a resposta ficaria indistinguível de bundle velho",
          ),
        }),
        { status: 400, headers: { ...corsHeaders, "Content-Type": "application/json" } },
      );
    }
    if (decisaoCanaria.tipo === "sonda") {
      // A MEDIÇÃO (fixture, contagem pelo nome literal, controle do sempre-verde) mora em
      // `canariaSemPreco` (extracao-pedido-saida-ia.ts), para o teste Deno rodar a MESMA conta que esta edge serve. O
      // `contrato` fica LITERAL aqui: é por ele que o `canaria-contrato-bump-gate` acha esta canária, e
      // quem o exige é o card de Governança (`CONTRATO_ESPERADO`, código do FRONT) — a troca só
      // discrimina com o Publish E o deploy. ⚠️ BUMP a cada fatia que mude o que ela atesta.
      return new Response(
        JSON.stringify({
          canary: true,
          contrato: "ia-nao-precifica-v3",
          ...canariaSemPreco(),
        }),
        { headers: { ...corsHeaders, "Content-Type": "application/json" } },
      );
    }

    // Support single image (imageBase64) or multiple images (imagesBase64)
    const allImages: string[] = [];
    if (imagesBase64 && Array.isArray(imagesBase64)) {
      allImages.push(...imagesBase64.slice(0, 5));
    } else if (imageBase64) {
      allImages.push(imageBase64);
    }

    // O miolo (catálogo, prompt, IA, resgate, cliente) é o núcleo compartilhado com o agente de pedido.
    const resultado = await extrairPedido(
      {
        texto: text || "",
        imagensBase64: allImages,
        ferramentasDoCliente: userTools || [],
        clienteUserId: customerUserId || null,
        buscarCliente: !!searchCustomer,
        excluirDosCandidatos: loggedInUserId,
      },
      {
        // Os três `get` são sob demanda de propósito: o núcleo só os lê quando precisa, então corpo vazio
        // continua 400 (e não 500) sem a chave da IA, e o Omie só é configurado depois da transcrição.
        get db() {
          // Cast estrutural: o núcleo testável não importa supabase-js (a suíte roda --no-remote).
          return createClient(supabaseUrl, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!) as unknown as ClienteSupabase;
        },
        get anthropic() {
          const ANTHROPIC_API_KEY = Deno.env.get("ANTHROPIC_API_KEY");
          if (!ANTHROPIC_API_KEY) throw new Error("ANTHROPIC_API_KEY is not configured");
          return criarClienteAnthropic(ANTHROPIC_API_KEY);
        },
        sinal: req.signal,
        iniciadoEm,
        get buscarClientesOmie(): DepsExtracao["buscarClientesOmie"] {
          const OMIE_APP_KEY = Deno.env.get("OMIE_OBEN_APP_KEY");
          const OMIE_APP_SECRET = Deno.env.get("OMIE_OBEN_APP_SECRET");
          const credenciais = OMIE_APP_KEY && OMIE_APP_SECRET
            ? { appKey: OMIE_APP_KEY, appSecret: OMIE_APP_SECRET }
            : null;
          return (termos, sinal) => buscarClientesOmie(termos, credenciais && { credenciais, sinal });
        },
        carregarHistorico,
      },
      "tela",
    );
    return new Response(JSON.stringify(resultado.ok ? resultado.resposta : resultado.corpo), {
      status: resultado.ok ? 200 : resultado.status,
      headers: { ...corsHeaders, "Content-Type": "application/json" },
    });

  } catch (error) {
    // O objeto inteiro levava a mensagem, e a mensagem pode trazer dado (URL com o termo, trecho do body
    // num SyntaxError, documento num erro de validação). A classe e o ponto do `throw` bastam para achar.
    console.error("analyze-unified-order error:", erroSemDado(error));
    return new Response(JSON.stringify({ error: "Erro ao processar solicitação" }), {
      status: 500, headers: { ...corsHeaders, "Content-Type": "application/json" },
    });
  }
});
