// Fluxo da efetivação de NF-e no Omie DEPOIS do gate staff (que fica no `index.ts`), com as
// dependências INJETADAS (Omie, banco, relógio) — sem import remoto, para o teste Deno
// (`fluxo_test.ts`, `--no-remote`) exercitar a sequência inteira de escrita.
//
// Recebimento Fase 1 · PR 1.4 — EFETIVAÇÃO ÚNICA. Esta é a única porta do app que escreve um
// recebimento no Omie. A `process-nfe` (aba Manual, sem lock nem gate) foi desligada, e a aba
// Manual virou busca + conferência + reconciliação — ela não efetiva sem contagem física (Codex P0.1).
//
// Sequência:
//   lock → tentativa+1 → ConsultarRecebimento (com a chave)
//   → identidade (nIdReceb + chave OBRIGATÓRIA) → cancelada? (recusa)
//   → recebida? → reconcilia: às cegas só se o app NUNCA escreveu; se escreveu, confronta com a
//     intenção persistida (Codex P0.3 — senão "Reprocessar" apagava uma divergência provada)
//   → aberta e `acao` ≠ "efetivar": responde "aberta" SEM mexer no status
//   → etapa 80 sem recebido / estado desconhecido: recusa
//   → gates (status, lote) → itens (regras.ts) → retomada só com a MESMA intenção
//   → conversão revalidada no decisor canônico (P1.10) → política de lote (ConsultarProduto, UMA rodada
//     por chamada — contrato "cadastro nesta chamada", founder 2026-12-19)
//   → SETs pendentes: trégua → consulta DECISORA pela chave (depois do cadastro) → conversão
//     → [intenção] AlterarRecebimento → [intenção] AlterarEtapa 40
//   → conclusão anterior sem desfecho? NÃO reenvia (Codex P0.4)
//   → Concluir: sem escrita nesta chamada e com a decisora ainda válida, ela vale; senão trégua → nova
//     consulta decisora → conversão → [intenção] ConcluirRecebimento → parcial "aguardando confirmação"
//   Portão de TODA escrita: a última ConsultarRecebimento começou depois de o cadastro de todos os
//   produtos terminar nesta chamada, e tem < 46s antes da intenção e < 61s no envio.
//
// Recebimento 1.5-B (pré-requisitos da escrita, PR B: edge defensiva): a trava anti-redundância do Omie morde o MÉTODO por conta
// (omie-nfe-reconcile: params distintos a 4s já voltaram REDUNDANT), e o caminho é síncrono (~150s).
// Toda consulta repetida espera a trégua desde a ÚLTIMA chamada do mesmo método (de qualquer
// parâmetro); a espera que passaria do prazo desta execução vira "adiada" (parcial, retomável) — nunca
// timeout. A reconsulta final (juiz) saiu do caminho síncrono: 2×61s não cabem; quem confirma é o
// "Reprocessar" (e, no PR C, o status durável + reconciliação). Sucesso de escrita exige cCodStatus "0"
// explícito e o nIdReceb ecoado (P1.9).
//
// Recusa ANTES de escrever não muda o `status` da NF — grava só `efetivacao_erro` e o ledger. Antes,
// "Já recebida no Omie?" numa NF pendente e aberta virava `falha_efetivacao` (D4).
// Banco: todo UPDATE é condicionado ao MEU lock e exige exatamente 1 linha; a intenção que não grava
// impede a chamada ao Omie; o estado que não grava DEPOIS de um efeito no Omie responde
// `estado_nao_gravado` — a próxima chamada consulta antes de escrever.
import { statusHttpEfetivacao } from "./resposta.ts";
import { mensagemDeErro } from "../_shared/erro-mensagem.ts";
import {
  ARMAZENS_COM_ESCRITA, asRecord, asStr, avaliarLoteDoProduto, classificarRespostaEscrita, classificarRespostaOmie, confrontarAntesDoSet, confrontarComPretendidos,
  concluirFoiPedido, confrontarConversao, type Credenciais, decidirAcaoRecebimento, type DecisaoConversao, decidirItensParaEscrita, decidirStatusEfetivacao,
  ehRedundante, erroBenigno, escritaHabilitada, evidenciaDaConversao, extrairEstadoConsulta, type ItemApp, type ItemPretendido, lerAcao,
  mesmaIdentidadeDaIntencao, mesmosPretendidos, type PassoFlags, pretendidosDaIntencao, resumirErros, validarGatesEscrita, validarIdentidade,
} from "./regras.ts";

/** TTL do lock. Cada chamada ao Omie pode levar até 140s; a posse é conferida antes de cada escrita. */
const LOCK_TTL_MIN = 10;
/** Trégua anti-redundância do Omie (~60s) — por MÉTODO e conta, não só para a chamada idêntica. */
const TREGUA_MS = 61_000;
/**
 * Até quando, desde o início da execução, uma espera pela trégua pode TERMINAR. O caminho é síncrono
 * (~150s de teto); depois de esperar ainda vêm consultas e o Concluir (até 1 tentativa). Espera que
 * passaria daqui não dorme: a coreografia para em parcial e o "Reprocessar" retoma (Codex 1.5 P1-D).
 */
const PRAZO_ESPERA_MS = 90_000;
/** Depois disto (desde a ENTRADA da requisição) nenhuma intenção nova é gravada: não haveria tempo de enviar e persistir. */
const PRAZO_INTENCAO_MS = 105_000;
/** Deadline absoluto que o transporte recebe (desde a entrada): nenhuma chamada ao Omie passa disto. */
export const TETO_SINCRONO_MS = 140_000;
/**
 * Sobra mínima de deadline no instante do envio (Codex 1.5-B P1.6): margem PRÓPRIA desta edge, acima do
 * piso de ~2s do transporte (`_shared/omie-deadline.ts`) — um Concluir com pouco tempo vira "não enviado"
 * com motivo honesto, em vez de ir ao fetch sem tempo de ler a resposta.
 */
const ENVIO_MIN_MS = 20_000;
/** Revalidações de conversão em voo ao mesmo tempo (Codex 1.5-B: 100 itens em série estouravam o prazo). */
const CONCORRENCIA_CONVERSAO = 8;
/**
 * Teto de produtos DISTINTOS por NF para a escrita pelo app (Codex 1.5-B 3ª rodada): cada produto consulta o
 * cadastro duas vezes com trégua própria, e acima disto a 2ª rodada não cabe no prazo — o Reprocessar nunca
 * avançaria. Medido na prod (psql-ro, 2026-12-19): NFs do OB em 180 dias têm no máximo 31 (p95 29).
 */
const TETO_PRODUTOS_DISTINTOS = 40;
/**
 * Folga de frescor da consulta decisora (Codex 1.5-B P0.2): a intenção só é gravada com a consulta mais nova
 * que `TREGUA - RESERVA` (46s); no envio, mais nova que a trégua (61s).
 */
const RESERVA_FRESCOR_MS = 15_000;
/**
 * Evidência DURÁVEL de "o Omie mostrou recebida" quando o ledger recusou a linha `omie_recebida_vista`
 * (Codex 1.5-B P0.2 5ª rodada: parar só nesta chamada não bastava — a próxima, com leitura regressiva,
 * soltava o Concluir). Vai no `efetivacao_erro`, e toda gravação posterior do motivo a preserva.
 */
export const MARCA_RECEBIDA_VISTA = "[o Omie já mostrou esta NF recebida]";
/**
 * Motivos INTERNOS que mandam receber a NF no Omie, no formato COMPLETO em que o app os grava (Codex 1.5-B P1.4
 * 7ª rodada: uma regex solta casava texto de terceiros, ex. "NÃO receba a NF no Omie sem conferir o lote").
 * Só o motivo inteiro casa (com ou sem a marca em prefixo); qualquer outro texto é preservado.
 */
const MOTIVOS_RECEBER_MANUAL: readonly RegExp[] = [
  /^escrita_desligada: escrita no Omie pelo app ainda desligada para o armazém [^|—]{1,60} — receba a NF no Omie e use "Já recebida no Omie\?"$/,
  /^capacidade: NF com \d+ produtos distintos \(teto \d+ para a escrita pelo app\) — receba no Omie e use "Já recebida no Omie\?"$/,
  /^politica_lote: produto \d+ controla lote no Omie — o envio de lote ao Omie ainda não existe \(Fase 5\): receba esta NF no Omie$/,
  /^inconsistente: etapa 80 sem cRecebido=S no Omie — requer recebimento manual no Omie$/,
  // Legado anterior ao PR 1.4 (Codex 1.5-B P1.2 8ª rodada): ainda persistido em NFs antigas e exibido na tabela.
  /^inconsistente: etapa 80 sem cRecebido=S no Omie — requer conferência\/recebimento manual$/,
];
export function ehMotivoReceberManualObsoleto(txt: string | null | undefined): boolean {
  if (!txt) return false;
  const t = txt.startsWith(MARCA_RECEBIDA_VISTA) ? txt.slice(MARCA_RECEBIDA_VISTA.length).trimStart() : txt;
  return t === `concluir_recebimento: ${MSG_CONCLUIR_NAO_ENVIADO}` || MOTIVOS_RECEBER_MANUAL.some((re) => re.test(t));
}
const MSG_LEITURA_INCOMPLETA = "não consegui ler o histórico desta NF — NÃO receba no Omie sem conferir lá antes; tente de novo em instantes";
const MSG_RECEBIDA_TROCA = 'o Omie mostrou esta NF recebida — NÃO receba de novo; use "Já recebida no Omie?" para reconciliar';
const MSG_AGUARDANDO_CONFIRMACAO = "ConcluirRecebimento aceito pelo Omie — confirmação pendente: use Reprocessar em 1 minuto";
const MSG_CONCLUIR_NAO_ENVIADO = "a conclusão anterior NÃO foi enviada ao Omie e um novo pedido ainda não é possível pelo app — receba a NF no Omie e use \"Já recebida no Omie?\"";
/** Desfecho sintético quando a trégua coordenada no banco não cabe no prazo — o MESMO tratamento de um REDUNDANT. */
const ERRO_TREGUA_BANCO = "REDUNDANT — trégua do Omie coordenada no banco: outra execução usou este método nesta conta há menos de 61s; nada consultado";
const MSG_CONCLUIR_SEM_DESFECHO = "conclusão anterior sem desfecho — não reenviada; confira no Omie e use \"Já recebida no Omie?\"";

interface OmieCallSuccess { error: false; data: unknown; }
interface OmieCallError {
  error: true;
  status?: number;
  /** Escrita com desfecho DESCONHECIDO no Omie (pode ter gravado) — `data.message` diz o quê. */
  indeterminada?: true;
  /** O transporte recusou ANTES do fetch (sem tempo): a chamada não foi feita. */
  naoEnviado?: true;
  data: unknown;
}
export type OmieCallResult = OmieCallSuccess | OmieCallError;

export interface NfeRow {
  id: string;
  numero_nfe: string | null;
  status: string | null;
  omie_id_receb: number | null;
  chave_acesso: string | null;
  efetivacao_tentativas: number | null;
  alterar_recebimento_ok: boolean | null;
  alterar_etapa_ok: boolean | null;
  concluir_recebimento_ok: boolean | null;
  /** Motivo persistido — pode carregar a `MARCA_RECEBIDA_VISTA` (evidência durável fora do ledger). */
  efetivacao_erro: string | null;
  /** `warehouses.code` da NF. */
  armazem: string | null;
  /** PR C: o Concluir foi aceito e a NF espera o Omie mostrar recebida (o cron `recebimento-confirmacao` retoma). */
  aguardando_confirmacao_desde?: string | null;
}

export interface LinhaLedger {
  tentativa: number;
  operacao: string;
  /** `null` na intenção (ainda não há desfecho); booleano no resultado. */
  sucesso: boolean | null;
  erro?: string | null;
  omie_status?: string | null;
  /** `intencao` = gravada ANTES da escrita no Omie, com o que vai ser enviado; `resultado` = depois. */
  fase: "intencao" | "resultado";
  detalhe?: Record<string, unknown> | null;
}
/** Linha do ledger já gravada (leitura). */
export interface RegistroLedger {
  operacao: string;
  fase: "intencao" | "resultado";
  sucesso: boolean | null;
  detalhe: unknown;
}

/**
 * Desfecho da RPC `registrar_intencao_escrita_nfe` (PR C). `ok` = intenção gravada (e trégua do método reservada)
 * na MESMA transação que conferiu posse, época, armazém, status, identidade, itens e conversão. Recusa = nada
 * gravado, nada a enviar: `lock`/`epoca` = outra execução é a dona; `tregua` = o método está em trégua nesta conta.
 */
export type ResultadoIntencao = { ok: true } | { ok: false; motivo: string; esperaMs?: number; erro?: string };

/** Acesso ao banco, já preso à NF do pedido (e à execução, no ledger). Todo método LANÇA se o banco recusou. */
export interface RepoEfetivacao {
  /** RPC `reservar_efetivacao_nfe` (PR C): a ÉPOCA nova (fencing token) ou `null` = lock de outro. */
  reservarLock(lockTs: string, cutoff: string): Promise<number | null>;
  liberarLock(lockTs: string): Promise<void>;
  lerNfe(): Promise<NfeRow | null>;
  lerItens(): Promise<ItemApp[]>;
  /**
   * Grava a INTENÇÃO de uma escrita só se o lock e a época ainda são meus, numa transação (RPC
   * `registrar_intencao_escrita_nfe`, PR C). Recusa = nada gravado, nada enviado.
   * Lança se o banco recusou — inclusive a 2ª intenção de Concluir da NF (índice único).
   */
  registrarIntencao(lockTs: string, epoca: number, linha: LinhaLedger): Promise<ResultadoIntencao>;
  /**
   * Trégua do Omie coordenada no BANCO (PR C, RPC `omie_tregua_reservar`): a trava REDUNDANT é por método e
   * conta, entre TODAS as execuções. `0` = reservada para esta execução; senão, ms até a trégua vencer.
   */
  reservarTregua(conta: string, metodo: string): Promise<number>;
  /** Fim da chamada: a trégua conta daqui (61s). Só a dona libera; falha só atrasa a próxima. */
  liberarTregua(conta: string, metodo: string): Promise<void>;
  /** UPDATE condicionado a `efetivacao_lock_at = lockTs`; lança se o banco recusou ou se ≠ 1 linha. */
  /** `statusEsperado`: compare-and-update — falha se o status mudou desde a leitura (conferência concorrente). */
  atualizarNfe(lockTs: string, patch: Record<string, unknown>, statusEsperado?: string): Promise<void>;
  registrar(linha: LinhaLedger): Promise<void>;
  /** Ledger de ESCRITA desta NF (alterar/etapa/concluir), do mais recente para o mais antigo. */
  historicoEscrita(): Promise<RegistroLedger[]>;
  /**
   * Roda de novo o decisor canônico de conversão (`recebimento_resolver_conversao`) para o item, com os
   * argumentos do importador (conta, CNPJ do emitente, emissão da NF) e a evidência gravada.
   * `null` = o decisor não devolveu linha. Lança se o banco recusou. Codex 1.5 P1.10.
   */
  redecidirConversao(item: ItemApp, evidenciaOmie: Record<string, unknown>): Promise<DecisaoConversao | null>;
}

export interface DepsEfetivacao {
  repo: RepoEfetivacao;
  /** `deadline` = instante absoluto (ms) além do qual o transporte não chama (Codex 1.5-B P1.6). */
  omie(metodo: string, param: Record<string, unknown>, cred: Credenciais, conta: string, deadline: number): Promise<OmieCallResult>;
  /** `ConsultarProduto` (geral/produtos) — leitura do cadastro, para a política de lote (1.5). */
  omieProduto(param: Record<string, unknown>, cred: Credenciais, conta: string, deadline: number): Promise<OmieCallResult>;
  credenciais(armazem: string | null): Credenciais | null;
  agora(): Date;
  dormir(ms: number): Promise<void>;
  /** Id ÚNICO da execução (o UUID que o index.ts grava em `execucao_id`) — pareia pendência, resolução e
   * evidência no ledger. NUNCA o `lockTs`: duas execuções no mesmo milissegundo colidiam (Codex 1.5-B P0 7ª
   * rodada). Padrão: UUID novo. */
  execucaoId?: string;
  /** Instante (ms) da ENTRADA da requisição — os prazos contam daqui, não do lock. Padrão: agora. */
  inicio?: number;
  /** SÓ para teste: a produção (index.ts) não passa e vale `ARMAZENS_COM_ESCRITA` (vazia no 1.5). */
  armazensComEscrita?: readonly string[];
  /**
   * Chamada do cron `recebimento-confirmacao` (PR C): só `reconciliar`, só NF parcial aguardando confirmação
   * (revalidado aqui, sob o lock), e uma recusa não sobrescreve o motivo persistido.
   */
  viaCron?: boolean;
}

export interface RespostaFluxo { http: number; body: Record<string, unknown>; }

/** O `error` do supabase-js é objeto PLANO: `String()` nele rende "[object Object]" (#1642). */
function msgErro(e: unknown): string {
  return mensagemDeErro(e) ?? "erro sem mensagem";
}

export async function efetivarNfe(corpo: Record<string, unknown>, nfeId: string, deps: DepsEfetivacao): Promise<RespostaFluxo> {
  const inicio = deps.inicio ?? deps.agora().getTime();
  const acao = lerAcao(corpo);
  if (!acao) return { http: 400, body: { error: 'acao inválida (use "efetivar" ou "reconciliar")' } };
  const { repo } = deps;

  const lockTs = deps.agora().toISOString();
  const cutoff = new Date(deps.agora().getTime() - LOCK_TTL_MIN * 60_000).toISOString();
  if (deps.viaCron && acao !== "reconciliar") return { http: 403, body: { error: "o cron só reconcilia" } };
  let epoca: number | null;
  try {
    epoca = await repo.reservarLock(lockTs, cutoff);
  } catch (e) {
    console.error("[omie-nfe-recebimento] erro ao reservar a efetivação:", msgErro(e));
    return { http: 500, body: { error: "Erro ao reservar a efetivação" } };
  }
  if (epoca == null) return { http: 409, body: { error: "Efetivação já em andamento para esta NF-e", modo: "lock" } };

  const ctx: CtxPendencia = { execucao: deps.execucaoId ?? crypto.randomUUID(), pendente: false, tentativa: 0, evidenciaPerdida: false };
  try {
    const r = await efetivarComLock(acao, nfeId, lockTs, epoca, inicio, deps, ctx);
    // Fecha a pendência desta execução (founder, 2026-12-19): só se nenhuma consulta viu S sem deixar registro
    // durável. Não gravou → a pendência fica aberta e a próxima execução trava a NF (fail-closed).
    if (ctx.pendente && !ctx.evidenciaPerdida) {
      try {
        await repo.registrar({ tentativa: ctx.tentativa, operacao: "consulta_resolvida", sucesso: true, fase: "resultado", detalhe: { execucao: ctx.execucao } });
      } catch (e) {
        console.error("[omie-nfe-recebimento] pendência não fechada (a próxima execução trava a NF):", msgErro(e));
        r.body = { ...r.body, ledger_incompleto: true };
      }
    }
    return r;
  } finally {
    // libera só se ainda é o MEU (compare-and-clear). Falha aqui só atrasa a próxima até o TTL.
    try {
      await repo.liberarLock(lockTs);
    } catch (e) {
      console.error("[omie-nfe-recebimento] lock não liberado (expira no TTL):", msgErro(e));
    }
  }
}

/**
 * Pendência de consulta (founder, 2026-12-19 — Codex 1.5-B P0.2 6ª rodada): `consulta_pendente` é gravada ANTES
 * da 1ª ConsultarRecebimento e `consulta_resolvida` ao fim, salvo se uma consulta viu a NF recebida e NEM o
 * ledger NEM a marca gravaram. Pendência de outra execução sem resolução = "pode ter visto recebida": trava.
 */
interface CtxPendencia { execucao: string; pendente: boolean; tentativa: number; evidenciaPerdida: boolean; }

async function efetivarComLock(acao: "efetivar" | "reconciliar", nfeId: string, lockTs: string, epoca: number, inicio: number, deps: DepsEfetivacao, ctx: CtxPendencia): Promise<RespostaFluxo> {
  const { repo } = deps;
  const ledger = { incompleto: false };
  const deadline = inicio + TETO_SINCRONO_MS;

  let nfe: NfeRow | null;
  try {
    nfe = await repo.lerNfe();
  } catch (e) {
    return { http: 500, body: { error: `Erro ao ler a NF-e: ${msgErro(e)}` } };
  }
  if (!nfe) return { http: 404, body: { error: "NF-e não encontrada" } };
  if (nfe.omie_id_receb == null) return { http: 400, body: { error: "omie_id_receb ausente — NF-e não importada pelo Omie" } };
  const nIdReceb = nfe.omie_id_receb;
  // Elegibilidade do cron revalidada SOB O LOCK (Codex PR C): entre a seleção do job e aqui, um humano pode ter
  // reconciliado, descartado ou mudado a NF. Fora do escopo = nada consultado, nada gravado.
  if (deps.viaCron && (nfe.status !== "efetivacao_parcial" || !nfe.aguardando_confirmacao_desde)) {
    return { http: 200, body: { nfe_recebimento_id: nfeId, success: false, modo: "fora_do_escopo_do_cron" } };
  }

  const creds = deps.credenciais(nfe.armazem);
  if (!creds) {
    return { http: 500, body: { error: `Sem credencial Omie para o armazém "${nfe.armazem ?? "?"}" — nada foi enviado` } };
  }
  const conta = (nfe.armazem ?? "").toUpperCase();
  const tentativa = (nfe.efetivacao_tentativas ?? 0) + 1;
  try {
    await repo.atualizarNfe(lockTs, { efetivacao_tentativas: tentativa });
  } catch (e) {
    return { http: 500, body: { error: `Não consegui registrar a tentativa — nada foi enviado ao Omie (${msgErro(e)})` } };
  }

  const base = { nfe_recebimento_id: nfeId, numero_nfe: nfe.numero_nfe, acao };
  /** A NF carrega a marca durável de "recebida vista" (de uma execução anterior ou desta)? */
  // Prefixo RESERVADO (Codex 1.5-B P2 6ª rodada): `includes()` sobre texto livre aceitava a marca citada no meio
  // de uma mensagem de erro. `motivo()` sempre a põe no início.
  let vistaPersistida = (nfe.efetivacao_erro ?? "").startsWith(MARCA_RECEBIDA_VISTA);
  const vistaPersistidaAntes = vistaPersistida;
  /** Todo motivo gravado preserva a marca durável. */
  const motivo = (texto: string): string => (vistaPersistida && !texto.startsWith(MARCA_RECEBIDA_VISTA) ? `${MARCA_RECEBIDA_VISTA} ${texto}` : texto);
  const extras = () => (ledger.incompleto ? { ledger_incompleto: true } : {});
  const responder = (body: { success: boolean; modo: string } & Record<string, unknown>): RespostaFluxo => {
    const b = { ...base, ...body, ...extras() };
    return { http: statusHttpEfetivacao(b), body: b };
  };
  const estadoNaoGravado = (efeito: string, e: unknown): RespostaFluxo => {
    console.error(`[omie-nfe-recebimento] estado não gravado após ${efeito}:`, msgErro(e));
    return {
      http: 500,
      body: {
        ...base, success: false, modo: "estado_nao_gravado", ...extras(),
        erro: `${efeito}, mas o app não gravou o estado — use Reprocessar: a próxima chamada consulta o Omie antes de escrever`,
      },
    };
  };
  const registrar = async (linha: Omit<LinhaLedger, "tentativa">) => {
    try {
      await repo.registrar({ tentativa, ...linha });
    } catch (e) {
      ledger.incompleto = true;
      console.error(`[omie-nfe-recebimento] ledger (${linha.operacao}/${linha.fase}) não gravou:`, msgErro(e));
    }
  };
  /** Recusa SEM efeito no Omie: status inalterado; só o motivo e o ledger. */
  const recusar = async (operacao: string, erro: string, modo = "recusado"): Promise<RespostaFluxo> => {
    await registrar({ operacao, sucesso: false, erro, fase: "resultado" });
    // O cron não sobrescreve o motivo persistido (Codex PR C): uma falha transitória às 3h apagaria a orientação
    // que o humano lê na tela. O ledger guarda a recusa.
    if (deps.viaCron) return responder({ success: false, modo, erro });
    try {
      await repo.atualizarNfe(lockTs, { efetivacao_erro: motivo(`${operacao}: ${erro}`) });
    } catch (e) {
      ledger.incompleto = true;
      console.error("[omie-nfe-recebimento] efetivacao_erro não gravou:", msgErro(e));
    }
    return responder({ success: false, modo, erro });
  };
  /** Para com o status decidido pelo que JÁ tem efeito (parcial) — e diz por quê. */
  const parar = async (flags: PassoFlags, falhas: { operacao: string; erro: string }[], efeitoPossivel: boolean): Promise<RespostaFluxo> => {
    const status = decidirStatusEfetivacao(flags, efeitoPossivel);
    const erro = resumirErros(falhas);
    try {
      // Compare-and-update pelo status lido (Codex código 1.5 P1.5): uma divergência gravada pela
      // conferência no meio não é sobrescrita por "parcial".
      await repo.atualizarNfe(lockTs, { status, efetivacao_erro: motivo(erro) }, nfe.status ?? "");
    } catch (e) {
      return estadoNaoGravado(`efetivação interrompida (${status})`, e);
    }
    return responder({ success: false, modo: status, erro });
  };

  /**
   * Trégua do Omie coordenada no BANCO (PR C): antes de toda ConsultarRecebimento, a reserva do método nesta conta
   * (as escritas reservam na RPC da intenção, na mesma transação). Espera dentro do prazo; não cabendo, devolve
   * o MESMO desfecho de um REDUNDANT do Omie — transitório, status intacto, nada chamado.
   */
  const reservarConsulta = async (): Promise<string | null> => {
    for (let t = 0; t < 3; t++) {
      let espera: number;
      try {
        espera = await repo.reservarTregua(conta, "ConsultarRecebimento");
      } catch (e) {
        return `REDUNDANT — a trégua do Omie não pôde ser reservada no banco (${msgErro(e)}); nada consultado`;
      }
      if (espera <= 0) return null;
      if (deps.agora().getTime() + espera - inicio > PRAZO_ESPERA_MS) break;
      await deps.dormir(espera);
    }
    return ERRO_TREGUA_BANCO;
  };
  const callReceb = async (metodo: string, param: Record<string, unknown>): Promise<OmieCallResult> => {
    if (metodo === "ConsultarRecebimento") {
      const recusa = await reservarConsulta();
      if (recusa) return { error: false, data: { faultstring: recusa } };
    }
    try {
      return await deps.omie(metodo, param, creds, conta, deadline);
    } finally {
      // A resposta nunca fica escondida atrás da liberação (Codex PR C): falhou, a reserva provisória vence sozinha.
      try {
        await repo.liberarTregua(conta, metodo);
      } catch (e) {
        console.error(`[omie-nfe-recebimento] trégua de ${metodo} não liberada (vence sozinha):`, msgErro(e));
      }
    }
  };
  /** Fim da última `ConsultarRecebimento` desta execução — a trava do Omie é por MÉTODO e conta. */
  let ultimaConsultaReceb = 0;
  /**
   * INÍCIO da última `ConsultarRecebimento` (Codex 1.5-B P0 3ª rodada): é a idade da INFORMAÇÃO — o tempo
   * em trânsito da resposta não a rejuvenesce. Frescor mede daqui; a trégua (trava) mede do fim.
   */
  let inicioUltimaConsulta = 0;
  /**
   * ORDEM dos eventos nesta chamada (contador monotônico, não relógio: duas leituras no mesmo milissegundo
   * empatariam). `fimProduto` = ordem do FIM do cadastro de cada produto; `ordemInicioConsulta` = ordem do
   * INÍCIO da última ConsultarRecebimento. A decisora vale só se começou depois de todo o cadastro.
   */
  let ordemEvento = 0;
  let ordemInicioConsulta = 0;
  const fimProduto = new Map<number, number>();
  const consultar = async (param: Record<string, unknown>) => {
    const comeco = deps.agora().getTime();
    const ordem = ++ordemEvento;
    const r = await callReceb("ConsultarRecebimento", param);
    inicioUltimaConsulta = comeco;
    ordemInicioConsulta = ordem;
    ultimaConsultaReceb = deps.agora().getTime();
    return { cls: classificarRespostaOmie({ httpOk: !r.error, status: r.error ? r.status : 200, body: r.data }), data: r.data };
  };
  /**
   * Espera a trégua do Omie desde `desde` (Codex 1.5 P1-D). `false` = a espera passaria de
   * `PRAZO_ESPERA_MS` desde o início desta execução: não dorme, e quem chama adia.
   */
  const esperarTregua = async (desde: number): Promise<boolean> => {
    const espera = desde + TREGUA_MS - deps.agora().getTime();
    if (espera <= 0) return true;
    if (deps.agora().getTime() + espera - inicio > PRAZO_ESPERA_MS) return false;
    await deps.dormir(espera);
    return true;
  };

  /** `consultadoEm` = INÍCIO da consulta mais antiga da rodada (Codex 1.5-B P2 4ª rodada: o ledger mentia a idade). */
  type Politica = { tipo: "ok"; produtos: Record<string, "N">; consultadoEm: number } | { tipo: "throttle" } | { tipo: "recusa"; erro: string };
  /**
   * Cadastro de cada produto DISTINTO, com a credencial da NF — UMA rodada por chamada (contrato "cadastro
   * nesta chamada", founder 2026-12-19): ela vale para as escritas desta chamada desde que a consulta
   * decisora do recebimento comece DEPOIS dela. Primeira recusa para tudo.
   */
  const consultarPoliticaLote = async (ids: number[]): Promise<Politica> => {
    const produtos: Record<string, "N"> = {};
    let consultadoEm = Number.POSITIVE_INFINITY;
    for (const id of [...ids].sort((a, b) => a - b)) {
      consultadoEm = Math.min(consultadoEm, deps.agora().getTime());
      const r = await deps.omieProduto({ codigo_produto: id }, creds, conta, deadline);
      fimProduto.set(id, ++ordemEvento);
      const cls = classificarRespostaOmie({ httpOk: !r.error, status: r.error ? r.status : 200, body: r.data });
      if (!cls.sucesso && ehRedundante(cls.erro)) return { tipo: "throttle" };
      if (!cls.sucesso) return { tipo: "recusa", erro: `produto ${id}: consulta do cadastro falhou (${cls.erro ?? "erro"})` };
      const av = avaliarLoteDoProduto(r.data, id);
      if (!av.ok) return { tipo: "recusa", erro: av.erro };
      produtos[String(id)] = av.produtoLote;
    }
    await registrar({
      operacao: "politica_lote",
      sucesso: true, fase: "resultado", detalhe: { produtos, consultado_em: new Date(consultadoEm).toISOString() },
    });
    return { tipo: "ok", produtos, consultadoEm };
  };

  // ── 1. Consultar ANTES ──
  const chave = nfe.chave_acesso;
  const MSG_EVIDENCIA = "o Omie mostra a NF recebida e o app não conseguiu gravar essa evidência — nada foi alterado nem enviado; use Reprocessar";
  /**
   * Toda consulta com identidade validada que VÊ a NF recebida vira evidência no ledger ANTES de qualquer
   * outra gravação (Codex 1.5-B P0 4ª rodada e P0.2 5ª rodada: a evidência da consulta inicial sumia quando
   * o UPDATE para efetivado falhava, e uma leitura regressiva depois deixava sair o Concluir — a 2ª entrada
   * de estoque). Gravação ESTRITA: `false` = não gravou, e quem chama não segue para escrita nenhuma.
   * Roda sobre o CORPO de toda resposta, ANTES da recusa por classificação (Codex 1.5-B P0.1 6ª rodada: uma
   * leitura S com código de status malformado era recusada sem deixar evidência): a leitura malformada não
   * AUTORIZA nada, mas um S com identidade válida é evidência defensiva.
   */
  let motivoManualTrocado = false;
  /**
   * Troca o motivo interno obsoleto que manda receber no Omie. Até 2 tentativas (Codex 1.5-B P1 residual 9ª
   * rodada: uma falha transitória antes de uma saída antecipada, ex. REDUNDANT, deixava a orientação velha).
   * A flag só vale DEPOIS de gravar (P1.1 8ª rodada). Duas falhas: `ledger_incompleto`, e quem chama segue.
   */
  const trocarMotivoManual = async (texto: string): Promise<void> => {
    for (let t = 1; t <= 2; t++) {
      try {
        await repo.atualizarNfe(lockTs, { efetivacao_erro: motivo(texto) });
        motivoManualTrocado = true;
        return;
      } catch (e3) {
        console.error(`[omie-nfe-recebimento] motivo obsoleto não trocado (tentativa ${t}):`, msgErro(e3));
      }
    }
    ledger.incompleto = true;
  };
  const notarSeRecebida = async (est: ReturnType<typeof extrairEstadoConsulta>, origem: string): Promise<boolean> => {
    if (est.cRecebido !== "S" || !validarIdentidade(est, { nIdReceb, chaveAcesso: chave }).ok) return true;
    try {
      await repo.registrar({ tentativa, operacao: "omie_recebida_vista", sucesso: true, fase: "resultado", detalhe: { origem, etapa: est.cEtapa, execucao: ctx.execucao } });
      // A orientação persistida de receber no Omie ficou obsoleta (Codex 1.5-B P1.4 7ª rodada): também quando a
      // chamada sai cedo (REDUNDANT/recusa) depois de ver S. Uma vez por chamada; falha não bloqueia.
      if (!motivoManualTrocado && ehMotivoReceberManualObsoleto(nfe.efetivacao_erro)) {
        await trocarMotivoManual(`${origem}: ${MSG_RECEBIDA_TROCA}`);
      }
      return true;
    } catch (e) {
      ledger.incompleto = true;
      console.error("[omie-nfe-recebimento] evidência de recebida não gravou:", msgErro(e));
      // Fallback durável: a marca no motivo. Se nem isso gravar, nada mais é durável — e nada é enviado.
      vistaPersistida = true;
      try {
        await repo.atualizarNfe(lockTs, { efetivacao_erro: motivo(MSG_EVIDENCIA) });
      } catch (e2) {
        console.error("[omie-nfe-recebimento] marca de recebida vista não gravou:", msgErro(e2));
        ctx.evidenciaPerdida = true; // a pendência desta execução fica aberta: a próxima trava
      }
      return false;
    }
  };
  try {
    await repo.registrar({ tentativa, operacao: "consulta_pendente", sucesso: true, fase: "resultado", detalhe: { execucao: ctx.execucao } });
  } catch (e) {
    return { http: 500, body: { ...base, success: false, modo: "pendencia_nao_gravada", erro: `não consegui registrar a consulta — nada foi consultado nem enviado ao Omie (${msgErro(e)})` } };
  }
  ctx.pendente = true;
  ctx.tentativa = tentativa;
  const c1 = await consultar(chave ? { nIdReceb, cChaveNfe: chave } : { nIdReceb });
  const estado = extrairEstadoConsulta(c1.data);
  if (!(await notarSeRecebida(estado, "consultar"))) return responder({ success: false, modo: "evidencia_nao_gravada", erro: MSG_EVIDENCIA });
  await registrar({ operacao: "consultar", sucesso: c1.cls.sucesso, erro: c1.cls.erro, omie_status: c1.cls.omieStatus, fase: "resultado" });
  if (!c1.cls.sucesso && ehRedundante(c1.cls.erro)) {
    // Trégua anti-redundância do Omie (mesma consulta <60s) é TRANSITÓRIA — não mexe no status.
    return responder({ success: false, modo: "throttle", erro: "Omie em trégua de consulta (~60s) — tente novamente em instantes" });
  }
  if (!c1.cls.sucesso) return await recusar("consultar", c1.cls.erro ?? "erro na consulta");

  // ── 2. Identidade (chave obrigatória) ──
  const ident = validarIdentidade(estado, { nIdReceb, chaveAcesso: chave });
  if (!ident.ok) return await recusar("identidade", ident.erro ?? "identidade não confere");
  const chaveAcesso = chave as string;
  const identidade = { conta, nIdReceb, chave: chaveAcesso };


  const flags: PassoFlags = {
    alterarOk: nfe.alterar_recebimento_ok ?? false,
    etapaOk: nfe.alterar_etapa_ok ?? false,
    concluirOk: nfe.concluir_recebimento_ok ?? false,
  };
  let historico: RegistroLedger[];
  try {
    historico = await repo.historicoEscrita();
    // Prova de completude extra: a pendência DESTA execução acabou de ser gravada e tem de estar na leitura.
    if (!historico.some((r) => r.operacao === "consulta_pendente" && asStr(asRecord(r.detalhe).execucao) === ctx.execucao)) {
      throw new Error("a pendência desta execução não veio na leitura — histórico incompleto");
    }
  } catch (e) {
    // Recusa SEM sobrescrever o motivo (Codex 1.5-B P1 9ª rodada): uma divergência legítima ou a orientação de
    // segurança recém-gravada ficam. Só um motivo interno que ainda manda receber no Omie é trocado.
    const erro = `leitura do ledger falhou (fail-closed): ${msgErro(e)}`;
    await registrar({ operacao: "ler_ledger", sucesso: false, erro, fase: "resultado" });
    if (!motivoManualTrocado && ehMotivoReceberManualObsoleto(nfe.efetivacao_erro)) {
      await trocarMotivoManual(`ler_ledger: ${MSG_LEITURA_INCOMPLETA}`);
    }
    return responder({ success: false, modo: "recusado", erro });
  }
  // O Omie JÁ mostrou esta NF recebida antes? (Codex 1.5-B P1.8 3ª rodada) Toda linha `reconciliado` nasce
  // de uma consulta com cRecebido=S. É evidência que prevalece sobre uma leitura posterior "aberta".
  const EVIDENCIA_RECEBIDA = ["reconciliado", "omie_recebida_vista"];
  // Só a evidência de execuções ANTERIORES: a desta chamada (consulta inicial) não é "mostrou antes".
  const jaVistaRecebida = vistaPersistidaAntes ||
    historico.some((r) => EVIDENCIA_RECEBIDA.includes(r.operacao) && asRecord(r.detalhe).execucao !== ctx.execucao);
  const PENDENCIA = ["consulta_pendente", "consulta_resolvida"];
  const execucaoDe = (r: RegistroLedger) => asStr(asRecord(r.detalhe).execucao);
  const resolvidas = new Set(historico.filter((r) => r.operacao === "consulta_resolvida").map(execucaoDe));
  const pendenciaAberta = historico.some((r) => r.operacao === "consulta_pendente" && execucaoDe(r) !== ctx.execucao && !resolvidas.has(execucaoDe(r)));
  historico = historico.filter((r) => !EVIDENCIA_RECEBIDA.includes(r.operacao) && !PENDENCIA.includes(r.operacao));
  const intencaoAlterar = historico.find((r) => r.operacao === "alterar_recebimento" && r.fase === "intencao");
  // "O app escreveu" é PROVA no ledger (toda escrita nova grava intenção antes), não as flags: a
  // reconciliação — esta e a do cron — liga as 3 flags sem escrever nada (Codex código P1.1).
  const appJaEscreveu = historico.length > 0;
  const houveIntencao = historico.some((r) => r.fase === "intencao");
  // Identidade de TODAS as intenções de escrita (Codex código 1.5 P1.4): uma só intenção de outra
  // conta/recebimento/chave — de Alterar, Etapa ou Concluir — torna o histórico contraditório, e nada
  // dele é reaproveitado nem serve de prova para reconciliar.
  const identidadeContraditoria = historico.some((r) => r.fase === "intencao" && !mesmaIdentidadeDaIntencao(r.detalhe, identidade));
  const pretendidosConfiaveis = !identidadeContraditoria && intencaoAlterar ? pretendidosDaIntencao(intencaoAlterar.detalhe) : null;
  const MSG_SEM_INTENCAO_CONFIAVEL = identidadeContraditoria
    ? "o histórico tem intenção de escrita de outra conta/recebimento/chave"
    : "o app escreveu nesta NF, mas não há intenção legível para confrontar";
  // Flags de passo ligadas pela METADE e nenhuma escrita no ledger: histórico INCONCLUSIVO (o escritor
  // antigo gravava o ledger em best-effort). A reconciliação liga as 3 juntas — metade não é ela (Codex P1-A).
  const qtdFlags = [flags.alterarOk, flags.etapaOk, flags.concluirOk].filter(Boolean).length;
  const historicoInconclusivo = !appJaEscreveu && qtdFlags > 0 && qtdFlags < 3;

  // ── 3. Bifurcação pelo estado no Omie ──
  const situacao = decidirAcaoRecebimento(estado);
  if (situacao === "cancelada") return await recusar("cancelada", "NF cancelada no Omie — nada foi enviado", "cancelada");

  if (situacao === "recebida") {
    if (historicoInconclusivo) {
      return await recusar("historico_inconclusivo", "passos marcados pela metade sem registro de escrita no app — confira no Omie; nada foi alterado");
    }
    // Idempotente: já efetivada e o Omie confirma recebida → nada a mudar (nem o efetivado_at). Mas, com
    // intenção do app no ledger, o Omie ainda tem de bater com ela (Codex P1-B): divergência é sinalizada
    // (motivo gravado, status histórico preservado), nunca "reconciliado".
    if (nfe.status === "efetivado") {
      if (houveIntencao) {
        const confE = pretendidosConfiaveis
          ? confrontarComPretendidos(estado, { nIdReceb, chaveAcesso, pretendidos: pretendidosConfiaveis, recebido: "S" })
          : { confirmado: false, divergencias: [MSG_SEM_INTENCAO_CONFIAVEL] };
        if (!confE.confirmado) {
          return await recusar("pos_efetivacao", `efetivada, mas o Omie hoje diverge do que o app pediu: ${confE.divergencias.join(" | ")}`);
        }
      }
      await registrar({ operacao: "reconciliado", sucesso: true, fase: "resultado", detalhe: { ja_efetivada: true } });
      return responder({ success: true, modo: "reconciliado" });
    }
    if (appJaEscreveu) {
      // O app escreveu nesta NF: "recebida" só vale com o que o app pediu.
      const conf = pretendidosConfiaveis
        ? confrontarComPretendidos(estado, { nIdReceb, chaveAcesso, pretendidos: pretendidosConfiaveis, recebido: "S" })
        : { confirmado: false, divergencias: [MSG_SEM_INTENCAO_CONFIAVEL] };
      if (!conf.confirmado) {
        await registrar({ operacao: "reconciliado", sucesso: false, erro: conf.divergencias.join(" | "), fase: "resultado", detalhe: { com_intencao: true } });
        try {
          await repo.atualizarNfe(lockTs, { status: "efetivacao_parcial", efetivacao_erro: motivo(resumirErros(conf.divergencias.map((d) => ({ operacao: "reconsulta", erro: d })))) }, nfe.status ?? "");
        } catch (e) {
          return estadoNaoGravado("NF recebida no Omie com divergência", e);
        }
        return responder({ success: false, modo: "efetivacao_parcial", divergencias: conf.divergencias });
      }
    }
    try {
      // Compare-and-update pelo status lido (Codex P1.4): se a conferência mudou a NF no meio (ex.: virou
      // divergencia), o UPDATE não pega e nada é sobrescrito.
      await repo.atualizarNfe(lockTs, {
        status: "efetivado", efetivado_at: deps.agora().toISOString(),
        alterar_recebimento_ok: true, alterar_etapa_ok: true, concluir_recebimento_ok: true, efetivacao_erro: null,
      }, nfe.status ?? "");
    } catch (e) {
      return estadoNaoGravado("NF já recebida no Omie", e);
    }
    // Sucesso só DEPOIS do UPDATE gravado (Codex P2): antes, o ledger dizia "reconciliado" num estado_nao_gravado.
    await registrar({ operacao: "reconciliado", sucesso: true, fase: "resultado", ...(appJaEscreveu ? { detalhe: { com_intencao: true } } : {}) });
    return responder({ success: true, modo: "reconciliado" });
  }
  // NF já efetivada também é evidência (Codex 1.5-B P1.8 4ª rodada): efetivadas antigas não têm `reconciliado`.
  if ((situacao === "aberta" || situacao === "inconsistente" || situacao === "desconhecido") && (jaVistaRecebida || nfe.status === "efetivado" || pendenciaAberta)) {
    // Leitura regressiva: nada aqui orienta receber (seria a 2ª entrada) e nada sobrescreve o status nem o
    // motivo persistido legítimo (ex.: a divergência que a reconciliação gravou). Um humano confere no Omie.
    // Pendência aberta de outra execução = ela pode ter visto a NF recebida sem registrar: trava igual.
    const vista = jaVistaRecebida || nfe.status === "efetivado";
    const erro = vista
      ? "o Omie já mostrou esta NF recebida antes e agora não mostra — NÃO receba de novo; confira no Omie"
      : "uma execução anterior consultou o Omie e não conseguiu registrar o que viu — a NF fica travada no app; NÃO receba de novo sem conferir no Omie (se já está recebida lá, use \"Já recebida no Omie?\")";
    await registrar({ operacao: "leitura_regressiva", sucesso: false, erro, fase: "resultado", detalhe: { situacao, ...(vista ? {} : { pendencia: true }) } });
    // Exceção (Codex 1.5-B P1.4 6ª rodada): um motivo persistido que ORIENTA receber no Omie ficou obsoleto
    // (a tela o exibe) e contradiz esta resposta. Ele, e só ele, é trocado por esta orientação.
    if (!motivoManualTrocado && ehMotivoReceberManualObsoleto(nfe.efetivacao_erro)) {
      try {
        await repo.atualizarNfe(lockTs, { efetivacao_erro: motivo(`leitura_regressiva: ${erro}`) });
      } catch (e) {
        ledger.incompleto = true;
        console.error("[omie-nfe-recebimento] motivo obsoleto não trocado:", msgErro(e));
      }
    }
    return responder({ success: false, modo: "recusado", erro });
  }
  if ((situacao === "inconsistente" || situacao === "desconhecido" || (situacao === "aberta" && acao !== "efetivar")) && concluirFoiPedido(historico)) {
    // O app JÁ pediu a conclusão (Codex 1.5-B P1.8, 2ª rodada: ANTES do ramo inconsistente, nas duas
    // ações): o Omie ainda não mostra recebida, e "receba no Omie" orientaria uma 2ª entrada manual de
    // estoque. `efetivar` para em parcial como o passo 4 (P2-A); `reconciliar` só consulta — status
    // intacto, e o motivo persistido troca para a orientação de esperar.
    const erro = "o app já pediu a conclusão desta NF e o Omie ainda não mostra recebida — NÃO receba manualmente no Omie; tente de novo em 1 minuto";
    if (acao === "efetivar") return await parar(flags, [{ operacao: "concluir_recebimento", erro }], true);
    await registrar({ operacao: "reconciliar", sucesso: false, erro, fase: "resultado", detalhe: { conclusao_pedida: true, situacao } });
    if (deps.viaCron) return responder({ success: false, modo: "efetivacao_parcial", aguardando_confirmacao: true, erro });
    try {
      await repo.atualizarNfe(lockTs, { efetivacao_erro: motivo(`concluir_recebimento: ${erro}`) });
    } catch (e) {
      ledger.incompleto = true;
      console.error("[omie-nfe-recebimento] efetivacao_erro não gravou:", msgErro(e));
    }
    return responder({ success: false, modo: "efetivacao_parcial", aguardando_confirmacao: true, erro });
  }
  // Inconclusivo não é "aberta" (Codex código P2.2): recusa com o motivo, status intacto.
  if (situacao === "inconsistente") return await recusar("inconsistente", "etapa 80 sem cRecebido=S no Omie — requer recebimento manual no Omie");
  if (situacao === "desconhecido") {
    return await recusar("estado_omie", `estado da NF no Omie desconhecido (recebido ${estado.cRecebido ?? "?"}, cancelada ${estado.cCancelada ?? "?"}) — nada foi enviado`);
  }
  if (acao !== "efetivar") {
    // Só consulta. Aberta no Omie não é falha de ninguém: a NF segue no status em que estava.
    await registrar({ operacao: "reconciliar", sucesso: false, erro: "ainda aberta no Omie", fase: "resultado" });
    return responder({ success: false, modo: "aberta_no_omie", erro: "A NF-e ainda não foi recebida no Omie" });
  }

  // ── 4. Conclusão anterior ANTES de gates e itens (Codex P2-A) ──
  // Qualquer pedido anterior de Concluir: o Omie pode ter dado entrada e ainda não mostrar. Antes, uma
  // recusa de gate/itens saía primeiro e a NF ficava no status de antes, como se nada tivesse sido pedido.
  if (concluirFoiPedido(historico)) {
    return await parar(flags, [{ operacao: "concluir_recebimento", erro: MSG_CONCLUIR_SEM_DESFECHO }], true);
  }
  // Concluir anterior comprovadamente NÃO enviado (par intenção→não enviado): o banco só aceita UMA
  // intenção de Concluir por NF (uq_nfe_concluir_intencao) — o 2º pedido ficou ADIADO (PR C: a época
  // é fencing token, não reabre o Concluir). A saída segura é a manual: nada chegou ao Omie, então receber lá não é 2ª entrada de estoque.
  // ANTES de qualquer SET (Codex 1.5-B P1.6 3ª rodada): reenviar a Etapa só para depois mandar concluir
  // à mão desfazia uma mudança humana no Omie.
  if (historico.some((r) => r.operacao === "concluir_recebimento" && r.fase === "intencao")) {
    return await parar(flags, [{ operacao: "concluir_recebimento", erro: MSG_CONCLUIR_NAO_ENVIADO }], true);
  }
  /**
   * Recusa ANTES de escrever nesta chamada. Sem intenção no histórico, o status fica intacto. Com
   * intenção, o Omie pode ter o efeito de uma tentativa anterior: a recusa vira `efetivacao_parcial`
   * (Codex P2-A) — nunca o status "limpo" de antes.
   */
  const recusarAntesDeEscrever = async (operacao: string, erro: string, modo?: string): Promise<RespostaFluxo> =>
    houveIntencao ? await parar(flags, [{ operacao, erro }], true) : await recusar(operacao, erro, modo);

  // Escrita no Omie desligada por armazém (1.5: lista VAZIA até os pré-requisitos fecharem). Recusa
  // antes de ler itens. Sem intenção anterior o status não muda (a NF segue conferida, e "Já recebida
  // no Omie?" reconcilia); com intenção, vira parcial como toda recusa (Codex código 1.5 P2.1).
  if (!escritaHabilitada(nfe.armazem, deps.armazensComEscrita ?? ARMAZENS_COM_ESCRITA)) {
    return await recusarAntesDeEscrever("escrita_desligada", `escrita no Omie pelo app ainda desligada para o armazém ${conta || "?"} — receba a NF no Omie e use "Já recebida no Omie?"`, "escrita_desligada");
  }

  // ── 5. Gates e itens, ANTES de qualquer write ──
  let itensApp: ItemApp[];
  try {
    itensApp = await repo.lerItens();
  } catch (e) {
    return await recusarAntesDeEscrever("ler_itens", `leitura falhou (fail-closed): ${msgErro(e)}`);
  }
  const gates = validarGatesEscrita({ statusApp: nfe.status ?? "" });
  if (!gates.ok) return await recusarAntesDeEscrever("gate", gates.erro ?? "pré-condição não atendida");
  const decisao = decidirItensParaEscrita(estado.itensOmie, itensApp);
  if (!decisao.ok) return await recusarAntesDeEscrever("cruzar_itens", decisao.erro);
  const pretendidos: ItemPretendido[] = decisao.pretendidos;

  // Retomada: flag de passo só vale para a MESMA operação (Codex P1.2).
  if (flags.alterarOk || flags.etapaOk || flags.concluirOk || houveIntencao) {
    if (!pretendidosConfiaveis || !mesmosPretendidos(pretendidosConfiaveis, pretendidos)) {
      return await recusarAntesDeEscrever("retomada", "a operação a retomar não é a mesma que o app pediu antes — confira no Omie; nada foi enviado");
    }
  }

  const idsProdutos = [...new Set(pretendidos.map((p) => p.nIdProduto))];
  if (idsProdutos.length > TETO_PRODUTOS_DISTINTOS) {
    return await recusarAntesDeEscrever("capacidade", `NF com ${idsProdutos.length} produtos distintos (teto ${TETO_PRODUTOS_DISTINTOS} para a escrita pelo app) — receba no Omie e use "Já recebida no Omie?"`);
  }

  // ── 5b. Regra de conversão revalidada (Codex 1.5 P1.10) ──
  // O decisor canônico, com a MESMA evidência, tem de chegar à MESMA decisão que o item gravou: regra
  // suspensa, versão mais nova ou fator diferente desde a importação recusam. Só os itens que vão ao Omie.
  const seqsPretendidas = new Set(pretendidos.map((p) => p.nSequencia));
  const itensEscritos = itensApp.filter((i) => seqsPretendidas.has(i.sequencia));
  const verificarUma = async (item: ItemApp): Promise<string | null> => {
    const ev = evidenciaDaConversao(item.conversao_evidencia);
    if (!ev) return `seq ${item.sequencia}: sem a evidência da decisão de conversão — não há como revalidar a regra`;
    let hoje: DecisaoConversao | null;
    try {
      hoje = await repo.redecidirConversao(item, ev);
    } catch (e) {
      return `seq ${item.sequencia}: decisor de conversão falhou (fail-closed): ${msgErro(e)}`;
    }
    return confrontarConversao(item, hoje);
  };
  // Em lotes concorrentes (Codex 1.5-B 2ª rodada): em série, 100 itens a ~225ms estouravam o prazo e o
  // Reprocessar nunca avançava. O 1º erro na ordem dos itens decide (mensagem determinística).
  const verificarConversoes = async (): Promise<string | null> => {
    for (let i = 0; i < itensEscritos.length; i += CONCORRENCIA_CONVERSAO) {
      const lote = await Promise.all(itensEscritos.slice(i, i + CONCORRENCIA_CONVERSAO).map(verificarUma));
      const div = lote.find((d) => d != null);
      if (div) return div;
    }
    return null;
  };
  const convAntes = await verificarConversoes();
  if (convAntes) return await recusarAntesDeEscrever("conversao", convAntes);

  // ── 6. Política de lote (1.5): o cadastro do Omie, AO VIVO, da conta da NF ──
  // O lote escaneado no app não bloqueia mais (não vai ao Omie até a Fase 5). Bloqueia o produto que
  // CONTROLA lote no Omie: receber sem `lote_validade` deixaria o estoque sem lote. Só "N" explícito passa.
  /** Houve escrita ENVIADA ao Omie nesta chamada? Com ela, a consulta decisora anterior não vale mais. */
  let escreveuNestaChamada = false;
  const politica = await consultarPoliticaLote(idsProdutos);
  if (politica.tipo === "throttle") {
    return responder({ success: false, modo: "throttle", erro: "Omie em trégua de consulta de produto (~60s) — tente novamente em instantes" });
  }
  if (politica.tipo === "recusa") return await recusarAntesDeEscrever("politica_lote", politica.erro);
  /**
   * A consulta decisora (a ÚLTIMA ConsultarRecebimento) ainda decide? Começou depois de o cadastro de TODOS
   * os produtos terminar nesta chamada (Codex 1.5-B P0.1/P0.3/P1.4 5ª rodada: a consulta inicial, anterior
   * ao cadastro, autorizava um Concluir com a NF alterada durante o ConsultarProduto) e tem menos de
   * `folgaMs` desde o seu INÍCIO (o trânsito da resposta não rejuvenesce a informação).
   */
  const decisoraVale = (folgaMs: number): boolean =>
    idsProdutos.every((id) => (fimProduto.get(id) ?? Number.POSITIVE_INFINITY) < ordemInicioConsulta) &&
    deps.agora().getTime() - inicioUltimaConsulta < folgaMs;

  // ── 6b. Consulta decisora dos SETs: DEPOIS do cadastro, pela chave (o Omie aceita `{cChaveNfe}` sozinho,
  // medido 2026-12-19), com o mesmo estado que decidiu a escrita. A trava do Omie é por método e conta:
  // espera a trégua desde a consulta inicial.
  let estadoVigente = estado;
  const reconsultarAntesDoSet = async (): Promise<RespostaFluxo | null> => {
    if (!(await esperarTregua(ultimaConsultaReceb))) {
      return responder({ success: false, modo: "throttle", erro: "a trégua do Omie não cabe no tempo desta chamada — nada enviado; tente de novo em 1 minuto" });
    }
    const cs = await consultar({ cChaveNfe: chaveAcesso });
    const agoraOmie = extrairEstadoConsulta(cs.data);
    if (!(await notarSeRecebida(agoraOmie, "reconsultar_antes_set"))) return await recusarAntesDeEscrever("evidencia", MSG_EVIDENCIA);
    await registrar({ operacao: "reconsultar_antes_set", sucesso: cs.cls.sucesso, erro: cs.cls.erro, omie_status: cs.cls.omieStatus, fase: "resultado" });
    if (!cs.cls.sucesso && ehRedundante(cs.cls.erro)) {
      return responder({ success: false, modo: "throttle", erro: "Omie em trégua de consulta (~60s) — tente novamente em instantes" });
    }
    if (!cs.cls.sucesso) return await recusarAntesDeEscrever("reconsultar_antes_set", cs.cls.erro ?? "reconsulta falhou");
    const div = confrontarAntesDoSet(estado, agoraOmie, itensApp, pretendidos, { nIdReceb, chaveAcesso });
    estadoVigente = agoraOmie;
    if (div.length > 0) return await recusarAntesDeEscrever("reconsultar_antes_set", `a NF mudou no Omie desde a 1ª consulta: ${div.join(" | ")}`);
    return null;
  };
  if (!flags.alterarOk || !flags.etapaOk) {
    // Etapa legível antes de QUALQUER SET (Codex 1.5-B P2.9 2ª rodada) — e antes de gastar a trégua: na
    // decisora, etapa ilegível já é divergência no `confrontarAntesDoSet`.
    if (estado.cEtapa == null) return await recusarAntesDeEscrever("estado_omie", "etapa ilegível na consulta do Omie — nada foi enviado");
    const parou = await reconsultarAntesDoSet();
    if (parou) return parou;
    // Conversão de novo DEPOIS da espera e logo antes do 1º SET (Codex 1.5-B 2ª rodada): uma regra suspensa
    // durante a trégua não sai nos SETs. Só com SET de fato pendente depois da decisora (Codex 1.5-B P1.3 6ª
    // rodada): com a etapa 40 comprovada e o Alterar feito, a checagem antes do Concluir basta, e a dupla
    // estourava o prazo da retomada.
    if (!flags.alterarOk || estadoVigente.cEtapa !== "40") {
      const convSet = await verificarConversoes();
      if (convSet) return await recusarAntesDeEscrever("conversao", convSet);
    }
  }

  const falhas: { operacao: string; erro: string }[] = [];
  // Efeito de tentativa ANTERIOR conta (Codex código P1.2): com intenção no ledger, o Omie pode ter
  // aplicado — uma recusa agora é parcial, nunca "falha sem efeito".
  let efeitoPossivel = houveIntencao;
  /** `benigno` = o Omie REJEITOU dizendo que o efeito já existe ("já está na etapa", "já concluído"). */
  type Passo = { tipo: "ok" } | { tipo: "falhou" } | { tipo: "benigno"; erro: string } | { tipo: "resposta"; resposta: RespostaFluxo };

  const executarPasso = async (
    operacao: string, flagCol: string, metodo: string, param: Record<string, unknown>, detalhe: Record<string, unknown>,
  ): Promise<Passo> => {
    // ── Portão ANTES da intenção (nada gravado, nada enviado) ──
    // Sem tempo para enviar E persistir dentro do teto síncrono (Codex 1.5-B P1.6).
    if (deps.agora().getTime() - inicio > PRAZO_INTENCAO_MS) {
      falhas.push({ operacao, erro: "sem tempo nesta chamada para enviar com segurança — nada enviado; use Reprocessar" });
      return { tipo: "falhou" };
    }
    // Toda escrita sai com a consulta decisora ainda válida: depois do cadastro desta chamada e fresca (Codex
    // 1.5-B P0.2 + P0 da 2ª rodada + P0.1/P0.3 da 5ª). A folga cobre o registro da intenção.
    if (!decisoraVale(TREGUA_MS - RESERVA_FRESCOR_MS)) {
      falhas.push({ operacao, erro: "a consulta do Omie que decidiu esta escrita não é posterior ao cadastro desta chamada ou está perto de vencer a trégua — nada enviado; use Reprocessar em 1 minuto" });
      return { tipo: "falhou" };
    }
    // Intenção ANTES, e só com a posse do lock — as duas na MESMA transação (Codex P1.3). Se não
    // gravar, não escreve: o ledger é a prova do que foi pedido ao Omie.
    let int: ResultadoIntencao;
    try {
      int = await repo.registrarIntencao(lockTs, epoca, { tentativa, operacao, sucesso: null, fase: "intencao", detalhe: { metodo, conta, nIdReceb, chave: chaveAcesso, ...detalhe } });
    } catch (e) {
      falhas.push({ operacao, erro: `intenção não gravada — nada enviado (${msgErro(e)})` });
      return { tipo: "falhou" };
    }
    if (!int.ok) {
      if (int.motivo === "lock" || int.motivo === "epoca") {
        return { tipo: "resposta", resposta: { http: 409, body: { ...base, success: false, modo: "lock_perdido", erro: `o lock ${int.motivo === "epoca" ? "passou a outra execução" : "expirou"} antes de ${operacao} — nada enviado neste passo; tente de novo`, ...extras() } } };
      }
      // Recusa do banco: nada gravado como operação de escrita (Codex PR C — uma linha de `alterar_*` aqui viraria
      // "o app escreveu"). O registro é de outra operação, fora do histórico de escrita.
      const erro = int.motivo === "tregua"
        ? `Omie em trégua para ${metodo} nesta conta (outra execução, ~${Math.ceil((int.esperaMs ?? 0) / 1000)}s) — nada enviado; tente de novo em 1 minuto`
        : `o banco recusou a intenção (${int.motivo}${int.erro ? `: ${int.erro}` : ""}) — nada enviado`;
      await registrar({ operacao: "intencao_recusada", sucesso: false, erro, fase: "resultado", detalhe: { operacao, motivo: int.motivo } });
      if (int.motivo === "tregua" && !escreveuNestaChamada && !houveIntencao) {
        return { tipo: "resposta", resposta: responder({ success: false, modo: "throttle", erro }) };
      }
      falhas.push({ operacao, erro });
      return { tipo: "falhou" };
    }
    // ── Portão ENTRE a intenção gravada e o envio (Codex 1.5-B P0.2/P1.6) ──
    // A intenção pode ter demorado: consulta vencida ou deadline curto → "não enviado" no ledger (o
    // `concluirFoiPedido` libera o Reprocessar só com esse par intenção→não enviado).
    const t = deps.agora().getTime();
    const naoEnviar = !decisoraVale(TREGUA_MS)
      ? "a consulta que decidiu a escrita envelheceu além da trégua antes do envio — nada enviado; use Reprocessar"
      : (inicio + TETO_SINCRONO_MS) - t < ENVIO_MIN_MS
        ? "sem tempo para enviar depois de gravar a intenção — nada enviado; use Reprocessar"
        : null;
    if (naoEnviar) {
      await registrar({ operacao, sucesso: false, erro: naoEnviar, fase: "resultado", detalhe: { nao_enviado: true } });
      falhas.push({ operacao, erro: naoEnviar });
      return { tipo: "falhou" };
    }
    escreveuNestaChamada = true;
    const res = await callReceb(metodo, param);
    if (res.error && res.naoEnviado) {
      // O transporte recusou ANTES do fetch: a chamada não foi feita.
      const erro = `${asStr(asRecord(res.data).message) ?? "sem tempo para chamar o Omie"} — use Reprocessar`;
      await registrar({ operacao, sucesso: false, erro, fase: "resultado", detalhe: { nao_enviado: true } });
      falhas.push({ operacao, erro });
      return { tipo: "falhou" };
    }
    // Indeterminada pelo transporte (sem resposta) OU pelo contrato da resposta (Codex 1.5 P1.9: 200
    // sem `cCodStatus` "0" explícito ou sem o `nIdReceb` ecoado). NÃO marca a flag, NÃO passa pelo
    // erroBenigno, e o efeito fica possível.
    const des = res.error && res.indeterminada
      ? { tipo: "indeterminada" as const, erro: asStr(asRecord(res.data).message) ?? "escrita indeterminada no Omie", omieStatus: null }
      : classificarRespostaEscrita({ httpOk: !res.error, status: res.error ? res.status : 200, body: res.data }, nIdReceb);
    if (des.tipo === "indeterminada") {
      await registrar({ operacao, sucesso: false, erro: des.erro, omie_status: des.omieStatus, fase: "resultado", detalhe: { indeterminada: true } });
      falhas.push({ operacao, erro: des.erro });
      efeitoPossivel = true;
      return { tipo: "falhou" };
    }
    const sucesso = des.tipo === "sucesso";
    if (des.tipo === "rejeitada") {
      // "Já está na etapa"/"já concluído" é REJEIÇÃO explícita (Codex 1.5-B P1.4): nunca liga a flag nem
      // vira sucesso — o ledger guarda a rejeição como foi, e quem confirma o efeito é a consulta.
      const benigno = erroBenigno(des.erro, operacao);
      await registrar({ operacao, sucesso: false, erro: des.erro, omie_status: des.omieStatus, fase: "resultado", ...(benigno ? { detalhe: { benigno: true } } : {}) });
      if (benigno) return { tipo: "benigno", erro: des.erro };
      falhas.push({ operacao, erro: des.erro });
      return { tipo: "falhou" };
    }
    await registrar({ operacao, sucesso, erro: null, omie_status: des.omieStatus, fase: "resultado" });
    try {
      await repo.atualizarNfe(lockTs, { [flagCol]: true });
    } catch (e) {
      return { tipo: "resposta", resposta: estadoNaoGravado(`${metodo} aplicado no Omie`, e) };
    }
    return { tipo: "ok" };
  };

  if (!flags.alterarOk) {
    const r = await executarPasso("alterar_recebimento", "alterar_recebimento_ok", "AlterarRecebimento",
      { ide: { nIdReceb }, itensRecebimentoEditar: decisao.itensEditar },
      { itens: pretendidos, politica_lote: { produtos: politica.produtos, consultado_em: new Date(politica.consultadoEm).toISOString() } });
    if (r.tipo === "resposta") return r.resposta;
    if (r.tipo === "falhou" || r.tipo === "benigno") {
      if (r.tipo === "benigno") falhas.push({ operacao: "alterar_recebimento", erro: r.erro });
      return await parar(flags, falhas, efeitoPossivel);
    }
    flags.alterarOk = true;
  }
  // Etapa 40 COMPROVADA pela consulta vigente (Codex 1.5-B P1 4ª rodada): não reenvia o SET — a flag
  // não liga (não houve sucesso do app), e a revalidação antes do Concluir segue exigindo a etapa 40.
  if (!flags.etapaOk && estadoVigente.cEtapa !== "40") {
    const r = await executarPasso("alterar_etapa", "alterar_etapa_ok", "AlterarEtapaRecebimento",
      { nIdReceb, cChaveNfe: chaveAcesso, cEtapa: "40" }, { cEtapa: "40" });
    if (r.tipo === "resposta") return r.resposta;
    if (r.tipo === "falhou") return await parar(flags, falhas, efeitoPossivel);
    // "Já está na etapa" (benigno): a flag NÃO liga; segue, e a revalidação antes do Concluir exige a
    // etapa 40 CONFIRMADA na consulta — é ela o juiz, não a mensagem.
    if (r.tipo === "ok") flags.etapaOk = true;
  }
  if (!flags.concluirOk) {
    // Conclusão anterior sem desfecho definitivo (intenção órfã ou resposta indeterminada): o Omie
    // pode ter concluído e ainda não mostrar. Reenviar seria a 2ª entrada de estoque (Codex P0.4).
    // QUALQUER pedido anterior de conclusão bloqueia o reenvio (Codex código P0.1/P0.2): sucesso cuja
    // flag não gravou, intenção órfã, timeout que voltou como faultstring desconhecida — nenhum prova
    // "rejeitado sem efeito". Precisão > recall: fica parcial até o Omie mostrar recebida.
    // (o bloqueio mora no passo 4, antes dos gates — Codex P2-A; aqui só chega sem concluir no histórico)
    // Consulta decisora do Concluir (Codex 1.5 P0.6/P1-D + 1.5-B P0.1 5ª rodada): é a ÚLTIMA leitura antes
    // da escrita irreversível, e começa depois do cadastro desta chamada. Sem escrita nesta chamada, a
    // decisora dos SETs ainda válida É ela; senão espera a trégua desde a última ConsultarRecebimento (a
    // trava é por MÉTODO e conta) e consulta de novo. A consulta inicial nunca serve: precede o cadastro.
    const reaproveitar = !escreveuNestaChamada && decisoraVale(TREGUA_MS - RESERVA_FRESCOR_MS);
    let estadoRevalidado = estadoVigente;
    if (!reaproveitar) {
      if (!(await esperarTregua(ultimaConsultaReceb))) {
        falhas.push({ operacao: "revalidar", erro: "a trégua do Omie não cabe no tempo desta chamada — conclusão adiada; use Reprocessar em 1 minuto" });
        return await parar(flags, falhas, efeitoPossivel);
      }
      const rv = await consultar({ nIdReceb });
      estadoRevalidado = extrairEstadoConsulta(rv.data);
      if (!(await notarSeRecebida(estadoRevalidado, "revalidar"))) {
        falhas.push({ operacao: "evidencia", erro: MSG_EVIDENCIA });
        return await parar(flags, falhas, efeitoPossivel);
      }
      if (!rv.cls.sucesso) {
        falhas.push({ operacao: "revalidar", erro: `${rv.cls.erro ?? "consulta falhou"} — conclusão adiada` });
        return await parar(flags, falhas, efeitoPossivel);
      }
    }
    const reval = confrontarComPretendidos(estadoRevalidado, { nIdReceb, chaveAcesso, pretendidos, recebido: "N", etapaExigida: "40" });
    await registrar({ operacao: "revalidar", sucesso: reval.confirmado, erro: reval.confirmado ? null : reval.divergencias.join(" | "), fase: "resultado", ...(reaproveitar ? { detalhe: { reaproveitada: true } } : {}) });
    if (!reval.confirmado) {
      for (const d of reval.divergencias) falhas.push({ operacao: "revalidar", erro: d });
      return await parar(flags, falhas, efeitoPossivel);
    }
    // Conversão de novo, DEPOIS de todas as esperas e imediatamente antes da intenção (Codex 1.5 P1.10 +
    // 1.5-B P0.1): uma regra suspensa durante a trégua pega aqui, antes da entrada de estoque.
    const convConcluir = await verificarConversoes();
    if (convConcluir) {
      falhas.push({ operacao: "conversao", erro: `${convConcluir} — conclusão não enviada` });
      return await parar(flags, falhas, efeitoPossivel);
    }
    // Os itens vão na intenção (PR C): o banco confere, na mesma transação, que são os do último Alterar e que a
    // conferência e a conversão ainda os sustentam.
    const r = await executarPasso("concluir_recebimento", "concluir_recebimento_ok", "ConcluirRecebimento",
      { nIdReceb, cChaveNfe: chaveAcesso }, { itens: pretendidos });
    if (r.tipo === "resposta") return r.resposta;
    // Concluir só roda com Alterar e Etapa já ok — o status já sai parcial; o `true` deixa explícito
    // que um Concluir que falhou é efeito possível (P0.2). O que impede o REENVIO é o passo 4.
    if (r.tipo === "falhou") return await parar(flags, falhas, true);
    if (r.tipo === "benigno") {
      // "Já concluído" é rejeição: nada prova esta conclusão — flag desligada, parcial, e o "Já recebida
      // no Omie?" confronta a intenção quando o Omie mostrar recebida.
      falhas.push({ operacao: "concluir_recebimento", erro: `o Omie recusou dizendo que já está concluído (${r.erro}) — confira no Omie e use "Já recebida no Omie?"` });
      return await parar(flags, falhas, true);
    }
    flags.concluirOk = true;
    // ── 7. Sem juiz final no caminho síncrono (Codex 1.5 P1-D) ──
    // A reconsulta que confirmaria precisa de mais uma trégua desde a revalidação: 2×61s não cabem no
    // teto de ~150s. Fica parcial "aguardando confirmação"; o "Reprocessar" (consulta → recebida →
    // confronto com a intenção persistida) fecha como efetivada. Durável desde o PR C: a RPC da intenção do
    // Concluir marca `aguardando_confirmacao_desde`, e o cron `recebimento-confirmacao` reconcilia com backoff.
    try {
      await repo.atualizarNfe(lockTs, { status: "efetivacao_parcial", efetivacao_erro: motivo(`concluir_recebimento: ${MSG_AGUARDANDO_CONFIRMACAO}`) });
    } catch (e) {
      return estadoNaoGravado("ConcluirRecebimento aceito pelo Omie", e);
    }
    console.log(`[omie-nfe-recebimento] NF ${nfe.numero_nfe} → concluída no Omie, aguardando confirmação.`);
    return responder({ success: false, modo: "efetivacao_parcial", aguardando_confirmacao: true, erro: MSG_AGUARDANDO_CONFIRMACAO });
  }
  // As três flags já ligadas e nenhum Concluir no ledger (o passo 4 pararia antes): é a reconciliação
  // antiga, que liga as três sem escrever — com o Omie ainda aberto, nada aqui prova a conclusão.
  return await parar(flags, [{ operacao: "concluir_recebimento", erro: "passos marcados sem pedido de conclusão no ledger e a NF segue aberta no Omie — confira no Omie" }], true);
}
