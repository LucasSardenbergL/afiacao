// Envio da proposta 1-toque (PR-4). Orquestra: cotação JÁ avaliada (travas) → edge
// whatsapp-send-template (ÚNICO caminho de envio — dedupe-first/opt-out/gate provados no PR-1)
// → orçamento `sales_orders status='orcamento'` com o ELO whatsapp_conversation_id (writer
// único que o funil do PR-3 espera). Money-path (endurecido pelo challenge Codex 2026-07-13):
// - proposta travada NÃO passa daqui (guard na fronteira; botão desabilitado é só UX), e as
//   invariantes de linha/total são REVALIDADAS aqui (defesa em profundidade — não confia só
//   em cotacao.travada);
// - preços do orçamento = RECOTADOS agora (jamais ultimoPrecoRef da cesta, que é debug);
// - edge falhou → NADA gravado; mensagem saiu e INSERT falhou → ok com `orcamentoErro`
//   visível (não mentir que o envio falhou — o cliente JÁ recebeu);
// - 409 duplicate: NUNCA re-envia. Send 'queued' = outra aba em voo → erro claro (não é
//   "já enviada" — Codex P1). Send sent/delivered/read sem orçamento → grava agora com
//   nota explícita de pós-retry (os preços são os da recotação ATUAL; a mensagem não cita
//   preços), e SÓ se os itens desta cotação são os que o cliente recebeu (`body_params`
//   gravado na reserva): outra aba pode ter cotado outra cesta;
// - depois do envio confirmado nada lança: falha ao gravar o orçamento volta em `orcamentoErro`
//   (a exceção virava "Envio não realizado" na tela, com a mensagem já no cliente);
// - idempotência do orçamento é ATÔMICA no banco: whatsapp_proposta_dedupe UNIQUE
//   (migration 050000) — INSERT direto; 23505 → reusar o existente (Codex P0: o padrão
//   SELECT-então-INSERT por conversa+status+janela criava 2 orçamentos sob concorrência).
// Supabase INJETADO (testável) — mesmo padrão de services/orderSubmission.

import type { SupabaseClient } from '@supabase/supabase-js';
import type { Database } from '@/integrations/supabase/types';
import { isValidUnitPrice } from '@/lib/pricing/mergeCustomerPrices';
import type { CotacaoProposta } from '@/lib/whatsapp/proposta-cotacao';
import { montarParamsProposta } from '@/lib/whatsapp/proposta-cotacao';
import { sanitizeTemplateParam } from '@/lib/whatsapp/template-payload';
import { mensagemDeErro } from '@/lib/erro-mensagem';
import { waChaveTelefone } from '@/lib/whatsapp/inbound';
import { LensReadOnlyError } from '@/lib/impersonation/lens-write-guard';

export const TEMPLATE_PROPOSTA = 'colacor_proposta_recompra';

/** 1 proposta por cliente×rota — retry legítimo (status failed) reusa a MESMA reserva na edge. */
export function dedupeKeyProposta(customerUserId: string, prazoIso: string): string {
  return `proposta:${customerUserId}:${prazoIso}`;
}

/**
 * Cliente injetado (teste puro), tipado pelo `types.ts` — mesmo idioma de `services/orderSubmission`
 * (`SubmitClient`). A porta antiga declarava `from(table: string)` e `insert(Record<string, unknown>)`:
 * o chamador fazia `supabase as unknown as …` e o INSERT do orçamento não era checado contra
 * `sales_orders`. Só o mock do teste carrega cast agora.
 */
export type SupabaseWhatsappProposta = Pick<SupabaseClient<Database>, 'from' | 'functions'>;

export interface EnviarPropostaParams {
  supabase: SupabaseWhatsappProposta;
  customerUserId: string;
  account: string;
  phoneE164: string;
  primeiroNome: string;
  prazo: { iso: string; label: string };
  cotacao: CotacaoProposta;
  createdBy: string;
  customerDocument: string | null;
}

export type EnviarPropostaResult =
  | { ok: true; conversationId: string; jaEnviada: boolean; orcamentoId: string | null; orcamentoErro: string | null }
  // 'incerto' = a mensagem PODE ter saído: a tela não pode dizer "recusado" nem sugerir reenvio.
  | { ok: false; motivo: 'travada' | 'edge' | 'envio_em_andamento' | 'incerto' | 'ja_enviada_sem_registro'; detalhe: string };

/** Corpo de erro da edge como ele CHEGA: `detail` do 502 é o JSON do provedor (objeto), não texto. */
interface EdgeErrorBody {
  error?: unknown;
  detail?: unknown;
  motivo?: unknown;
  nada_reservado?: unknown;
  existing?: { id?: string; status?: string; wa_message_id?: string | null };
}

/** Corpo real do erro da edge (FunctionsHttpError expõe a Response em `context`). */
async function lerCorpoErroEdge(err: unknown): Promise<EdgeErrorBody | null> {
  if (!err || typeof err !== 'object') return null;
  const e = err as { context?: { clone?: () => { json(): Promise<unknown> } } };
  const clone = e.context?.clone;
  if (typeof clone !== 'function') return null;
  try {
    const parsed = await clone.call(e.context).json();
    return parsed && typeof parsed === 'object' ? (parsed as EdgeErrorBody) : null;
  } catch {
    return null; // corpo não-JSON — fallback genérico
  }
}

const DIA_VIROU = 'o prazo de entrega não vale mais para hoje — recarregue a página e recote';
const PEDIU_PARAR = 'o cliente pediu PARAR e não recebe mais mensagens automáticas';
const TELEFONE_INVALIDO = 'o telefone de destino não é um número brasileiro válido — confira o cadastro e recote';
const SEM_ACESSO = 'sua sessão expirou ou não tem permissão de envio — entre de novo e recote';
const MENSAGEM_PARADA = 'há mensagem recebida ainda não processada, e ela pode ser um pedido de PARAR — avise a gestão';

/**
 * `vaga_recusada`: nada saiu. Motivos da RPC whatsapp_template_reservar (e das funções que ela chama) que alcançam o
 * envio MANUAL de proposta. Os do motor de rota e os do aviso de pedido não chegam aqui e caem no texto genérico.
 */
const TEXTO_RECUSA: ReadonlyMap<string, string> = new Map([
  ['prazo_divergente', DIA_VIROU],
  ['data_divergente', DIA_VIROU],
  ['sem_entrega', 'não há entrega no dia prometido e nada foi enviado — recarregue a página'],
  ['proposta_incerta_em_voo', 'outra proposta a este cliente está sem confirmação de envio nas últimas 24 h — confira no WhatsApp dele antes de tentar de novo'],
  ['conversa_sem_cliente', 'a conversa deste telefone não está ligada a nenhum cliente — abra a conversa no WhatsApp e escolha o cliente'],
  ['conversa_divergente', 'o telefone de destino não é o desta conversa — recarregue a página e recote'],
  ['cliente_divergente', 'a conversa deste telefone está ligada a outro cliente — confira na conversa do WhatsApp de quem ela é'],
  ['destino_divergente', TELEFONE_INVALIDO],
  ['telefone_ilegivel', TELEFONE_INVALIDO],
  ['sem_consentimento_ofertas', 'o cliente ainda não autorizou receber ofertas neste telefone — registre a autorização na ficha do cliente antes de enviar'],
  ['opt_out', PEDIU_PARAR],
  ['opt_out_cliente', `${PEDIU_PARAR} (o pedido veio de outro telefone dele)`],
  ['origem_incompativel', 'esta mensagem não pode ser enviada por esta tela — avise a gestão'],
  ['inbound_nao_reconciliado', 'o envio de propostas ainda não foi liberado — avise a gestão'],
  ['parada_sem_telefone', MENSAGEM_PARADA],
  ['parada_sem_fato', MENSAGEM_PARADA],
  ['parada_sem_fato_cliente', MENSAGEM_PARADA],
  ['linha_incoerente', 'a autorização registrada para este telefone não bate com as mensagens recebidas — avise a gestão'],
]);

/** Os outros `error` da edge que PROVAM que nada saiu. `duplicate` é tratado em enviarProposta. */
const TEXTO_ERRO: ReadonlyMap<string, string> = new Map([
  ['send_failed', 'o WhatsApp recusou a mensagem e ela não foi enviada — se acontecer de novo, avise a gestão'],
  ['opt_out', PEDIU_PARAR],
  ['virada_do_dia', 'o dia virou durante o envio e nada foi enviado — recarregue a página e recote'],
  ['teto_diario', 'o limite diário de mensagens foi atingido e nada foi enviado — tente amanhã'],
  ['cap_meta', 'o limite diário de destinatários do WhatsApp foi atingido e nada foi enviado — tente amanhã'],
  ['conflito_payload', 'já existe uma proposta desta rota para este cliente, feita para outro telefone ou conversa — avise a gestão'],
  // a edge devolve este 500 antes do POST; repetir é seguro (mesma dedupe), mas a reserva pode ter ficado gravada
  ['falha ao reservar envio', 'o servidor não confirmou a reserva e nada foi enviado — tente de novo em instantes; se continuar, avise a gestão'],
  ['template inativo (aguardando aprovação Meta?)', 'o modelo da mensagem ainda não foi aprovado pelo WhatsApp — avise a gestão'],
  ['template não encontrado', 'o modelo da mensagem não está cadastrado — avise a gestão'],
  ['conversa não encontrada', 'a conversa deste cliente não foi encontrada — recarregue a página e recote'],
  ['telefone inválido', TELEFONE_INVALIDO],
  ['telefone da conversa ilegível', TELEFONE_INVALIDO],
  ['Unauthorized', SEM_ACESSO],
  ['Forbidden', SEM_ACESSO],
]);

const texto = (v: unknown): string | null => (typeof v === 'string' && v.trim() !== '' ? v : null);

/** Resposta de erro da edge → o que a vendedora lê. Só interpola texto; na dúvida, não afirma que nada saiu. */
function lerRecusa(corpo: EdgeErrorBody | null): { motivo: 'edge' | 'incerto'; detalhe: string } {
  const error = texto(corpo?.error);
  // a edge falhou ANTES da reserva e disse isso (a marca é prova; ver falhaAntesDaReserva na send-template)
  if (corpo?.nada_reservado === true) {
    return { motivo: 'edge', detalhe: 'falha no servidor antes do envio — nada foi enviado; tente de novo em instantes' };
  }
  if (error === 'vaga_recusada') {
    const motivo = texto(corpo?.motivo);
    const detalhe = texto(corpo?.detail) ?? TEXTO_RECUSA.get(motivo ?? '')
      ?? `o envio foi recusado e nada foi enviado — avise a gestão (código: ${motivo ?? 'vaga_recusada'})`;
    return { motivo: 'edge', detalhe };
  }
  if (error === 'send_incerto') {
    return { motivo: 'incerto', detalhe: 'o WhatsApp não confirmou: a proposta pode ter saído — confira no WhatsApp do cliente e não reenvie sem conferir' };
  }
  const conhecido = TEXTO_ERRO.get(error ?? '');
  if (conhecido) return { motivo: 'edge', detalhe: conhecido };
  // 400 de validação dos parâmetros, antes da reserva (o número do parâmetro varia)
  if (error && /^(templateNome, |template exige |parâmetro \d)/.test(error)) {
    return { motivo: 'edge', detalhe: 'a mensagem ficou incompleta e nada foi enviado — recote; se continuar, avise a gestão' };
  }
  return { motivo: 'incerto', detalhe: `${error ? 'o servidor respondeu algo inesperado' : 'o envio ficou sem resposta reconhecível do servidor'}: `
    + `a proposta pode ter saído — confira no WhatsApp do cliente e avise a gestão${error ? ` (código: ${error})` : ''}` };
}

const umaCasa = (qtd: number) => Math.round(qtd * 10) / 10;

/** O texto mostra a quantidade com 1 casa (fmtQty): 2,25 sairia "2,3×" e o orçamento gravaria 2,25. Mesma regra do motor
 * (violacaoInvariantes em whatsapp-disparo-rota/plano.ts): o que o cliente lê tem de ser o que se grava. */
export function quantidadeCabeNoTexto(qtd: number): boolean {
  return Math.abs(umaCasa(qtd) - qtd) < 1e-9; // a mediana de 1,1 e 1,3 dá 1.2000000000000002
}

/** Defesa em profundidade: revalida as invariantes money-path independentemente do avaliador. */
function violacaoInvariantes(cotacao: CotacaoProposta): string | null {
  if (cotacao.travada || cotacao.total === null || cotacao.render === null) return 'proposta travada';
  if (!(Number.isFinite(cotacao.total) && cotacao.total > 0)) return 'total inválido';
  for (const l of cotacao.linhas) {
    if (l.motivoTrava !== null) return `linha travada: ${l.nome}`;
    if (!isValidUnitPrice(l.preco)) return `preço inválido: ${l.nome}`;
    if (!(Number.isFinite(l.qtd) && l.qtd > 0)) return `quantidade inválida: ${l.nome}`;
    if (!quantidadeCabeNoTexto(l.qtd)) return `quantidade que a mensagem arredondaria: ${l.nome}`;
  }
  return null;
}

export async function enviarProposta(params: EnviarPropostaParams): Promise<EnviarPropostaResult> {
  const { supabase, cotacao, prazo } = params;

  const violacao = violacaoInvariantes(cotacao);
  if (violacao) {
    const motivos = [
      ...cotacao.travasGerais,
      ...cotacao.linhas.filter(l => l.motivoTrava).map(l => `${l.nome}: ${l.motivoTrava}`),
    ];
    return { ok: false, motivo: 'travada', detalhe: motivos.join('; ') || violacao };
  }

  const dedupeKey = dedupeKeyProposta(params.customerUserId, prazo.iso);
  const bodyParams = montarParamsProposta({
    primeiroNome: params.primeiroNome,
    prazoLabel: prazo.label,
    linhas: cotacao.linhas,
    crossSellOk: cotacao.crossSellOk,
  });

  const { data, error } = await supabase.functions.invoke('whatsapp-send-template', {
    body: {
      templateNome: TEMPLATE_PROPOSTA,
      phoneE164: params.phoneE164,
      dedupeKey,
      bodyParams,
      origem: 'proposta',
    },
  }).catch((e: unknown) => {
    // a lente recusa ANTES de chamar o servidor: nada saiu. Qualquer outra rejeição pode ser depois do envio.
    if (e instanceof LensReadOnlyError) throw e;
    return { data: null, error: e };
  });

  if (error) {
    const corpo = await lerCorpoErroEdge(error);
    if (corpo?.error === 'duplicate') {
      // Já reservada/enviada pra esta rota — NUNCA re-envia daqui.
      const statusSend = corpo.existing?.status ?? null;
      if (statusSend === 'queued') {
        // Outra aba/tentativa está COM o envio em voo agora — não é "já enviada".
        return { ok: false, motivo: 'envio_em_andamento', detalhe: 'outro envio desta proposta está em andamento — aguarde alguns segundos e recote. Se continuar assim por mais de alguns minutos, avise a gestão: a reserva pode ter ficado presa' };
      }
      if (!envioConfirmado(statusSend)) {
        // A edge só devolve 'duplicate' de um 'failed' quando o resultado foi INCERTO (rede caiu,
        // 5xx): a recusa provada (4xx) ela mesma reenvia. Reenviar às cegas pode cobrar 2×.
        return { ok: false, motivo: 'incerto', detalhe: 'o envio anterior desta proposta teve resultado incerto — confira no WhatsApp do cliente e avise a gestão: esta proposta fica bloqueada e não pode ser reenviada' };
      }
      // sent/delivered/read: mensagem JÁ foi. Auto-conserto: se o envio anterior gravou o
      // send mas não o orçamento (falha pós-envio), grava agora — com nota de pós-retry.
      return registrarJaEnviada(params);
    }
    return { ok: false, ...lerRecusa(corpo) };
  }

  const conversationId = (data as { conversationId?: string } | null)?.conversationId;
  if (!conversationId) {
    // Mensagem pode ter saído; sem o elo não há como gravar o orçamento — falha VISÍVEL.
    return { ok: true, conversationId: '', jaEnviada: false, orcamentoId: null, orcamentoErro: 'edge não retornou conversationId — orçamento não gravado' };
  }

  const orc = await semLancar(() => garantirOrcamento(params, conversationId, dedupeKey, { posRetry: false }));
  return { ok: true, conversationId, jaEnviada: false, orcamentoId: orc.id, orcamentoErro: orc.erro };
}

interface Orcamento { id: string | null; erro: string | null }

/** Posição do {{3}} (a lista de itens) em montarParamsProposta. */
const ITENS = 2;

/** A mensagem JÁ saiu: rejeição aqui (rede, write-guard da lente "Ver como") é orçamento pendente, nunca "não enviado". */
async function semLancar(gravar: () => Promise<Orcamento>): Promise<Orcamento> {
  try {
    return await gravar();
  } catch (e) {
    return { id: null, erro: mensagemDeErro(e) ?? 'erro desconhecido ao gravar o orçamento' };
  }
}

/** Só estes status provam que a mensagem saiu; qualquer outro (inclusive um novo) é dúvida. */
export function envioConfirmado(status: string | null | undefined): boolean {
  return status === 'sent' || status === 'delivered' || status === 'read';
}

/** Produtos e quantidades do {{3}}, sem a sugestão: ela não entra no orçamento, e trocá-la não muda o que se grava. */
function soItens(texto: string): string {
  return sanitizeTemplateParam(texto).replace(/; sugest(?:ão|ões): .*$/, '');
}

const TETO_HOMONIMOS = 200; // bateu no teto = pode haver outro igual que não veio: não identifica

/** O envio junta espaços repetidos: "Disco  Azul" e "Disco Azul" chegam iguais ao cliente, e quebra de linha vira vírgula. Busca larga, só por letras e
 * números (nenhum curinga do nome chega ao padrão); quem decide é a igualdade. */
function padraoDoNome(nome: string): string {
  return ['', ...nome.split(/[^\p{L}\p{N}]+/u).filter(Boolean), ''].join('%');
}

/** A mensagem só guarda nomes: cada um tem de apontar UM produto da conta (inativos contam, o enviado pode ter saído de linha). */
async function nomesIdentificam({ supabase, account, cotacao }: EnviarPropostaParams): Promise<boolean> {
  const achados = await Promise.all(cotacao.linhas.map(async (l) => {
    const { data, error } = await supabase.from('omie_products')
      .select('omie_codigo_produto, descricao').eq('account', account).ilike('descricao', padraoDoNome(l.nome)).limit(TETO_HOMONIMOS);
    if (error) throw new Error(error.message);
    const iguais = data.filter(p => sanitizeTemplateParam(p.descricao) === sanitizeTemplateParam(l.nome));
    return data.length < TETO_HOMONIMOS && iguais.length === 1 && iguais[0].omie_codigo_produto === l.omie_codigo_produto;
  }));
  return achados.every(Boolean);
}

/** A conta sai dos pedidos dos 365 dias antes do envio (JANELA_FETCH_DIAS da tela, JANELA_HISTORICO_DIAS do motor); a folga cobre o envio anterior ao prazo. */
const JANELA_CONTA_DIAS = 400;

/**
 * O envio não guarda a conta, e a predominante do cliente pode ter mudado desde então: a mesma lista pode ser de outra
 * empresa, com outro SKU. Comparar os nomes de lá não basta (o sync renomeia produto): só é seguro quem não teve pedido noutra
 * conta na janela que a escolhe. Qualquer status conta: o que foi cancelado depois também pesava na escolha.
 */
async function temPedidoNoutraConta({ supabase, account, customerUserId, prazo }: EnviarPropostaParams): Promise<boolean> {
  const desde = new Date(Date.parse(prazo.iso) - JANELA_CONTA_DIAS * 86_400_000).toISOString();
  const { data, error } = await supabase.from('sales_orders')
    .select('id').eq('customer_user_id', customerUserId).neq('account', account).gte('created_at', desde).limit(1);
  if (error) throw new Error(error.message);
  return data.length > 0;
}

/** Confere o que o cliente recebeu contra a cotação da tela: null = pode gravar; texto = por que não, e o que fazer. */
async function motivoParaNaoRegistrar(
  params: EnviarPropostaParams, send: { conversation_id: string; body_params: unknown; phone_e164: string }, itensDesta: string,
): Promise<string | null> {
  const recebidos = Array.isArray(send.body_params) ? send.body_params[ITENS] : null;
  if (typeof recebidos === 'string' && soItens(recebidos) === soItens(itensDesta)) {
    if (!await nomesIdentificam(params)) {
      return 'o nome enviado não aponta um único produto do catálogo de hoje — registre o orçamento à mão';
    }
    if (await temPedidoNoutraConta(params)) {
      return 'este cliente tem pedidos em mais de uma empresa, e o envio não guarda de qual saiu a proposta — confira e registre o orçamento à mão';
    }
    // o telefone pode ter mudado de dono, ou o cliente de telefone, depois do envio: o elo não pode ligar A à conversa de B
    const { data: conv, error: convErro } = await params.supabase.from('whatsapp_conversations')
      .select('customer_user_id').eq('id', send.conversation_id).maybeSingle();
    if (convErro) throw new Error(convErro.message);
    if (conv?.customer_user_id !== params.customerUserId || waChaveTelefone(send.phone_e164) !== waChaveTelefone(params.phoneE164)) {
      return 'a conversa ou o telefone deste cliente mudou depois do envio — avise a gestão para registrar o orçamento';
    }
    return null;
  }
  return typeof recebidos === 'string'
    ? `o cliente recebeu outra lista de itens (${recebidos}) — registre o orçamento por ela, à mão`
    : 'não consegui ler os itens que o cliente recebeu — confira no WhatsApp dele e registre o orçamento à mão';
}

/**
 * Grava o orçamento que faltou de uma proposta JÁ enviada, conferindo antes o que o cliente recebeu. Nunca chama o envio:
 * o cliente pode ter pedido PARAR depois de receber, e a edge recusaria o que é só um registro. Chame SÓ com o envio
 * confirmado (resposta da edge ou status lido): a linha pode seguir `queued` se a edge não conseguiu gravar o aceite.
 */
export async function registrarJaEnviada(params: EnviarPropostaParams): Promise<EnviarPropostaResult> {
  const violacao = violacaoInvariantes(params.cotacao);
  if (violacao) return { ok: false, motivo: 'travada', detalhe: violacao };
  const dedupeKey = dedupeKeyProposta(params.customerUserId, params.prazo.iso);
  const itensDesta = montarParamsProposta({
    primeiroNome: params.primeiroNome, prazoLabel: params.prazo.label,
    linhas: params.cotacao.linhas, crossSellOk: params.cotacao.crossSellOk,
  })[ITENS];
  let conversationId = '';
  const orc = await semLancar(async () => {
    const { data: send, error } = await params.supabase.from('whatsapp_template_sends')
      .select('conversation_id, body_params, phone_e164').eq('dedupe_key', dedupeKey).maybeSingle();
    if (error) throw new Error(error.message);
    conversationId = send?.conversation_id ?? '';
    if (!send || !conversationId) return { id: null, erro: null };
    const existente = await orcamentoDaProposta(params.supabase, dedupeKey);
    if (existente) return { id: existente, erro: null };
    const recusa = await motivoParaNaoRegistrar(params, { ...send, conversation_id: conversationId }, itensDesta);
    if (recusa === null) return garantirOrcamento(params, conversationId, dedupeKey, { posRetry: true });
    // outra aba pode ter gravado durante a conferência: "registre à mão" com o orçamento pronto viraria duplicata
    const gravadoNoMeio = await orcamentoDaProposta(params.supabase, dedupeKey);
    return gravadoNoMeio ? { id: gravadoNoMeio, erro: null } : { id: null, erro: recusa };
  });
  if (!conversationId) {
    return { ok: false, motivo: 'ja_enviada_sem_registro', detalhe: 'Esta proposta já foi enviada para esta rota, mas não localizei a conversa dela para registrar o orçamento. Não reenvie e avise a gestão.' };
  }
  return { ok: true, conversationId, jaEnviada: true, orcamentoId: orc.id, orcamentoErro: orc.erro };
}

/** O orçamento já gravado para esta proposta (chave única); falha de leitura LANÇA — não é "não existe". */
export async function orcamentoDaProposta(
  supabase: Pick<SupabaseWhatsappProposta, 'from'>, dedupeKey: string,
): Promise<string | null> {
  const { data, error } = await supabase.from('sales_orders')
    .select('id').eq('whatsapp_proposta_dedupe', dedupeKey).maybeSingle();
  if (error) throw new Error(error.message);
  return data?.id ?? null;
}

/** Grava o orçamento com o elo — idempotência ATÔMICA pela chave única da proposta
 * (whatsapp_proposta_dedupe UNIQUE, migration 050000): INSERT direto; 23505 → reusar. */
async function garantirOrcamento(
  params: EnviarPropostaParams,
  conversationId: string,
  dedupeKey: string,
  opts: { posRetry: boolean },
): Promise<Orcamento> {
  const { supabase, cotacao, prazo } = params;

  // violacaoInvariantes (na entrada) já barrou total/preço nulos — o estreitamento aqui é o que o tipo
  // enxerga (`total`/`subtotal` são NOT NULL em sales_orders). Se a invariante um dia afrouxar, o
  // orçamento NÃO é gravado com zero inventado: devolve erro visível.
  const total = cotacao.total;
  if (total === null) return { id: null, erro: 'orçamento não gravado: total ausente (invariante violada)' };
  const items = [];
  for (const l of cotacao.linhas) {
    if (l.preco === null) return { id: null, erro: `orçamento não gravado: linha sem preço (${l.nome})` };
    items.push({
      product_id: l.product_id,
      omie_codigo_produto: l.omie_codigo_produto,
      codigo: l.codigo,
      descricao: l.descricao ?? l.nome,
      unidade: l.unidade,
      quantidade: umaCasa(l.qtd), // a mesma do texto (violacaoInvariantes já barrou o que não cabe)
      valor_unitario: l.preco,
      valor_total: umaCasa(l.qtd) * l.preco,
    });
  }

  const notes = opts.posRetry
    ? `Proposta WhatsApp — entrega ${prazo.label} (orçamento registrado após reenvio: preços desta recotação; a mensagem enviada não citava preços)`
    : `Proposta WhatsApp — entrega ${prazo.label}`;

  const { data: criado, error: insErr } = await supabase.from('sales_orders').insert({
    customer_user_id: params.customerUserId,
    created_by: params.createdBy,
    items,
    subtotal: total,
    total,
    status: 'orcamento',
    account: params.account,
    customer_document: params.customerDocument,
    customer_phone: params.phoneE164,
    notes,
    whatsapp_conversation_id: conversationId,
    whatsapp_proposta_dedupe: dedupeKey,
  }).select('id').single();

  if (!insErr && criado) return { id: criado.id, erro: null };

  if (insErr?.code === '23505') {
    // Outra aba/tentativa já gravou — reusar (idempotente, sem duplicar).
    let id: string | null;
    try {
      id = await orcamentoDaProposta(supabase, dedupeKey);
    } catch (e) {
      return { id: null, erro: `o orçamento pode já ter sido gravado por outra aba, e não consegui conferir: ${mensagemDeErro(e) ?? 'erro desconhecido'}` };
    }
    return id ? { id, erro: null } : { id: null, erro: 'orçamento duplicado mas ilegível: não encontrado' };
  }

  return { id: null, erro: insErr?.message ?? 'insert do orçamento falhou' };
}
