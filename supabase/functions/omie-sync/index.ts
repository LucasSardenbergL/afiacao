import { createClient, type SupabaseClient } from "npm:@supabase/supabase-js@2";
import { authorizeCronOrStaff } from "../_shared/auth.ts";
import { documentoParaCadastro, normalizarDocumento } from "../_shared/cnpj-alfanumerico.ts";
import { lookupDevolveuOMesmoDocumento } from "../_shared/lookup-documento.ts";
import { razaoFiscalParaCadastro, razaoSemCpf, temCpfMascarado } from "../_shared/razao-fiscal.ts";
import { paginaDeClientesPorDocumento, primeiroClientePorDocumento } from "./busca-documento.ts";
import { buscarClienteEstrito } from "../_shared/lookup-cliente-estrito.ts";
import { classificarFaultstring, redigirSegredo } from "../_shared/omie-falha.ts";
import { chamarComRelogio, prazoDaChamadaOmie } from "../_shared/omie-chamada-relogio.ts";
import { montarParcelasOS, parcelasComValor } from "./parcelas-os.ts";
import { classificarSonda, EFEITO, erroSondaAmbigua, respostaSonda, VERSAO } from "./versao.ts";
import { ausenciaDaOS, montarAssinaturaOS } from "./chave-os.ts";
import { criarOuReconciliarOS, type DesfechoOS, OsAcaoNoOmieError, type ReservaOS } from "./os-idempotente.ts";
import { enderecoDaOs, MODALIDADE_LEGADA, modalidadeDaOs, turnoDaOs } from "./modalidade-os.ts";
import { avisoEnderecoTurnoOs } from "./reenvio-os-local.ts";
import { escapeHtml } from "../_shared/escape-html.ts";
import { mensagemDeErro } from "../_shared/erro-mensagem.ts";
import { decidirVinculoOS, type DesfechoVinculoOS, mensagemVinculoOS } from "./vinculo-os.ts";
import {
  aplicarReciboNoPayload,
  type DepsConsultaExclusaoOs,
  depsRegistroLocalOs,
  type DepsReciboOs,
  type DesfechoOsRecibo,
  enviarOsPorRecibo,
  alvosDaExclusaoOs,
  chaveDoEspelho,
  ausenciaAfirmadaDaOS,
  provarAusenciaDaOs,
  provaDaExclusaoOs,
  itensParaRegistroLocal,
  registrarLocalOs,
  validarReciboOs,
} from "./recibo-os.ts";
import { type LinhaRecibo, type ReciboEnvio, recusaSemRecibo } from "../_shared/recibo-conta.ts";
import { DESCONTO_ALTERAR_OS_RECUSADO, type ItemAlterarOs, reciboPertenceAOs, servicosDoAlterarOs } from "./servicos-alterar-os.ts";
import { ALTERACAO_OS_RECUSADA, type AlteracaoPendente, depsAlteracaoOs, falhaPermanenteDoOmie, liberarPendente, reconciliarAlteracao } from "./alteracao-os.ts";
// Resend usado via fetch direto à REST API (https://api.resend.com/emails) para evitar dep npm

// Origem fixa "*" (igual ao `_shared/auth.ts`; a auth é por Bearer, não cookie): o secret ALLOWED_ORIGIN
// valia "123456" em prod e o navegador rejeitava todo preflight — 5 edges mudas para o app (2026-10-12).
const ALLOWED_ORIGIN = "*";

const corsHeaders = {
  "Access-Control-Allow-Origin": ALLOWED_ORIGIN,
  "Access-Control-Allow-Headers":
    "authorization, x-client-info, apikey, content-type, x-supabase-client-platform, x-supabase-client-platform-version, x-supabase-client-runtime, x-supabase-client-runtime-version",
};

const OMIE_API_URL = "https://app.omie.com.br/api/v1";

interface OmieResponse {
  faultstring?: string;
  faultcode?: string;
  nCodCli?: number;
  cCodIntCli?: string;
  nCodOS?: number;
  cNumOS?: string;
}

interface OmieClienteCadastro {
  codigo_cliente_omie?: number;
  codigo_cliente_integracao?: string | null;
  razao_social?: string;
  nome_fantasia?: string;
  cnpj_cpf?: string;
  email?: string;
  telefone1_numero?: string;
  codigo_vendedor?: number | null;
  recomendacoes?: { codigo_vendedor?: number | null };
}

interface OmieListarClientesResponse {
  clientes_cadastro?: OmieClienteCadastro[];
  total_de_paginas?: number;
  faultstring?: string;
}

interface OmieIncluirClienteResponse {
  codigo_cliente_omie?: number;
  nCodCli?: number;
  faultstring?: string;
}

interface OmieServicoCadastro {
  intListar?: { nCodServ?: number; cCodIntServ?: string };
  descricao?: { cDescricao?: string; cDescrCompleta?: string };
  cabecalho?: { cDescricao?: string; cIdTrib?: string; nValorUnit?: number; cUnidade?: string };
  impostos?: { nCodServ?: string };
  info?: { inativo?: string };
}

interface OmieListarServicosResponse {
  cadastros?: OmieServicoCadastro[];
  faultstring?: string;
}

interface OmieContaCorrente {
  nCodCC?: number;
  descricao?: string;
  cDescricao?: string;
  cCodCCInt?: string;
  cNomeBanco?: string;
  cAgencia?: string;
  cNumeroConta?: string;
  cTipo?: string;
  tipo?: string;
}

interface OmieListarContasCorrentesResponse {
  ListarContasCorrentes?: OmieContaCorrente[];
  conta_corrente_lista?: OmieContaCorrente[];
  faultstring?: string;
}

interface ServicoLocalRow {
  id: string;
  omie_codigo_servico: number;
  descricao: string;
  inativo: boolean;
}

// As contas do grupo que esta edge sabe consultar. A da edge é a Colacor SC (afiação); Oben e Colacor só são lidas
// para achar a razão FISCAL de um cliente que já existe lá (criar_cliente_afiacao com a razão mascarada).
const CREDENCIAIS_OMIE = {
  colacor_sc: { key: "OMIE_COLACOR_SC_APP_KEY", secret: "OMIE_COLACOR_SC_APP_SECRET", nome: "Colacor SC" },
  oben: { key: "OMIE_OBEN_APP_KEY", secret: "OMIE_OBEN_APP_SECRET", nome: "Oben" },
  colacor: { key: "OMIE_COLACOR_APP_KEY", secret: "OMIE_COLACOR_APP_SECRET", nome: "Colacor" },
} as const;
type ContaOmie = keyof typeof CREDENCIAIS_OMIE;

// Função para fazer chamadas à API do Omie
async function callOmieApi(
  endpoint: string,
  call: string,
  params: Record<string, unknown>,
  conta: ContaOmie = "colacor_sc",
): Promise<OmieResponse> {
  const cred = CREDENCIAIS_OMIE[conta];
  const OMIE_APP_KEY = Deno.env.get(cred.key);
  const OMIE_APP_SECRET = Deno.env.get(cred.secret);

  if (!OMIE_APP_KEY || !OMIE_APP_SECRET) {
    throw new Error(`Credenciais do Omie (${cred.nome}) não configuradas`);
  }

  const body = {
    call,
    app_key: OMIE_APP_KEY,
    app_secret: OMIE_APP_SECRET,
    param: [params],
  };

  console.log(`[Omie API] Chamando ${endpoint} - ${call}`);
  // ⚠️ NUNCA logar `body`: ele carrega `app_key`/`app_secret` INTEIROS, e o log da edge fica
  // RETIDO e visível no painel do Supabase/Lovable — a cada invocação. Publicar credencial em
  // log não é diagnóstico, é vazamento (mesmo corolário de privacidade que obrigou o
  // `redigirSegredo` na faultstring logo abaixo: money-path §"O MARCADOR mente"). O que torna a
  // chamada diagnosticável é o `param` — mas ele carrega CPF/CNPJ, nome e endereço de cliente (M-36,
  // LGPD), então só os NOMES dos campos vão para o log, nunca os valores.
  console.log(`[Omie API] Param (campos):`, body.param.map((p) => Object.keys(p ?? {}).join(",")).join(" | "));

  // Teto de relógio (M-33 p3, molde do #3001): 140s por chamada, uma tentativa só (não há retry
  // aqui). Falha de ESCRITA (IncluirOS/AlterarOS/ExcluirOS/IncluirCliente) sai marcada como
  // indeterminada — o Omie pode ter gravado — e nunca como "não existe" (ver osAusenteNoOmie) nem
  // como transitória. A chave do IncluirOS é determinística do pedido desde a v1.15
  // (`chave-os.ts` + reserva `afiacao_os_envio`): o reenvio após a indeterminada reconcilia pela
  // chave em vez de duplicar. _shared/omie-chamada-relogio.ts
  const { response, result } = await chamarComRelogio(async (signal) => {
    const response = await fetch(`${OMIE_API_URL}/${endpoint}`, {
      method: "POST",
      headers: {
        "Content-Type": "application/json",
      },
      body: JSON.stringify(body),
      signal,
    });
    const result = await response.json();
    return { response, result };
  }, { metodo: call, conta, deadline: prazoDaChamadaOmie(Date.now()) });
  // Só a forma da resposta: o corpo traz cadastro de cliente/pedido (PII — M-36, LGPD).
  console.log(`[Omie API] Resposta (campos):`, Object.keys(result ?? {}).join(","));

  // `faultstring` ANTES do status (ordem canônica do #1614 — docs/agent/sync.md): o EOF do
  // contrato Omie chega às vezes acompanhado de 5xx, e lê-lo como falha de transporte trocaria
  // ausência REAL por erro. Quem separa "não existe" de "não consegui ver" são os call-sites,
  // pelo TEXTO da faultstring — por isso ela tem de sobreviver ao guard de status.
  if (result.faultstring) {
    throw new Error(`Erro Omie: ${redigirSegredo(String(result.faultstring))}`);
  }

  // Sem faultstring, só um 2xx é resposta. `fetch` NÃO lança em HTTP não-2xx: um 429/5xx cujo
  // corpo parseia sem `faultstring` (o `{}` de proxy/gateway) chegava aqui como resposta BOA, e
  // cada call-site o lia como um fato afirmado pelo Omie — `IncluirOS` gravava a OS com status
  // "enviado" e `omie_codigo_os` undefined (pedido carimbado como enviado ao ERP sem existir
  // lá), e o `ListarClientes` do self-service via `clientes_cadastro ?? []` = cliente inexistente,
  // porta de entrada para cadastro DUPLICADO. `HTTP <n>` é a forma que `classificarFaultstring`
  // reconhece como transitória (marcador ancorado, nunca o dígito solto — §"O MARCADOR mente").
  if (!response.ok) {
    throw new Error(`Erro Omie: HTTP ${response.status} em ${call}`);
  }

  // `faultcode` sem `faultstring` é a mesma família (erro sinalizado que o parse não enxerga) e
  // fecha a ordem canônica do #1614. Sem isto, um `200 {"faultcode":"5113"}` passava como sucesso:
  // o `sync_services` lia `cadastros` ausente como `[]` e INATIVAVA todo serviço local, e o
  // `IncluirOS` seguia gravando a OS como enviada (achado Codex xhigh).
  if (result.faultcode) {
    throw new Error(`Erro Omie: faultcode ${redigirSegredo(String(result.faultcode))} em ${call}`);
  }

  return result;
}

// Prova POSITIVA de que a OS não existe mais no Omie — o ÚNICO desfecho que autoriza a deleção
// local (o `sync_deleted_orders` apaga o pedido de 6 tabelas, e isso não tem volta).
//
// A classe transitória/permanente vence ANTES de qualquer marcador de ausência, e é essa ordem
// que faz o predicado valer: um "sem permissão para consultar" (credencial revogada) e um
// "timeout" carregam o vocabulário da negação sem provar ausência nenhuma — e devolveriam o
// mesmo erro para TODA OS da varredura, transformando um incidente do Omie em deleção da
// carteira inteira. Falha de transporte é "não consegui verificar", nunca "não existe".
//
// A lista é deliberadamente CONSERVADORA (precisão > recall): errar para "não deletar" deixa um
// pedido órfão visível, que o ciclo seguinte reavalia; errar para "deletar" destrói pedido,
// mensagens, avaliações e pontos de fidelidade de um cliente real. Ela é auto-instrumentada — o
// `console.warn` do call-site imprime toda mensagem que NÃO casou, então a faultstring real de
// OS inexistente aparece nos logs em vez de ser adivinhada aqui.
const MARCADORES_OS_AUSENTE = ["nao existe", "nao encontrad", "nao cadastrad"];

function osAusenteNoOmie(erro: unknown): boolean {
  const texto = erro instanceof Error ? erro.message : String(erro);
  const classe = classificarFaultstring(texto);
  // Só a classe INDETERMINADA chega aos marcadores. Barrar apenas transitório/permanente era o
  // furo: `fim_de_pagina` — o EOF do contrato Omie, "Não existem registros para a página" — passava
  // pela peneira e, normalizado, casava o marcador "nao existe" (achado Codex xhigh, confirmado
  // executando `classificarFaultstring`). O EOF de PAGINAÇÃO chegando por um `ConsultarOS` (que
  // não pagina) é sinal fora de contexto, e a resposta a sinal fora de contexto não pode ser
  // apagar 6 tabelas. Exigir `indeterminada` barra exatamente a frase do EOF sem cegar as demais
  // formas de ausência, que não citam "para a página".
  if (classe !== "indeterminada") return false;
  // Normalização ASCII (sem acento, minúsculo) — o Omie mistura caixa e acentuação entre
  // mensagens, e casar acento é armadilha recorrente do repo (money-path §"a sabotagem não
  // casou nada"). Sequência de ESCAPE, nunca combining mark literal no fonte.
  const t = texto.normalize("NFD").replace(/[\u0300-\u036f]/g, "").toLowerCase();
  return MARCADORES_OS_AUSENTE.some((m) => t.includes(m));
}

// Função para enviar notificação de novo pedido para administração
async function sendOrderNotificationEmail(
  profileData: { name: string; email?: string; phone?: string; document?: string },
  osNumber: string,
  orderItems: Array<{ category: string; quantity: number; toolName?: string }>
): Promise<void> {
  const RESEND_API_KEY = Deno.env.get("RESEND_API_KEY");
  const ADMIN_EMAIL = "colacorcomercial@gmail.com";
  // O nome vem do body (o front manda o nome_fantasia ou a razão do cliente). Razão de MEI com o CPF do titular sai
  // mascarada no assunto e no corpo, para qualquer build do front (_shared/razao-fiscal.ts, M1 de 2026-11-11).
  const nomeCliente = razaoSemCpf(profileData.name);

  if (!RESEND_API_KEY) {
    console.log("[Notificação] RESEND_API_KEY não configurada, pulando envio de email");
    return;
  }

  try {
    // Formatar lista de itens. Todo valor do body passa por escapeHtml (scanner `ec253a34`): o
    // nome do cliente e o item digitado chegavam crus ao HTML do e-mail da equipe.
    const itemsList = orderItems
      .map(item => `• ${escapeHtml(item.quantity)}x ${escapeHtml(item.toolName || item.category)}`)
      .join("<br>");

    const emailHtml = `
      <div style="font-family: Arial, sans-serif; max-width: 600px; margin: 0 auto;">
        <h2 style="color: #1a1a2e; border-bottom: 2px solid #e94560; padding-bottom: 10px;">
          🔔 Novo Pedido Recebido
        </h2>
        
        <div style="background-color: #f8f9fa; padding: 20px; border-radius: 8px; margin: 20px 0;">
          <h3 style="color: #16213e; margin-top: 0;">Ordem de Serviço: ${escapeHtml(osNumber)}</h3>
          
          <p><strong>Cliente:</strong> ${escapeHtml(nomeCliente)}</p>
          ${profileData.email ? `<p><strong>Email:</strong> ${escapeHtml(profileData.email)}</p>` : ""}
          ${profileData.phone ? `<p><strong>Telefone:</strong> ${escapeHtml(profileData.phone)}</p>` : ""}
          ${profileData.document ? `<p><strong>Documento:</strong> ${escapeHtml(profileData.document)}</p>` : ""}
        </div>
        
        <div style="margin: 20px 0;">
          <h4 style="color: #16213e;">Itens do Pedido:</h4>
          <div style="background-color: #fff; border: 1px solid #ddd; padding: 15px; border-radius: 8px;">
            ${itemsList}
          </div>
        </div>
        
        <p style="color: #666; font-size: 12px; margin-top: 30px;">
          Este é um email automático enviado pelo sistema ColaCor App.
        </p>
      </div>
    `;

    const emailResponse = await fetch("https://api.resend.com/emails", {
      method: "POST",
      headers: {
        Authorization: `Bearer ${RESEND_API_KEY}`,
        "Content-Type": "application/json",
      },
      body: JSON.stringify({
        from: "ColaCor App <onboarding@resend.dev>",
        to: [ADMIN_EMAIL],
        subject: `Novo Pedido - OS ${osNumber} - ${nomeCliente}`,
        html: emailHtml,
      }),
    });

    const emailData = await emailResponse.json().catch(() => ({}));
    console.log("[Notificação] Email enviado com sucesso:", emailData);
  } catch (error) {
    // Não lançar erro para não afetar o fluxo principal do pedido
    console.error("[Notificação] Erro ao enviar email de notificação:", error);
  }
}
// Onda D 4b-3: o código Omie (colacor_sc) da OS é DESTE titular? Mapa fresco primeiro; sem linha no mapa,
// o documento da Omie para o código contra o do perfil (vinculo-os.ts). Leitura com erro → indeterminado.
async function conferirVinculoOS(
  supabase: SupabaseClient,
  customerUserId: string,
  codigo: number,
): Promise<DesfechoVinculoOS> {
  if (!Number.isSafeInteger(codigo) || codigo <= 0) return { ok: false, motivo: "indeterminado" };
  const { data: mapaRows, error: mapaErr } = await supabase
    .from("omie_customer_account_map_fresco")
    .select("user_id")
    .eq("account", "colacor_sc")
    .eq("omie_codigo_cliente", codigo);
  const mapa = mapaErr
    ? { erro: true as const }
    : { erro: false as const, userIds: (mapaRows ?? []).map((r) => r.user_id).filter((u): u is string => !!u) };
  if (mapa.erro || mapa.userIds.length > 0) return decidirVinculoOS({ customerUserId, codigo, mapa });
  let omie: { erro: true } | { erro: false; codigo: number | null; cnpjCpf: string | null };
  try {
    const r = await callOmieApi("geral/clientes/", "ListarClientes", {
      pagina: 1, registros_por_pagina: 2, clientesFiltro: { codigo_cliente_omie: codigo },
    }) as unknown as OmieListarClientesResponse;
    const lista = r.clientes_cadastro ?? [];
    const c = lista.length === 1 ? lista[0] : null;
    omie = { erro: false, codigo: c ? Number(c.codigo_cliente_omie) : null, cnpjCpf: c?.cnpj_cpf ?? null };
  } catch (e) {
    console.error(`[vinculo-os] cliente ${codigo} não lido na Omie: ${e instanceof Error ? e.message : "erro"}`);
    omie = { erro: true };
  }
  const { data: perfilRow, error: perfilErr } = await supabase
    .from("profiles")
    .select("document, cnpj")
    .eq("user_id", customerUserId)
    .maybeSingle();
  const perfil = perfilErr
    ? { erro: true as const }
    : { erro: false as const, document: perfilRow?.document ?? null, cnpj: perfilRow?.cnpj ?? null };
  return decidirVinculoOS({ customerUserId, codigo, mapa, omie, perfil });
}

interface ClienteOmieResult {
  omieCodigoCliente: number;
  omieCodigoVendedor?: number;
}

// MIRROR-START omie-sync-identidade — espelhado verbatim de src/lib/omie/omie-sync-identidade.ts
// Decisão de identidade Omie do PEDIDO SELF-SERVICE (conta colacor_sc) — money-path P0-B-bis. PURA:
// recebe a linha da VIEW FRESCA account-correta (omie_customer_account_map_fresco) já buscada + os
// matches da API Omie (registros_por_pagina:2) e decide o código autoritativo OU fail-closed.
// Precisão>recall: doc-ambíguo (2+ códigos distintos), ausência confirmada, ou código bigint não
// representável = REJECT. NÃO lê o espelho poluído omie_clientes. A âncora (user_id, account) e o I/O
// (buscar a view, buscar a API, write-back) ficam no chamador; aqui só a decisão. Espelhado no edge
// (Deno não importa de src/); paridade textual no CI em src/__tests__/edge-money-path-invariants.test.ts.
interface MatchOmie { codigo_cliente: number; codigo_vendedor: number | null }
type IdentidadeSelfService =
  | { ok: true; codigo_cliente: number; codigo_vendedor: number | null }
  | { ok: false; needOmie: true }
  | { ok: false; erro: 'doc-ambíguo' | 'sem-vinculo' | 'codigo-inseguro' };

function decidirIdentidadeSelfService(args: {
  viewRow: MatchOmie | null;
  omieMatches: MatchOmie[] | null;
  /** A busca API foi TRUNCADA (Omie indicou mais registros que os buscados)? Se sim, registros:2 não
   *  prova unicidade — pode haver um código distinto nas páginas não vistas (Codex P1). */
  omieTruncado?: boolean;
}): IdentidadeSelfService {
  const { viewRow, omieMatches, omieTruncado } = args;

  let cand: MatchOmie;
  if (viewRow) {
    // View fresca já é account-correta (1 linha por (user_id, account)) — resolve sem API, não pagina.
    cand = viewRow;
  } else {
    // Ausência na view → o chamador precisa buscar a API Omie por documento.
    if (omieMatches === null) return { ok: false, needOmie: true };
    // Dedup por código: 2+ códigos DISTINTOS no mesmo doc = ambíguo — chutar o 1º seria last-write-wins.
    const distintos = [...new Map(omieMatches.map((m) => [String(m.codigo_cliente), m])).values()];
    if (distintos.length > 1) return { ok: false, erro: 'doc-ambíguo' };
    if (distintos.length === 0) return { ok: false, erro: 'sem-vinculo' };
    // 1 código distinto nos matches vistos. Se a busca foi TRUNCADA, um código diferente pode existir
    // nas páginas não vistas → registros:2 não prova unicidade → fail-closed (não arrisca cliente errado).
    if (omieTruncado) return { ok: false, erro: 'doc-ambíguo' };
    cand = distintos[0];
  }

  // Segurança de representação (bigint): códigos Omie são bigint; Number perde precisão ≥ 2^53. Um código
  // truncado mandaria o pedido pro cliente errado — fail-closed em vez de arriscar (espelha o guard do
  // decideAccountIdentity). Vendedor é secundário (não é âncora de identidade) → passa como veio.
  if (!Number.isSafeInteger(cand.codigo_cliente) || cand.codigo_cliente <= 0) {
    return { ok: false, erro: 'codigo-inseguro' };
  }
  return { ok: true, codigo_cliente: cand.codigo_cliente, codigo_vendedor: cand.codigo_vendedor };
}
// MIRROR-END

// Função para buscar cliente no Omie (apenas existentes)
async function syncClienteOmie(
  supabase: SupabaseClient,
  userId: string,
  profile: {
    name: string;
    email?: string;
    phone?: string;
    document?: string;
  },
  address?: {
    street: string;
    number: string;
    complement?: string;
    neighborhood: string;
    city: string;
    state: string;
    zip_code: string;
  }
): Promise<ClienteOmieResult> {
  // VALIDAÇÃO: CPF/CNPJ é obrigatório
  if (!profile.document || normalizarDocumento(profile.document).length < 11) {
    throw new Error("CPF ou CNPJ é obrigatório para criar pedidos. Por favor, atualize seu perfil.");
  }

  // Gramática estrita do cadastro: o código achado vira o cliente do pedido, e o só-dígitos reduzia
  // "ABC12345678909" ao CPF de OUTRA pessoa (Codex ALTO, #3180; 0 profiles com letra em 2026-10-21).
  const documentClean = documentoParaCadastro(profile.document);

  // P0-B-bis: identidade Omie pela VIEW FRESCA account-correta (colacor_sc), NÃO o espelho poluído
  // omie_clientes (mix de contas, rótulo 'colacor' mentiroso). Ausência na view → fallback API
  // fail-closed (registros:2, rejeita doc-ambíguo — o :1 antigo era last-write-wins). Ver
  // docs/superpowers/specs/2026-07-09-omie-leituras-money-path-p0b-bis-design.md.
  const { data: viewRow, error: viewErr } = await supabase
    .from("omie_customer_account_map_fresco")
    .select("omie_codigo_cliente, omie_codigo_vendedor")
    .eq("user_id", userId)
    .eq("account", "colacor_sc")
    .maybeSingle();
  // Erro de leitura (schema/RLS/indisponibilidade) NÃO é ausência — loga e degrada p/ a API fail-closed
  // (Codex P2: não mascarar erro de leitura como "sem vínculo"; o pedido nunca usa código não-provado).
  if (viewErr) console.error("[Omie] Erro lendo view fresca (colacor_sc), degradando p/ API:", viewErr.message);

  const viaView = decidirIdentidadeSelfService({
    viewRow: viewRow?.omie_codigo_cliente
      ? { codigo_cliente: viewRow.omie_codigo_cliente, codigo_vendedor: viewRow.omie_codigo_vendedor ?? null }
      : null,
    omieMatches: null,
  });
  if (viaView.ok) {
    console.log(`[Omie] Cliente resolvido pela view fresca (colacor_sc): ${viaView.codigo_cliente}, vendedor: ${viaView.codigo_vendedor ?? 'N/A'}`);
    return {
      omieCodigoCliente: viaView.codigo_cliente,
      omieCodigoVendedor: viaView.codigo_vendedor ?? undefined,
    };
  }

  // Sem vínculo fresco na view (ausência ou código inseguro) → buscar no Omie por CPF/CNPJ com
  // registros_por_pagina:2 para detectar duplicata-CNPJ (o :1 antigo pegava só o 1º = last-write-wins).
  console.log(`[Omie] Sem vínculo fresco na view p/ colacor_sc; buscando no Omie por CPF/CNPJ (documento fora do log — LGPD)`);
  const searchResult = await callOmieApi(
    "geral/clientes/",
    "ListarClientes",
    {
      pagina: 1,
      registros_por_pagina: 2,
      clientesFiltro: {
        cnpj_cpf: documentClean
      }
    }
  ) as unknown as OmieListarClientesResponse;

  const omieMatches: MatchOmie[] = (searchResult.clientes_cadastro ?? [])
    .filter((c) => c.codigo_cliente_omie)
    .map((c) => ({
      codigo_cliente: c.codigo_cliente_omie as number,
      codigo_vendedor: c.recomendacoes?.codigo_vendedor ?? c.codigo_vendedor ?? null,
    }));

  // registros:2 lê só a 1ª página; se o Omie indica mais páginas, um código distinto pode estar escondido
  // além dos 2 vistos (Codex P1) → sinaliza truncado p/ o helper fechar fail-closed em vez de chutar.
  const omieTruncado = (searchResult.total_de_paginas ?? 1) > 1;
  const viaOmie = decidirIdentidadeSelfService({ viewRow: null, omieMatches, omieTruncado });
  if (!viaOmie.ok) {
    if ("erro" in viaOmie && viaOmie.erro === "doc-ambíguo") {
      // Fail-closed: 2+ cadastros DISTINTOS no mesmo CNPJ/CPF → não chuta (o 1º seria last-write-wins,
      // podendo mandar o pedido pro cliente errado). Precisão>recall no money-path.
      throw new Error(
        `O CNPJ/CPF informado tem 2+ cadastros distintos na conta colacor_sc — cadastro ambíguo, ` +
        `pedido bloqueado por segurança. Entre em contato conosco para consolidar o cadastro.`
      );
    }
    // sem-vinculo | codigo-inseguro → cliente não utilizável para pedido.
    throw new Error(
      `Cliente não encontrado no Omie com o CPF/CNPJ informado. ` +
      `Por favor, verifique se você está cadastrado como cliente ou entre em contato conosco.`
    );
  }

  const omieCodigoCliente = viaOmie.codigo_cliente;
  const omieCodigoVendedor = viaOmie.codigo_vendedor;
  // Cliente cru correspondente (há exatamente 1 match não-ambíguo aqui) — preserva o integração no write-back.
  const cliente = (searchResult.clientes_cadastro ?? []).find((c) => c.codigo_cliente_omie === omieCodigoCliente);

  console.log(`[Omie] Cliente encontrado no Omie: ${omieCodigoCliente}`); // sem razão social: PII (M-36)
  console.log(`[Omie] Vendedor associado: ${omieCodigoVendedor ?? 'Nenhum'}`);

  // [P0-B-bis Fatia 4] O write-back saiu do espelho poluído `omie_clientes` (que gravava SEM conta, sob
  // o rótulo default 'colacor') para a RPC, que escreve as duas pontas: membership no ledger + vínculo na
  // proof account-correta. A conta é 'colacor_sc' e não é chute — todo este caminho consulta a conta
  // colacor_sc (credencial default do `omie-sync`), como o erro de doc-ambíguo logo acima já explicita.
  // Segue NÃO-BLOQUEANTE: o pedido não depende do write-back (o código já foi resolvido acima). O
  // `omie_codigo_cliente_integracao` foi descartado junto com o espelho (resíduo §9 do design: 41 de
  // 6909 linhas o tinham, todas de março, e nenhum leitor o consome).
  const { error: writeErr } = await supabase.rpc("register_carteira_member", {
    p_user_id: userId,
    p_account: "colacor_sc",
    p_omie_codigo_cliente: omieCodigoCliente,
    p_omie_codigo_vendedor: omieCodigoVendedor ?? null,
  });
  if (writeErr) console.error("[Omie] write-back do vínculo falhou (não bloqueia o pedido):", writeErr.message);

  return {
    omieCodigoCliente,
    omieCodigoVendedor: omieCodigoVendedor ?? undefined,
  };
}

type PedidoOS = {
  items: Array<{
    category: string;
    quantity: number;
    omie_codigo_servico?: number;
    brandModel?: string;
    notes?: string;
    unitPrice?: number;
  }>;
  service_type: string;
  subtotal: number;
  delivery_fee: number;
  total: number;
  notes?: string;
  payment_method?: string;
  /** Modalidade escolhida no Novo Pedido (`DeliveryOption`); o front antigo não envia. */
  delivery_option?: string;
  /** Turno (id de TIME_SLOTS) quando há coleta/entrega. */
  time_slot?: string | null;
};

// Payload do IncluirOS — inalterado, exceto a chave: `cCodIntOS` agora é determinística do pedido
// (`chave-os.ts`), não mais `OS_<8>_<Date.now()>`, para que o Omie reconheça o reenvio.
function montarPayloadOS(
  cCodIntOS: string,
  omieCodigoCliente: number,
  omieCodigoVendedor: number | undefined,
  order: PedidoOS,
): Record<string, unknown> {

  // Montar descrição dos itens
  const descricaoItens = order.items
    .map((item) => `${item.quantity}x ${item.category}${item.brandModel ? ` (${item.brandModel})` : ''}`)
    .join(", ");

  // Montar lista de serviços prestados a partir dos itens
  const servicosPrestados = order.items.map((item) => {
    if (item.omie_codigo_servico && item.omie_codigo_servico > 0) {
      const svc: Record<string, unknown> = {
        nCodServico: item.omie_codigo_servico,
        nQtde: item.quantity,
      };
      if (item.unitPrice && item.unitPrice > 0) {
        svc.nValUnit = item.unitPrice;
      }
      return svc;
    }

    return {
      cCodServLC116: "14.01",
      cCodServMun: "01015",
      cDescServ: item.category,
      cDadosAdicItem: item.brandModel
        ? `Marca/Modelo: ${item.brandModel}${item.notes ? ` | Obs: ${item.notes}` : ""}`
        : item.notes || "",
      cRetemISS: "N",
      cTribServ: "01",
      nQtde: item.quantity,
      nValUnit: 0,
      cTpDesconto: "V",
      nValorDesconto: 0,
    } as Record<string, unknown>;
  });

  // Calcular parcelas com base no método de pagamento
  const paymentMethod = order.payment_method || 'a_vista';

  // Vencimentos a partir de HOJE em SP (`./parcelas-os.ts`): o `getDate()` do servidor UTC fazia a OS
  // criada às 21h+ BRT vencer tudo um dia adiante (a à vista, amanhã).
  const { parcelas, nQtdeParc } = montarParcelasOS(paymentMethod, new Date());
  console.log(`[Omie] Pagamento: ${paymentMethod}, ${nQtdeParc} parcela(s)`);

  // Montar cabeçalho com vendedor se existir
  const cabecalho: Record<string, unknown> = {
    cCodIntOS: cCodIntOS,
    nCodCli: omieCodigoCliente,
    cEtapa: "10", // 10 = Aberta
    nQtdeParc: nQtdeParc,
  };

  // Adicionar vendedor se o cliente tiver um associado
  if (omieCodigoVendedor && omieCodigoVendedor > 0) {
    cabecalho.nCodVend = omieCodigoVendedor;
    console.log(`[Omie] Vendedor associado à OS: ${omieCodigoVendedor}`);
  }

  const osParams: Record<string, unknown> = {
    Cabecalho: cabecalho,
    InformacoesAdicionais: {
      cDadosAdicNF: `Pedido App - ${descricaoItens}`,
      cCodCateg: "1.01.03",
      nCodCC: 3543828789, // Conta Corrente: Omie.CASH
    },
    ServicosPrestados: servicosPrestados,
    Observacoes: {
      cObsOS: order.notes || `Pedido via App - ${descricaoItens}`,
    },
  };

  // Só incluir Parcelas se o total for > 0 (Omie exige nValor > 0)
  // `Number()`: o orderData chega do JSON do cliente — "100.00" passava pela coerção da fórmula antiga.
  const totalOS = Number(order.total);
  if (totalOS > 0) {
    // Rateio em centavos com o saldo na última e o percentual derivado do valor (`./parcelas-os.ts`).
    osParams.Parcelas = parcelasComValor(parcelas, totalOS);
  }

  // Log do payload para debug
  // LGPD: o payload leva a observação livre do cliente (`cObsOS`) e a descrição dos itens — no log vão
  // só os identificadores e as contagens.
  console.log("[Omie] Payload OS (resumo):", JSON.stringify({
    cCodIntOS,
    nCodCli: omieCodigoCliente,
    nCodVend: cabecalho.nCodVend ?? null,
    nQtdeParc,
    servicos: servicosPrestados.length,
    parcelas: Array.isArray(osParams.Parcelas) ? osParams.Parcelas.length : 0,
    obs_chars: typeof order.notes === "string" ? order.notes.length : 0,
  }));
  return osParams;
}

// Cria a OS de forma IDEMPOTENTE por pedido (follow-up Codex do #4042): reserva em
// `afiacao_os_envio` (migration 20261121120002) → IncluirOS com chave determinística → em falha,
// ConsultarOS pela chave. Toda a decisão está em `os-idempotente.ts` (testada em Deno); aqui só o
// banco e o Omie. Erro de banco na reserva LANÇA: sem reserva não há como impedir a 2ª OS.
async function criarOrdemServicoOmie(
  supabase: SupabaseClient,
  orderId: string,
  omieCodigoCliente: number,
  omieCodigoVendedor: number | undefined,
  order: PedidoOS,
  assinatura: string,
): Promise<DesfechoOS> {
  const desfecho = await criarOuReconciliarOS({
    async reservar(linha) {
      const { error } = await supabase.from("afiacao_os_envio")
        .upsert(linha, { onConflict: "order_id", ignoreDuplicates: true });
      if (error) throw new Error(`Reserva da OS falhou (afiacao_os_envio): ${error.message}`);
    },
    async lerReserva(id) {
      const { data, error } = await supabase.from("afiacao_os_envio")
        .select("order_id, chave_integracao, assinatura, omie_codigo_cliente, omie_codigo_os, omie_numero_os, reservado_em")
        .eq("order_id", id).maybeSingle();
      if (error) throw new Error(`Leitura da reserva da OS falhou: ${error.message}`);
      return data as ReservaOS | null;
    },
    async reabrir(id, chaveAnterior, reservadaAntesDe, nova) {
      const { data, error } = await supabase.from("afiacao_os_envio")
        .update(nova)
        .eq("order_id", id).eq("chave_integracao", chaveAnterior).is("omie_codigo_os", null)
        .lt("reservado_em", reservadaAntesDe)
        .select("order_id");
      if (error) throw new Error(`Reabrir a reserva da OS falhou: ${error.message}`);
      return (data ?? []).length === 1;
    },
    async adquirir(id, chave, agoraIso) {
      const { data, error } = await supabase.from("afiacao_os_envio")
        .update({ reservado_em: agoraIso })
        .eq("order_id", id).eq("chave_integracao", chave).is("omie_codigo_os", null)
        .select("order_id");
      if (error) throw new Error(`Adquirir a reserva da OS falhou: ${error.message}`);
      return (data ?? []).length === 1;
    },
    async vincular(id, chave, os) {
      const { data, error } = await supabase.from("afiacao_os_envio")
        .update({
          omie_codigo_os: os.nCodOS, omie_numero_os: os.cNumOS, desfecho: os.desfecho,
          confirmado_em: new Date().toISOString(),
        })
        .eq("order_id", id).eq("chave_integracao", chave).is("omie_codigo_os", null).select("order_id");
      if (error) {
        // A OS EXISTE no Omie; sem o vínculo, o reenvio reconcilia pela chave (não duplica).
        throw new Error(`OS ${os.cNumOS} criada no Omie, mas o vínculo local falhou: ${error.message}. Reenvie para concluir.`);
      }
      return (data ?? []).length === 1;
    },
    incluirOS: (osParams) => callOmieApi("servicos/os/", "IncluirOS", osParams),
    consultarOS: (chave) => callOmieApi("servicos/os/", "ConsultarOS", { cCodIntOS: chave }),
    osAusente: osAusenteNoOmie,
    log: (m) => console.warn(m),
  }, {
    orderId,
    omieCodigoCliente,
    assinatura,
    montarPayload: (chave) => montarPayloadOS(chave, omieCodigoCliente, omieCodigoVendedor, order),
  });

  // Espelho omie_ordens_servico: 1 linha por order_id (UNIQUE desde a migration 20261121120002 —
  // update_order/delete_order leem com maybeSingle). Completado em TODO desfecho que confere: quem
  // vinculou pode ter caído antes de gravá-lo (Codex P1). Upsert ignorando duplicata = atômico entre
  // dois reenvios simultâneos. `payload_enviado` só o que ESTA chamada enviou (recalcular mudaria os
  // vencimentos). Erro LANÇA: o reenvio é seguro e conclui.
  if (desfecho.conferencia === "confere") {
    const { error } = await supabase.from("omie_ordens_servico").upsert({
      order_id: orderId,
      omie_numero_os: desfecho.cNumOS,
      omie_codigo_os: desfecho.nCodOS,
      status: "enviado",
      payload_enviado: desfecho.payloadEnviado,
      resposta_omie: desfecho.resposta ?? { recomposto: true, motivo: "payload da criacao indisponivel nesta chamada" },
    }, { onConflict: "order_id", ignoreDuplicates: true });
    if (error) throw new Error(`OS ${desfecho.cNumOS} existe no Omie, mas o registro local falhou: ${error.message}. Reenvie para concluir.`);
  }

  console.log(
    `[Omie] OS ${desfecho.reconciliada ? "reconciliada" : "criada"}: ${desfecho.cNumOS} (código: ${desfecho.nCodOS}, conferência: ${desfecho.conferencia})`,
  );
  return desfecho;
}

// 2.2 (PR-A2): OS a partir do RECIBO por conta (./recibo-os.ts). O vínculo em afiacao_os_envio é gravado DENTRO do
// confirmar_recibo (atômico com o veredito); aqui ficam as pontas: Omie, espelho omie_ordens_servico e `orders`.
function depsReciboOs(supabase: SupabaseClient): DepsReciboOs {
  // Nome da RPC LITERAL em cada call-site: o `preflight:rpcs` não lê nome por indireção e o `pendencias:pacote`
  // recusa o deploy sem a lista completa (mesma correção do #4468 na omie-vendas-sync).
  const conferir = (nome: string, r: { data: unknown; error: { code?: string; message: string } | null }) => {
    if (r.error) throw new Error(`${nome} falhou [${r.error.code ?? "sem código"}]: ${r.error.message}`);
    return r.data;
  };
  return {
    registrarDespacho: async (reciboId) => {
      const { data, error } = await supabase.rpc("registrar_despacho", { p_recibo_id: reciboId });
      if (error) {
        // Lápide conferida DENTRO do despacho (trigger os_recibo_recusa_excluida): desfecho, não falha de transporte.
        if (/^OS_RECIBO_EXCLUIDA\b/.test(error.message ?? "")) {
          throw new OsAcaoNoOmieError("os_excluida", null, "A OS deste pedido foi excluída — refaça o pedido.");
        }
        throw new Error(`registrar_despacho falhou [${error.code ?? "sem código"}]: ${error.message}`);
      }
      const d = data as { despacho_id?: unknown } | null;
      if (typeof d?.despacho_id !== "string" || d.despacho_id === "") {
        throw new Error(`registrar_despacho não devolveu o despacho (${JSON.stringify(d)}) — nada enviado ao Omie.`);
      }
      return d.despacho_id;
    },
    concluirDespacho: async (despachoId, desfecho) => {
      conferir("concluir_despacho", await supabase.rpc("concluir_despacho", { p_despacho_id: despachoId, p_desfecho: desfecho }));
    },
    ultimoDespacho: async (reciboId) => {
      const { data, error } = await supabase.from("pedido_recibo_despacho")
        .select("id").eq("recibo_id", reciboId).order("despachado_em", { ascending: false }).order("id").limit(1);
      if (error) throw new Error(`Leitura do despacho do recibo falhou: ${error.message}`);
      const id = (data ?? [])[0]?.id;
      return typeof id === "string" && id !== "" ? id : null;
    },
    confirmacaoDaReserva: async (orderId) => {
      const { data, error } = await supabase.from("afiacao_os_envio").select("confirmado_em")
        .eq("order_id", orderId).maybeSingle();
      if (error) throw new Error(`Leitura da reserva da OS falhou: ${error.message}`);
      const d = data?.confirmado_em != null ? new Date(String(data.confirmado_em)) : null;
      return d !== null && Number.isFinite(d.getTime()) ? d : null;
    },
    instantesDosDespachos: async (reciboId) => {
      const { data, error } = await supabase.from("pedido_recibo_despacho").select("despachado_em").eq("recibo_id", reciboId);
      if (error) throw new Error(`Leitura dos despachos do recibo falhou: ${error.message}`);
      return (data ?? []).map((d) => new Date(String(d.despachado_em))).filter((d) => Number.isFinite(d.getTime()));
    },
    releRecibo: async (reciboId) => {
      const { data, error } = await supabase.rpc("recibo_para_envio", { p_recibo_id: reciboId });
      if (error || !data || typeof data !== "object") throw new Error(`Releitura do recibo falhou: ${error?.message ?? "vazio"}`);
      return data as ReciboEnvio;
    },
    pidDaReserva: async (orderId) => {
      const { data, error } = await supabase.from("afiacao_os_envio").select("omie_codigo_os").eq("order_id", orderId).maybeSingle();
      if (error) throw new Error(`Leitura da reserva da OS falhou: ${error.message}`);
      const n = Number(data?.omie_codigo_os);
      return data?.omie_codigo_os != null && Number.isSafeInteger(n) && n > 0 ? n : null;
    },
    osExcluida: async (orderId) => {
      const { data, error } = await supabase.from("afiacao_os_exclusao").select("order_id").eq("order_id", orderId).maybeSingle();
      if (error) throw new Error(`Leitura da lápide da OS falhou: ${error.message} — nada enviado.`);
      return data !== null;
    },
    incluirOS: (payload) => callOmieApi("servicos/os/", "IncluirOS", payload),
    consultarOS: (chave) => callOmieApi("servicos/os/", "ConsultarOS", { cCodIntOS: chave }),
    consultarOSPorPid: (pid) => callOmieApi("servicos/os/", "ConsultarOS", { nCodOS: pid }),
    osAusente: osAusenteNoOmie,
    confirmarRecibo: async (args) => {
      try {
        return conferir("confirmar_recibo_na_versao", await supabase.rpc("confirmar_recibo_na_versao", { ...args })) as { ok?: boolean; estado?: string; erp_numero?: string | null; valor_observado?: number | string | null; ja_resolvida?: boolean };
      } catch (e) {
        // Outra chamada confirmou o recibo entre a nossa leitura e a confirmação: a leitura é velha, não grava.
        if ((mensagemDeErro(e) ?? "").includes("CONFIRMAR_RECIBO_VERSAO_MUDOU")) {
          throw new OsAcaoNoOmieError("aguardar", null, "Outro envio deste pedido atualizou o recibo agora — reenvie para conferir de novo.");
        }
        throw e;
      }
    },
    log: (m) => console.warn(m),
  };
}

/** Vendedor Omie (nCodVend) da OS do recibo: a view fresca do TITULAR do recibo, senão o cadastro do cliente no Omie
 *  — NUNCA o código do corpo (Codex r1 P1: a atribuição comercial não é do chamador). Só LEITURA: o caminho do recibo
 *  nunca chama o syncClienteOmie (que grava vínculo). */
async function vendedorDaOsRecibo(
  supabase: SupabaseClient,
  codigoCliente: number,
  titularUserId: string,
): Promise<number | undefined> {
  const { data, error } = await supabase.from("omie_customer_account_map_fresco")
    .select("omie_codigo_vendedor").eq("user_id", titularUserId).eq("account", "colacor_sc").maybeSingle();
  if (error) console.error("[Omie] Erro lendo vendedor na view (colacor_sc), tentará API:", error.message);
  const daView = Number(data?.omie_codigo_vendedor);
  if (Number.isSafeInteger(daView) && daView > 0) return daView;
  try {
    const r = await callOmieApi("geral/clientes/", "ListarClientes", {
      pagina: 1, registros_por_pagina: 1, clientesFiltro: { codigo_cliente_omie: codigoCliente },
    }) as unknown as OmieListarClientesResponse;
    const c = r.clientes_cadastro?.[0];
    if (c && Number(c.codigo_cliente_omie) !== codigoCliente) return undefined;
    return c?.recomendacoes?.codigo_vendedor || c?.codigo_vendedor || undefined;
  } catch (e) {
    console.log("[Omie] Não foi possível buscar vendedor do cliente:", e);
    return undefined;
  }
}

/** `sync_order` com `recibo_id`. Toda a conferência do recibo vem ANTES de qualquer efeito (Codex r2 #9). Devolve a
 *  Response da recusa (400) ou o `result` do envio. */
async function syncOrderPorRecibo(
  supabase: SupabaseClient,
  args: {
    reciboId: unknown;
    userId: string | null;
    orderId: string;
    titularUserId: string;
    orderData: PedidoOS;
    profileData: Parameters<typeof sendOrderNotificationEmail>[0];
    addressData: unknown;
    staffContext: { customerOmieCode?: unknown } | null | undefined;
  },
): Promise<Response | Record<string, unknown>> {
  const recusar = (motivo: string, codigo = "recibo") =>
    new Response(JSON.stringify({ versao: VERSAO, error: `Envio recusado: ${motivo}.`, motivo: codigo }), {
      status: 400, headers: { ...corsHeaders, "Content-Type": "application/json" },
    });
  const { reciboId, orderId, orderData } = args;
  if (typeof reciboId !== "string" || reciboId === "") return recusar("recibo_id inválido");
  if (!args.userId) return recusar("o envio por recibo exige o vendedor autenticado");
  const { data: rec, error: recErr } = await supabase.rpc("recibo_para_envio", { p_recibo_id: reciboId });
  if (recErr) throw new Error(`Não consegui ler o recibo ${reciboId} (${recErr.code ?? "sem código"}: ${recErr.message}).`);
  if (!rec || typeof rec !== "object") return recusar(`recibo ${reciboId} não encontrado`);
  const recibo = rec as ReciboEnvio;
  const recusa = validarReciboOs(recibo, {
    userId: args.userId,
    titularUserId: args.titularUserId,
    orderId,
    clienteDeclarado: args.staffContext?.customerOmieCode,
    itens: Array.isArray(orderData.items) ? orderData.items : [],
    metodoPagamento: orderData.payment_method,
  });
  if (recusa) return recusar(recusa);

  // O código Omie é o CONGELADO no recibo, e tem de seguir sendo DO titular congelado (Onda D 4b-3).
  const cliente = Number(recibo.cliente_conta);
  const vinculoOS = await conferirVinculoOS(supabase, recibo.titular_user_id, cliente);
  if (!vinculoOS.ok) {
    console.error(`[vinculo-os] OS ${orderId} (recibo ${recibo.id}) recusada: ${vinculoOS.motivo}`);
    return recusar(mensagemVinculoOS(vinculoOS.motivo), vinculoOS.motivo);
  }
  // `orders` deste id de OUTRO titular: recusa ANTES de qualquer efeito (Codex r1 #9 — antes, a OS era criada e só o
  // registro local acusava o conflito, com o espelho já ligado ao pedido do outro cliente).
  const { data: existente, error: exErr } = await supabase.from("orders").select("user_id").eq("id", orderId).maybeSingle();
  if (exErr) throw new Error(`Não consegui conferir o pedido ${orderId} no app (${exErr.message}) — nada enviado.`);
  if (existente && existente.user_id !== recibo.titular_user_id) return recusar("este pedido já está gravado no app para outro cliente");

  const vendedor = await vendedorDaOsRecibo(supabase, cliente, recibo.titular_user_id);
  // Total 0 no montador legado: as parcelas saem do recibo (o total do corpo não rateia nada — Codex r1 P1).
  const agora = new Date();
  const payload = aplicarReciboNoPayload(montarPayloadOS(recibo.chave_externa, cliente, vendedor, { ...orderData, total: 0 }), recibo, agora);

  let d: DesfechoOsRecibo;
  try {
    d = await enviarOsPorRecibo(depsReciboOs(supabase), { recibo, payload, agora });
  } catch (e) {
    if (!(e instanceof OsAcaoNoOmieError)) throw e;
    return { success: false, motivo: e.motivo, omie_os: e.cNumOS ? { cNumOS: e.cNumOS } : null, error: e.message };
  }
  const omieOs = { nCodOS: d.nCodOS, cNumOS: d.cNumOS };
  console.log(`[Omie] OS por recibo ${d.reconciliada ? "reconciliada" : "criada"}: ${d.cNumOS} (código: ${d.nCodOS}, recibo: ${d.estado})`);

  const modalidade = modalidadeDaOs(orderData.delivery_option);
  const enderecoEnvio = enderecoDaOs(modalidade.valor, args.addressData as Parameters<typeof enderecoDaOs>[1]);
  const turnoEnvio = turnoDaOs(modalidade.valor, orderData.time_slot);
  let total: number;
  let estadoEfetivo: string;
  let numeroEfetivo: string;
  try {
    ({ total, estado: estadoEfetivo, numero: numeroEfetivo } = await registrarLocalOs(depsRegistroLocalOs(supabase), {
      orderId,
      recibo,
      desfecho: d,
      pedido: {
        // Recomposição terminal com o carrinho já mudado: os itens são os do recibo CONGELADO (Codex r1 #6).
        // Desconto e unitário DA LINHA do recibo, pareados item a item (2.2 · B2 — o do corpo nunca sobrevive).
        items: itensParaRegistroLocal(orderData.items, recibo.linhas),
        service_type: orderData.service_type || "padrao",
        delivery_option: modalidade.valor,
        address: enderecoEnvio,
        time_slot: turnoEnvio,
        notes: orderData.notes || null,
        status: "pedido_recebido",
      },
    }));
  } catch (e) {
    if (e instanceof OsAcaoNoOmieError) {
      return { success: false, motivo: e.motivo, omie_os: omieOs, recibo_estado: d.estado, error: e.message };
    }
    console.error("[Omie Sync] Registro local da OS do recibo falhou:", e);
    return { success: false, reconciliada: d.reconciliada, omie_os: omieOs, recibo_estado: d.estado, error: mensagemDeErro(e) ?? "registro local falhou" };
  }

  // Divergente: a OS existe no Omie com outro conteúdo/valor — registrada localmente (com o valor OBSERVADO), mas o
  // vendedor confere. Pendente (`despachada` com PID): a leitura não comprovou valor/serviços/parcelas.
  // Estado e número EFETIVOS do registro local (a transação leu o recibo sob lock), não os desta chamada.
  const conferencia = estadoEfetivo === "divergente" ? "diverge" : estadoEfetivo === "confirmada" ? "confere" : "pendente";
  // O registro local materializa a chave congelada quando o recibo terminou sem número comercial; a releitura desta
  // chamada pode tê-lo obtido (Codex pós-migration r2 P1) — a resposta não regride para a chave.
  if (numeroEfetivo === recibo.chave_externa && d.cNumOS !== recibo.chave_externa) numeroEfetivo = d.cNumOS;
  omieOs.cNumOS = numeroEfetivo;
  if (d.primeiro && conferencia !== "diverge") {
    try {
      await sendOrderNotificationEmail(args.profileData, numeroEfetivo, orderData.items);
    } catch (notifyError) {
      console.error("[Omie Sync] Erro ao enviar notificação (não crítico):", notifyError);
    }
  }
  return {
    success: conferencia !== "diverge",
    reconciliada: d.reconciliada,
    conferencia,
    recibo_estado: estadoEfetivo,
    total,
    omie_cliente: cliente,
    omie_vendedor: vendedor ?? null,
    omie_os: omieOs,
    ...(conferencia === "diverge"
      ? { error: `A OS ${numeroEfetivo} existe no Omie com serviços ou valor diferentes do recibo — confira no Omie.` }
      : {}),
  };
}

// Função para alterar Ordem de Serviço no Omie
async function alterarOrdemServicoOmie(
  supabase: SupabaseClient,
  orderId: string,
  order: {
    items: Array<{
      category: string;
      quantity: number;
      omie_codigo_servico?: number;
      brandModel?: string;
      notes?: string;
      unitPrice?: number;
      desconto?: unknown;
    }>;
    subtotal: number;
    delivery_fee: number;
    total: number;
    notes?: string;
    status?: string;
    /** Só a etapa (Cabecalho/cEtapa): o admin manda em OS de recibo quando só o status mudou. */
    somente_etapa?: boolean;
    /** 2.2 · B4-pré: os itens que a tela CARREGOU (OS de recibo) — a RPC confere com `orders.items` (aba velha = recusa). */
    itens_base?: unknown;
  }
): Promise<{ success: boolean; nCodOS?: number; cNumOS?: string; error?: string }> {
  // Buscar a OS existente no banco
  const { data: osData, error: osError } = await supabase
    .from("omie_ordens_servico")
    .select("omie_codigo_os, omie_numero_os, payload_enviado, recibo_id")
    .eq("order_id", orderId)
    .maybeSingle();

  if (osError || !osData?.omie_codigo_os) {
    console.log(`[Omie] OS não encontrada para o pedido ${orderId}`);
    return { success: false, error: "Ordem de Serviço não encontrada no Omie" };
  }

  const nCodOS = osData.omie_codigo_os;
  const cNumOS = osData.omie_numero_os;

  console.log(`[Omie] Alterando OS ${cNumOS} (código: ${nCodOS})`);

  // Serviços com o desconto DA LINHA (2.2 · B2): desconto ilegível ou maior que a linha recusa ANTES do HTTP.
  // Mapear status do app para etapa do Omie
  const etapaOmie = (() => {
    switch (order.status) {
      case "pedido_recebido":
      case "aguardando_coleta":
        return "10"; // Aberta
      case "em_triagem":
      case "em_afiacao":
        return "20"; // Em andamento
      case "pronto_entrega":
      case "em_rota":
        return "30"; // Aguardando faturamento
      case "entregue":
        return "50"; // Faturada
      default:
        return "10";
    }
  })();

  // Só a etapa (2.2 · B2, revisão adversarial P1): OS de recibo cujo save mudou SÓ o status não reenvia serviços — o
  // valor confirmado/observado no Omie (inclusive o divergente ou ajustado à mão) não é sobrescrito por um save de status.
  // Só em OS DE RECIBO (o hook só manda nela; chamada direta em OS legada segue o envio completo de antes) e pelo MAPA
  // operacional (`mapearStatusEtapa`): 'entregue' → null = não mexe na etapa (nunca sobrescreve faturamento manual).
  if (order.somente_etapa === true && osData.recibo_id) {
    const etapa = mapearStatusEtapa(String(order.status ?? ""));
    if (etapa === null) return { success: true, nCodOS, cNumOS };
    const r = await alterarEtapaOS(nCodOS, etapa);
    return r.success ? { success: true, nCodOS, cNumOS } : { success: false, error: r.error };
  }

  // OS de recibo: as linhas congeladas decidem o desconto (sem recibo, ele é ignorado — o legado de antes).
  let linhasDoRecibo: LinhaRecibo[] | null = null;
  if (osData.recibo_id) {
    const { data: rec, error: recErr } = await supabase.from("pedido_recibo_conta")
      .select("linhas, account, os_order_id, erp_id").eq("id", osData.recibo_id).maybeSingle();
    if (recErr || !rec || !Array.isArray(rec.linhas)) {
      return { success: false, error: `Não consegui ler o recibo da OS ${cNumOS} (${recErr?.message ?? "ausente"}) — nada enviado ao Omie.` };
    }
    if (!reciboPertenceAOs(rec, orderId, nCodOS)) {
      return { success: false, error: `${DESCONTO_ALTERAR_OS_RECUSADO}: o recibo vinculado não é desta OS ${cNumOS} — nada enviado ao Omie.` };
    }
    linhasDoRecibo = rec.linhas as LinhaRecibo[];
  }
  let servicosPrestados: Record<string, unknown>[];
  try {
    servicosPrestados = servicosDoAlterarOs(order.items, linhasDoRecibo);
  } catch (e) {
    const msg = mensagemDeErro(e) ?? DESCONTO_ALTERAR_OS_RECUSADO;
    console.error(`[Omie] AlterarOS da OS ${cNumOS} recusado antes do Omie: ${msg}`);
    return { success: false, error: msg };
  }

  // 2.2 · B4-pré: OS de recibo troca preço por INTENÇÃO gravada ANTES do HTTP (alteracao-os.ts). A troca pendente
  // anterior é reconciliada primeiro; o AlterarOS sai dos itens que a RPC CONFERIU com a base do servidor.
  const depsAlt = linhasDoRecibo !== null
    ? depsAlteracaoOs(supabase as unknown as Parameters<typeof depsAlteracaoOs>[0], (pid) => callOmieApi("servicos/os/", "ConsultarOS", { nCodOS: pid }))
    : null;
  let alteracaoId: string | null = null;
  let intencao: AlteracaoPendente | null = null;
  if (depsAlt !== null && linhasDoRecibo !== null) {
    try {
      const recusa = await liberarPendente(depsAlt, orderId, linhasDoRecibo, nCodOS, cNumOS);
      if (recusa !== null) return { success: false, error: recusa };
      const prep = await depsAlt.preparar({ orderId, itensBase: order.itens_base, itens: order.items, total: order.total });
      alteracaoId = prep.alteracao_id;
      // A RPC conferiu `itens_base` = `orders.items` (senão 40001): é a base da reconciliação.
      intencao = { id: prep.alteracao_id, itens: prep.itens, itens_base: order.itens_base as ItemAlterarOs[], criada_em: "" };
      servicosPrestados = servicosDoAlterarOs(prep.itens, linhasDoRecibo);
    } catch (e) {
      // Nada foi ao Omie: a intenção já gravada (se houver) é descartada sem consulta — o desfecho é conhecido. Se o
      // descarte falhar, ela fica pendente e a próxima edição a reconcilia pelo ConsultarOS (= base → descartada).
      const msg = `${ALTERACAO_OS_RECUSADA}: ${mensagemDeErro(e) ?? "falha"} — nada enviado ao Omie.`;
      console.error(`[Omie] AlterarOS da OS ${cNumOS} recusado antes do Omie: ${msg}`);
      if (alteracaoId !== null) await depsAlt.resolver(alteracaoId, "descartada", false).catch(() => undefined);
      return { success: false, error: msg };
    }
  }


  const osParams: Record<string, unknown> & { Cabecalho: Record<string, unknown> } = {
    Cabecalho: {
      nCodOS: nCodOS,
      cEtapa: etapaOmie,
    },
    InformacoesAdicionais: {
      cCodCateg: "1.01.03",
      nCodCC: 3543828789,
    },
    ServicosPrestados: servicosPrestados,
    Observacoes: {
      cObsOS: order.notes || `Pedido via App - Atualizado`,
    },
  };

  // LGPD: `cObsOS` é texto livre do cliente — no log vão só os identificadores e as contagens.
  console.log("[Omie] Payload AlterarOS (resumo):", JSON.stringify({
    nCodOS,
    cEtapa: etapaOmie,
    servicos: servicosPrestados.length,
    obs_chars: typeof order.notes === "string" ? order.notes.length : 0,
  }));

  try {
    const result = await callOmieApi(
      "servicos/os/",
      "AlterarOS",
      osParams
    );

    // Atualizar registro no banco. O payload guardado MANTÉM a chave do IncluirOS (2.2 A3a, Codex r5 da A3, P0 #4): a
    // exclusão prova a ausência da chave lida daqui — o AlterarOS não a leva, e sem ela a prova perderia a OS.
    const chaveIncluida = chaveDoEspelho(
      ((osData.payload_enviado as Record<string, unknown> | null)?.Cabecalho as Record<string, unknown> | undefined)?.cCodIntOS,
      osData.omie_numero_os,
    );
    await supabase
      .from("omie_ordens_servico")
      .update({
        status: "atualizado",
        payload_enviado: chaveIncluida ? { ...osParams, Cabecalho: { ...osParams.Cabecalho, cCodIntOS: chaveIncluida } } : osParams,
        resposta_omie: result,
        updated_at: new Date().toISOString(),
      })
      .eq("order_id", orderId);

    console.log(`[Omie] OS ${cNumOS} alterada com sucesso`);

    if (alteracaoId !== null && depsAlt !== null) {
      try {
        await depsAlt.resolver(alteracaoId, "aplicada", false);
      } catch (e) {
        // O Omie TEM o preço novo e o app não gravou: a intenção fica pendente e é reconciliada pelo ConsultarOS no
        // próximo save (= intenção → aplicada). Nunca "sucesso": o app ainda mostra o preço antigo.
        console.error(`[Omie] CRÍTICO: OS ${cNumOS} alterada no Omie, mas o app não gravou a troca ${alteracaoId}: ${mensagemDeErro(e)}`);
        return {
          success: false,
          error: `${ALTERACAO_OS_RECUSADA}: o Omie aceitou a OS ${cNumOS}, mas o app não gravou o preço novo. A troca ficou pendente e é conferida com o Omie no próximo "Salvar e sincronizar" (em ~15 min). Não reenvie outro preço antes.`,
        };
      }
    }
    return { success: true, nCodOS, cNumOS };
  } catch (alterError) {
    console.error(`[Omie] Erro ao alterar OS ${cNumOS}:`, alterError);
    // 2.2 · B4-pré: o Omie pode ter gravado mesmo com erro. ConsultarOS NA HORA: tem o preço novo → aplicada (sucesso
    // de fato); recusa PERMANENTE do Omie com o preço antigo lá → descartada; o resto fica pendente (reconcilia depois).
    let pendente = false;
    if (intencao !== null && depsAlt !== null && linhasDoRecibo !== null) {
      pendente = true;
      try {
        const modo = falhaPermanenteDoOmie(alterError) ? "falha_permanente" : "falha_indeterminada";
        const desfecho = await reconciliarAlteracao(depsAlt, intencao, linhasDoRecibo, nCodOS, modo);
        if (desfecho === "aplicada") {
          console.log(`[Omie] OS ${cNumOS}: o AlterarOS falhou, mas o Omie tem o preço novo — troca ${alteracaoId} aplicada`);
          return { success: true, nCodOS, cNumOS };
        }
        pendente = desfecho === "divergente";
        if (!pendente) console.log(`[Omie] OS ${cNumOS}: o Omie recusou o AlterarOS — troca ${alteracaoId} descartada`);
      } catch (e) {
        console.error(`[Omie] OS ${cNumOS}: não consegui reconciliar a troca ${alteracaoId} na hora: ${mensagemDeErro(e)}`);
      }
    }
    
    // Registrar erro no banco
    await supabase
      .from("omie_ordens_servico")
      .update({
        status: "erro_atualizacao",
        resposta_omie: { error: alterError instanceof Error ? alterError.message : "Erro desconhecido" },
        updated_at: new Date().toISOString(),
      })
      .eq("order_id", orderId);

    const erroOmie = alterError instanceof Error ? alterError.message : "Erro ao alterar OS no Omie";
    return {
      success: false,
      error: pendente
        ? `${erroOmie} — a troca de preço ficou pendente: o próximo "Salvar e sincronizar" (em ~15 min) a confere com o Omie.`
        : erroOmie,
    };
  }
}

// Espelho VERBATIM de src/lib/afiacao/os-etapa.ts (e da SQL mapear_status_etapa).
// 10 Aberta · 20 Em andamento · 30 Aguardando faturamento · null = mantém (não sincroniza).
function mapearStatusEtapa(status: string): string | null {
  switch (status) {
    case "pedido_recebido":
    case "aguardando_coleta":
    case "orcamento_enviado":
    case "aprovado":
      return "10";
    case "em_triagem":
    case "em_afiacao":
    case "controle_qualidade":
      return "20";
    case "pronto_entrega":
    case "em_rota":
      return "30";
    default:
      return null; // 'entregue' + desconhecido
  }
}

/**
 * AlterarOS status-only: troca SÓ a etapa da OS, sem reenviar serviços/preços do app
 * (preserva ajustes manuais feitos na OS dentro do Omie). Envia apenas o Cabecalho
 * (atualização parcial). NÃO reusa alterarOrdemServicoOmie (aquele remonta serviços).
 */
async function alterarEtapaOS(
  nCodOS: number,
  etapaAlvo: string
): Promise<{ success: boolean; error?: string }> {
  try {
    await callOmieApi("servicos/os/", "AlterarOS", {
      Cabecalho: { nCodOS: nCodOS, cEtapa: etapaAlvo },
    });
    return { success: true };
  } catch (e) {
    return { success: false, error: e instanceof Error ? e.message : "Erro AlterarOS" };
  }
}

/**
 * Processa 1 item da fila de sync de etapa. Recalcula a etapa do status ATUAL
 * (não confia na fila velha), aplica idempotência e backoff. Devolve um resumo.
 */
async function processarItemFilaOsSync(
  supabaseAdmin: SupabaseClient,
  orderId: string,
  tentativas: number
): Promise<Record<string, unknown>> {
  const removerDaFila = () =>
    supabaseAdmin.from("afiacao_os_sync_fila").delete().eq("order_id", orderId);

  // 1) status atual do pedido
  const { data: ord, error: ordErr } = await supabaseAdmin
    .from("orders").select("status").eq("id", orderId).maybeSingle();
  if (ordErr) {
    // erro transitório de DB/PostgREST → recuperável: backoff, NÃO apaga da fila
    return await bumpRetryOsSync(supabaseAdmin, orderId, tentativas, `orders_read: ${ordErr.message}`);
  }
  if (!ord) {
    // pedido realmente não existe (sem erro) → sai da fila
    await removerDaFila();
    return { order_id: orderId, skip: "pedido_inexistente" };
  }
  const etapaAtual = mapearStatusEtapa(ord.status as string);

  // 2) etapa null (ex.: entregue) → noop, sai da fila
  if (etapaAtual === null) {
    await removerDaFila();
    return { order_id: orderId, noop: "sem_etapa" };
  }

  // 3) acha a OS no Omie. order_id pode ter +1 linha (schema sem unique; sync_order faz insert cru) →
  //    pega a mais recente; .limit(1) evita o 406 do .maybeSingle() com duplicata (poison-pill).
  const { data: os, error: osErr } = await supabaseAdmin
    .from("omie_ordens_servico")
    .select("omie_codigo_os, last_etapa_sincronizada")
    .eq("order_id", orderId)
    .order("created_at", { ascending: false })
    .limit(1)
    .maybeSingle();

  if (osErr || !os?.omie_codigo_os) {
    // erro transitório OU OS ainda sendo criada → recuperável (backoff), mantém na fila
    return await bumpRetryOsSync(
      supabaseAdmin, orderId, tentativas, osErr ? `os_read: ${osErr.message}` : "sem_os"
    );
  }

  // 4) idempotência
  if (etapaAtual === os.last_etapa_sincronizada) {
    await removerDaFila();
    return { order_id: orderId, noop: "ja_sincronizado" };
  }

  // 5) AlterarOS status-only
  const r = await alterarEtapaOS(os.omie_codigo_os as number, etapaAtual);
  if (r.success) {
    await supabaseAdmin.from("omie_ordens_servico").update({
      last_etapa_sincronizada: etapaAtual,
      last_status_sincronizado: ord.status,
      last_sync_at: new Date().toISOString(),
      last_sync_error: null,
      status: "atualizado",
      updated_at: new Date().toISOString(),
    }).eq("order_id", orderId);
    await removerDaFila();
    return { order_id: orderId, ok: etapaAtual };
  }
  return await bumpRetryOsSync(supabaseAdmin, orderId, tentativas, r.error || "erro_omie");
}

/** Backoff exponencial (teto 30min). 6 tentativas → desiste e marca erro persistente. */
async function bumpRetryOsSync(
  supabaseAdmin: SupabaseClient,
  orderId: string,
  tentativas: number,
  erro: string
): Promise<Record<string, unknown>> {
  const novasTent = (tentativas ?? 0) + 1;
  if (novasTent >= 6) {
    await supabaseAdmin.from("afiacao_os_sync_fila").delete().eq("order_id", orderId);
    await supabaseAdmin.from("omie_ordens_servico").update({
      last_sync_error: erro, status: "erro_atualizacao", updated_at: new Date().toISOString(),
    }).eq("order_id", orderId);
    return { order_id: orderId, erro_persistente: erro };
  }
  const backoffMin = Math.min(Math.pow(2, novasTent), 30);
  await supabaseAdmin.from("afiacao_os_sync_fila").update({
    tentativas: novasTent,
    next_retry_em: new Date(Date.now() + backoffMin * 60000).toISOString(),
    atualizado_em: new Date().toISOString(),
  }).eq("order_id", orderId);
  await supabaseAdmin.from("omie_ordens_servico")
    .update({ last_sync_error: erro }).eq("order_id", orderId);
  return { order_id: orderId, retry: novasTent, em_min: backoffMin };
}

Deno.serve(async (req) => {
  // Handle CORS preflight
  if (req.method === "OPTIONS") {
    return new Response("ok", { headers: corsHeaders });
  }

  const auth = await authorizeCronOrStaff(req);
  if (!auth.ok) return auth.response;

  try {
    // ⚠️ SONDA DE VERSÃO ({"probe":true}) — ANTES do createClient, para seguir sendo o único
    // caminho sem custo. O `authorizeCronOrStaff` acima aceita o `x-cron-secret` do SQL Editor ⇒
    // sem gate próprio. Daqui pra frente a edge inclui/altera/EXCLUI OS no Omie e reescreve
    // `orders`/`omie_ordens_servico`/`loyalty_points`. Ver versao.ts / _shared/sonda-versao.ts.
    //
    // ⚠️ O corpo de um Request só se lê UMA vez, e o parse teve de SUBIR para cá. O erro de JSON
    // inválido é guardado e RELANÇADO no ponto antigo (abaixo), para que a resposta continue sendo
    // o 500 do catch geral — engoli-lo faria um corpo quebrado virar `action: undefined` e cair no
    // `default` 400 "Ação não reconhecida", mandando o chamador consertar a coisa errada.
    // Sem anotação de propósito (mesma razão da `omie-nfe-webhook`): `req.json()` devolve `any`, e
    // é esse o tipo que os acessos com alias abaixo (`orderData`, `staffContext?.customerOmieCode`,
    // …) sempre tiveram. Anotar `unknown` os quebraria; anotar `Record<string, any>` reprova no
    // ESLint. Instrumentar não é hora de retipar.
    let corpoBruto;
    let erroParseCorpo: unknown = null;
    try {
      corpoBruto = await req.json();
    } catch (e) {
      corpoBruto = {};
      erroParseCorpo = e;
    }

    const decisaoSonda = classificarSonda(corpoBruto);
    if (decisaoSonda.tipo === "sonda") {
      return new Response(JSON.stringify(respostaSonda(VERSAO)), {
        headers: { ...corsHeaders, "Content-Type": "application/json" },
      });
    }
    if (decisaoSonda.tipo === "ambiguo") {
      return new Response(
        JSON.stringify({ versao: VERSAO, error: erroSondaAmbigua(decisaoSonda.valor, EFEITO) }),
        { status: 400, headers: { ...corsHeaders, "Content-Type": "application/json" } },
      );
    }

    const supabaseUrl = Deno.env.get("SUPABASE_URL")!;
    const supabaseServiceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;

    // Cliente com service role para operações internas
    const supabaseAdmin = createClient(supabaseUrl, supabaseServiceKey);

    // Já parseado acima (para a sonda); o throw do corpo inválido é relançado no ponto antigo.
    if (erroParseCorpo !== null) throw erroParseCorpo;
    const body = corpoBruto;
    const { action, orderId, orderData, profileData, addressData, staffContext } = body;

    // userId preenchido apenas quando o caller é staff (JWT). Em chamadas
    // via cron/service_role, userId fica null (mesmo comportamento das
    // antigas "publicActions").
    const userId: string | null = auth.via === "staff" ? (auth.userId ?? null) : null;


    console.log(`[Omie Sync] Ação: ${action}, Usuário: ${userId || 'N/A (público)'}`);

    let result: Record<string, unknown> = {};

    switch (action) {
      case "sync_order": {
        if (!orderId || !orderData || !profileData) {
          return new Response(
            JSON.stringify({ error: "Dados incompletos para sincronização" }),
            { status: 400, headers: { ...corsHeaders, "Content-Type": "application/json" } }
          );
        }

        // Onda D 4b-2: titular da OS = o cliente do pedido. O chamador é sempre staff (ou cron), então o
        // antigo `|| userId` gravava a OS no nome do VENDEDOR. Sem cliente vinculado → recusa ANTES de
        // qualquer efeito na Omie (o front novo já não envia assim).
        const orderUserId: string | null = staffContext?.customerUserId || null;
        if (!orderUserId) {
          return new Response(
            JSON.stringify({ versao: VERSAO, error: "Cliente sem cadastro vinculado: selecione o cliente de novo antes de enviar a OS." }),
            { status: 400, headers: { ...corsHeaders, "Content-Type": "application/json" } }
          );
        }

        // 2.2 (PR-A2): com `recibo_id`, a OS sai do RECIBO por conta (o front só manda no PR-B). Desvia AQUI, antes do
        // syncCliente (que grava vínculo): toda a conferência do recibo precede qualquer efeito. Sem `recibo_id`, nada muda.
        const reciboId = (body as { recibo_id?: unknown }).recibo_id;
        // B4a: sem `recibo_id`, a OS que NASCEU do recibo (order_id = rascunho) é recusada antes de qualquer efeito.
        if (reciboId === undefined || reciboId === null) {
          const recusa = await recusaSemRecibo(supabaseAdmin, { orderId });
          if (recusa) {
            return new Response(
              JSON.stringify({ versao: VERSAO, error: recusa }),
              { status: 409, headers: { ...corsHeaders, "Content-Type": "application/json" } }
            );
          }
        }
        if (reciboId !== undefined && reciboId !== null) {
          const r = await syncOrderPorRecibo(supabaseAdmin, {
            reciboId, userId, orderId, titularUserId: orderUserId, orderData, profileData, addressData, staffContext,
          });
          if (r instanceof Response) return r;
          result = r;
          break;
        }

        let clienteResult: ClienteOmieResult;

        // If staff is creating an order for a customer, use the customer's Omie code directly
        if (staffContext?.customerOmieCode) {
          console.log(`[Omie] Staff criando pedido para cliente Omie: ${staffContext.customerOmieCode}`);
          
          // Use vendedor passed from frontend if available (already resolved per-account)
          let omieCodigoVendedor: number | undefined = staffContext.customerCodigoVendedor || undefined;

          // P0-B-bis: fallback do vendedor pela VIEW FRESCA account-correta (colacor_sc), não o espelho
          // poluído omie_clientes (poderia devolver vendedor de OUTRA conta). Nota: colacor_sc hoje tem
          // omie_codigo_vendedor 100% NULL (psql-ro) → na prática cai no fallback API abaixo — que é mais
          // correto que herdar um vendedor de conta errada.
          if (!omieCodigoVendedor && staffContext.customerUserId) {
            const { data: mapping, error: vendErr } = await supabaseAdmin
              .from("omie_customer_account_map_fresco")
              .select("omie_codigo_vendedor")
              .eq("user_id", staffContext.customerUserId)
              .eq("account", "colacor_sc")
              .maybeSingle();
            if (vendErr) console.error("[Omie] Erro lendo vendedor na view (colacor_sc), tentará API:", vendErr.message);
            omieCodigoVendedor = mapping?.omie_codigo_vendedor || undefined;
          }

          // If still no vendor found, search in Omie
          if (!omieCodigoVendedor) {
            try {
              const searchResult = await callOmieApi(
                "geral/clientes/",
                "ListarClientes",
                {
                  pagina: 1,
                  registros_por_pagina: 1,
                  clientesFiltro: {
                    codigo_cliente_omie: staffContext.customerOmieCode,
                  },
                }
              ) as unknown as OmieListarClientesResponse;
              const clienteOmie = searchResult.clientes_cadastro?.[0];
              omieCodigoVendedor = clienteOmie?.recomendacoes?.codigo_vendedor || clienteOmie?.codigo_vendedor || undefined;
            } catch (e) {
              console.log("[Omie] Não foi possível buscar vendedor do cliente:", e);
            }
          }

          clienteResult = {
            omieCodigoCliente: staffContext.customerOmieCode,
            omieCodigoVendedor,
          };
        } else {
          // 1. Sincronizar cliente (busca existente no Omie) - fluxo normal do cliente
          clienteResult = await syncClienteOmie(
            supabaseAdmin,
            userId!,
            profileData,
            addressData
          );
        }

        // Onda D 4b-3: o código da OS tem de ser DESTE titular (A com o código de B mandava a OS para o
        // cadastro de B). Recusa ANTES de qualquer efeito na Omie.
        const vinculoOS = await conferirVinculoOS(supabaseAdmin, orderUserId, Number(clienteResult.omieCodigoCliente));
        if (!vinculoOS.ok) {
          console.error(`[vinculo-os] OS ${orderId} recusada: ${vinculoOS.motivo}`);
          return new Response(
            JSON.stringify({ versao: VERSAO, error: mensagemVinculoOS(vinculoOS.motivo), motivo: vinculoOS.motivo }),
            { status: 400, headers: { ...corsHeaders, "Content-Type": "application/json" } }
          );
        }

        // 2. Criar Ordem de Serviço (com vendedor se existir) — idempotente pelo orderId (= checkoutId
        //    do front): o reenvio do MESMO checkout devolve a OS que já existe em vez de criar outra.
        let osResult: DesfechoOS;
        try {
          osResult = await criarOrdemServicoOmie(
            supabaseAdmin,
            orderId,
            clienteResult.omieCodigoCliente,
            clienteResult.omieCodigoVendedor,
            orderData,
            montarAssinaturaOS(body.assinaturaAfiacao, clienteResult.omieCodigoCliente, orderData),
          );
        } catch (e) {
          // Desfecho que pede AÇÃO do vendedor (cancelada, excluída, pedido mudou, aguardar): 200
          // estruturado — num 500 o SDK do front só vê "non-2xx" e a instrução se perde (Codex).
          if (!(e instanceof OsAcaoNoOmieError)) throw e;
          result = { success: false, motivo: e.motivo, omie_os: e.cNumOS ? { cNumOS: e.cNumOS } : null, error: e.message };
          break;
        }
        const omieOs = { nCodOS: osResult.nCodOS, cNumOS: osResult.cNumOS };

        // A OS que já existe é de um carrinho DIFERENTE deste pedido: nada de gravar este carrinho em
        // `orders` nem confirmar ao front — o vendedor confere no Omie.
        if (osResult.conferencia === "diverge") {
          result = {
            success: false,
            reconciliada: true,
            conferencia: "diverge",
            omie_os: omieOs,
            error: `A OS ${osResult.cNumOS} já existe no Omie para este pedido, com ferramentas ou condições diferentes do carrinho atual.`,
          };
          break;
        }

        // 3. Registro em `orders` — idempotente (PK = orderId): o reenvio que reconcilia completa o
        //    que a chamada anterior não chegou a gravar. Erro → success:false (o reenvio conclui).
        // Modalidade REAL (antes 'retirada' fixo, e a OS nunca entrava no roteirizador) — ./modalidade-os.ts.
        const modalidade = modalidadeDaOs(orderData.delivery_option);
        if (modalidade.invalida) {
          console.warn(`[Omie Sync] delivery_option fora do vocabulário (${String(orderData.delivery_option)}) — gravando '${modalidade.valor}'`);
        }
        const enderecoEnvio = enderecoDaOs(modalidade.valor, addressData);
        const turnoEnvio = turnoDaOs(modalidade.valor, orderData.time_slot);
        const { error: orderInsertError } = await supabaseAdmin
          .from("orders")
          .upsert({
            id: orderId,
            user_id: orderUserId,
            items: orderData.items,
            service_type: orderData.service_type || 'padrao',
            subtotal: orderData.subtotal || 0,
            delivery_fee: orderData.delivery_fee || 0,
            total: orderData.total || 0,
            delivery_option: modalidade.valor,
            // Endereço e turno ESCOLHIDOS: sem eles a parada da rota caía no endereço padrão, sem turno.
            address: enderecoEnvio,
            time_slot: turnoEnvio,
            notes: orderData.notes || null,
            status: 'pedido_recebido',
          }, { onConflict: "id", ignoreDuplicates: true });

        if (orderInsertError) {
          console.error("[Omie Sync] Erro ao gravar o pedido na tabela orders:", orderInsertError);
          result = {
            success: false,
            reconciliada: osResult.reconciliada,
            omie_os: omieOs,
            error: `A OS ${osResult.cNumOS} foi criada no Omie, mas o registro do pedido falhou (${orderInsertError.message}). Reenvie — a OS não duplica.`,
          };
          break;
        }

        // 3b. Reenvio que RECONCILIOU a OS (PR 2.5): o upsert acima não regrava a linha que já existia,
        //     e o endereço/turno deste envio se perderia em silêncio. Só AVISA (não regrava) —
        //     ./reenvio-os-local.ts. Falha da leitura NÃO derruba o envio (a OS está certa no Omie): vira aviso.
        let avisoLocal: string | null = null;
        if (osResult.reconciliada) {
          const { data: atual, error: lerErr } = await supabaseAdmin
            .from("orders")
            .select("address, time_slot, delivery_option")
            .eq("id", orderId)
            .maybeSingle();
          avisoLocal = lerErr
            ? `A OS ${osResult.cNumOS} já existia e não deu para conferir o endereço/turno gravado no app (${lerErr.message}) — confira no roteiro.`
            : avisoEnderecoTurnoOs(
              atual,
              { address: enderecoEnvio, time_slot: turnoEnvio },
              modalidade.valor === MODALIDADE_LEGADA ? null : modalidade.valor,
              osResult.cNumOS,
            );
          if (avisoLocal) console.warn(`[Omie Sync] ${avisoLocal}`);
        }

        // 4. Notificação por e-mail: só quem vinculou a OS (o reenvio não repete o e-mail).
        if (osResult.primeiro) {
          try {
            await sendOrderNotificationEmail(
              profileData,
              osResult.cNumOS,
              orderData.items
            );
          } catch (notifyError) {
            console.error("[Omie Sync] Erro ao enviar notificação (não crítico):", notifyError);
          }
        }

        result = {
          success: true,
          reconciliada: osResult.reconciliada,
          conferencia: osResult.conferencia,
          // Aviso de endereço/turno no reenvio reconciliado (PR 2.5); null = nada a avisar. O front
          // ainda não o exibe (espelho fica para depois do #4138) — a trilha é o log acima.
          aviso_local: avisoLocal,
          omie_cliente: clienteResult.omieCodigoCliente,
          omie_vendedor: clienteResult.omieCodigoVendedor || null,
          omie_os: omieOs,
        };
        break;
      }

      case "buscar_cliente_por_documento": {
        const { document } = body;
        if (!document) {
          return new Response(
            JSON.stringify({ error: "Documento é obrigatório" }),
            { status: 400, headers: { ...corsHeaders, "Content-Type": "application/json" } }
          );
        }
        // Mesma gramática estrita do cadastro, FORA do try (que lê falha como "não existe"): o código
        // devolvido vira o cliente do pedido, e o só-dígitos do normalizarDocumento reduzia
        // "ABC12345678909" ao CPF 12345678909 de OUTRA pessoa (Codex ALTO, #3180).
        const documentClean = documentoParaCadastro(document);
        // EOF = ausência; resposta malformada ou outro erro falham alto (500) — nunca falsa ausência
        // (Codex retroativo do #3311 e 2026-10-27; `./busca-documento.ts`).
        const devolvido = await primeiroClientePorDocumento<OmieClienteCadastro>(() =>
          callOmieApi("geral/clientes/", "ListarClientes", {
            pagina: 1,
            registros_por_pagina: 1,
            clientesFiltro: { cnpj_cpf: documentClean },
          })
        );
        if (devolvido && lookupDevolveuOMesmoDocumento(documentClean, devolvido.cnpj_cpf)) {
          result = {
            success: true,
            codigo_cliente: devolvido.codigo_cliente_omie,
            codigo_vendedor: devolvido.recomendacoes?.codigo_vendedor || devolvido.codigo_vendedor || null,
          };
        } else {
          result = { success: true, codigo_cliente: null };
        }
        // O código vira o cliente do pedido: registro com OUTRO documento é INDETERMINADO — 500, nunca o
        // código alheio nem "não existe" (Codex 2026-10-21).
        if (devolvido && !lookupDevolveuOMesmoDocumento(documentClean, devolvido.cnpj_cpf)) {
          throw new Error("OMIE_LOOKUP_DIVERGENTE: o ListarClientes devolveu um cliente com OUTRO documento — não dá pra afirmar identidade");
        }
        break;
      }

      case "criar_cliente_afiacao": {
        // Auto-create a client in the afiação Omie account using data from another account
        const { document: docCriar, razao_social, nome_fantasia, endereco, endereco_numero, bairro, cidade, estado, cep, telefone, contato } = body;
        if (!docCriar || !razao_social) {
          return new Response(
            JSON.stringify({ error: "Documento e razão social são obrigatórios" }),
            { status: 400, headers: { ...corsHeaders, "Content-Type": "application/json" } }
          );
        }
        const docClean = documentoParaCadastro(docCriar);
        try {
          // Lookup ESTRITO (_shared/lookup-cliente-estrito.ts, MÉDIO 2 do Codex no #3803 — o mesmo do criar_cliente
          // da omie-vendas-sync): pagina até a página vazia e confere TODOS os registros. Só a ausência PROVADA (EOF
          // do Omie ou 1ª página vazia e válida) segue para o IncluirCliente; registro com OUTRO documento =
          // OMIE_LOOKUP_DIVERGENTE, 2+ códigos = OMIE_LOOKUP_AMBIGUO, resposta inválida ou contraditória
          // ({registros:1, clientes_cadastro:[]}) = OMIE_LOOKUP_INDETERMINADO → catch → success:false.
          const listarNa = (conta: ContaOmie) => paginaDeClientesPorDocumento((pagina, porPagina) =>
            callOmieApi("geral/clientes/", "ListarClientes", { pagina, registros_por_pagina: porPagina, clientesFiltro: { cnpj_cpf: docClean } }, conta)
          );
          const existing = await buscarClienteEstrito(docClean, "colacor_sc", listarNa("colacor_sc"));
          if (existing) {
            result = {
              success: true,
              codigo_cliente: existing.codigo_cliente,
              codigo_vendedor: existing.codigo_vendedor,
              created: false,
            };
          } else {
            // Razão com o CPF mascarado (o perfil do cliente MEI guarda assim) nunca vira cadastro no ERP: vira a
            // razão FISCAL do mesmo documento na Oben ou na Colacor, pelo MESMO lookup estrito acima, ou a action recusa
            // (_shared/razao-fiscal.ts). Fica DEPOIS do lookup: cliente que já existe na conta resolve o código mesmo com a
            // razão mascarada. A recusa por concorrência é retentada na página (o criar_cliente da Colacor consulta a
            // MESMA Oben ao mesmo tempo — paginaDeClientesPorDocumento).
            const razaoFiscal = await razaoFiscalParaCadastro(String(razao_social), ["oben", "colacor"], async (conta) =>
              (await buscarClienteEstrito(docClean, conta, listarNa(conta as ContaOmie)))?.razao_social ?? null);
            const fantasia = typeof nome_fantasia === "string" && nome_fantasia.trim() !== "" && !temCpfMascarado(nome_fantasia)
              ? nome_fantasia : razaoFiscal;
            // Create the client
            const clienteParams: Record<string, unknown> = {
              codigo_cliente_integracao: `APP_${docClean}_${Date.now()}`,
              razao_social: razaoFiscal,
              nome_fantasia: fantasia,
              cnpj_cpf: docClean,
              pessoa_fisica: docClean.length <= 11 ? "S" : "N",
            };
            if (endereco) clienteParams.endereco = endereco;
            if (endereco_numero) clienteParams.endereco_numero = endereco_numero;
            if (bairro) clienteParams.bairro = bairro;
            if (cidade) clienteParams.cidade = cidade;
            if (estado) clienteParams.estado = estado;
            if (cep) clienteParams.cep = cep.replace(/\D/g, "");
            if (telefone) clienteParams.telefone1_numero = telefone;
            if (contato) clienteParams.contato = contato;

            console.log(`[Omie] Criando cliente na conta afiação (${docClean.length === 11 ? "CPF" : "CNPJ"})`); // sem nome/documento: PII (M-36)
            const createResult = await callOmieApi(
              "geral/clientes/",
              "IncluirCliente",
              clienteParams
            ) as unknown as OmieIncluirClienteResponse;
            result = {
              success: true,
              codigo_cliente: createResult.codigo_cliente_omie || createResult.nCodCli,
              codigo_vendedor: null,
              created: true,
            };
          }
        } catch (e) {
          console.error("[Omie] Erro ao criar cliente na afiação:", e);
          result = { success: false, error: e instanceof Error ? e.message : "Erro ao criar cliente" };
        }
        break;
      }

      case "check_client": {
        // P0-B-bis: view fresca account-correta (colacor_sc), não o espelho poluído. Ausência → honesto
        // (exists:false); sem fallback API — não há consumidor money-path (o pedido resolve via
        // syncClienteOmie, que já tem fallback API fail-closed). exists sse há código na conta do fluxo.
        const { data: mapping, error: checkErr } = await supabaseAdmin
          .from("omie_customer_account_map_fresco")
          .select("omie_codigo_cliente")
          .eq("user_id", userId)
          .eq("account", "colacor_sc")
          .maybeSingle();
        if (checkErr) console.error("[Omie] Erro lendo check_client na view (colacor_sc):", checkErr.message);

        result = {
          exists: !!mapping?.omie_codigo_cliente,
          omie_codigo_cliente: mapping?.omie_codigo_cliente || null,
        };
        break;
      }

      case "list_services": {
        // Buscar serviços do Omie
        console.log("[Omie] Buscando serviços do Omie...");
        
        try {
          const omieResult = await callOmieApi(
            "servicos/servico/",
            "ListarCadastroServico",
            {
              nPagina: 1,
              nRegPorPagina: 100
            }
          ) as unknown as OmieListarServicosResponse;

          const servicos = omieResult.cadastros || [];
          console.log(`[Omie] ${servicos.length} serviços encontrados`);

          // Formatar para o app
          const servicosFormatados = servicos.map((s) => ({
            omie_codigo_servico: s.intListar?.nCodServ || 0,
            omie_codigo_integracao: s.intListar?.cCodIntServ || "",
            descricao: s.descricao?.cDescricao || s.cabecalho?.cDescricao || "Sem descrição",
            codigo_lc116: s.cabecalho?.cIdTrib || "",
            codigo_servico_municipio: s.impostos?.nCodServ || "",
            valor_unitario: s.cabecalho?.nValorUnit || 0,
            unidade: s.cabecalho?.cUnidade || "UN",
          }));

          result = {
            success: true,
            servicos: servicosFormatados,
          };
        } catch (listError) {
          console.error("[Omie] Erro ao listar serviços:", listError);
          result = {
            success: false,
            error: listError instanceof Error ? listError.message : "Erro ao listar serviços",
            servicos: [],
          };
        }
        break;
      }

      case "list_contas_correntes": {
        // Buscar contas correntes do Omie para encontrar o nCodCC
        console.log("[Omie] Buscando contas correntes...");
        
        try {
          const omieResult = await callOmieApi(
            "geral/contacorrente/",
            "ListarContasCorrentes",
            {
              pagina: 1,
              registros_por_pagina: 50
            }
          ) as unknown as OmieListarContasCorrentesResponse;

          const contas = omieResult.ListarContasCorrentes || omieResult.conta_corrente_lista || [];
          console.log(`[Omie] ${contas.length} contas correntes encontradas`);
          // A resposta completa (banco, agência, conta, saldo) NÃO vai ao log: a contagem acima basta.

          // Formatar para o app
          const contasFormatadas = contas.map((c) => ({
            nCodCC: c.nCodCC,
            cDescricao: c.descricao || c.cDescricao || "Sem descrição",
            cCodCCInt: c.cCodCCInt || "",
            cNomeBanco: c.cNomeBanco || "",
            cAgencia: c.cAgencia || "",
            cNumeroConta: c.cNumeroConta || "",
            cTipo: c.tipo || c.cTipo || "",
          }));

          result = {
            success: true,
            contas_correntes: contasFormatadas,
            raw_response: omieResult, // para debug
          };
        } catch (listError) {
          console.error("[Omie] Erro ao listar contas correntes:", listError);
          result = {
            success: false,
            error: listError instanceof Error ? listError.message : "Erro ao listar contas correntes",
            contas_correntes: [],
          };
        }
        break;
      }

      case "list_clientes": {
        // Buscar clientes do Omie
        console.log("[Omie] Buscando clientes...");
        
        try {
          const omieResult = await callOmieApi(
            "geral/clientes/",
            "ListarClientes",
            {
              pagina: 1,
              registros_por_pagina: 20
            }
          ) as unknown as OmieListarClientesResponse;

          const clientes = omieResult.clientes_cadastro || [];
          console.log(`[Omie] ${clientes.length} clientes encontrados`);

          // Formatar para o app
          const clientesFormatados = clientes.map((c) => ({
            codigo_cliente_omie: c.codigo_cliente_omie,
            razao_social: razaoSemCpf(c.razao_social),
            nome_fantasia: razaoSemCpf(c.nome_fantasia),
            cnpj_cpf: c.cnpj_cpf,
            email: c.email,
            telefone: c.telefone1_numero,
          }));

          result = {
            success: true,
            clientes: clientesFormatados,
          };
        } catch (listError) {
          console.error("[Omie] Erro ao listar clientes:", listError);
          result = {
            success: false,
            error: listError instanceof Error ? listError.message : "Erro ao listar clientes",
            clientes: [],
          };
        }
        break;
      }

      case "update_order": {
        // Alterar OS existente no Omie
        const { orderId: updateOrderId, orderData: updateOrderData } = body;
        
        if (!updateOrderId || !updateOrderData) {
          return new Response(
            JSON.stringify({ error: "Dados incompletos para atualização" }),
            { status: 400, headers: { ...corsHeaders, "Content-Type": "application/json" } }
          );
        }

        // Verificar se usuário é funcionário/admin
        const { data: roleData } = await supabaseAdmin
          .from("user_roles")
          .select("role")
          .eq("user_id", userId)
          .maybeSingle();

        if (!roleData || (roleData.role !== "master" && roleData.role !== "employee")) {
          return new Response(
            JSON.stringify({ error: "Apenas funcionários podem alterar pedidos" }),
            { status: 403, headers: { ...corsHeaders, "Content-Type": "application/json" } }
          );
        }

        console.log(`[Omie] Funcionário ${userId} alterando pedido ${updateOrderId}`);

        const updateResult = await alterarOrdemServicoOmie(
          supabaseAdmin,
          updateOrderId,
          updateOrderData
        );

        result = updateResult;
        break;
      }

      case "sync_os_status": {
        // Cron-only: drena a fila afiacao_os_sync_fila e sincroniza a etapa de cada OS.
        if (auth.via !== "cron" && auth.via !== "service_role") {
          return new Response(
            JSON.stringify({ error: "Apenas cron pode sincronizar etapas de OS" }),
            { status: 403, headers: { ...corsHeaders, "Content-Type": "application/json" } }
          );
        }

        const { data: fila } = await supabaseAdmin
          .from("afiacao_os_sync_fila")
          .select("order_id, tentativas")
          .lte("next_retry_em", new Date().toISOString())
          .order("criado_em", { ascending: true })
          .limit(25);

        const detalhes: Record<string, unknown>[] = [];
        for (const item of fila ?? []) {
          detalhes.push(
            await processarItemFilaOsSync(
              supabaseAdmin,
              item.order_id as string,
              (item.tentativas as number) ?? 0
            )
          );
        }

        result = { processados: detalhes.length, detalhes };
        break;
      }

      case "sync_services": {
        // Sincronizar serviços do Omie com o banco local
        console.log("[Omie] Iniciando sincronização de serviços...");
        
        try {
          // 1. Buscar todos os serviços do Omie (ativos e inativos)
          const omieResult = await callOmieApi(
            "servicos/servico/",
            "ListarCadastroServico",
            {
              nPagina: 1,
              nRegPorPagina: 500 // Buscar mais para garantir todos
            }
          ) as unknown as OmieListarServicosResponse;

          const servicosOmie = omieResult.cadastros || [];
          console.log(`[Omie] ${servicosOmie.length} serviços encontrados no Omie`);

          // 2. Buscar serviços existentes no banco
          const { data: servicosLocaisRaw } = await supabaseAdmin
            .from("omie_servicos")
            .select("id, omie_codigo_servico, descricao, inativo");

          const servicosLocais = (servicosLocaisRaw || []) as unknown as ServicoLocalRow[];

          const servicosLocaisMap = new Map<number, ServicoLocalRow>(
            servicosLocais.map((s) => [s.omie_codigo_servico, s])
          );

          let adicionados = 0;
          let atualizados = 0;
          let inativados = 0;

          // 3. Processar serviços do Omie
          const codigosOmie = new Set<number>();
          
          for (const s of servicosOmie) {
            const codigoServico = s.intListar?.nCodServ;
            if (!codigoServico) continue;
            
            codigosOmie.add(codigoServico);
            
            const descricao = s.descricao?.cDescrCompleta || s.cabecalho?.cDescricao || "Sem descrição";
            const inativoOmie = s.info?.inativo === "S";
            const codigoIntegracao = s.intListar?.cCodIntServ || null;

            const servicoLocal = servicosLocaisMap.get(codigoServico);

            if (servicoLocal) {
              // Atualizar serviço existente
              const { error: updateError } = await supabaseAdmin
                .from("omie_servicos")
                .update({
                  descricao,
                  inativo: inativoOmie,
                  omie_codigo_integracao: codigoIntegracao,
                  updated_at: new Date().toISOString(),
                })
                .eq("omie_codigo_servico", codigoServico);

              if (!updateError) {
                if (servicoLocal.inativo !== inativoOmie || servicoLocal.descricao !== descricao) {
                  atualizados++;
                }
              }
            } else {
              // Adicionar novo serviço
              console.log(`[Omie] Inserindo serviço: ${codigoServico} - ${descricao}`);
              const { error: insertError } = await supabaseAdmin
                .from("omie_servicos")
                .insert({
                  omie_codigo_servico: codigoServico,
                  omie_codigo_integracao: codigoIntegracao,
                  descricao,
                  app_service_type: "afiacao", // Tipo padrão
                  inativo: inativoOmie,
                });

              if (insertError) {
                console.error(`[Omie] Erro ao inserir serviço ${codigoServico}:`, insertError);
              } else {
                adicionados++;
                console.log(`[Omie] Novo serviço adicionado: ${descricao}`);
              }
            }
          }

          // 4. Inativar serviços locais que não existem mais no Omie
          for (const [codigo, servicoLocal] of servicosLocaisMap) {
            if (!codigosOmie.has(codigo) && !servicoLocal.inativo) {
              await supabaseAdmin
                .from("omie_servicos")
                .update({ inativo: true, updated_at: new Date().toISOString() })
                .eq("omie_codigo_servico", codigo);
              
              inativados++;
              console.log(`[Omie] Serviço inativado (removido do Omie): ${servicoLocal.descricao}`);
            }
          }

          console.log(`[Omie] Sincronização concluída: ${adicionados} adicionados, ${atualizados} atualizados, ${inativados} inativados`);

          result = {
            success: true,
            adicionados,
            atualizados,
            inativados,
            total_omie: servicosOmie.length,
          };
        } catch (syncError) {
          console.error("[Omie] Erro ao sincronizar serviços:", syncError);
          result = {
            success: false,
            error: syncError instanceof Error ? syncError.message : "Erro ao sincronizar serviços",
          };
        }
        break;
      }

      case "delete_order": {
        // Excluir OS no Omie e hard delete no banco
        const { orderId: deleteOrderId } = body;
        
        if (!deleteOrderId) {
          return new Response(
            JSON.stringify({ error: "orderId obrigatório" }),
            { status: 400, headers: { ...corsHeaders, "Content-Type": "application/json" } }
          );
        }

        // Verificar se usuário é staff
        const { data: deleteRoleData } = await supabaseAdmin
          .from("user_roles")
          .select("role")
          .eq("user_id", userId)
          .maybeSingle();

        if (!deleteRoleData || (deleteRoleData.role !== "master" && deleteRoleData.role !== "employee")) {
          return new Response(
            JSON.stringify({ error: "Apenas funcionários podem excluir pedidos" }),
            { status: 403, headers: { ...corsHeaders, "Content-Type": "application/json" } }
          );
        }

        // 2.2 A3a: o MODO e o relógio do banco ANTES de ler o estado local e de consultar o Omie — `agora` volta na
        // prova como consultado_desde (a lápide mede a janela de voo contra ele, Codex r3 da A3, P0 #3).
        const { data: modoRaw, error: modoErr } = await supabaseAdmin.rpc("exclusao_os_modo");
        const modo = (modoRaw ?? {}) as { habilitado?: unknown; agora?: unknown };
        if (modoErr || typeof modo.habilitado !== "boolean") {
          result = { success: false, error: `Não deu para conferir o modo da exclusão (${modoErr?.message ?? "resposta ilegível"}) — nada excluído.` };
          break;
        }

        // Espelho, reserva e recibos lidos COM o erro conferido: leitura que falha = não sei, nada sai.
        const [
          { data: espelhoRec, error: espelhoErr }, { data: reservaRec, error: reservaErr }, { data: recibosOs, error: recibosErr },
          { data: lapidePrevia, error: lapidePreviaErr },
        ] =
          await Promise.all([
            supabaseAdmin.from("omie_ordens_servico").select("omie_codigo_os, omie_numero_os, payload_enviado").eq("order_id", deleteOrderId).maybeSingle(),
            supabaseAdmin.from("afiacao_os_envio").select("omie_codigo_os, chave_integracao").eq("order_id", deleteOrderId).maybeSingle(),
            supabaseAdmin.from("pedido_recibo_conta").select("id, chave_externa, erp_id, versao, pedido_recibo_despacho(count)").eq("os_order_id", deleteOrderId),
            supabaseAdmin.from("afiacao_os_exclusao").select("order_id").eq("order_id", deleteOrderId).maybeSingle(),
          ]);
        if (espelhoErr || reservaErr || recibosErr || lapidePreviaErr) {
          result = { success: false, error: `Não deu para conferir o registro local da OS (${(espelhoErr ?? reservaErr ?? recibosErr ?? lapidePreviaErr)!.message}) — nada excluído.` };
          break;
        }
        const pidLocal = (v: unknown) => (v != null && Number.isSafeInteger(Number(v)) && Number(v) > 0 ? Number(v) : null);
        const textoOuNull = (v: unknown) => (typeof v === "string" && v !== "" ? v : null);
        const pidEspelho = pidLocal(espelhoRec?.omie_codigo_os);
        const recibosDoPedido = (recibosOs ?? []).map((r) => ({
          id: String(r.id),
          chave_externa: String(r.chave_externa),
          erp_id: r.erp_id as number | null,
          versao: Number(r.versao),
          despachos: Number((r.pedido_recibo_despacho as Array<{ count?: number }> | null)?.[0]?.count ?? 0),
        }));

        if (lapidePrevia != null) {
          // Lápide JÁ gravada (Codex r5 da A3, P1 #3): a ausência foi provada numa tentativa anterior cuja limpeza local
          // não chegou ao fim (a edge caiu, ou a RPC falhou). Nada a consultar nem excluir no Omie, em nenhum modo — só a
          // limpeza, que confere a lápide sob o advisory.
          console.log(`[Omie] Pedido ${deleteOrderId} já tem a exclusão registrada — só a limpeza local`);
        } else if (!modo.habilitado) {
          // DESLIGADA = o legado da main: ExcluirOS só do PID do espelho, falha tolerada, e apaga. Pedido COM recibo
          // (rollback da flag) recusa ANTES de qualquer efeito no Omie — o local não sairia (B6) e a OS sumiria.
          if (recibosDoPedido.length > 0) {
            result = { success: false, error: "Pedido NÃO excluído: ele tem OS de recibo e o recibo por conta está desligado. Resolva no Omie ou religue o recibo por conta." };
            break;
          }
          if (pidEspelho !== null) {
            try {
              console.log(`[Omie] Excluindo OS ${espelhoRec?.omie_numero_os} (código: ${pidEspelho})`);
              await callOmieApi("servicos/os/", "ExcluirOS", { nCodOS: pidEspelho });
              console.log(`[Omie] OS ${espelhoRec?.omie_numero_os} excluída com sucesso`);
            } catch (excluirError) {
              console.error(`[Omie] Erro ao excluir OS:`, excluirError);
              // Continue with local delete even if Omie fails
            }
          }
        } else {
          // LIGADA (founder, 2026-12-04): o app NÃO exclui a OS no Omie. Só CONSULTA todo PID e toda chave que o banco
          // conhece; a lápide nasce só com a ausência provada, conferida sob lock contra o estado lido aqui.
          if (typeof modo.agora !== "string") {
            result = { success: false, error: "Não deu para conferir o relógio da exclusão — nada excluído." };
            break;
          }
          const espelhoChave = chaveDoEspelho(
            ((espelhoRec?.payload_enviado as Record<string, unknown> | null)?.Cabecalho as Record<string, unknown> | undefined)?.cCodIntOS,
            espelhoRec?.omie_numero_os,
          );
          // Nenhum rastro local: só sai se o código for de um pedido (Codex r4 da A3, P1 #2). Um rascunho ainda sem
          // preparo não tem orders — a lápide dele recusaria o primeiro envio de verdade.
          if (espelhoRec == null && reservaRec == null && recibosDoPedido.length === 0) {
            const { data: pedidoRec, error: pedidoErr } = await supabaseAdmin.from("orders").select("id").eq("id", deleteOrderId).maybeSingle();
            if (pedidoErr || pedidoRec == null) {
              result = { success: false, error: pedidoErr ? `Não deu para conferir o pedido (${pedidoErr.message}) — nada excluído.` : "Pedido NÃO excluído: não há pedido com este código." };
              break;
            }
          }
          const alvos = alvosDaExclusaoOs({
            recibos: recibosDoPedido,
            espelho: { existe: espelhoRec != null, pid: pidEspelho, chave: espelhoChave },
            reserva: { existe: reservaRec != null, pid: pidLocal(reservaRec?.omie_codigo_os), chave: textoOuNull(reservaRec?.chave_integracao) },
          });
          const depsConsulta: DepsConsultaExclusaoOs = {
            consultarOS: (chave) => callOmieApi("servicos/os/", "ConsultarOS", { cCodIntOS: chave }),
            consultarOSPorPid: (pid) => callOmieApi("servicos/os/", "ConsultarOS", { nCodOS: pid }),
            osAusente: osAusenteNoOmie,
          };
          const prova = alvos.motivo ? { ausentes: [], chaves: [], motivo: alvos.motivo } : await provarAusenciaDaOs(depsConsulta, alvos);
          if (prova.motivo) {
            console.warn(`[Omie] Exclusão do pedido ${deleteOrderId} recusada: ${prova.motivo}`);
            result = {
              success: false,
              error: `Pedido NÃO excluído: ${prova.motivo}. Enquanto a OS existir no Omie — inclusive cancelada ou faturada — o pedido não sai do app.`,
            };
            break;
          }
          const pProva = provaDaExclusaoOs(recibosDoPedido, prova.ausentes, prova.chaves, modo.agora);
          const { data: lapide, error: lapideErr } = recibosDoPedido.length > 0
            ? await supabaseAdmin.rpc("registrar_exclusao_os", { p_order_id: deleteOrderId, p_prova: pProva })
            : await supabaseAdmin.rpc("registrar_exclusao_os_legado", { p_order_id: deleteOrderId, p_prova: pProva });
          if (lapideErr) {
            const m = lapideErr.message ?? "";
            result = /^REGISTRAR_EXCLUSAO_OS_(LEGADO_)?EM_VOO\b/.test(m)
              ? { success: false, error: "Pedido NÃO excluído: o envio desta OS ao Omie está em andamento. Tente de novo em alguns minutos." }
              : /^REGISTRAR_EXCLUSAO_OS_(LEGADO_)?PROVA_MUDOU\b/.test(m)
              ? { success: false, error: "Pedido NÃO excluído: a OS mudou durante a conferência (outra tela enviou o pedido). Tente de novo." }
              : /^REGISTRAR_EXCLUSAO_OS_LEGADO_COM_RECIBO\b|^REGISTRAR_EXCLUSAO_OS_SEM_RECIBO\b/.test(m)
              ? { success: false, error: "Pedido NÃO excluído: ele acabou de mudar de forma de envio em outra tela. Tente de novo." }
              : /^REGISTRAR_EXCLUSAO_OS_CONFIRMADA\b/.test(m)
              ? { success: false, error: "Pedido NÃO excluído: um recibo deste pedido foi confirmado no Omie durante a exclusão — confira o recibo antes de excluir." }
              : /^REGISTRAR_EXCLUSAO_OS_(LEGADO_)?SEM_CHAVE\b/.test(m)
              ? { success: false, error: "Pedido NÃO excluído: o registro local da OS não tem o número nem a chave da OS no Omie — confira no Omie." }
              : { success: false, error: `Pedido NÃO excluído: registrar a exclusão falhou (${m}). Tente de novo.` };
            break;
          }
          // Legado que voltou "desligado": a flag virou no meio — nada apaga, a nova tentativa segue o modo novo.
          if (recibosDoPedido.length === 0 && (lapide as { gravada?: boolean } | null)?.gravada !== true) {
            result = { success: false, error: "Pedido NÃO excluído: o modo do recibo por conta mudou durante a exclusão. Tente de novo." };
            break;
          }
        }

        // Hard delete numa transação só: advisory do rascunho, lápide exigida quando o pedido tem recibo ou a flag está
        // ligada, e as 6 tabelas juntas — ou nada sai.
        const { error: apagarErr } = await supabaseAdmin.rpc("apagar_registro_local_os", { p_order_id: deleteOrderId });
        if (apagarErr) {
          console.error(`[Omie] Erro ao excluir pedido local ${deleteOrderId}: ${apagarErr.message}`);
          result = { success: false, error: `O registro local do pedido não foi excluído (${apagarErr.message}). Nada saiu — tente de novo.` };
        } else {
          console.log(`[Omie] Pedido ${deleteOrderId} excluído com sucesso`);
          result = { success: true };
        }
        break;
      }

      case "check_os_exists": {
        // Verificar se uma OS ainda existe no Omie
        const { orderId: checkOrderId } = body;
        
        if (!checkOrderId) {
          return new Response(
            JSON.stringify({ error: "orderId obrigatório" }),
            { status: 400, headers: { ...corsHeaders, "Content-Type": "application/json" } }
          );
        }

        const { data: osCheck } = await supabaseAdmin
          .from("omie_ordens_servico")
          .select("omie_codigo_os")
          .eq("order_id", checkOrderId)
          .maybeSingle();

        if (!osCheck?.omie_codigo_os) {
          result = { exists: true }; // No OS linked, assume exists locally
          break;
        }

        try {
          await callOmieApi("servicos/os/", "ConsultarOS", {
            nCodOS: osCheck.omie_codigo_os,
          });

          // 2xx sem faultstring = existe. (O `!consultaResult.faultstring` de antes era código
          // morto — o wrapper já lança em faultstring, então este ramo só é alcançado no sucesso.)
          result = { exists: true };
        } catch (erro) {
          // Mesma regra do sync_deleted_orders: só a prova positiva de ausência afirma que a OS
          // sumiu. Falha de transporte devolvia `exists:false` — "não consegui verificar" com
          // cara de fato, e o consumidor não tinha como distinguir (money-path §2).
          // Ausência AFIRMADA da OS (Codex r2 da A3, P0 #7): a tela dispara o delete_order quando exists=false —
          // "não cadastrado" de outra entidade não pode virar exclusão.
          if (ausenciaAfirmadaDaOS(osAusenteNoOmie, erro)) {
            result = { exists: false };
          } else {
            // Indeterminado responde `exists: true`, e isso NÃO é fabricar um fato: é o mesmo
            // fail-safe que o consumidor já escolhe sozinho nas outras duas portas de falha
            // (`checkOsExistsInOmie` devolve `{exists:true}` em erro de invoke e no catch —
            // "assume exists on error"). O motivo é o efeito: `useAdminOrderDetail` faz
            // `if (!osCheck.exists) → deleteOrderFromOmie()`, então QUALQUER valor falsy — `false`,
            // `null`, `undefined` — apaga o pedido do cliente. Um campo novo `exists: null` seria
            // falsy e viraria deleção por falha de rede; a flag separada preserva o diagnóstico
            // sem tocar no predicado que decide (money-path §7 — a correção termina na tela).
            result = {
              exists: true,
              indeterminado: true,
              motivo: redigirSegredo(erro instanceof Error ? erro.message : String(erro)),
            };
          }
        }
        break;
      }

      case "sync_deleted_orders": {
        // Cron job: check all orders with linked OS and verify they still exist in Omie
        console.log("[Omie] Verificando OS excluídas no Omie...");

        // 2.2 A3a: relógio do banco ANTES de ler as OS e de consultar o Omie (consultado_desde da prova — ligada, a
        // lápide do legado mede a janela de voo contra ele; desligada, a RPC é no-op e o legado segue como na main).
        const { data: modoSyncRaw, error: modoSyncErr } = await supabaseAdmin.rpc("exclusao_os_modo");
        const consultadoDesde = (modoSyncRaw as { agora?: unknown } | null)?.agora;
        const syncLigado = (modoSyncRaw as { habilitado?: unknown } | null)?.habilitado;
        if (modoSyncErr || typeof consultadoDesde !== "string" || typeof syncLigado !== "boolean") {
          result = { success: false, error: `Não deu para conferir o modo da exclusão (${modoSyncErr?.message ?? "resposta ilegível"}) — nada excluído.` };
          break;
        }

        const { data: allOs, error: allOsErr } = await supabaseAdmin
          .from("omie_ordens_servico")
          .select("order_id, omie_codigo_os, omie_numero_os, chave_payload:payload_enviado->Cabecalho->>cCodIntOS")
          .not("omie_codigo_os", "is", null);
        if (allOsErr) {
          // Leitura que falha = não sei (Codex r1 da A3, P2): nada é verificado nem apagado, e o resultado diz isso.
          result = { success: false, error: `Não deu para ler as OS a verificar (${allOsErr.message}) — nada excluído.` };
          break;
        }

        let deletedCount = 0;
        
        // A3/B5: o pedido sai das 6 tabelas numa transação só (RPC apagar_registro_local_os) e o erro conta — o
        // Promise.all de antes apagava em paralelo e ignorava o erro, deixando a lápide sobre um pedido meio apagado.
        let falhasLocais = 0;

        // Outer loop também paraleliza (chunks de 5) pra não floodar API Omie.
        // ConsultarOS chama API externa; manter concorrência conservadora.
        //
        // ⚠️ Este laço DELETA o pedido de 6 tabelas. Antes, o `catch` deletava em QUALQUER
        // exceção — timeout, rede, credencial revogada, rate-limit — e o ramo `if
        // (consultaResult.faultstring)` dentro do try era código MORTO (o wrapper lança em
        // faultstring), então 100% das deleções já vinham do catch genérico. Um incidente do
        // Omie apagava a carteira de pedidos inteira, com `success:true`. E o guard de status
        // recém-posto no wrapper AMPLIARIA isso: o 5xx que antes voltava `{}` (e por acidente
        // não deletava) passa a lançar. Consertar a leitura sem consertar o consumidor torna o
        // caminho ruim ALCANÇÁVEL — money-path §7, e aqui o efeito é destrutivo e irreversível.
        //
        // Regra: deleção exige PROVA POSITIVA de ausência (§1, precisão > recall). Falha de
        // transporte é "não consegui verificar", nunca "não existe" — o pedido fica, e o
        // resultado REPORTA quantos ficaram por verificar (ausência de sinal ≠ aprovação).
        const CHUNK = 5;
        let naoVerificados = 0;
        let comRecibo = 0;
        for (let i = 0; i < (allOs || []).length; i += CHUNK) {
          const chunk = (allOs || []).slice(i, i + CHUNK);
          await Promise.all(chunk.map(async (os) => {
            try {
              await callOmieApi("servicos/os/", "ConsultarOS", {
                nCodOS: os.omie_codigo_os,
              });
              // 2xx sem faultstring = a OS EXISTE no Omie. Nada a fazer.
            } catch (erro) {
              // Ausência AFIRMADA da OS (Codex r1 da A3, P0 #3): o predicado E a mensagem falando da OS.
              if (!ausenciaAfirmadaDaOS(osAusenteNoOmie, erro)) {
                naoVerificados++;
                console.warn(
                  `[Omie] OS ${os.omie_numero_os} NÃO verificada (mantida): ${redigirSegredo(erro instanceof Error ? erro.message : String(erro))}`,
                );
                return;
              }
              // Lápide antes de apagar: OS de RECIBO não sai por aqui (COM_RECIBO — fica para o delete_order). A prova
              // (A3/B2) é a consulta acima e, LIGADA, o resto do MESMO conjunto que a lápide exige (Codex r5 da A3, P1 #1):
              // a chave do espelho e o PID/chave da reserva, pelo caminho da exclusão — sem reconsultar o PID já provado
              // (o Omie recusa a mesma consulta repetida em 60 s). Desligada, a RPC é no-op, como na main.
              const pidProvado = Number(os.omie_codigo_os);
              const provaSync = { ausentes: [pidProvado], chaves: [] as string[], consultado_desde: consultadoDesde };
              if (syncLigado) {
                const { data: reservaSync, error: reservaSyncErr } = await supabaseAdmin
                  .from("afiacao_os_envio").select("omie_codigo_os, chave_integracao").eq("order_id", os.order_id).maybeSingle();
                if (reservaSyncErr) {
                  naoVerificados++;
                  console.warn(`[Omie] OS ${os.omie_numero_os} mantida: reserva ilegível (${reservaSyncErr.message})`);
                  return;
                }
                const pidReserva = Number(reservaSync?.omie_codigo_os);
                const alvosSync = alvosDaExclusaoOs({
                  recibos: [],
                  espelho: { existe: true, pid: pidProvado, chave: chaveDoEspelho(os.chave_payload, os.omie_numero_os) },
                  reserva: {
                    existe: reservaSync != null,
                    pid: Number.isSafeInteger(pidReserva) && pidReserva > 0 ? pidReserva : null,
                    chave: typeof reservaSync?.chave_integracao === "string" && reservaSync.chave_integracao !== "" ? reservaSync.chave_integracao : null,
                  },
                });
                const resto = await provarAusenciaDaOs(
                  {
                    consultarOS: (chave) => callOmieApi("servicos/os/", "ConsultarOS", { cCodIntOS: chave }),
                    consultarOSPorPid: (pid) => callOmieApi("servicos/os/", "ConsultarOS", { nCodOS: pid }),
                    osAusente: osAusenteNoOmie,
                  },
                  { pids: alvosSync.pids.filter((p) => p !== pidProvado), chaves: alvosSync.chaves },
                );
                if (resto.motivo) {
                  naoVerificados++;
                  console.warn(`[Omie] OS ${os.omie_numero_os} mantida: ${redigirSegredo(resto.motivo)}`);
                  return;
                }
                provaSync.ausentes.push(...resto.ausentes);
                provaSync.chaves.push(...resto.chaves);
              }
              const { data: lapide, error: lapideErr } = await supabaseAdmin.rpc("registrar_exclusao_os_legado", {
                p_order_id: os.order_id,
                p_prova: provaSync,
              });
              if (lapideErr) {
                if (/^REGISTRAR_EXCLUSAO_OS_LEGADO_COM_RECIBO\b/.test(lapideErr.message ?? "")) comRecibo++;
                else naoVerificados++;
                console.warn(`[Omie] OS ${os.omie_numero_os} mantida: ${lapideErr.message}`);
                return;
              }
              const r = (lapide ?? {}) as { gravada?: boolean; motivo?: string };
              // Varredura que COMEÇOU ligada só apaga com a lápide gravada (Codex r4 da A3, P0 #4): a flag desligada no
              // meio (rollback) não transforma em "desligado" a prova que esta varredura não fez.
              if (r.gravada !== true && (syncLigado || r.motivo !== "desligado")) {
                naoVerificados++;
                console.warn(`[Omie] OS ${os.omie_numero_os} mantida: exclusão não provada (${r.motivo ?? "sem resposta"})`);
                return;
              }
              console.log(`[Omie] OS ${os.omie_numero_os} não existe mais no Omie, excluindo localmente...`);
              const { data: apagado, error: apagarErr } = await supabaseAdmin.rpc("apagar_registro_local_os", { p_order_id: os.order_id });
              if (apagarErr) {
                falhasLocais++;
                console.error(`[Omie] OS ${os.omie_numero_os}: registro local não excluído (${apagarErr.message})`);
                return;
              }
              // Conta o que ESTA chamada apagou (Codex r3 da A3, P2): duas execuções sobre o mesmo espelho contavam 2.
              if (Number((apagado as { orders?: unknown } | null)?.orders) > 0) deletedCount++;
            }
          }));
        }

        console.log(
          `[Omie] Sincronização de exclusões concluída: ${deletedCount} pedidos removidos, ${naoVerificados} não verificados, ${falhasLocais} com falha local`,
        );
        result = {
          success: true, deleted: deletedCount, nao_verificados: naoVerificados, com_recibo: comRecibo,
          falhas_locais: falhasLocais, parcial: naoVerificados > 0 || falhasLocais > 0,
        };
        break;
      }

      default:
        return new Response(
          JSON.stringify({ error: "Ação não reconhecida" }),
          { status: 400, headers: { ...corsHeaders, "Content-Type": "application/json" } }
        );
    }

    return new Response(JSON.stringify(result), {
      status: 200,
      headers: { ...corsHeaders, "Content-Type": "application/json" },
    });
  } catch (error) {
    console.error("[Omie Sync] Erro:", error);
    const errorMessage = error instanceof Error ? error.message : "Erro desconhecido";
    return new Response(
      JSON.stringify({ error: errorMessage }),
      { status: 500, headers: { ...corsHeaders, "Content-Type": "application/json" } }
    );
  }
});
