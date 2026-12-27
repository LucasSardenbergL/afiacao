// extracao-pedido.ts — o NÚCLEO da leitura de pedido por IA: texto e/ou fotos → itens, serviços e cliente.
//
// Morava inteiro no handler da `analyze-unified-order`, que exige login de equipe. Saiu de lá (F1.3 do
// agente de pedido por WhatsApp, spec 2026-12-24 §6.4) para a tela e o agente usarem o MESMO núcleo.
// Quem chama é dono do HTTP, da autenticação e das credenciais; aqui não há `Request`, `Response` nem env.
//
// A política `tela` é o comportamento que o vendedor já usa, e está FOTOGRAFADA em
// `analyze-unified-order/caracterizacao_test.ts` (corpo, consultas ao banco e argumentos do modelo).
//
// A política `agente` (F1.4) lê a mensagem do CLIENTE, sem ninguém na frente: não procura cliente, não escolhe
// empresa, não assume quantidade e marca o que for incerto (`montarRespostaAgente`). Os dois caminhos dividem as
// leituras, o ranking e a chamada à IA; separam-se no prompt, na ferramenta e na saída.
//
// Sem import remoto, nem para tipo: a suíte de edge roda `--no-remote`. Banco e IA entram por forma.
import {
  avisoImagensRejeitadas,
  type BlocoImagem,
  type ImagemRejeitada,
  prepararImagens,
} from "./extracao-pedido-imagem-helpers.ts";
import {
  type Descartado,
  documentoLegivel,
  emConflito,
  extrairToolUseUnico,
  MOTIVO_CONFLITO_DE_QUANTIDADE,
  montarRespostaAgente,
  montarRespostaAnalise,
  quantidadeEcoaProduto,
  sanitizarClienteIA,
  sanitizarListaIA,
  type RespostaAgente,
  type RespostaAnalise,
  type TipoDeLista,
  TOOL_AGENTE,
} from "./extracao-pedido-saida-ia.ts";
import { razaoSemCpf } from "./razao-fiscal.ts";
import { rotuloEstoqueCurto, rotuloEstoquePrompt } from "./estoque-desconhecido.ts";
import { escolherContaPorQuantidade } from "./extracao-pedido-escolha-conta.ts";
import {
  chaveDeProduto,
  colapsarMesmoCodigo,
  codigoCanonico,
  codigosDoSku,
  tudoParaSugestao,
  filtrarParaResgate,
  indicePorCodigo,
  MAX_CANDIDATOS_AMBIGUOS,
  normalizarCodigo,
  representantesPorCodigo,
  type Resolucao,
  resolverCandidatos,
  rotuloItem,
  type SugestaoProduto,
  sugestoesDeAmbiguo,
} from "./extracao-pedido-variantes.ts";
import {
  type AcumuladorCache,
  acumularUsoCache,
  type BlocoTextoSistema,
  criarAcumuladorCache,
  MIN_CHARS_BLOCO_ESTAVEL,
  montarBlocoDinamico,
  montarDadosAgente,
  montarMensagemAgente,
  montarSystemBlocks,
  montarSystemBlocksAgente,
  pagaEscritaSemNuncaLer,
  resumirUsoCache,
} from "./extracao-pedido-prompt-sistema.ts";
import {
  carregarCatalogoAtivo,
  carregarPerfis,
  interpretarTranscricao,
  MAX_ITENS_TRANSCRITOS,
  NOME_TOOL_TRANSCRICAO,
  PALAVRAS_GENERICAS_CLIENTE,
  type PerfilMinimo,
  type ProdutoCatalogoMinimo,
  rankearClientes,
  rankearProdutos,
  type ResultadoRanking,
  termos,
  TOOL_TRANSCRICAO,
  type Transcricao,
} from "./extracao-pedido-transcricao.ts";
import type { BancoPostgrest, QueryPostgrest } from "./paginate.ts";
import { MODELO_PADRAO } from "./anthropic.ts";
import { buscarCandidatosPorTexto } from "./extracao-pedido-busca-candidatos.ts";
import { mapearComTeto, TETO_CONCORRENCIA } from "./extracao-pedido-concorrencia.ts";
import {
  classificarInterrupcao,
  correrAteSinal,
  type Interrupcao,
  MENSAGEM_INTERRUPCAO,
  prazoDaChamadaMs,
  sinalDaChamada,
  TETO_ANALISE_MS,
  TETO_TRANSCRICAO_MS,
} from "./extracao-pedido-prazo-ia.ts";

// ─────────────── Contrato ───────────────

export type PoliticaExtracao = "tela" | "agente";

/** A política `agente` ignora `ferramentasDoCliente`, `buscarCliente` e `excluirDosCandidatos`: o cliente vem do telefone. */
export interface EntradaExtracao {
  texto: string;
  /** Até 5 — o corte é do chamador. */
  imagensBase64: string[];
  ferramentasDoCliente: unknown[];
  clienteUserId: string | null;
  buscarCliente: boolean;
  /** Quem vende não é candidato a cliente: o `user_id` de quem está logado. */
  excluirDosCandidatos: string | null;
}

interface ConsultaExtracao<T> extends QueryPostgrest<T> {
  select(colunas: string, opts?: { count?: "exact"; head?: boolean }): ConsultaExtracao<T>;
  or(filtro: string): ConsultaExtracao<T>;
}

/** O cliente `service_role`, por forma (o `SupabaseClient` real entra por cast no chamador). */
export interface ClienteSupabase extends BancoPostgrest {
  from<T>(tabela: string): ConsultaExtracao<T>;
}

/** O pedaço do SDK da Anthropic que o núcleo usa, por forma. */
export interface ClienteAnthropic {
  messages: {
    create(
      parametros: {
        model: string;
        max_tokens: number;
        system: string | BlocoTextoSistema[];
        tools: Array<{ name: string; description: string; input_schema: { type: "object"; properties: object; required: string[] } }>;
        tool_choice: { type: "tool"; name: string; disable_parallel_tool_use: boolean };
        messages: Array<{ role: "user"; content: BlocoConteudo[] }>;
      },
      opcoes: { signal: AbortSignal },
    ): Promise<{ stop_reason: string | null; content: Array<{ type: string; input?: unknown }>; usage?: unknown }>;
  };
}

/** Uma linha do que o cliente já comprou ou mandou afiar. */
export type ItemHistorico =
  | {
    tipo: "produto";
    /** O que faz duas linhas serem o MESMO produto. */
    chave: string;
    /** `null` = a linha existe, mas o produto saiu do cadastro. */
    produto: { descricao: string; codigo: string; account: string } | null;
    quantidade: number;
  }
  | { tipo: "servico"; nome: string };

export interface ClienteOmie {
  codigo_cliente_omie?: number;
  nome_fantasia?: string;
  razao_social?: string;
  cnpj_cpf?: string;
  cidade?: string;
  estado?: string;
}

export interface BuscaClientesOmie {
  clientes: ClienteOmie[];
  /** `null` = alguma consulta não respondeu: "não sei", nunca "nenhum" (vira aviso ao vendedor). */
  consultado: boolean | null;
  falhas: number;
}

/**
 * O chamador pode montar `db`, `anthropic` e `buscarClientesOmie` sob demanda (getter): o núcleo lê cada
 * um UMA vez e só no ponto em que passa a precisar dele. Antecipar a leitura muda a resposta da tela.
 */
export interface DepsExtracao {
  db: ClienteSupabase;
  anthropic: ClienteAnthropic;
  sinal: AbortSignal;
  /** Quando a requisição começou (ms): o orçamento de tempo vale para ela INTEIRA. Ausente = agora. */
  iniciadoEm?: number;
  /** `null` = este chamador não procura cliente no Omie. */
  buscarClientesOmie: ((termos: string[], sinal: AbortSignal) => Promise<BuscaClientesOmie>) | null;
  carregarHistorico: (db: ClienteSupabase, clienteUserId: string) => Promise<ItemHistorico[]>;
}

/**
 * `corpo` é o JSON que a tela recebe naquele ramo, sem reinterpretar; `falha` é para quem não é a tela
 * decidir o motivo. Erro inesperado (leitura do catálogo, IA com status desconhecido) LANÇA.
 */
export interface FalhaExtracao {
  ok: false;
  status: number;
  corpo: unknown;
  falha: "entrada_invalida" | "imagem_rejeitada" | "interrompido" | "anthropic" | "saida_invalida";
}

export type ResultadoExtracao = { ok: true; resposta: RespostaAnalise } | FalhaExtracao;
export type ResultadoExtracaoAgente = { ok: true; resposta: RespostaAgente } | FalhaExtracao;

function falhaDaExtracao(motivo: FalhaExtracao["falha"], status: number, corpo: unknown): FalhaExtracao {
  return { ok: false, status, corpo, falha: motivo };
}

// Hit rate acumulado POR VARIANTE, vivo enquanto o isolate durar. Um request
// isolado não distingue cold miss legítimo (1ª chamada, TTL de 5min vencido) de
// miss permanente — só a repetição distingue, e é justamente o miss permanente
// que este PR existe para evitar. Escopo honesto: "nesta instância", não global.
const acumuladoresCache = new Map<string, AcumuladorCache>();

// Strip diacritics/accents for fuzzy comparison
function stripAccents(str: string): string {
  return str.normalize("NFD").replace(/[\u0300-\u036f]/g, "");
}

// MIRROR-START postgrest-or — manter IDÊNTICO ao bloco de src/lib/postgrest.ts (Deno não importa de src/).
// Sanitiza o termo para o `.or()` do PostgREST: tira vírgula, parênteses, barra, aspas e os curingas
// `% _ *` (o `*` é alias de `%` em like/ilike). `isSearchablePostgrestTerm` é o gate do termo DEGENERADO:
// só-metacaracteres (`***` de negrito do WhatsApp, `%%%`) sanitiza para vazio, e `col.ilike.%%` casaria
// TODA linha — o caller não consulta. A paridade deste bloco × src é vigiada pelo CI
// (edge-money-path-invariants): esta cópia ficou sem o `*` quando o #1051 o pôs só na fonte (B1).
function sanitizeForPostgrestOr(input: string): string {
  return input.replace(/[%_,()\\"*]/g, '');
}
function isSearchablePostgrestTerm(term: string): boolean {
  return sanitizeForPostgrestOr(term) !== '';
}
// MIRROR-END postgrest-or

/** Constrói cláusula .or() segura para múltiplas colunas ILIKE. */
function ilikeOr(term: string, ...cols: string[]): string {
  const safe = sanitizeForPostgrestOr(term);
  return cols.map((c) => `${c}.ilike.%${safe}%`).join(",");
}

interface CustomerCandidate {
  user_id?: string;
  nome?: string;
  nome_fantasia?: string;
  razao_social?: string;
  cnpj_cpf?: string;
  documento?: string;
  cidade?: string;
  estado?: string;
  codigo_cliente?: number | null;
}

interface ProdutoCatalogo {
  id: string;
  codigo: string;
  descricao: string;
  account?: string | null;
  valor_unitario?: number | null;
  estoque?: number | null;
}

interface UserToolRow {
  id: string;
  generated_name?: string | null;
  custom_name?: string | null;
  quantity?: number | null;
  tool_categories?: { name?: string | null } | null;
}

// Sem `unit_price` nos dois tipos abaixo: a IA não precifica (fronteira em
// `montarRespostaAnalise`, extracao-pedido-saida-ia.ts). Tirar do TIPO faz o compilador recusar quem tentar
// voltar a atribuí-lo aqui dentro.
interface AIProduct {
  product_id?: string;
  codigo?: string;
  descricao?: string;
  quantity?: number;
  /** PR 3.1: a quantidade NÃO foi dita pelo vendedor (marca de `sanitizarItemIA`). */
  quantidade_inferida?: boolean;
  account?: string;
  notes?: string;
}

interface AIService {
  userToolId: string;
  omie_codigo_servico: number;
  servico_descricao: string;
  quantity: number;
  notes?: string;
}

interface AISuggestion {
  type: "product" | "service";
  product_id?: string;
  codigo?: string;
  descricao: string;
  quantity?: number;
  quantidade_inferida?: boolean;
  account?: string;
  reason: string;
  userToolId?: string;
  omie_codigo_servico?: number;
  servico_descricao?: string;
  /** Alternativas do MESMO item (#4413 PR 3). Só a edge o escreve: o da IA é apagado. */
  grupo?: string;
  notes?: string;
}

/** Content block da Anthropic: texto ou imagem base64 com media type real. */
type BlocoConteudo = { type: "text"; text: string } | BlocoImagem;

/** Modelo e teto de saída — ver convenção de LLM em edge no CLAUDE.md (o modelo é o do `_shared`). */
const MODELO = MODELO_PADRAO;
const MAX_TOKENS = 8000;
/** Passo 1 do modo só-imagem: só transcrição (até MAX_ITENS_TRANSCRITOS linhas curtas). */
const MAX_TOKENS_TRANSCRICAO = 4000;


/**
 * Erro para o LOG sem a mensagem: classe, código/status e o ponto do `throw` (arquivo:linha do stack).
 * A mensagem fica de fora porque carrega dado pessoal em mais de um caminho — a falha de rede do Deno
 * cita a URL (com o termo de busca = nome de cliente), o `SyntaxError` do JSON cita um trecho do body e
 * as validações de documento citam o documento.
 */
export function erroSemDado(e: unknown): string {
  if (!(e instanceof Error)) return `não-Error (${typeof e})`;
  const extra = e as { code?: unknown; status?: unknown };
  const partes = [e.name];
  if (typeof extra.code === "string" || typeof extra.code === "number") partes.push(`code=${extra.code}`);
  if (typeof extra.status === "number") partes.push(`status=${extra.status}`);
  const onde = (e.stack ?? "").split("\n").map((l) => l.trim()).filter((l) => l.startsWith("at ")).slice(0, 2);
  if (onde.length > 0) partes.push(onde.join(" < "));
  return partes.join(" ");
}

/**
 * Erro da API da Anthropic → resposta ao vendedor. Compartilhado pelos DOIS passos do modo
 * só-imagem (transcrição e análise): o mesmo status tem o mesmo significado nos dois.
 */
function respostaDeErroAnthropic(e: unknown, passo: string, imagensRejeitadas: ImagemRejeitada[]): FalhaExtracao {
  const status = (e as { status?: number })?.status;
  const detalhe = e instanceof Error ? e.message : String(e);
  console.error(`[analyze-unified-order] erro na API da Anthropic (${passo}):`, status, detalhe);

  // O 402 NÃO desapareceu com o gateway: a Anthropic devolve billing_error.
  // Sem tratá-lo, a mesma falha que motivou esta migração voltaria como 500
  // genérico e ninguém saberia que o problema é saldo.
  const porStatus: Record<number, { http: number; msg: string }> = {
    // 400 = requisição inválida (defeito nosso), não recusa — mandar trocar de foto esconderia
    // o bug (ver _shared/anthropic.ts). A recusa do modelo chega como 200 + stop_reason "refusal".
    400: { http: 500, msg: "Falha na requisição à IA — avise a equipe. Monte o pedido manualmente por enquanto." },
    402: { http: 402, msg: "Créditos da IA esgotados — avise a equipe. Monte o pedido manualmente por enquanto." },
    401: { http: 500, msg: "IA mal configurada — avise a equipe." },
    403: { http: 500, msg: "IA mal configurada — avise a equipe." },
    404: { http: 500, msg: "IA mal configurada — avise a equipe." },
    413: { http: 413, msg: "Envio grande demais. Mande menos fotos por vez." },
    429: { http: 429, msg: "Limite de requisições excedido. Tente novamente." },
    500: { http: 503, msg: "IA sobrecarregada no momento. Tente de novo em instantes." },
    503: { http: 503, msg: "IA sobrecarregada no momento. Tente de novo em instantes." },
    529: { http: 503, msg: "IA sobrecarregada no momento. Tente de novo em instantes." },
  };
  const mapeado = status ? porStatus[status] : undefined;
  if (mapeado) {
    return falhaDaExtracao("anthropic", mapeado.http, { error: mapeado.msg, imagens_rejeitadas: imagensRejeitadas });
  }
  throw new Error("Erro ao processar com IA");
}

interface ToolPropertySchema {
  type: string | string[];
  description?: string;
  items?: unknown;
  properties?: Record<string, unknown>;
  required?: string[];
  enum?: string[];
}

/** O histórico como o prompt o lê: os 15 produtos mais pedidos e os serviços já usados. */
function textoDoHistorico(itens: ItemHistorico[]): string {
  const produtos = itens.filter((i) => i.tipo === "produto");
  const servicos = itens.filter((i) => i.tipo === "servico");
  let historico = "";
  if (produtos.length > 0) {
    const productCounts: Record<string, { descricao: string; codigo: string; account: string; totalQty: number; count: number }> = {};
    for (const { chave, produto, quantidade } of produtos) {
      if (!produto) continue;
      if (!productCounts[chave]) productCounts[chave] = { ...produto, totalQty: 0, count: 0 };
      productCounts[chave].totalQty += quantidade;
      productCounts[chave].count += 1;
    }
    const sorted = Object.values(productCounts).sort((a, b) => b.count - a.count).slice(0, 15);
    historico = "\n\nHISTÓRICO DE COMPRAS DO CLIENTE (produtos mais comprados):\n" +
      sorted.map(p => `- ${p.descricao} (${p.codigo}, ${p.account}) — pedido ${p.count}x, total ${p.totalQty} un`).join("\n");
  }
  const serviceTypes = new Set(servicos.map((s) => s.nome));
  if (serviceTypes.size > 0) {
    historico += "\nServiços já utilizados: " + [...serviceTypes].join(", ");
  }
  return historico;
}

export function extrairPedido(entrada: EntradaExtracao, deps: DepsExtracao, politica: "tela"): Promise<ResultadoExtracao>;
export function extrairPedido(entrada: EntradaExtracao, deps: DepsExtracao, politica: "agente"): Promise<ResultadoExtracaoAgente>;
export async function extrairPedido(
  entrada: EntradaExtracao,
  deps: DepsExtracao,
  politica: PoliticaExtracao,
): Promise<ResultadoExtracao | ResultadoExtracaoAgente> {
  const agente = politica === "agente";
  const { texto: text, imagensBase64: allImages, clienteUserId: customerUserId } = entrada;
  // O cliente do agente vem do telefone, nunca da leitura: nem perfis nem Omie são consultados.
  const searchCustomer = agente ? false : entrada.buscarCliente;
  const loggedInUserId = entrada.excluirDosCandidatos ?? "";
  // Relógio e cancelamento da análise (extracao-pedido-prazo-ia.ts): o orçamento vale para a requisição INTEIRA.
  const inicioAnalise = deps.iniciadoEm ?? Date.now();
  const cancelamento = deps.sinal;
  const respostaInterrompida = (motivo: Interrupcao, passo: string): FalhaExtracao => {
    console.warn(`[analyze-unified-order] ${passo} interrompida: ${motivo} (${Date.now() - inicioAnalise}ms)`);
    const m = MENSAGEM_INTERRUPCAO[motivo];
    return falhaDaExtracao("interrompido", m.status, { products: [], services: [], suggestions: [], customer: null, error: m.error });
  };

  if (!text && allImages.length === 0) {
    return falhaDaExtracao("entrada_invalida", 400, { error: "Texto ou imagem é obrigatório" });
  }

  // Lidos só DEPOIS da validação: o handler da tela os monta sob demanda, e entrada vazia responde 400
  // mesmo sem a chave da IA configurada.
  const { anthropic, db } = deps;

  // ─── Modo só-imagem, passo 1: TRANSCREVER a foto (ver extracao-pedido-transcricao.ts) ───
  // Antes, este modo lia 1.000 perfis e 1.000 produtos (de 5.668 e 3.223) e despejava as listas
  // no prompt. Agora a IA transcreve cliente + itens, e o catálogo e os perfis INTEIROS (keyset,
  // fail-closed) são ranqueados aqui por relevância a cada item/cliente transcrito.
  let transcricao: Transcricao | null = null;
  let itensTranscritos = 0; // contados ANTES de o parser descartar os ilegíveis (política `agente`)
  let catalogoRanqueado: ResultadoRanking<ProdutoCatalogoMinimo> | null = null;
  let perfisRanqueados: PerfilMinimo[] = [];
  // Catálogo ativo INTEIRO, lido uma vez por análise nos DOIS modos (só-imagem aqui embaixo; texto
  // no Promise.all das leituras). O resgate de product_id consulta ESTA lista em memória.
  let catalogoCompleto: ProdutoCatalogo[] = [];
  if (allImages.length > 0 && !text) {
    const preparadasP1 = prepararImagens(allImages, 0);
    if (preparadasP1.blocos.length === 0) {
      return falhaDaExtracao("imagem_rejeitada", 400, {
        products: [], services: [], suggestions: [], customer: null,
        imagens_rejeitadas: preparadasP1.rejeitadas,
        error: avisoImagensRejeitadas(preparadasP1.rejeitadas),
      });
    }
    const prazoP1 = prazoDaChamadaMs(inicioAnalise, Date.now(), TETO_TRANSCRICAO_MS);
    if (prazoP1 === 0) return respostaInterrompida("prazo", "transcrição");
    const sinalP1 = sinalDaChamada(cancelamento, prazoP1);
    let respostaP1;
    try {
      // `correrAteSinal`: o SDK espera o Retry-After num sleep que o sinal não corta (revisão do Codex).
      respostaP1 = await correrAteSinal(anthropic.messages.create({
        model: MODELO,
        max_tokens: MAX_TOKENS_TRANSCRICAO,
        system:
          "Você transcreve fotos de pedidos (papel, quadro, print de conversa). Copie o que está ESCRITO — " +
          "não corrija, não complete, não invente item nem código. Uma entrada por linha de item, sem omitir nenhuma.",
        tools: [TOOL_TRANSCRICAO],
        tool_choice: { type: "tool", name: NOME_TOOL_TRANSCRICAO, disable_parallel_tool_use: true },
        messages: [{
          role: "user",
          content: [{ type: "text", text: "Transcreva o cliente e todos os itens destas imagens:" }, ...preparadasP1.blocos],
        }],
      }, { signal: sinalP1 }), sinalP1);
    } catch (e: unknown) {
      const interrupcao = classificarInterrupcao(cancelamento, sinalP1);
      if (interrupcao) return respostaInterrompida(interrupcao, "transcrição");
      return respostaDeErroAnthropic(e, "transcrição", preparadasP1.rejeitadas);
    }
    // Transcrição cortada = lista de itens incompleta com cara de completa (§8 money-path).
    if (respostaP1.stop_reason === "max_tokens") {
      console.error(`[analyze-unified-order] transcrição truncada em ${MAX_TOKENS_TRANSCRICAO} tokens`);
      return falhaDaExtracao("saida_invalida", 422, {
        products: [], services: [], suggestions: [], customer: null,
        error: "Pedido grande demais para ler de uma vez. Divida em duas partes e envie de novo.",
      });
    }
    const extraidoP1 = extrairToolUseUnico(respostaP1.content);
    transcricao = extraidoP1.ok ? interpretarTranscricao(extraidoP1.input) : null;
    if (transcricao === null) {
      console.error("[analyze-unified-order] transcrição ausente ou malformada", extraidoP1.ok ? "" : extraidoP1.motivo);
      return falhaDaExtracao("saida_invalida", 422, {
        products: [], services: [], suggestions: [], customer: null,
        error: "A IA não conseguiu ler o pedido nas imagens. Tente de novo ou digite o pedido.",
      });
    }
    if (agente && extraidoP1.ok) itensTranscritos = (extraidoP1.input as { itens: unknown[] }).itens.length;
    // Acima do teto RECUSA — seguir com os primeiros N seria pedido parcial com cara de completo.
    if (transcricao.itens.length > MAX_ITENS_TRANSCRITOS) {
      return falhaDaExtracao("saida_invalida", 422, {
        products: [], services: [], suggestions: [], customer: null,
        error: `O pedido tem ${transcricao.itens.length} itens (máximo ${MAX_ITENS_TRANSCRITOS} por vez). Divida em partes e envie de novo.`,
      });
    }
    const [catalogo, perfis] = await Promise.all([
      carregarCatalogoAtivo(db),
      searchCustomer ? carregarPerfis(db) : Promise.resolve([] as PerfilMinimo[]),
    ]);
    catalogoCompleto = catalogo;
    catalogoRanqueado = rankearProdutos(transcricao.itens, catalogo);
    perfisRanqueados = rankearClientes(transcricao.cliente, perfis, loggedInUserId);
    console.log(
      `[analyze-unified-order] só-imagem: ${transcricao.itens.length} item(ns) transcrito(s), ` +
        `cliente=${transcricao.cliente ? "sim" : "não"} | catálogo ${catalogo.length} → ` +
        `${catalogoRanqueado.candidatos.length} candidato(s), ${catalogoRanqueado.semCandidato} item(ns) sem candidato | ` +
        `perfis ${perfis.length} → ${perfisRanqueados.length} candidato(s)`,
    );
  }

  // ─── Leituras ANTES do LLM — em PARALELO (PR 3.3) ───
  // Até a v1.16: até ~40 consultas em SÉRIE (perfis e produtos por termo, só nos 5 primeiros
  // termos) e até 3 chamadas ao Omie sem teto de relógio. Agora as leituras independentes correm
  // juntas; as por termo, com teto de concorrência (extracao-pedido-concorrencia.ts); o Omie, sob relógio, com
  // falha legível como "não sei" (clientes-omie.ts). A busca de PRODUTOS não consulta mais o banco
  // por termo: o catálogo inteiro é lido uma vez e ranqueado em memória (extracao-pedido-busca-candidatos.ts).
  const searchText = text || "";
  let customerSection = "";
  const customerCandidates: CustomerCandidate[] = [];
  const buscaCliente = !!searchCustomer && (!!text || allImages.length > 0);

  // Só-imagem: o nome TRANSCRITO (sem os genéricos "ltda", "comércio"…) alimenta a busca no Omie.
  const nameTerms = transcricao !== null
    ? termos(transcricao.cliente ?? "", PALAVRAS_GENERICAS_CLIENTE)
    : searchText
      .split(/[\s,;]+/)
      .map((t: string) => t.trim())
      .filter((t: string) => t.length >= 3);

  // O tipo entra na LEITURA do resultado, não em `.from<T>(…)`: os gates estruturais casam `.from("tabela")`.
  type LinhaServico = { id?: string; omie_codigo_servico: number; descricao: string | null };
  type LinhaPerfil = { user_id: string; name: string | null; document: string | null };
  const buscarPerfisPorTermo = async (term: string): Promise<LinhaPerfil[]> => {
    try {
      const { data: profiles, error } = await db
        .from("profiles")
        .select("user_id, name, document")
        .or(ilikeOr(term, "name"))
        .limit(20);
      // LGPD: o termo é nome de cliente, e a mensagem do PostgREST ecoa o filtro (PGRST100) — só o código.
      if (error) console.error(`[analyze-unified-order] busca de perfil falhou (termo de ${term.length} chars):`, error.code || "sem código");
      return (profiles ?? []) as LinhaPerfil[];
    } catch (e) {
      // A mensagem de falha de rede do Deno traz a URL, e a URL traz o termo: vai só a classe do erro.
      console.error(`[analyze-unified-order] busca de perfil lançou (termo de ${term.length} chars):`, erroSemDado(e));
      return [];
    }
  };

  // Histórico de compras do cliente selecionado: quem lê é o chamador; falha = sem histórico.
  const carregarHistorico = async (): Promise<string> => {
    if (!customerUserId) return "";
    try {
      return textoDoHistorico(await deps.carregarHistorico(db, customerUserId));
    } catch (e) {
      console.error("Error fetching purchase history:", agente ? erroSemDado(e) : e);
      return "";
    }
  };

  // Lida aqui, com ou sem busca de cliente: é onde o handler sempre leu as credenciais do Omie.
  const { buscarClientesOmie } = deps;

  const inicioLeituras = Date.now();
  const [leituraServicos, catalogoDoTexto, perfisPorTermo, buscaOmie, historicoCompras] = await Promise.all([
    db
      .from("omie_servicos")
      .select(agente ? "id, omie_codigo_servico, descricao" : "omie_codigo_servico, descricao")
      .eq("inativo", false),
    // Modo texto: o catálogo ativo INTEIRO (keyset, fail-closed — falha é 500, nunca lista vazia).
    catalogoRanqueado === null ? carregarCatalogoAtivo(db) : Promise.resolve(null),
    // Perfis por termo do TEXTO: TODOS os termos (sem o corte de 5 da v1.16), com teto de
    // concorrência. Termo DEGENERADO fica fora: `***` vira `name.ilike.%%` = 20 perfis arbitrários (B1).
    buscaCliente && transcricao === null
      ? mapearComTeto(nameTerms.filter(isSearchablePostgrestTerm), TETO_CONCORRENCIA, buscarPerfisPorTermo)
      : Promise.resolve([] as LinhaPerfil[][]),
    buscaCliente && buscarClientesOmie !== null
      ? buscarClientesOmie(nameTerms.filter((t: string) => t.length >= 3), cancelamento)
      : Promise.resolve(null),
    carregarHistorico(),
  ]);
  const msLeituras = Date.now() - inicioLeituras;
  // Na tela o vendedor percebe a falta; no agente, serviço pedido viraria "não encontrado" em silêncio.
  const { data: servicos } = leituraServicos;
  if (agente && leituraServicos.error) {
    throw new Error(`leitura de omie_servicos falhou (${(leituraServicos.error as { code?: string }).code || "sem código"})`);
  }

  if (buscaCliente) {
    const candidateIds = new Set<string>();

    // Modo só-imagem: os candidatos vêm do ranking do nome TRANSCRITO contra os perfis inteiros
    // (passo 1, acima). Sem nome na foto → nenhum candidato, e o passo 2 devolve cliente null.
    if (transcricao !== null) {
      for (const p of perfisRanqueados) {
        candidateIds.add(p.user_id);
        customerCandidates.push({
          user_id: p.user_id,
          nome: p.name ?? "",
          nome_fantasia: p.name ?? "",
          documento: p.document ?? undefined,
          // P0-B (item 3): NÃO emitir código cross-conta — o espelho é PARCIAL e o código colide entre
          // contas. A identidade por-conta é derivada na fronteira (edge); handleAICustomerSelect
          // re-resolve por documento/conta. O código aqui era só display e induzia colacor→oben.
          codigo_cliente: null,
        });
      }
    } else {
      // Ordem de entrada preservada (mapearComTeto): os perfis do 1º termo vêm antes, como na série.
      for (const profiles of perfisPorTermo) {
        for (const p of profiles) {
          if (p.user_id === loggedInUserId) continue; // exclude seller
          if (!candidateIds.has(p.user_id)) {
            candidateIds.add(p.user_id);
            customerCandidates.push({
              user_id: p.user_id,
              nome: p.name ?? undefined,
              documento: p.document ?? undefined,
              // P0-B (item 3): NÃO emitir código cross-conta (espelho parcial + colisão). Edge deriva.
              codigo_cliente: null,
            });
          }
        }
      }
    }

    // Omie (nome_fantasia), consultado em paralelo e sob relógio — ver clientes-omie.ts.
    for (const c of buscaOmie?.clientes ?? []) {
      const key = `omie_${c.codigo_cliente_omie}`;
      if (!candidateIds.has(key)) {
        candidateIds.add(key);
        // O candidato vai ao prompt do LLM, aos logs e à resposta ao navegador: o CPF do titular de MEI na
        // razão (e no fantasia, que costuma repeti-la) sai mascarado já aqui (_shared/razao-fiscal.ts, M1).
        customerCandidates.push({
          nome_fantasia: razaoSemCpf(c.nome_fantasia || ""),
          razao_social: razaoSemCpf(c.razao_social || ""),
          cnpj_cpf: c.cnpj_cpf || "",
          cidade: c.cidade || "",
          estado: c.estado || "",
          codigo_cliente: c.codigo_cliente_omie,
        });
      }
    }
    if (buscaOmie?.consultado === null) {
      console.warn(`[analyze-unified-order] busca de cliente no Omie: ${buscaOmie.falhas} consulta(s) sem resposta — candidatos possivelmente incompletos`);
    }

    // Onda D 4b-3: o documento dos candidatos NÃO vai ao LLM (de nenhum candidato — o da carteira também
    // não faz falta): a IA devolve o documento que ESTÁ no pedido, e o casamento com o candidato
    // (`matchedCandidate`, abaixo) roda aqui no servidor. Antes ia o CPF/CNPJ de qualquer cliente Omie
    // com nome parecido, fora da carteira de quem pediu.
    if (customerCandidates.length > 0) {
      customerSection = "\n\nCLIENTES ENCONTRADOS NA BASE (para identificação):\n" +
        customerCandidates.map((c, i) => {
          if (c.nome_fantasia !== undefined) {
            return `- [${i}] NomeFantasia:${c.nome_fantasia} | RazãoSocial:${c.razao_social} | Cidade:${c.cidade || 'N/A'} | Estado:${c.estado || 'N/A'} | CódigoCliente:${c.codigo_cliente}`;
          }
          return `- [${i}] Nome:${c.nome} | CódigoCliente:${c.codigo_cliente || 'N/A'}`;
        }).join("\n");
    }
  }

  const servicosLista = ((servicos || []) as LinhaServico[]).map(s => `- CódigoServiço:${s.omie_codigo_servico} | ${s.descricao}`).join("\n");

  // ─── Candidatos de produto ───
  // Só-imagem: top-K de relevância por item TRANSCRITO (extracao-pedido-transcricao.ts). Texto (com ou sem foto):
  // top-K por termo DITO, sobre o catálogo inteiro (extracao-pedido-busca-candidatos.ts). Em nenhum dos dois o
  // candidato vem de "os N primeiros do catálogo": o corte é no eixo da decisão.
  let prodList: ProdutoCatalogo[];
  if (catalogoRanqueado !== null) {
    prodList = catalogoRanqueado.candidatos;
  } else {
    const catalogoTexto = catalogoDoTexto ?? [];
    catalogoCompleto = catalogoTexto;
    const busca = buscarCandidatosPorTexto(searchText, catalogoTexto);
    prodList = busca.candidatos;
    console.log(
      `[analyze-unified-order] texto: ${busca.ocorrencias} termo(s), ${busca.semCandidato} sem candidato | ` +
        `catálogo ${catalogoCompleto.length} → ${prodList.length} candidato(s)`,
    );
  }

  console.log(
    `[analyze-unified-order] leituras em ${msLeituras}ms | Total products: ${prodList.length}, ` +
      `customer candidates: ${customerCandidates.length}, searchCustomer: ${!!searchCustomer}, ` +
      `omie: ${buscaOmie === null ? "—" : buscaOmie.consultado === null ? "incompleto" : String(buscaOmie.consultado)}`,
  );

  const produtosLista = prodList.map((p) => agente
    // Sem estoque (é a pista que faria o modelo escolher a empresa) e sem empresa padrão.
    ? `- ID:${p.id} | Código:${p.codigo} | ${p.descricao} | Empresa:${p.account ?? "não informada"}`
    :
    // Sem `Preço:` — a IA não precifica. Era a ÚNICA fonte de preço do modelo (a TABELA), e ele
    // a ecoava no `unit_price` do item e na prosa da `message` como se fosse o preço do cliente.
    `- ID:${p.id} | Código:${p.codigo} | ${p.descricao} | Conta:${p.account || 'oben'} | ${rotuloEstoquePrompt(p.estoque)}`
  ).join("\n");

  // Format user tools
  const tools = entrada.ferramentasDoCliente as UserToolRow[];
  const ferramentasLista = tools.length > 0
    ? tools.map((t) => {
        const nome = t.generated_name || t.custom_name || t.tool_categories?.name || "Ferramenta";
        return `- ToolID:${t.id} | Nome:${nome} | Categoria:${t.tool_categories?.name || ''} | Qtd:${t.quantity || 1}`;
      }).join("\n")
    : "Nenhuma ferramenta cadastrada";

  // ─── Prompt: system = regras estáveis; dados = 1º texto da MENSAGEM do usuário ───
  // As REGRAS vêm primeiro (prefixo cacheável) e os DADOS depois — desde a v1.11 fora do
  // system, dentro de <dados_desta_consulta> (scanner Lovable, lote 7). O porquê, as duas
  // variantes de cache e as referências posicionais reescritas estão em extracao-pedido-prompt-sistema.ts.
  // `!!`: na tela o `searchCustomer` chega do corpo como a STRING do termo de busca (o handler já o
  // normaliza). Aqui é cinto e suspensório — os bytes do prefixo cacheado dependem desta variante
  // (pinado em extracao-pedido-prompt-sistema_test.ts).
  const blocosSistema = agente ? montarSystemBlocksAgente() : montarSystemBlocks(!!searchCustomer);
  const blocoEstavel = blocosSistema[0];
  const textoDosDados = agente
    ? montarDadosAgente({ produtosLista, servicosLista, historicoCompras })
    : montarBlocoDinamico(!!searchCustomer, {
      produtosLista,
      ferramentasLista,
      servicosLista,
      historicoCompras,
      customerSection,
    });

  // Piso de erosão: enxugar as regras abaixo do mínimo do modelo faz a API
  // parar de cachear em SILÊNCIO (sem erro, `cache_creation_input_tokens: 0`).
  // Isto é o AVISO; a PROVA é o número medido logo depois da chamada.
  if (blocoEstavel.text.length < MIN_CHARS_BLOCO_ESTAVEL) {
    console.warn(
      `[analyze-unified-order] bloco estável com ${blocoEstavel.text.length} chars (< ${MIN_CHARS_BLOCO_ESTAVEL}) — provavelmente abaixo do mínimo de cache do ${MODELO}`,
    );
  }

  // Concatenação usada SÓ para orçar as imagens: o system e o texto dos dados viajam no
  // MESMO corpo de request, então ambos descontam do orçamento.
  const textoOrcado = [...blocosSistema.map((b) => b.text), textoDosDados].join("\n");

  // O 1º bloco da mensagem é SEMPRE o dos dados; o pedido do vendedor (texto e fotos) vem depois.
  const conteudoUsuario: BlocoConteudo[] = [{ type: "text", text: textoDosDados }];
  let imagensRejeitadas: ImagemRejeitada[] = [];

  if (allImages.length > 0) {
    // Media type vem dos MAGIC BYTES. O gateway antigo sniffava o conteúdo e
    // engolia o rótulo fixo `image/jpeg`; a Anthropic valida o declarado.
    // O system e o bloco de dados (catálogo + candidatos) entram no MESMO corpo de
    // request, então descontam do orçamento antes de acomodar as fotos.
    const bytesTexto = new TextEncoder().encode(textoOrcado).byteLength;
    const preparadas = prepararImagens(allImages, bytesTexto);
    imagensRejeitadas = preparadas.rejeitadas;

    // Nenhuma foto legível e nenhum texto: não há o que analisar. Responder
    // "não identifiquei itens" aqui esconderia o motivo real do vendedor.
    if (preparadas.blocos.length === 0 && !text) {
      return falhaDaExtracao("imagem_rejeitada", 400, {
        products: [], services: [], suggestions: [], customer: null,
        imagens_rejeitadas: imagensRejeitadas,
        error: avisoImagensRejeitadas(imagensRejeitadas),
      });
    }

    conteudoUsuario.push({
      type: "text",
      text: agente ? montarMensagemAgente(text) : text || "Identifique os produtos, ferramentas e cliente nestas imagens e sugira os itens para o pedido:",
    });
    conteudoUsuario.push(...preparadas.blocos);
  } else if (text) {
    conteudoUsuario.push({ type: "text", text: agente ? montarMensagemAgente(text) : text });
  } else {
    // INALCANÇÁVEL, e o ramo existe para o TS ENXERGAR isso — não para tratar um caso real.
    // `allImages` vazio só chega aqui se o guard "texto ou imagem é obrigatório"
    // tiver visto `text` truthy, e `allImages` não é mutado depois dele. Sem o `else if`, `text` é `string | undefined` no push e o bloco
    // mente no tipo — inerte hoje, mas é a mentira que esconde a próxima.
    //
    // Por que `throw` e não um texto padrão: não há valor honesto a inventar aqui. Fabricar um
    // prompt faria o modelo devolver itens que ninguém pediu, e eles viram sugestão de PEDIDO na
    // tela do vendedor (money-path §3: a IA nunca fabrica o número firme). Cair sem push também
    // não serve — `conteudoUsuario` vazio manda um request sem conteúdo ao modelo e o erro chega
    // disfarçado de falha da Anthropic. O 500 do catch geral, com esta mensagem no log, é o
    // desfecho honesto de um invariante quebrado.
    throw new Error(
      "invariante quebrado: sem imagem e sem texto depois do guard de 'texto ou imagem é obrigatório'",
    );
  }

  // Build tool schema
  const toolProperties: Record<string, ToolPropertySchema> = {
    products: {
      type: "array",
      description: "Produtos do catálogo identificados com certeza",
      items: {
        type: "object",
        properties: {
          product_id: { type: "string", description: "ID UUID do produto" },
          codigo: { type: "string", description: "Código do produto" },
          descricao: { type: "string", description: "Descrição do produto" },
          quantity: { type: "number", description: "Quantidade (padrão 1)" },
          quantidade_explicita: { type: "boolean", description: "true SÓ se o vendedor disse ou escreveu a quantidade deste item; false se você assumiu (ex.: não havia número e você usou 1)" },
          account: { type: "string", description: "Conta: oben ou colacor" },
          notes: { type: "string", description: "Observações" },
        },
        required: ["product_id", "quantity", "quantidade_explicita", "account"],
      },
    },
    services: {
      type: "array",
      description: "Serviços de afiação identificados",
      items: {
        type: "object",
        properties: {
          userToolId: { type: "string", description: "ID da ferramenta cadastrada" },
          omie_codigo_servico: { type: "number", description: "Código do serviço Omie" },
          servico_descricao: { type: "string", description: "Descrição do serviço" },
          quantity: { type: "number", description: "Quantidade" },
          quantidade_explicita: { type: "boolean", description: "true SÓ se o vendedor disse ou escreveu a quantidade deste item; false se você assumiu (ex.: não havia número e você usou 1)" },
          notes: { type: "string", description: "Observações (danos, urgência, etc)" },
        },
        required: ["userToolId", "omie_codigo_servico", "servico_descricao", "quantity", "quantidade_explicita"],
      },
    },
    suggestions: {
      type: "array",
      description: "Sugestões de produtos/serviços quando não há correspondência exata ou baseado no histórico",
      items: {
        type: "object",
        properties: {
          type: { type: "string", enum: ["product", "service"], description: "Tipo da sugestão" },
          product_id: { type: "string", description: "ID UUID do produto sugerido (se type=product)" },
          codigo: { type: "string", description: "Código do produto sugerido" },
          descricao: { type: "string", description: "Descrição do item sugerido" },
          quantity: { type: "number", description: "Quantidade sugerida" },
          quantidade_explicita: { type: "boolean", description: "true SÓ se o vendedor disse ou escreveu a quantidade deste item; false se você assumiu (ex.: não havia número e você usou 1)" },
          account: { type: "string", description: "Conta: oben ou colacor" },
          reason: { type: "string", description: "Motivo da sugestão" },
          userToolId: { type: "string", description: "ID da ferramenta (se type=service)" },
          omie_codigo_servico: { type: "number", description: "Código do serviço (se type=service)" },
          servico_descricao: { type: "string", description: "Descrição do serviço (se type=service)" },
        },
        required: ["type", "descricao", "reason"],
      },
    },
    message: { type: "string", description: "Mensagem amigável explicando o que foi identificado" },
  };

  const requiredFields = ["products", "services", "suggestions", "message"];

  if (searchCustomer) {
    toolProperties.customer = {
      type: ["object", "null"],
      description: "Cliente identificado no pedido. null se nenhum cliente foi mencionado.",
      properties: {
        nome_fantasia: { type: "string", description: "Nome fantasia do cliente" },
        razao_social: { type: "string", description: "Razão social do cliente" },
        cnpj_cpf: { type: "string", description: "CNPJ ou CPF do cliente" },
        cidade: { type: "string", description: "Cidade do cliente" },
        codigo_cliente: { type: "number", description: "Código do cliente no Omie (use 0 se não disponível)" },
        user_id: { type: "string", description: "user_id do cliente no sistema (se disponível na lista de candidatos)" },
        confidence: { type: "string", enum: ["high", "medium", "low"], description: "Nível de confiança na identificação" },
      },
      required: ["nome_fantasia", "confidence"],
    };
    requiredFields.push("customer");
  }

  const prazoAnalise = prazoDaChamadaMs(inicioAnalise, Date.now(), TETO_ANALISE_MS);
  if (prazoAnalise === 0) return respostaInterrompida("prazo", "análise");
  const sinalAnalise = sinalDaChamada(cancelamento, prazoAnalise);
  let resposta;
  try {
    resposta = await correrAteSinal(anthropic.messages.create({
      model: MODELO,
      max_tokens: MAX_TOKENS,
      // Prompt caching por PREFIXO: o único bloco do system (regras estáveis) leva o
      // `cache_control: ephemeral`; os dados (catálogo, serviços, histórico, candidatos)
      // vão na mensagem, depois do prefixo, porque mudam a cada request. Como a ordem de
      // renderização é `tools` → `system` → `messages`, o `input_schema` da
      // tool entra no MESMO prefixo cacheado, de graça.
      system: blocosSistema,
      tools: [
        agente ? TOOL_AGENTE : {
          name: "identify_order_items",
          description: "Retorna produtos, serviços e cliente identificados no pedido",
          input_schema: {
            type: "object" as const,
            properties: toolProperties,
            required: requiredFields,
          },
        },
      ],
      // `type:"tool"` sozinho NÃO desliga chamada paralela: o modelo poderia
      // emitir um bloco por grupo de itens e o consumo pegaria só o primeiro,
      // entregando pedido PARCIAL com cara de completo.
      //
      // DESVIO CONSCIENTE da convenção "tool-use não forçado" (avaliado no PR 3.3, mantido): aqui a
      // ferramenta É a resposta — não há caminho em que o modelo deva responder em prosa —, e o
      // `auto` abriria o desfecho "texto sem tool", que cai em "Não consegui identificar itens":
      // a análise falharia em silêncio, com cara de pedido vazio. Forçar não custa cache (o
      // `tool_choice` não muda entre requests). O mesmo vale para a transcrição do passo 1.
      tool_choice: {
        type: "tool",
        name: "identify_order_items",
        disable_parallel_tool_use: true,
      },
      messages: [{ role: "user", content: conteudoUsuario }],
    }, { signal: sinalAnalise }), sinalAnalise);
  } catch (e: unknown) {
    const interrupcao = classificarInterrupcao(cancelamento, sinalAnalise);
    if (interrupcao) return respostaInterrompida(interrupcao, "análise");
    return respostaDeErroAnthropic(e, "análise", imagensRejeitadas);
  }

  // PROVA do cache, não suposição (foi a crítica do Codex no #1608): sem estes
  // contadores não dá para saber se o `cache_control` pegou — hit rate se mede,
  // não se acredita. Campo que a API não mandou sai como "—" e NÃO conta como
  // zero (ausente ≠ zero).
  const variante = agente ? "agente" : searchCustomer ? "com-cliente" : "sem-cliente";
  const usoCache = resumirUsoCache(resposta.usage);
  const acc = acumularUsoCache(
    acumuladoresCache.get(variante) ?? criarAcumuladorCache(),
    usoCache,
  );
  acumuladoresCache.set(variante, acc);

  const numero = (n: number | null) => (n === null ? "—" : String(n));
  console.log(
    `[analyze-unified-order] cache variante=${variante} estado=${usoCache.estado} ` +
      `escrita=${numero(usoCache.escrita)} leitura=${numero(usoCache.leitura)} ` +
      `entrada=${numero(usoCache.entrada)} estavel_chars=${blocoEstavel.text.length} | ` +
      `nesta instância: ${acc.chamadas} chamada(s) · ${acc.leitura} leitura · ` +
      `${acc.escrita} escrita · ${acc.inativo} inativo · ${acc.desconhecido} desconhecido`,
  );

  // Dois alertas DIFERENTES, porque são falhas diferentes.
  if (usoCache.estado === "inativo") {
    console.warn(
      `[analyze-unified-order] cache INATIVO: escrita=0 E leitura=0 com cache_control ativo — ` +
        `prefixo abaixo do mínimo de 1024 tokens do ${MODELO}`,
    );
  }
  // Este é o desastre do #1608 de volta: paga 1,25× de escrita toda chamada e
  // nunca colhe o 0,1× de leitura. Só a REPETIÇÃO distingue isto de cold miss.
  if (pagaEscritaSemNuncaLer(acc)) {
    console.warn(
      `[analyze-unified-order] cache NUNCA LIDO: ${acc.escrita} escrita(s) e 0 leitura na variante ` +
        `${variante} desta instância — o prefixo está mudando entre requests (algo variável ` +
        `vazou para o bloco estável ou para \`tools\`)`,
    );
  }

  // §8 money-path: teto que trunca fabrica completude. Uma lista cortada no
  // meio chega ao vendedor com cara de lista inteira e vira pedido incompleto.
  if (resposta.stop_reason === "max_tokens") {
    console.error(`[analyze-unified-order] resposta truncada em ${MAX_TOKENS} tokens`);
    return falhaDaExtracao("saida_invalida", 422, {
      products: [], services: [], suggestions: [], customer: null,
      error: "Pedido grande demais para analisar de uma vez — a resposta foi cortada. Divida em duas partes e envie de novo.",
    });
  }

  const extraido = extrairToolUseUnico(resposta.content);

  if (!extraido.ok) {
    if (extraido.motivo === "multiplo") {
      // Análise partida em vários blocos: não dá para provar que veio inteira,
      // e consumir só o primeiro entregaria pedido parcial como se completo.
      console.error(
        `[analyze-unified-order] ${extraido.quantidade} blocos tool_use (esperado 1)`,
      );
      return falhaDaExtracao("saida_invalida", 422, {
        products: [], services: [], suggestions: [], customer: null,
        imagens_rejeitadas: imagensRejeitadas,
        error:
          "A IA devolveu a análise em partes e não dá para garantir que veio inteira. Tente de novo ou divida o pedido.",
      });
    }

    const avisoSemTool = avisoImagensRejeitadas(imagensRejeitadas);
    const baseSemTool =
      "Não consegui identificar itens. Seja mais específico ou selecione manualmente.";
    // Status 200 de propósito: a tela mostra a `message` como resposta, não como erro.
    return falhaDaExtracao("saida_invalida", 200, {
      products: [], services: [], suggestions: [], customer: null,
      imagens_rejeitadas: imagensRejeitadas,
      message: avisoSemTool ? `${baseSemTool} ⚠️ ${avisoSemTool}` : baseSemTool,
    });
  }

  // O agente sai aqui: nada do que segue (resgate, troca de conta por estoque, quantidade 1, cliente) é dele.
  if (agente) {
    const respostaAgente = montarRespostaAgente(extraido.input, {
      mostrados: prodList,
      catalogo: catalogoCompleto,
      servicos: (servicos ?? []) as LinhaServico[],
      leituraParcial: imagensRejeitadas.length > 0,
      texto: text,
      itensTranscritos,
    });
    return { ok: true, resposta: respostaAgente };
  }

  // Forced tool-use garante que a ferramenta foi USADA — não que os tipos do
  // input_schema foram respeitados (isso só com `strict:true`). Esta é a
  // fronteira onde preço-string e quantidade-string param, antes de chegarem
  // ao carrinho: `"12.50" > 0` é true por coerção e explodiria no checkout;
  // `1 + "2"` viraria a quantidade "12".
  const bruto = extraido.input;
  // eslint-disable-next-line @typescript-eslint/no-explicit-any -- saída de LLM consumida de forma dinâmica em ~20 pontos a jusante (resgate por fuzzy match, casamento de cliente); os campos money-path já foram travados por sanitizarListaIA acima
  const result: any = bruto && typeof bruto === "object" && !Array.isArray(bruto)
    ? { ...bruto }
    : {};
  // PR 3.1: o que sai das listas sai com o MOTIVO (`descartados`), não some em silêncio.
  const descartados: Descartado[] = [];
  // Itens que a IA declarou com quantidade recusada ("não mandar thinner"): o MESMO item em outra linha,
  // de QUALQUER lista, também sai — antes só a sugestão saía, e a linha repetida em `products` voltava
  // com o default 1 (Codex r5 do PR).
  // O filtro roda no FIM, com o id resolvido (Codex r6 do PR).
  const conflitos = new Set<string>();
  result.products = sanitizarListaIA(result.products, descartados, conflitos, "produto");
  result.services = sanitizarListaIA(result.services, descartados, conflitos, "servico");
  result.suggestions = sanitizarListaIA(result.suggestions, descartados, conflitos, "sugestao");
  result.customer = sanitizarClienteIA(result.customer);
  // O `grupo` é da edge (alternativas de UM item): o que a IA escrever ali não agrupa nada.
  for (const s of result.suggestions as Array<Record<string, unknown>>) delete s.grupo;

  // ─── Resgate de product_id inválido (#4413 PR 3: só por CÓDIGO EXATO) ───
  // Até a v1.19 o resgate casava `codigo:"DR"` com THINNER DR.4403LT por substring, e um número
  // solto ("4403") + a pista de embalagem resolvia sozinho. Agora: o código que a IA leu, igual (forma
  // canônica, token INTEIRO) a um código do SKU (`codigosDoSku`), resgata — um produto só. O número
  // solto só OFERECE candidatos: viram sugestão, e o vendedor escolhe. Nunca adivinhar.
  const validProductIds = new Set(prodList.map((p) => p.id));
  // Catálogo que as etapas seguintes consultam: o da consulta + o que o resgate trouxe do banco.
  const catalogoConhecido = new Map<string, ProdutoCatalogo>(prodList.map((p) => [p.id, p]));
  const aiProducts: AIProduct[] = result.products || [];
  let validProducts: AIProduct[] = [];
  const sugestoesHonestas: SugestaoProduto[] = [];
  let itensAmbiguos = 0;
  result.suggestions = result.suggestions || [];
  // Grupo de sugestões = as alternativas de UM item. O front agrupa por ele (não pelo `reason`).
  let contadorGrupo = 0;
  const novoGrupo = () => `g${++contadorGrupo}`;
  const catalogoTodo = new Map<string, ProdutoCatalogo>();
  for (const p of [...prodList, ...catalogoCompleto]) catalogoTodo.set(p.id, p);
  const porCodigoExato = indicePorCodigo(catalogoTodo.values());
  // O que as etapas seguintes conhecem é o catálogo INTEIRO: um `set` por etapa (resgate, candidatos,
  // família) era fácil de esquecer e o colapso tratava o item como "solto".
  for (const [id, p] of catalogoTodo) catalogoConhecido.set(id, p);

  for (const ap of aiProducts) {
    if (validProductIds.has(ap.product_id ?? '')) {
      validProducts.push(ap);
      continue;
    }
    // LGPD: a descrição é texto livre do pedido (devolvido pela IA) — no log fica só o código.
    console.log(`[analyze-unified-order] Product ID not valid: ${ap.product_id}, trying rescue by codigo="${ap.codigo}"`);

    // 1. Código EXATO (igualdade, nunca substring). Se ele não está no pedido do VENDEDOR, quem barra é
    //    `exigirCodigoExato`, adiante: o resgatado vira sugestão como qualquer item sem código exato.
    const apCodigo = codigoCanonico(ap.codigo);
    const exatos = apCodigo ? porCodigoExato.get(apCodigo) ?? [] : [];
    let desfecho: Resolucao<ProdutoCatalogo> = exatos.length === 0
      ? { tipo: "nenhum" }
      : resolverCandidatos(exatos, ap.quantity);

    if (desfecho.tipo === "unico") {
      const match = desfecho.produto;
      console.log(`[analyze-unified-order] Rescued (código exato): ${ap.codigo} → ${match.descricao} (${match.id})`);
      // O texto da IA fica: é o que distingue duas linhas no colapso ("etiqueta azul" — Codex r4 e r6).
      // O cartão mostra o produto do catálogo (`tudoParaSugestao`).
      validProducts.push({ ...ap, product_id: match.id, account: match.account ?? undefined });
      continue;
    }

    // 2. Sem código exato: o NÚMERO (3+ dígitos, inteiro — "120" não casa "1200") de código e
    //    descrição só oferece candidatos. Prefixo da linha estreita (brando). Nenhum entra sozinho.
    if (desfecho.tipo === "nenhum") {
      const numeros = new Set<string>();
      for (const src of [ap.codigo, ap.descricao]) {
        if (typeof src !== "string") continue;
        for (const n of src.match(/\d{3,}/g) ?? []) numeros.add(n);
      }
      const prefixo = typeof ap.codigo === "string" ? ap.codigo.match(/^([A-Za-z]{2,3})/)?.[1] ?? null : null;
      for (const nc of numeros) {
        const reNum = new RegExp(`(?<!\\d)${nc}(?!\\d)`);
        const comNumero = [...catalogoTodo.values()].filter((p) => reNum.test(p.descricao ?? ""));
        if (comNumero.length === 0) continue;
        const oferta = representantesPorCodigo(filtrarParaResgate(comNumero, prefixo), ap.quantity);
        if (oferta.length > 0) {
          desfecho = { tipo: "ambiguo", candidatos: oferta };
          break;
        }
      }
    }

    if (desfecho.tipo === "ambiguo") {
      itensAmbiguos += 1;
      console.log(`[analyze-unified-order] Rescue sem código exato para ${ap.codigo}: ${desfecho.candidatos.length} candidato(s) — fica para o vendedor`);
      const n = desfecho.candidatos.length;
      const corte = n > MAX_CANDIDATOS_AMBIGUOS
        ? ` (${MAX_CANDIDATOS_AMBIGUOS} de ${n}: se o certo não está aqui, busque pelo código)`
        : "";
      sugestoesHonestas.push(...sugestoesDeAmbiguo(
        ap,
        desfecho.candidatos,
        n === 1
          ? `"${rotuloItem(ap)}" veio sem o código exato do produto — confira se é este`
          : `"${rotuloItem(ap)}" casa com ${n} produtos e o pedido não traz o código exato — escolha o certo${corte}`,
        novoGrupo(),
      ));
    } else {
      // 3. Sem candidato: vira sugestão sem product_id, com o motivo.
      console.log(`[analyze-unified-order] Could not rescue product (codigo="${ap.codigo}"), moving to suggestions`);
      result.suggestions.push({
        type: 'product',
        product_id: '',
        codigo: ap.codigo || '',
        descricao: ap.descricao || 'Produto não identificado',
        quantity: ap.quantity || 1,
        quantidade_inferida: ap.quantidade_inferida !== false,
        account: ap.account || 'oben',
        reason: `Produto "${ap.descricao || ap.codigo}" mencionado mas não encontrado no catálogo`,
        // A observação do vendedor ("etiqueta azul") não pode sumir antes da escolha manual (Codex r2).
        ...(typeof ap.notes === 'string' && ap.notes !== '' ? { notes: ap.notes } : {}),
        grupo: novoGrupo(),
      });
    }
  }

  // ─── Uma variante por item (PR 3.1): só a DUPLICATA exata vira um item (`colapsarMesmoCodigo`) ───
  validProducts = colapsarMesmoCodigo(validProducts, catalogoConhecido);

  // ─── Conta (oben × colacor) por estoque E quantidade pedida ───
  // Regra em `escolherContaPorQuantidade` (extracao-pedido-escolha-conta.ts): cobre o pedido (menor saldo) > cobre
  // em parte (maior saldo) > desconhecido > zero real. Estoque desconhecido não é zero.
  const optimizedProducts: AIProduct[] = [];
  for (const vp of validProducts) {
    const prod = catalogoConhecido.get(vp.product_id ?? '');
    if (!prod) { optimizedProducts.push(vp); continue; }

    const baseCode = prod.codigo;
    const otherAccount = prod.account === 'oben' ? 'colacor' : 'oben';
    // O par da outra empresa vem do catálogo INTEIRO (PR 3.3): procurá-lo só entre os candidatos
    // do prompt fazia a escolha de conta depender de o par ter sobrevivido ao corte.
    // Par = MESMO produto (código E descrição — `chaveDeProduto`): o código colide entre as contas
    // com produtos diferentes, e trocar por ele trocava o PRODUTO (P0 da revisão do PR 3.3).
    const chave = chaveDeProduto(prod);
    const ehPar = (p: ProdutoCatalogo) =>
      p.codigo === baseCode && p.account === otherAccount && chave !== "" && chaveDeProduto(p) === chave;
    const equivalent = catalogoCompleto.find(ehPar) ?? prodList.find(ehPar);
    if (equivalent) catalogoConhecido.set(equivalent.id, equivalent);

    if (equivalent && escolherContaPorQuantidade(prod.estoque, equivalent.estoque, vp.quantity) === "outra") {
      const currentStock = rotuloEstoqueCurto(prod.estoque);
      const otherStock = rotuloEstoqueCurto(equivalent.estoque);
      console.log(`[analyze-unified-order] Switching ${baseCode} from ${prod.account}(est:${currentStock}) to ${otherAccount}(est:${otherStock})`);
      optimizedProducts.push({
        ...vp,
        product_id: equivalent.id,
        account: otherAccount,
        notes: (vp.notes || '') + ` (Origem otimizada: ${otherAccount}, est: ${otherStock})`,
      });
    } else {
      optimizedProducts.push({ ...vp, account: prod.account ?? vp.account });
    }
  }
  validProducts = optimizedProducts;
  result.suggestions.push(...sugestoesHonestas);

  // Validate tool IDs
  const validToolIds = new Set(tools.map((t) => t.id));
  let validServices = ((result.services || []) as AIService[]).filter((s) => {
    if (validToolIds.has(s.userToolId)) return true;
    descartados.push({
      descricao: s.servico_descricao || 'Serviço de afiação',
      motivo: 'a ferramenta não está no cadastro deste cliente',
    });
    return false;
  });

  // Sem deduplicação contra os produtos (Codex r3 do PR 3): a sugestão com o mesmo id, quantidade e
  // observação pode ser OUTRA linha do pedido ("mais 2 de catalisador"). Duplicata custa um clique;
  // linha apagada some em silêncio.
  let validSuggestions = ((result.suggestions || []) as AISuggestion[]).filter((s) => {
    if (s.type === 'product') {
      if (s.product_id && s.product_id !== '') {
        const doCatalogo = catalogoConhecido.get(s.product_id);
        if (doCatalogo) {
          // A conta é a do PRODUTO, não a que a IA declarou (revisão do Codex, P0): sem `account`,
          // o cartão mostrava "Oben" e o item nascia na Colacor.
          if (doCatalogo.account) s.account = doCatalogo.account;
          return true;
        }
        descartados.push({ descricao: s.descricao || s.codigo || 'Sugestão', motivo: 'a IA citou um produto que não existe no catálogo' });
        return false;
      }
      return true;
    }
    if (s.type === 'service') {
      // Sugestão de serviço sem ferramenta não tem o que adicionar (o botão ficava sem efeito — Codex
      // r2 do PR): sai com motivo, como a de ferramenta fora do cadastro.
      // Sem `omie_codigo_servico` o "Adicionar" também não tem o que fazer (Codex r4 do PR).
      if (s.userToolId && validToolIds.has(s.userToolId) && s.omie_codigo_servico) return true;
      // O motivo diz o que FALTOU: ferramenta cadastrada sem código de serviço não é problema de
      // cadastro (Codex r5 do PR).
      const motivo = s.userToolId && validToolIds.has(s.userToolId)
        ? 'a IA não disse qual serviço fazer nesta ferramenta — escolha o serviço à mão'
        : 'a ferramenta não está no cadastro deste cliente';
      descartados.push({ descricao: s.servico_descricao || s.descricao || 'Serviço', motivo });
      return false;
    }
    // Tipo desconhecido (ou nulo) não tem botão que funcione: sai com motivo (Codex r3 do PR).
    descartados.push({ descricao: s.descricao || s.servico_descricao || 'Sugestão', motivo: 'a IA devolveu uma sugestão sem tipo válido' });
    return false;
  });

  // ─── Quantidade recusada bloqueia o MESMO item em toda lista (#4413 P0-7, Codex r4–r6 do PR) ───
  // "Não mandar thinner" numa linha e o thinner repetido em outra (sem quantidade = default 1) não
  // pode virar unidade no carrinho. Confere-se aqui, com o id FINAL (depois do resgate e da troca de
  // conta): o id provisório (`PRD00326`) só vira o SKU no resgate. Mesmo produto = mesmo id, código
  // lido igual ao código do SKU, ou o par da outra conta (`chaveDeProduto`, a regra da troca de conta).
  // O SKU recusado (quantidade 0) também não volta como IRMÃO de outra linha (Codex r4 do PR 3).
  let skuRecusado: (p: ProdutoCatalogo) => boolean = () => false;
  if (conflitos.size > 0) {
    const porId = new Map<string, ProdutoCatalogo>();
    for (const p of [...prodList, ...catalogoCompleto]) porId.set(p.id, p);
    const codigosRecusados = new Set<string>();
    const chavesRecusadas = new Set<string>();
    const recusadosCanon = new Set<string>();
    for (const k of conflitos) {
      if (k.startsWith("codigo:")) {
        codigosRecusados.add(normalizarCodigo(k.slice("codigo:".length)));
        recusadosCanon.add(codigoCanonico(k.slice("codigo:".length)));
      }
      const prod = k.startsWith("produto:") ? porId.get(k.slice("produto:".length)) : undefined;
      // A IA às vezes põe o CÓDIGO Omie no lugar do id ("PRD00326" — Codex r5): vale como código recusado.
      if (k.startsWith("produto:") && !prod) {
        // ...ou o da DESCRIÇÃO ("DR.4403LT" — Codex r6): os dois estão em `codigosDoSku`.
        recusadosCanon.add(codigoCanonico(k.slice("produto:".length)));
      }
      const chave = prod ? chaveDeProduto(prod) : "";
      if (chave) chavesRecusadas.add(chave);
    }
    codigosRecusados.delete("");
    recusadosCanon.delete("");
    skuRecusado = (prod: ProdutoCatalogo) => {
      // O código que a IA LEU na linha recusada, igual ao do SKU final: na dúvida, o vendedor confirma.
      if (codigosRecusados.has(normalizarCodigo(prod.codigo))) return true;
      // E qualquer código do SKU ("Não mandar DR.4403LT" e o SKU é PRD00901 — Codex r3 do PR 3).
      for (const c of codigosDoSku(prod)) if (recusadosCanon.has(c)) return true;
      const chave = chaveDeProduto(prod);
      return chave !== "" && chavesRecusadas.has(chave);
    };
    const recusado = (item: Record<string, unknown>, tipo: TipoDeLista) => {
      if (emConflito(item, conflitos, tipo)) return true;
      if (tipo === "servico" || (tipo === "sugestao" && item.type === "service")) return false;
      const prod = typeof item.product_id === "string" ? porId.get(item.product_id) : undefined;
      return prod ? skuRecusado(prod) : false;
    };
    const tirarConflitos = <T,>(lista: T[], tipo: TipoDeLista): T[] => lista.filter((cru) => {
      const item = cru as unknown as Record<string, unknown>;
      if (!recusado(item, tipo)) return true;
      const nome = [item.descricao, item.servico_descricao, item.codigo].find((v) => typeof v === "string" && v.trim());
      descartados.push({ descricao: (nome as string | undefined) ?? "Item sem descrição", motivo: MOTIVO_CONFLITO_DE_QUANTIDADE });
      return false;
    });
    validProducts = tirarConflitos(validProducts, "produto");
    validServices = tirarConflitos(validServices, "servico");
    validSuggestions = tirarConflitos(validSuggestions, "sugestao");
  }

  // ─── #4413 PR 3 (decisão 12-03): NENHUM produto entra direto — todo produto vira sugestão ───
  // Depois da conta e da recusa: o id e a conta já são os finais. Cada linha no seu grupo, com irmãos.
  if (validProducts.length > 0) {
    itensAmbiguos += validProducts.length;
    validSuggestions.push(...tudoParaSugestao(validProducts, [...catalogoTodo.values()], catalogoConhecido, novoGrupo, skuRecusado) as AISuggestion[]);
    validProducts = [];
  }

  // Toda sugestão sai com grupo: a da IA (sem grupo) é um item sozinho.
  for (const s of validSuggestions) if (typeof s.grupo !== "string" || s.grupo === "") s.grupo = novoGrupo();

  // ─── #4413 P0-3: quantidade igual a um número do produto ESCOLHIDO fica "conferir" ───
  // Com o id FINAL (depois do resgate, do colapso e da troca de conta). Só acrescenta o selo.
  const produtoFinal = (id: unknown) => (typeof id === "string" ? catalogoConhecido.get(id) : undefined);
  for (const s of validSuggestions) {
    if (s.type === "product" && quantidadeEcoaProduto(s.quantity, produtoFinal(s.product_id))) s.quantidade_inferida = true;
  }

  // Validate customer - MUST exist in our candidate list
  let validCustomer = null;
  // #4413: a IA leu um documento que não dá para ler sem adivinhar — nenhum cliente sai, e a mensagem diz.
  let documentoIlegivel = false;
  if (searchCustomer && result.customer) {
    console.log(`[analyze-unified-order] AI returned customer: ${result.customer.nome_fantasia ? "com nome" : "sem nome"}, candidates: ${customerCandidates.length}`);
    
    // Helper: check if two names share significant words
    // IMPORTANT: ignore common business suffixes that would cause false positives
    const STOP_WORDS = new Set(['ltda', 'eireli', 'epp', 'mei', 'sa', 'ss', 'me', 'comercio', 'industria', 'servicos', 'com', 'ind', 'serv', 'dos', 'das', 'para', 'que', 'the', 'and']);
    const shareWords = (name1: string, name2: string): boolean => {
      const w1 = stripAccents(name1.toLowerCase()).split(/\s+/).filter((w: string) => w.length >= 3 && !STOP_WORDS.has(w));
      const w2 = stripAccents(name2.toLowerCase()).split(/\s+/).filter((w: string) => w.length >= 3 && !STOP_WORDS.has(w));
      if (w1.length === 0 || w2.length === 0) return false;
      // Check direct word inclusion — require at least one SIGNIFICANT word match
      let significantMatches = 0;
      for (const w of w1) {
        if (w.length >= 4 && w2.some((w2w: string) => w2w.includes(w) || w.includes(w2w))) significantMatches++;
      }
      if (significantMatches >= 1) return true;
      // Edit distance for typos (Lorham→Lohan) — only for significant words (length >= 4)
      for (const a of w1) {
        if (a.length < 4) continue;
        for (const b of w2) {
          if (b.length < 4) continue;
          if (Math.abs(a.length - b.length) > 2) continue;
          let diffs = 0;
          const maxLen = Math.max(a.length, b.length);
          for (let i = 0; i < maxLen; i++) {
            if ((a[i] || '') !== (b[i] || '')) diffs++;
          }
          if (diffs <= 2) return true;
        }
      }
      return false;
    };

    // Check if this customer actually exists in our candidates
    // IMPORTANT: Do NOT trust AI's user_id — only match by name, document, or codigo_cliente
    // Identificador EXATO (código Omie ou documento) em TODOS os candidatos ANTES do nome fuzzy
    // (revisão do Codex, P0): num só `.find()`, "Lohan Móveis" antes na lista casava pela palavra
    // "Lohan" e vencia o documento exato de "Lohan Madeiras" — o user_id de A saía com a cidade de B.
    const casaPorCodigo = (c: (typeof customerCandidates)[number]) =>
      !!(c.codigo_cliente && result.customer.codigo_cliente && c.codigo_cliente === result.customer.codigo_cliente);
    const casaPorIdentificador = (c: (typeof customerCandidates)[number]) => {
      // O candidato do Omie traz `cnpj_cpf`; o perfil local, `documento` (revisão do Codex, r2).
      const docCandidato = c.documento || c.cnpj_cpf;
      if (docCandidato && result.customer.cnpj_cpf) {
        const cDoc = documentoLegivel(docCandidato);
        const rDoc = documentoLegivel(result.customer.cnpj_cpf);
        if (cDoc && rDoc && cDoc === rDoc) return true;
      }
      return false;
    };
    // Entre os exatos, o que tem vínculo LOCAL (user_id) vence o cadastro só-Omie do MESMO cliente;
    // sem nenhum, o perfil local de mesmo documento do exato (Codex, r2).
    // O DOCUMENTO vence o código Omie (r3): código de Móveis com o CNPJ de Madeiras é Madeiras —
    // e o conflito derruba a confiança.
    const porDocumento = customerCandidates.filter(casaPorIdentificador);
    const porCodigo = customerCandidates.filter(casaPorCodigo);
    const exatos = porDocumento.length > 0 ? porDocumento : porCodigo;
    const conflitoDeIdentificador = porDocumento.length > 0 && porCodigo.length > 0 &&
      !porCodigo.some((c) => porDocumento.includes(c));
    // O código casa um cliente cujo documento DIFERE do que a IA leu, e o documento lido não está na
    // lista (r4): não há identificador em que confiar — nenhum cliente sai, nem pelo nome.
    // #4413 (P0-6): gramática ESTRITA (`documentoLegivel`) — o rótulo sai, o CNPJ alfanumérico fica.
    const docDaIA = documentoLegivel(result.customer.cnpj_cpf) ?? "";
    // A IA leu ALGO como documento e não dá para ler sem adivinhar: não há identificador confiável, e o
    // nome não decide sozinho (precisão > recall — o vendedor escolhe o cliente).
    // Sem nenhum dígito ("N/A", que o cupom imprime) não é documento lido: é ausência (Codex r2 do PR).
    documentoIlegivel = result.customer.documento_ilegivel === true ||
      (/\p{Nd}/u.test(String(result.customer.cnpj_cpf ?? "")) && !docDaIA);
    const codigoContraDocumento = porDocumento.length === 0 && !!docDaIA && porCodigo.some((c) => {
      const d = c.documento || c.cnpj_cpf;
      return !!d && documentoLegivel(d) !== docDaIA;
    });
    const docDoExato = exatos[0] ? (documentoLegivel(exatos[0].documento || exatos[0].cnpj_cpf) ?? "") : "";
    // Vínculos LOCAIS do mesmo cliente exato: mais de um user_id é ambíguo, nenhum vence (r5).
    const vinculos = new Set([
      ...exatos.filter((c) => c.user_id).map((c) => c.user_id as string),
      ...(docDoExato
        ? customerCandidates.filter((c) => c.user_id && documentoLegivel(c.documento || c.cnpj_cpf) === docDoExato).map((c) => c.user_id as string)
        : []),
    ]);
    const vinculoAmbiguo = vinculos.size > 1;
    const exato = exatos.find((c) => c.user_id) ??
      (docDoExato ? customerCandidates.find((c) => c.user_id && documentoLegivel(c.documento || c.cnpj_cpf) === docDoExato) : undefined) ??
      exatos[0];
    // Documento CONHECIDO e diferente do que a IA leu: o candidato não é este cliente, por mais parecido
    // que seja o nome (r5 — "Lohan Móveis" saía para o CNPJ de Madeiras com confiança alta).
    const docConflita = (c: (typeof customerCandidates)[number]) => {
      const d = c.documento || c.cnpj_cpf;
      return !!docDaIA && !!d && documentoLegivel(d) !== docDaIA;
    };
    const semIdentidadeConfiavel = codigoContraDocumento || vinculoAmbiguo || documentoIlegivel;
    const matchedCandidate = semIdentidadeConfiavel ? undefined : exato ?? customerCandidates.find((c) => {
      if (docConflita(c)) return false;
      // DO NOT match by user_id — AI often returns wrong user_id from the candidate list index
      // Match by name (fuzzy)
      const cName = stripAccents((c.nome_fantasia || c.nome || '').toLowerCase().trim());
      const rName = stripAccents((result.customer.nome_fantasia || '').toLowerCase().trim());
      if (cName && rName && cName.length > 2 && rName.length > 2) {
        if (cName.includes(rName) || rName.includes(cName)) return true;
        if (shareWords(cName, rName)) return true;
      }
      return false;
    });

    if (matchedCandidate) {
      console.log(`[analyze-unified-order] Customer matched (user_id: ${matchedCandidate.user_id}, codigo_cliente: ${matchedCandidate.codigo_cliente ?? "—"})`);
      validCustomer = {
        nome_fantasia: matchedCandidate.nome_fantasia || matchedCandidate.nome || result.customer.nome_fantasia || "",
        razao_social: matchedCandidate.razao_social || matchedCandidate.nome || "",
        cnpj_cpf: matchedCandidate.cnpj_cpf || matchedCandidate.documento || result.customer.cnpj_cpf || "",
        // A identidade inteira vem do candidato casado; a da IA só preenche o que ele não tem.
        cidade: matchedCandidate.cidade || result.customer.cidade || "",
        codigo_cliente: matchedCandidate.codigo_cliente || result.customer.codigo_cliente || 0,
        confidence: conflitoDeIdentificador ? "low" : (result.customer.confidence || "medium"),
        user_id: matchedCandidate.user_id || null,
      };
    } else if (!semIdentidadeConfiavel && result.customer.nome_fantasia) {
      // LGPD: nem o nome que a IA leu nem os nomes dos candidatos vão ao log — só a contagem.
      console.log(`[analyze-unified-order] No direct match, trying broader search among ${customerCandidates.length} candidate(s)`);
      
      const bestMatch = customerCandidates.find((c) => {
        if (docConflita(c)) return false;
        const name = stripAccents((c.nome_fantasia || c.nome || '').toLowerCase());
        const aiName = stripAccents((result.customer.nome_fantasia || '').toLowerCase());
        if (!name || !aiName) return false;
        return shareWords(name, aiName);
      });
      
      if (bestMatch) {
        console.log(`[analyze-unified-order] Broader match found (user_id: ${bestMatch.user_id ?? "—"}, codigo_cliente: ${bestMatch.codigo_cliente ?? "—"})`);
        validCustomer = {
          nome_fantasia: bestMatch.nome_fantasia || bestMatch.nome || "",
          razao_social: bestMatch.razao_social || bestMatch.nome || "",
          cnpj_cpf: bestMatch.cnpj_cpf || bestMatch.documento || "",
          cidade: bestMatch.cidade || "",
          codigo_cliente: bestMatch.codigo_cliente || 0,
          confidence: "low",
          user_id: bestMatch.user_id || null,
        };
      } else {
        console.log(`[analyze-unified-order] No customer match found at all`);
      }
    }
  }

  // SEM enriquecimento de preço. Até a v1.3 este ponto lia `order_items` cru (service_role, sem
  // JOIN em sales_orders, LIMIT 200 por created_at) + `ListarPedidos` do Omie e aplicava o
  // "último praticado" em products/suggestions — um 2º decisor de preço, divergente do único que
  // o carrinho reconhece (`precoPartida`, que lê a RPC `get_ultimos_precos_cliente` para o cliente
  // SELECIONADO). Medido em prod (2026-09-30): além de só existir quando a IA identificava o
  // cliente, a leitura crua divergia da RPC em 11 pares (pedido cancelado), 4.315 (teto de 200
  // itens, 77 clientes) e 162 (empate de created_at, escolha não-determinística). A edge agora
  // só IDENTIFICA; o preço nasce no front. Ver `montarRespostaAnalise` (extracao-pedido-saida-ia.ts).

  // SECURITY: strip PII (cnpj_cpf/email/phone/document) from response payload.
  const safeCustomer = validCustomer
    ? {
        nome_fantasia: razaoSemCpf(validCustomer.nome_fantasia || ""),
        razao_social: razaoSemCpf(validCustomer.razao_social || ""),
        cidade: validCustomer.cidade || "",
        codigo_cliente: validCustomer.codigo_cliente || 0,
        confidence: validCustomer.confidence || "medium",
        user_id: validCustomer.user_id || null,
      }
    : null;

  // Foto que ficou de fora entra na MENSAGEM, não só num campo: análise de 3
  // de 5 fotos não pode chegar com cara de análise completa.
  const avisoFotos = avisoImagensRejeitadas(imagensRejeitadas);
  // A `message` é da IA e foi escrita ANTES das travas acima: se alguma coisa foi para as
  // sugestões ou saiu, a mensagem diz (PR 3.1 — o "identifiquei 3" não pode esconder a 4ª).
  const avisosHonestos = [
    itensAmbiguos > 0
      ? `${itensAmbiguos} item(ns) ficaram nas sugestões para você confirmar.`
      : null,
    descartados.length > 0 ? `${descartados.length} item(ns) não puderam ser usados.` : null,
    // Omie sem resposta = "não sei" (clientes-omie.ts): sem cliente casado, o vendedor precisa
    // saber que a busca ficou incompleta — não é "o cliente não existe".
    documentoIlegivel && !safeCustomer
      ? 'Não consegui ler o documento do cliente com segurança — selecione o cliente na busca.'
      : null,
    buscaOmie?.consultado === null && !safeCustomer
      ? 'A busca de clientes no Omie não respondeu — confira o cliente antes de seguir.'
      : null,
  ].filter(Boolean).join(' ');
  // `message` não-texto (objeto com `toString`) derrubava a interpolação com 500 (Codex r2 do PR).
  // Com o cliente vetado, a frase da IA ("Cliente X identificado") mentiria: sai a frase padrão.
  const mensagemIA = (typeof result.message === "string" && result.message.trim() && !documentoIlegivel
    ? result.message
    : "") ||
    `Identificado ${validProducts.length} produto(s) e ${validServices.length} serviço(s).`;
  const mensagemBase = avisosHonestos ? `${mensagemIA} ${avisosHonestos}` : mensagemIA;

  // FRONTEIRA DE SAÍDA (money-path): todo item sai pela lista fechada de `montarRespostaAnalise`
  // — nenhum `unit_price`/preço atravessa, venha do LLM ou de quem for. O vitest
  // (edge-money-path-invariants) exige que o retorno do fluxo real consuma ESTA chamada.
  // `corpoResposta`, não `resposta`: a função já tem `let resposta` (a resposta da Anthropic) no
  // MESMO escopo — redeclarar é early error do V8 e a edge não BOOTA (incidente 2026-10-01, BOOT_ERROR 503).
  const corpoResposta = montarRespostaAnalise({
    products: validProducts,
    services: validServices,
    suggestions: validSuggestions,
    descartados,
    customer: safeCustomer,
    imagens_rejeitadas: imagensRejeitadas,
    message: avisoFotos ? `${mensagemBase} ⚠️ ${avisoFotos}` : mensagemBase,
  });
  return { ok: true, resposta: corpoResposta };
}
