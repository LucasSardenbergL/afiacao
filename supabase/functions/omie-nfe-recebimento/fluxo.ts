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
// cron de confirmação (confirmacao.ts, 1.5-C2b-ii) ou o "Já recebida no Omie?", e o juiz é o banco. Sucesso de escrita exige cCodStatus "0"
// explícito e o nIdReceb ecoado (P1.9).
//
// Recusa ANTES de escrever não muda o `status` da NF — grava só `efetivacao_erro` e o ledger. Antes,
// "Já recebida no Omie?" numa NF pendente e aberta virava `falha_efetivacao` (D4).
// Banco: todo UPDATE é condicionado ao MEU lock e exige exatamente 1 linha; a intenção que não grava
// impede a chamada ao Omie; o estado que não grava DEPOIS de um efeito no Omie responde
// `estado_nao_gravado` — a próxima chamada consulta antes de escrever.
import { statusHttpEfetivacao } from "./resposta.ts";
import {
  ESPERA_SAIDA_MS, impressaoDaEvidencia, impressaoDaLeitura, impressaoIncompleta, type ItemLido, JUSTIFICATIVA_MIN, leituraConclusiva,
  leituraIncompleta, lerJustificativa, lerPedidoAceite, lidoDoAceite, mesmaLeitura, proposta, type PropostaAceite, propostaIncompleta,
} from "./aceite.ts";
import { type LeituraJuiz, leituraParaJuiz, type ResultadoJuiz } from "./juiz.ts";
import { mensagemDeErro } from "../_shared/erro-mensagem.ts";
import {
  ARMAZENS_COM_ESCRITA, NFS_COM_ESCRITA, nfLiberadaParaEscrita, asRecord, asStr, avaliarLoteDoProduto, classificarRespostaEscrita, classificarRespostaOmie, confrontarAntesDoSet, confrontarComPretendidos,
  concluirFoiPedido, confrontarConversao, type Credenciais, decidirAcaoRecebimento, type DecisaoConversao, decidirItensParaEscrita, decidirStatusEfetivacao,
  ehRedundante, erroBenigno, escritaHabilitada, evidenciaDaConversao, extrairEstadoConsulta, type ItemApp, type ItemOmie, type ItemPretendido, type Acao, lerAcao,
  mesmaIdentidadeDaIntencao, mesmosPretendidos, type PassoFlags, pretendidosDaIntencao, resumirErros, validarGatesEscrita, validarIdentidade,
} from "./regras.ts";

/** TTL do lock. Cada chamada ao Omie pode levar até 140s; a posse é conferida antes de cada escrita. */
export const LOCK_TTL_MIN = 10;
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
const MSG_AGUARDANDO_CONFIRMACAO = "ConcluirRecebimento aceito pelo Omie — confirmação pendente: o app confirma sozinho em alguns minutos. NÃO receba manualmente no Omie; \"Já recebida no Omie?\" confere na hora";
const MSG_CONCLUIR_NAO_ENVIADO = "a conclusão anterior NÃO foi enviada ao Omie e um novo pedido ainda não é possível pelo app — receba a NF no Omie e use \"Já recebida no Omie?\"";
const MSG_CONCLUIR_SEM_DESFECHO = "conclusão anterior sem desfecho — não reenviada; confira no Omie e use \"Já recebida no Omie?\"";
const MSG_CONCLUSAO_PEDIDA = "o app já pediu a conclusão desta NF e o Omie ainda não mostra recebida — NÃO receba manualmente no Omie; tente de novo em 1 minuto";
/**
 * Família de RETOMADA (1.5-C2b-i §3.10/§4/§6) — textos IDÊNTICOS aos que as RPCs gravam (migration
 * db/2026-12-21-recebimento-1-5-c2b-i-coordenacao.sql), sempre depois do prefixo da operação. Nenhum manda
 * receber no Omie: com intenção no histórico, receber lá pode ser a 2ª entrada de estoque.
 */
const MSG_RETOMADA_SET = "NÃO receba manualmente no Omie — o app está escrevendo esta NF; se parar, use Reprocessar";
const MSG_CONCLUIR_RETOMAVEL = "NÃO receba manualmente no Omie — a conclusão NÃO foi enviada e o app a retoma; use Reprocessar";
/** Escrita desligada no armazém com a NF em retomada (R8): a saída é o encerramento pelo dono (§7). */
const MSG_RETOMADA_SUSPENSA = "NÃO receba manualmente no Omie — o app escreveu nesta NF e a escrita pelo app está suspensa neste armazém; o responsável confere no Omie e encerra a retomada";
/** Motivo que o dono grava ao encerrar a retomada (§7), sem o prefixo `retomada_encerrada: `. */
const MSG_RETOMADA_ENCERRADA = 'o app NÃO escreve mais nesta NF — confira no Omie: se não estiver recebida lá, receba no Omie e use "Já recebida no Omie?"';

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
  /** Intenção do Concluir AUTORIZADA à espera de confirmação (1.5-C2b-ii): preenchida, quem promove é o banco. */
  confirmacao_intencao_id: string | null;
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
  /**
   * Época da execução (1.5-C2b-i): vai na COLUNA `epoca`, e o fluxo põe `execucao`/`epoca` também no detalhe
   * (o CHECK `ck_nfe_efetivacao_prova` exige os dois iguais à coluna). Toda linha que esta edge grava tem.
   */
  epoca?: number;
}
/**
 * Posse da efetivação (1.5-C2b-i): o lock E a época reservados juntos. Todo UPDATE, o liberar e toda RPC que
 * escreve exigem os dois — uma execução atrasada com o mesmo `lockTs` (mesmo milissegundo) não tem a época.
 */
export interface Posse { lockTs: string; epoca: number; }
/** Retorno tipado da RPC `registrar_intencao_escrita_nfe`: o banco já gravou status e motivo de retomada. */
interface IntencaoGravada { intencaoId: string; status: string; efetivacaoErro: string | null; }
/** Linha do ledger já gravada (leitura). */
export interface RegistroLedger {
  /** `id` da linha (a RPC C1 devolve): pareia a prova de não envio com a SUA intenção (§5). */
  id?: string;
  operacao: string;
  fase: "intencao" | "resultado";
  sucesso: boolean | null;
  detalhe: unknown;
}

/** Acesso ao banco, já preso à NF do pedido (e à execução, no ledger). Todo método LANÇA se o banco recusou. */
export interface RepoEfetivacao {
  /**
   * Lock E época numa instrução (RPC `reservar_efetivacao_nfe`, 1.5-C2b-i): devolve a ÉPOCA nova (inteiro ≥ 1)
   * ou `null` = não pegou. Lança se o banco recusou ou se a resposta não é inteiro.
   */
  reservarLock(lockTs: string, cutoff: string): Promise<number | null>;
  /** Compare-and-clear pelo lock E pela época. */
  liberarLock(posse: Posse): Promise<void>;
  lerNfe(): Promise<NfeRow | null>;
  lerItens(): Promise<ItemApp[]>;
  /**
   * Grava a INTENÇÃO de uma escrita (RPC `registrar_intencao_escrita_nfe`, 1.5-C2b-i): posse (lock + época),
   * prova quantitativa dos itens, conversão sob SHARE lock e, na MESMA transação, `status='efetivacao_parcial'`
   * e o motivo de retomada. `null` = não sou mais o dono: nada é enviado. Lança se o banco recusou ou se a
   * resposta não é `{intencao_id uuid, status, efetivacao_erro}` (fora do contrato = intenção falhou).
   */
  registrarIntencao(posse: Posse, linha: LinhaLedger): Promise<IntencaoGravada | null>;
  /**
   * ÚLTIMO portão no banco antes do ConcluirRecebimento (RPC `autorizar_envio_concluir_nfe`): `true` SÓ para
   * quem gravou a decisão `envio_autorizado` desta intenção. `false`/erro/resposta perdida = NÃO envia, e
   * também não prova não envio (pedido possível).
   */
  autorizarEnvioConcluir(posse: Posse, intencaoId: string): Promise<boolean>;
  /**
   * ÚNICA prova de não envio do Concluir (RPC `registrar_concluir_nao_enviado_nfe`): decisão `nao_enviado`,
   * resultado no ledger, motivo de retomada e a pendência DESTA execução fechada, numa transação. Só antes da
   * autorização (depois dela o banco recusa com RCB20). `null` = posse perdida.
   */
  registrarConcluirNaoEnviado(posse: Posse, tentativa: number, intencaoId: string, erro: string): Promise<{ efetivacaoErro: string | null; pendenciaFechada: boolean } | null>;
  /**
   * Aceite de divergência (RPC `aceitar_divergencia_recebimento_nfe`): registro, `efetivado` e ledger numa transação.
   * `null` = posse perdida; `recusado` = o banco PROVOU que não gravou; lança = pode ter gravado (resposta perdida).
   */
  aceitarDivergencia(posse: Posse, tentativa: number, pedido: { justificativa: string; impressao: string; impressaoVersao: number; lido: ItemLido[] | ItemOmie[]; cienteIncompleta: boolean }):
    Promise<{ tipo: "aceito"; concluirSemDesfecho: boolean } | { tipo: "recusado"; codigo: string; erro: string } | null>;
  /**
   * Encerra a NF que o Omie mostra cancelada (RPC `encerrar_nfe_cancelada_omie`): `descartado`, marca, confirmação e
   * ledger numa transação. O mesmo contrato do aceite: `null` = posse perdida; lança = pode ter gravado.
   */
  encerrarCancelada(posse: Posse, tentativa: number, justificativa: string): Promise<{ tipo: "encerrada" } | { tipo: "recusado"; codigo: string; erro: string } | null>;
  /** Desde quando o Omie mostra isto sem interrupção (RPC `nfe_leitura_omie_desde`), em ISO. `null` = nunca. Lança se o banco recusou. */
  leituraDesde(situacao: "cancelada" | "incompleta"): Promise<string | null>;
  /**
   * O banco julga a NF armada (RPC `resolver_confirmacao_nfe`): status, motivo, ledger e confirmação numa transação.
   * `null` = posse perdida (nada mudou); lança = recusado ou resposta perdida (pode ter gravado).
   */
  resolverConfirmacao(posse: Posse, tentativa: number, intencaoId: string, leitura: LeituraJuiz): Promise<ResultadoJuiz | null>;
  /**
   * UPDATE condicionado ao lock E à época (`.eq(efetivacao_epoca)`, 1.5-C2b-i); lança se o banco recusou ou se ≠ 1 linha.
   * `statusEsperado`: compare-and-update — falha se o status mudou desde a leitura (conferência concorrente).
   * `erroEsperado`: compare-and-update pelo motivo observado (1.5-C1) — falha se outro escritor o mudou.
   * Devolve o `efetivacao_erro` gravado, lido do PRIMÁRIO na mesma instrução (RETURNING).
   */
  atualizarNfe(posse: Posse, patch: Record<string, unknown>, statusEsperado?: string, erroEsperado?: string | null): Promise<{ efetivacao_erro: string | null }>;
  /**
   * Conta a tentativa NO PRIMÁRIO (RPC `incrementar_tentativa_efetivacao_nfe` com época, 1.5-C2b-i): `+ 1`
   * sobre a linha, só para o dono do lock e da época. Devolve o contador e o motivo gravados (RETURNING).
   */
  incrementarTentativa(posse: Posse): Promise<{ tentativa: number; efetivacao_erro: string | null }>;
  registrar(linha: LinhaLedger): Promise<void>;
  /**
   * Leitura DECISÓRIA no primário (RPC `ler_estado_efetivacao_nfe`, 1.5-C1): a NF e o ledger de escrita,
   * evidência, pendência e encerramento (do mais recente para o mais antigo, sem os pares pendente+resolvida
   * já fechados), numa consulta, só para o dono do lock e com a pendência DESTA execução já gravada. Leitura
   * não escreve: presa só ao lock. Lança se o banco recusou ou se a resposta não prova completude.
   */
  lerEstado(lockTs: string): Promise<{ nfe: NfeRow; historico: RegistroLedger[] }>;
  /**
   * Roda de novo o decisor canônico de conversão (`recebimento_resolver_conversao`) para o item, com os
   * argumentos do importador (conta, CNPJ do emitente, emissão da NF) e a evidência gravada.
   * `null` = o decisor não devolveu linha. Lança se o banco recusou. Codex 1.5 P1.10.
   */
  redecidirConversao(item: ItemApp, evidenciaOmie: Record<string, unknown>): Promise<DecisaoConversao | null>;
  /**
   * Trégua do Omie NO BANCO por (conta, método, parâmetro canônico) — RPC `omie_tregua_reservar` (1.5-C2b-i §8).
   * `ok=false` traz a espera em ms. Lança se o banco recusou (quem chama não consulta: throttle).
   */
  treguaReservar(conta: string, metodo: string, param: Record<string, unknown>, chamada: string): Promise<{ ok: boolean; esperaMs: number }>;
  /** Libera a reserva da MESMA chamada (`chamou` → fim agora; `redundant` → bloqueio de 61 s). */
  treguaLiberar(conta: string, metodo: string, param: Record<string, unknown>, chamada: string, chamou: boolean, redundant: boolean): Promise<boolean>;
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
  /** SÓ para teste: a produção (index.ts) não passa e vale `ARMAZENS_COM_ESCRITA` (vazia desde a v2.10). */
  armazensComEscrita?: readonly string[];
  /** SÓ para teste: a produção não passa e vale `NFS_COM_ESCRITA` (a trava do piloto; `null` = sem trava). */
  nfsComEscrita?: readonly string[] | null;
  /** Quem chama é master? Ausente = não (fail-closed): sem isto não há aceite de divergência. */
  autorMaster?: boolean;
}

export interface RespostaFluxo { http: number; body: Record<string, unknown>; }

/** O `error` do supabase-js é objeto PLANO: `String()` nele rende "[object Object]" (#1642). */
function msgErro(e: unknown): string {
  return mensagemDeErro(e) ?? "erro sem mensagem";
}

export async function efetivarNfe(corpo: Record<string, unknown>, nfeId: string, deps: DepsEfetivacao): Promise<RespostaFluxo> {
  const inicio = deps.inicio ?? deps.agora().getTime();
  const acao = lerAcao(corpo);
  if (!acao) return { http: 400, body: { error: 'acao inválida (use "efetivar", "reconciliar", "aceitar_divergencia" ou "encerrar_cancelada")' } };
  // Aceite de divergência: papel e corpo ANTES do lock e do Omie.
  let pedidoAceite: PedidoAceite = null;
  if (acao === "aceitar_divergencia") {
    if (deps.autorMaster !== true) return { http: 403, body: { success: false, modo: "aceite_proibido", erro: "só o responsável (master) aceita divergência de recebimento" } };
    pedidoAceite = lerPedidoAceite(corpo);
    if (!pedidoAceite) return { http: 400, body: { success: false, modo: "aceite_invalido", erro: `o aceite exige justificativa (de ${JUSTIFICATIVA_MIN} a 1.000 caracteres) e a conferência mostrada na tela` } };
  }
  let pedidoEncerramento: string | null = null;
  if (acao === "encerrar_cancelada") {
    if (deps.autorMaster !== true) return { http: 403, body: { success: false, modo: "encerramento_proibido", erro: "só o responsável (master) encerra NF cancelada no Omie" } };
    pedidoEncerramento = lerJustificativa(corpo);
    if (!pedidoEncerramento) return { http: 400, body: { success: false, modo: "encerramento_invalido", erro: `o encerramento exige justificativa (de ${JUSTIFICATIVA_MIN} a 1.000 caracteres)` } };
  }
  const { repo } = deps;

  const lockTs = deps.agora().toISOString();
  const cutoff = new Date(deps.agora().getTime() - LOCK_TTL_MIN * 60_000).toISOString();
  let epoca: number | null;
  try {
    epoca = await repo.reservarLock(lockTs, cutoff);
    // Contrato estrito (1.5-C2b-i): época inteira ≥ 1, ou null. Outra coisa = recusa — o lock (se pegou) vence no TTL.
    if (epoca !== null && !(Number.isSafeInteger(epoca) && epoca >= 1)) throw new Error("reservar_efetivacao_nfe: época fora do contrato");
  } catch (e) {
    console.error("[omie-nfe-recebimento] erro ao reservar a efetivação:", msgErro(e));
    return { http: 500, body: { error: "Erro ao reservar a efetivação" } };
  }
  if (epoca === null) {
    // `descartado` também não reserva: sem isto, repetir o clique de um encerramento cuja resposta se perdeu diria
    // "em andamento" para sempre. O GET pode vir de réplica atrasada; aí a resposta é a de sempre.
    const nfe = await repo.lerNfe().catch(() => null);
    if (nfe?.status === "descartado") return { http: 409, body: { success: false, modo: "ja_descartada", erro: "esta NF já está descartada no app — nada a fazer" } };
  }
  if (epoca === null) return { http: 409, body: { error: "Efetivação já em andamento para esta NF-e", modo: "lock" } };
  const posse: Posse = { lockTs, epoca };

  const ctx: CtxPendencia = { execucao: deps.execucaoId ?? crypto.randomUUID(), pendente: false, tentativa: 0, evidenciaPerdida: false };
  // Toda linha do ledger desta execução leva a época na coluna e `execucao`/`epoca` no detalhe (CHECK
  // `ck_nfe_efetivacao_prova`, 1.5-C2b-i): um só ponto para o fluxo inteiro.
  const repoDaEpoca: RepoEfetivacao = {
    ...repo,
    registrar: (linha) => repo.registrar({ ...linha, epoca, detalhe: { ...(linha.detalhe ?? {}), execucao: ctx.execucao, epoca } }),
  };
  const depsDaEpoca: DepsEfetivacao = { ...deps, repo: repoDaEpoca };
  try {
    const r = await efetivarComLock(acao, nfeId, posse, inicio, depsDaEpoca, ctx, pedidoAceite, pedidoEncerramento);
    // Fecha a pendência desta execução (founder, 2026-12-19): só se nenhuma consulta viu S sem deixar registro
    // durável. Não gravou → a pendência fica aberta e a próxima execução trava a NF (fail-closed). A RPC de não
    // envio do Concluir já a fecha na própria transação (R1): aí `ctx.pendente` volta a false.
    if (ctx.pendente && !ctx.evidenciaPerdida) {
      try {
        await repoDaEpoca.registrar({ tentativa: ctx.tentativa, operacao: "consulta_resolvida", sucesso: true, fase: "resultado", detalhe: {} });
      } catch (e) {
        console.error("[omie-nfe-recebimento] pendência não fechada (a próxima execução trava a NF):", msgErro(e));
        r.body = { ...r.body, ledger_incompleto: true };
      }
    }
    return r;
  } finally {
    // libera só se ainda é o MEU (compare-and-clear pelo lock E pela época). Falha aqui só atrasa a próxima até o TTL.
    try {
      await repo.liberarLock(posse);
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

type PedidoAceite = ReturnType<typeof lerPedidoAceite>;

async function efetivarComLock(acao: Acao, nfeId: string, posse: Posse, inicio: number, deps: DepsEfetivacao, ctx: CtxPendencia, pedidoAceite: PedidoAceite, pedidoEncerramento: string | null): Promise<RespostaFluxo> {
  const { repo } = deps;
  const { lockTs } = posse;
  const ledger = { incompleto: false };
  const deadline = inicio + TETO_SINCRONO_MS;

  // GET inicial (PostgREST, pode vir de RÉPLICA atrasada): só para falhar cedo — NF inexistente, sem
  // recebimento Omie, sem credencial. NENHUMA decisão de dinheiro usa esta leitura (1.5-C1): status, flags,
  // motivo e marca vêm da RPC no primário (`lerEstado`) ou do RETURNING do UPDATE sob o lock.
  let nfeGet: NfeRow | null;
  try {
    nfeGet = await repo.lerNfe();
  } catch (e) {
    return { http: 500, body: { error: `Erro ao ler a NF-e: ${msgErro(e)}` } };
  }
  if (!nfeGet) return { http: 404, body: { error: "NF-e não encontrada" } };
  if (nfeGet.omie_id_receb == null) return { http: 400, body: { error: "omie_id_receb ausente — NF-e não importada pelo Omie" } };
  if (!deps.credenciais(nfeGet.armazem)) {
    return { http: 500, body: { error: `Sem credencial Omie para o armazém "${nfeGet.armazem ?? "?"}" — nada foi enviado` } };
  }
  /** Contador desta execução, devolvido pelo PRIMÁRIO (1.5-C2a) — nunca o do GET + 1. */
  let tentativa: number;
  /**
   * Motivo persistido OBSERVADO no primário, sob o lock: o RETURNING deste UPDATE e, depois, a RPC. É a única
   * base para decidir se um motivo "receba no Omie" ficou obsoleto (Codex 1.5-C 3ª rodada: com o GET atrasado,
   * a troca apagava a marca durável de recebida). `undefined` = desconhecido → nenhuma troca.
   */
  let motivoObservado: string | null | undefined;
  try {
    const r = await repo.incrementarTentativa(posse);
    // Contrato estrito: sem inteiro ≥ 1 não há tentativa contada — nada vai ao Omie.
    if (!r || !Number.isInteger(r.tentativa) || r.tentativa < 1) throw new Error("incrementar_tentativa_efetivacao_nfe: resposta sem tentativa inteira ≥ 1");
    tentativa = r.tentativa;
    motivoObservado = typeof r.efetivacao_erro === "string" || r.efetivacao_erro === null ? r.efetivacao_erro : undefined;
  } catch (e) {
    return { http: 500, body: { error: `Não consegui registrar a tentativa — nada foi enviado ao Omie (${msgErro(e)})` } };
  }

  const base = { nfe_recebimento_id: nfeId, numero_nfe: nfeGet.numero_nfe, acao };
  /** A NF carrega a marca durável de "recebida vista" (de uma execução anterior ou desta)? */
  // Prefixo RESERVADO (Codex 1.5-B P2 6ª rodada): `includes()` sobre texto livre aceitava a marca citada no meio
  // de uma mensagem de erro. `motivo()` sempre a põe no início. Lida do PRIMÁRIO (1.5-C1), nunca do GET.
  let vistaPersistida = (motivoObservado ?? "").startsWith(MARCA_RECEBIDA_VISTA);
  /** Precedência da orientação de "não receba" gravada NESTA execução (0 = nenhuma) — ver `gravarOrientacao`. */
  let precedenciaGravada = 0;
  /** Todo motivo gravado preserva a marca durável. */
  const motivo = (texto: string): string => (vistaPersistida && !texto.startsWith(MARCA_RECEBIDA_VISTA) ? `${MARCA_RECEBIDA_VISTA} ${texto}` : texto);
  /** A NF lida no PRIMÁRIO pela RPC, atribuída ANTES da 1ª consulta ao Omie: toda decisão usa esta. */
  let nfe!: NfeRow;
  let nIdReceb = 0;
  let creds!: Credenciais;
  let conta = "";
  const extras =() => (ledger.incompleto ? { ledger_incompleto: true } : {});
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
  // ── Retomada exclusiva (1.5-C2b-i §6) ──
  /** O histórico (leitura C1) tem intenção de QUALQUER escrita. */
  let houveIntencaoHist = false;
  /** Esta execução gravou intenção (a RPC já pôs a NF em parcial com o motivo de retomada). */
  let intencaoNestaExecucao = false;
  /** O dono encerrou a retomada (`retomada_encerrada` no ledger, §7): o app não escreve mais nesta NF. */
  let encerrada = false;
  /** Operação da intenção mais recente (desta execução ou do histórico) — dá o prefixo da orientação. */
  let ultimaOpIntencao: string | null = null;
  /** Concluir pedido (histórico pelo espelho do §5, ou intenção de Concluir desta execução sem prova de não envio). */
  let concluirPedidoHist = false;
  let concluirNestaExecucao: "nenhum" | "pedido" | "nao_enviado" = "nenhum";
  /** NF aceita com divergência é terminal: nunca volta à orientação de retomada. */
  let aceita = false;
  const emRetomada = (): boolean => (houveIntencaoHist || intencaoNestaExecucao) && !encerrada && !aceita;
  const concluirPedidoAgora = (): boolean => concluirNestaExecucao === "pedido" || (concluirNestaExecucao === "nenhum" && concluirPedidoHist);
  /**
   * A orientação de retomada que a NF mostra enquanto o app a retoma (§6): nunca "receba no Omie". Família
   * fixa, com prefixo reservado (a tela não corta o texto — P2.6). `suspensa` = escrita desligada no armazém
   * com a NF em retomada (R8): a saída é o encerramento pelo dono (§7).
   */
  const orientacaoRetomada = (suspensa = false): string => {
    const op = ultimaOpIntencao ?? "alterar_recebimento";
    if (suspensa) return `${op}: ${MSG_RETOMADA_SUSPENSA}`;
    if (concluirPedidoAgora()) return `concluir_recebimento: ${MSG_CONCLUSAO_PEDIDA}`;
    if (op === "concluir_recebimento") return `concluir_recebimento: ${MSG_CONCLUIR_RETOMAVEL}`;
    return `${op}: ${MSG_RETOMADA_SET}`;
  };
  /**
   * Resposta e motivo EM RETOMADA (§6): o motivo persistido só pode ser da família de retomada — `recusar` e
   * `parar` nunca gravam o erro bruto (vai no ledger e em `causa`). A orientação só substitui motivo nulo,
   * motivo interno obsoleto que manda receber no Omie, ou orientação mais fraca desta execução (CAS).
   */
  const orientarEmRetomada = async (orientacao: string): Promise<void> => {
    await gravarOrientacao(orientacao, PRECEDENCIA.retomada, true);
  };
  /** Recusa SEM efeito no Omie: status inalterado; só o motivo e o ledger. */
  const recusar = async (operacao: string, erro: string, modo = "recusado", orientacao?: string): Promise<RespostaFluxo> => {
    await registrar({ operacao, sucesso: false, erro, fase: "resultado" });
    if (emRetomada()) {
      const o = orientacao ?? orientacaoRetomada();
      await orientarEmRetomada(o);
      return responder({ success: false, modo: modo === "cancelada" ? modo : "efetivacao_parcial", em_retomada: true, erro: o, causa: `${operacao}: ${erro}` });
    }
    // Uma orientação de "não receba" gravada nesta execução VENCE a recusa: a falha fica só no ledger (Codex
    // código C1 P1.2). E o motivo só é sobrescrito se ainda é o observado no primário (compare-and-update):
    // outro escritor — uma divergência gravada no meio — vence; motivo desconhecido → não sobrescreve.
    if (precedenciaGravada === 0 && motivoObservado !== undefined) {
      const novo = motivo(`${operacao}: ${erro}`);
      try {
        await repo.atualizarNfe(posse, { efetivacao_erro: novo }, undefined, motivoObservado);
        motivoObservado = novo;
      } catch (e) {
        ledger.incompleto = true;
        console.error("[omie-nfe-recebimento] efetivacao_erro não gravou:", msgErro(e));
      }
    }
    return responder({ success: false, modo, erro });
  };
  /** Para com o status decidido pelo que JÁ tem efeito (parcial) — e diz por quê. */
  const parar = async (flags: PassoFlags, falhas: { operacao: string; erro: string }[], efeitoPossivel: boolean, orientacao?: string): Promise<RespostaFluxo> => {
    // Em retomada (desde a 1ª intenção) o status NUNCA rebaixa para falha_efetivacao: a RPC já pôs a NF em
    // parcial, o motivo manda não receber no Omie, e o encerramento do dono exige parcial (revisão Fable C2b-i).
    const status = decidirStatusEfetivacao(flags, efeitoPossivel || emRetomada());
    const erro = resumirErros(falhas);
    if (emRetomada()) {
      // Status pelo CAS de sempre; o motivo, só a orientação de retomada (nunca o erro bruto).
      try {
        await repo.atualizarNfe(posse, { status }, nfe.status ?? "");
        nfe.status = status;
      } catch (e) {
        return estadoNaoGravado(`efetivação interrompida (${status})`, e);
      }
      const o = orientacao ?? orientacaoRetomada();
      await orientarEmRetomada(o);
      return responder({ success: false, modo: status, em_retomada: true, erro: o, causa: erro });
    }
    // Compare-and-update pelo status lido (Codex código 1.5 P1.5): uma divergência gravada pela conferência no
    // meio não é sobrescrita por "parcial". O MOTIVO segue o contrato da recusa (Codex código C1 2ª rodada
    // P1.2): orientação de "não receba" desta execução vence, e só se sobrescreve o motivo observado (CAS) —
    // se o motivo mudou, a TRANSIÇÃO DE STATUS ainda é gravada, sem ele.
    const comMotivo = precedenciaGravada === 0 && motivoObservado !== undefined;
    try {
      if (comMotivo) {
        const novo = motivo(erro);
        try {
          await repo.atualizarNfe(posse, { status, efetivacao_erro: novo }, nfe.status ?? "", motivoObservado);
          motivoObservado = novo;
        } catch (e1) {
          console.error("[omie-nfe-recebimento] motivo não gravado na parada (gravo só o status):", msgErro(e1));
          await repo.atualizarNfe(posse, { status }, nfe.status ?? "");
        }
      } else {
        await repo.atualizarNfe(posse, { status }, nfe.status ?? "");
      }
    } catch (e) {
      return estadoNaoGravado(`efetivação interrompida (${status})`, e);
    }
    return responder({ success: false, modo: status, erro });
  };

  const callReceb = (metodo: string, param: Record<string, unknown>) => deps.omie(metodo, param, creds, conta, deadline);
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
  /**
   * Trégua NO BANCO por (conta, método, parâmetro canônico) — 1.5-C2b-i §8. `null` = reservada; texto = por que
   * NÃO consultar (throttle, nada chamado). Negada com espera que termina dentro de `PRAZO_ESPERA_MS` → dorme e
   * tenta UMA vez. Erro do banco → throttle (nada consultado).
   */
  const reservarTregua = async (metodo: string, param: Record<string, unknown>, chamada: string): Promise<string | null> => {
    try {
      let r = await repo.treguaReservar(conta, metodo, param, chamada);
      if (r.ok) return null;
      const espera = r.esperaMs;
      if (!(Number.isFinite(espera) && espera > 0) || deps.agora().getTime() + espera - inicio > PRAZO_ESPERA_MS) {
        return `trégua do Omie para ${metodo} ocupada por outra execução — não cabe no tempo desta chamada`;
      }
      await deps.dormir(espera);
      r = await repo.treguaReservar(conta, metodo, param, chamada);
      return r.ok ? null : `trégua do Omie para ${metodo} ainda ocupada depois da espera`;
    } catch (e) {
      return `trégua do Omie para ${metodo} não reservada no banco (${msgErro(e)})`;
    }
  };
  /** Libera a reserva DESTA chamada. Falha SÓ loga: a posse vence sozinha em 180 s (§8). */
  const liberarTregua = async (metodo: string, param: Record<string, unknown>, chamada: string, redundant: boolean): Promise<void> => {
    try {
      if (!(await repo.treguaLiberar(conta, metodo, param, chamada, true, redundant))) {
        console.warn(`[omie-nfe-recebimento] trégua de ${metodo} não era desta chamada ao liberar (venceu?)`);
      }
    } catch (e) {
      console.error(`[omie-nfe-recebimento] trégua de ${metodo} não liberada (a posse vence em 180 s):`, msgErro(e));
    }
  };
  type Consulta =
    | { tipo: "throttle"; erro: string }
    | { tipo: "ok"; cls: ReturnType<typeof classificarRespostaOmie>; data: unknown; est: ReturnType<typeof extrairEstadoConsulta>; notou: boolean };
  /**
   * ConsultarRecebimento COORDENADA (§8): reserva no banco → chamada → `notarSeRecebida` (ANTES de liberar e
   * de qualquer decisão, inclusive com REDUNDANT — P0.1) → liberar. `notou=false` = viu S e não gravou a
   * evidência: quem chama não segue para escrita nenhuma.
   */
  const consultar = async (param: Record<string, unknown>, origem: string): Promise<Consulta> => {
    const chamada = crypto.randomUUID();
    const negada = await reservarTregua("ConsultarRecebimento", param, chamada);
    if (negada) return { tipo: "throttle", erro: negada };
    const comeco = deps.agora().getTime();
    const ordem = ++ordemEvento;
    const r = await callReceb("ConsultarRecebimento", param);
    inicioUltimaConsulta = comeco;
    ordemInicioConsulta = ordem;
    ultimaConsultaReceb = deps.agora().getTime();
    const cls = classificarRespostaOmie({ httpOk: !r.error, status: r.error ? r.status : 200, body: r.data });
    const est = extrairEstadoConsulta(r.data);
    const notou = await notarSeRecebida(est, origem, cls.sucesso);
    if (cls.sucesso) await notarSeCancelada(est, origem);
    await liberarTregua("ConsultarRecebimento", param, chamada, !cls.sucesso && ehRedundante(cls.erro));
    return { tipo: "ok", cls, data: r.data, est, notou };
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
      const param = { codigo_produto: id };
      const chamada = crypto.randomUUID();
      if (await reservarTregua("ConsultarProduto", param, chamada)) return { tipo: "throttle" };
      consultadoEm = Math.min(consultadoEm, deps.agora().getTime());
      const r = await deps.omieProduto(param, creds, conta, deadline);
      fimProduto.set(id, ++ordemEvento);
      const cls = classificarRespostaOmie({ httpOk: !r.error, status: r.error ? r.status : 200, body: r.data });
      await liberarTregua("ConsultarProduto", param, chamada, !cls.sucesso && ehRedundante(cls.erro));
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
  const MSG_EVIDENCIA = "o Omie mostra a NF recebida e o app não conseguiu gravar essa evidência — nada foi alterado nem enviado; use Reprocessar";
  const MSG_PENDENCIA_ALHEIA = "uma execução anterior consultou o Omie e não conseguiu registrar o que viu — a NF fica travada no app; NÃO receba de novo sem conferir no Omie (se já está recebida lá, use \"Já recebida no Omie?\")";
  const MSG_VISTA_ANTES = "o Omie já mostrou esta NF recebida antes e agora não mostra — NÃO receba de novo; confira no Omie";
  /**
   * Precedência GLOBAL das orientações desta edge (Codex 1.5-C 2ª rodada, bloqueio 4): quanto maior, mais forte.
   * Uma orientação só substitui (a) um motivo interno obsoleto que manda receber no Omie ou (b) uma orientação
   * MAIS FRACA gravada nesta mesma execução — nunca uma divergência legítima nem outra mais forte.
   */
  // `retomada` (1.5-C2b-i) empata com `conclusaoPedida`: as duas dizem "NÃO receba"; a 1ª gravada fica.
  const PRECEDENCIA = { leituraIncompleta: 1, conclusaoPedida: 2, retomada: 2, recebidaVistaAntes: 3, pendenciaAlheia: 3, recebidaTroca: 4 } as const;
  /**
   * Gravador ÚNICO das orientações. Compare-and-update pelo lock E pelo motivo observado no primário (1.5-C1):
   * se outro escritor mudou o motivo, 0 linhas — e o dele vence. Motivo desconhecido → nada. Até 2 tentativas
   * POR CHAMADA (Codex 1.5-B P1 residual 9ª rodada); duas falhas: `ledger_incompleto`, e quem chama segue — o
   * próximo ramo de orientação da mesma execução tenta de novo (1.5-B 8ª P1.1). Residual 2 do B, declarado.
   */
  const gravarOrientacao = async (texto: string, precedencia: number, aceitaNulo = false): Promise<void> => {
    if (precedencia <= precedenciaGravada || motivoObservado === undefined) return;
    // Em retomada (§6) o motivo nulo também recebe a orientação: a NF não pode ficar sem o "NÃO receba".
    if (precedenciaGravada === 0 && !ehMotivoReceberManualObsoleto(motivoObservado) && !(aceitaNulo && motivoObservado === null)) return;
    for (let t = 1; t <= 2; t++) {
      const novo = motivo(texto);
      try {
        await repo.atualizarNfe(posse, { efetivacao_erro: novo }, undefined, motivoObservado);
        motivoObservado = novo;
        precedenciaGravada = precedencia;
        return;
      } catch (e3) {
        console.error(`[omie-nfe-recebimento] orientação não gravada (tentativa ${t}):`, msgErro(e3));
      }
    }
    ledger.incompleto = true;
  };
  /**
   * Toda consulta com identidade validada que VÊ a NF recebida vira evidência no ledger ANTES de qualquer
   * outra gravação (Codex 1.5-B P0 4ª rodada e P0.2 5ª rodada: a evidência da consulta inicial sumia quando
   * o UPDATE para efetivado falhava, e uma leitura regressiva depois deixava sair o Concluir — a 2ª entrada
   * de estoque). Gravação ESTRITA: `false` = não gravou, e quem chama não segue para escrita nenhuma.
   * Roda sobre o CORPO de toda resposta, ANTES da recusa por classificação (Codex 1.5-B P0.1 6ª rodada: uma
   * leitura S com código de status malformado era recusada sem deixar evidência): a leitura malformada não
   * AUTORIZA nada, mas um S com identidade válida é evidência defensiva.
   */
  const notarSeRecebida = async (est: ReturnType<typeof extrairEstadoConsulta>, origem: string, respostaOk: boolean): Promise<boolean> => {
    if (est.cRecebido !== "S" || !validarIdentidade(est, { nIdReceb, chaveAcesso: nfe.chave_acesso }).ok) return true;
    try {
      // A impressão da leitura prende um aceite de divergência a ESTA consulta (RCB28).
      const impressao = await impressaoDaEvidencia(est, respostaOk);
      await repo.registrar({ tentativa, operacao: "omie_recebida_vista", sucesso: true, fase: "resultado", detalhe: { origem, etapa: est.cEtapa, execucao: ctx.execucao, ...impressao } });
      // A orientação persistida de receber no Omie ficou obsoleta (Codex 1.5-B P1.4 7ª rodada): também quando a
      // chamada sai cedo (REDUNDANT/recusa) depois de ver S. Falha não bloqueia.
      await gravarOrientacao(`${origem}: ${MSG_RECEBIDA_TROCA}`, PRECEDENCIA.recebidaTroca);
      return true;
    } catch (e) {
      ledger.incompleto = true;
      console.error("[omie-nfe-recebimento] evidência de recebida não gravou:", msgErro(e));
      // Fallback durável: a marca no motivo. Se nem isso gravar, nada mais é durável — e nada é enviado.
      vistaPersistida = true;
      try {
        const r2 = await repo.atualizarNfe(posse, { efetivacao_erro: motivo(MSG_EVIDENCIA) });
        motivoObservado = r2.efetivacao_erro;
      } catch (e2) {
        console.error("[omie-nfe-recebimento] marca de recebida vista não gravou:", msgErro(e2));
        ctx.evidenciaPerdida = true; // a pendência desta execução fica aberta: a próxima trava
      }
      return false;
    }
  };
  /**
   * O Omie mostrou ESTA NF cancelada: evidência do encerramento (saída A). Não gravou → só o encerramento fica para a
   * próxima leitura; cancelada já não autoriza escrita nenhuma.
   */
  const notarSeCancelada = async (est: ReturnType<typeof extrairEstadoConsulta>, origem: string): Promise<void> => {
    if (est.cCancelada !== "S" || !validarIdentidade(est, { nIdReceb, chaveAcesso: nfe.chave_acesso }).ok) return;
    await registrar({ operacao: "omie_cancelada_vista", sucesso: true, fase: "resultado",
      detalhe: { origem, chave: nfe.chave_acesso, nIdReceb, recebido: est.cRecebido, etapa: est.cEtapa } });
  };
  /** Quando o banco passa a aceitar a saída, para a tela dizer. Não sei → `null`; quem decide é a RPC (RCB34). */
  const liberadoEm = async (situacao: "cancelada" | "incompleta"): Promise<string | null> => {
    try {
      const desde = await repo.leituraDesde(situacao);
      const ms = desde === null ? Number.NaN : Date.parse(desde);
      return Number.isFinite(ms) ? new Date(ms + ESPERA_SAIDA_MS).toISOString() : null;
    } catch (e) {
      console.error(`[omie-nfe-recebimento] desde quando a NF está ${situacao}: não consultado:`, msgErro(e));
      return null;
    }
  };
  try {
    await repo.registrar({ tentativa, operacao: "consulta_pendente", sucesso: true, fase: "resultado", detalhe: { execucao: ctx.execucao } });
  } catch (e) {
    return { http: 500, body: { ...base, success: false, modo: "pendencia_nao_gravada", erro: `não consegui registrar a consulta — nada foi consultado nem enviado ao Omie (${msgErro(e)})` } };
  }
  ctx.pendente = true;
  ctx.tentativa = tentativa;

  // Leitura DECISÓRIA no primário, depois da pendência e ANTES da 1ª consulta (1.5-C1): a NF e o histórico na
  // mesma transação, sob o lock. Daqui em diante nenhuma decisão usa o GET inicial.
  let historico: RegistroLedger[];
  try {
    const estadoApp = await repo.lerEstado(lockTs);
    // Prova de completude extra: a pendência DESTA execução acabou de ser gravada e tem de estar na leitura.
    if (!estadoApp.historico.some((r) => r.operacao === "consulta_pendente" && asStr(asRecord(r.detalhe).execucao) === ctx.execucao)) {
      throw new Error("a pendência desta execução não veio na leitura — histórico incompleto");
    }
    const n = estadoApp.nfe;
    // A NF não pode ter trocado de recebimento/chave/armazém entre o GET e a leitura no primário.
    if (n.id !== nfeId || n.omie_id_receb == null || n.omie_id_receb !== nfeGet.omie_id_receb ||
        n.chave_acesso !== nfeGet.chave_acesso || n.armazem !== nfeGet.armazem) {
      throw new Error("a NF lida no primário não confere com a do início (recebimento, chave ou armazém)");
    }
    const c = deps.credenciais(n.armazem);
    if (!c) throw new Error(`sem credencial Omie para o armazém "${n.armazem ?? "?"}"`);
    nfe = n;
    nIdReceb = n.omie_id_receb;
    creds = c;
    conta = (n.armazem ?? "").toUpperCase();
    historico = estadoApp.historico;
    // O motivo persistido passa a ser o da leitura no primário (mais recente que o RETURNING da tentativa).
    motivoObservado = n.efetivacao_erro;
    vistaPersistida = (n.efetivacao_erro ?? "").startsWith(MARCA_RECEBIDA_VISTA);
  } catch (e) {
    // Recusa SEM sobrescrever o motivo (Codex 1.5-B P1 9ª rodada): uma divergência legítima ou a orientação de
    // segurança fica. Só um motivo interno que ainda manda receber no Omie é trocado — decidido pelo motivo que
    // o UPDATE da tentativa devolveu do primário, sob o lock (Codex 1.5-C 3ª rodada), nunca pelo GET.
    const erro = `leitura do ledger falhou (fail-closed): ${msgErro(e)}`;
    await registrar({ operacao: "ler_ledger", sucesso: false, erro, fase: "resultado" });
    await gravarOrientacao(`ler_ledger: ${MSG_LEITURA_INCOMPLETA}`, PRECEDENCIA.leituraIncompleta);
    return responder({ success: false, modo: "recusado", erro });
  }
  const vistaPersistidaAntes = vistaPersistida;
  // O Omie JÁ mostrou esta NF recebida antes? (Codex 1.5-B P1.8 3ª rodada) Toda linha `reconciliado` nasce
  // de uma consulta com cRecebido=S. É evidência que prevalece sobre uma leitura posterior "aberta".
  const EVIDENCIA_RECEBIDA = ["reconciliado", "omie_recebida_vista"];
  // Só a evidência de execuções ANTERIORES: a desta chamada (consulta inicial) não é "mostrou antes".
  const jaVistaRecebida = vistaPersistidaAntes ||
    historico.some((r) => EVIDENCIA_RECEBIDA.includes(r.operacao) && asRecord(r.detalhe).execucao !== ctx.execucao);
  const PENDENCIA = ["consulta_pendente", "consulta_resolvida"];
  // O PAREAMENTO pendente+resolvida mora SÓ na RPC (UUID válido, comparação exata — Codex código C1 P1.1, 2ª
  // rodada): a edge pareava `"x"` com `"x "` pelo trim, e `null` com `null`. Toda pendência ALHEIA que a RPC
  // devolve está aberta.
  const pendenciaAberta = historico.some((r) => r.operacao === "consulta_pendente" && asRecord(r.detalhe).execucao !== ctx.execucao);
  // `retomada_encerrada` (1.5-C2b-i §7): a saída manual do dono. Não é escrita nem evidência — sai do histórico de
  // escrita e vira o estado `encerrada`.
  encerrada = historico.some((r) => r.operacao === "retomada_encerrada");
  // O aceite de divergência também não é escrita: vira o estado `aceite`, com o recebido aceito.
  const aceite = historico.find((r) => r.operacao === "divergencia_aceita");
  aceita = aceite !== undefined;
  historico = historico.filter((r) => !EVIDENCIA_RECEBIDA.includes(r.operacao) && !PENDENCIA.includes(r.operacao) &&
    r.operacao !== "retomada_encerrada" && r.operacao !== "divergencia_aceita");
  // Retomada exclusiva desde a 1ª intenção de QUALQUER escrita (§6). O histórico vem do mais recente ao mais antigo.
  houveIntencaoHist = historico.some((r) => r.fase === "intencao");
  ultimaOpIntencao = historico.find((r) => r.fase === "intencao")?.operacao ?? null;
  concluirPedidoHist = concluirFoiPedido(historico);
  // Orientação conservadora ANTES de qualquer saída antecipada (REDUNDANT, recusa por classificação — Codex
  // 1.5-C 2ª rodada, bloqueio 4): com evidência anterior de recebida ou pendência alheia, um motivo que ainda
  // manda receber no Omie é trocado já aqui, qualquer que seja o desfecho da consulta.
  if (jaVistaRecebida || nfe.status === "efetivado") {
    await gravarOrientacao(`leitura_regressiva: ${MSG_VISTA_ANTES}`, PRECEDENCIA.recebidaVistaAntes);
  } else if (pendenciaAberta) {
    await gravarOrientacao(`leitura_regressiva: ${MSG_PENDENCIA_ALHEIA}`, PRECEDENCIA.pendenciaAlheia);
  } else if (emRetomada()) {
    // Com intenção no histórico (§6), "receba no Omie" seria a 2ª entrada — trocado antes de qualquer saída
    // antecipada (REDUNDANT, trégua). Inclui o Concluir pedido (Codex código C1 P1.3).
    await orientarEmRetomada(orientacaoRetomada());
  }

  const chave = nfe.chave_acesso;
  // A reserva da trégua vem DEPOIS da leitura decisória e da orientação (§8, Q10): uma reserva negada sai com
  // a orientação já neutralizada e o status intacto — nada consultado, nada enviado.
  const c1 = await consultar(chave ? { nIdReceb, cChaveNfe: chave } : { nIdReceb }, "consultar");
  if (c1.tipo === "throttle") {
    await registrar({ operacao: "consultar", sucesso: false, erro: c1.erro, fase: "resultado", detalhe: { tregua: true } });
    return responder({ success: false, modo: "throttle", erro: `${c1.erro} — nada foi consultado nem enviado; tente novamente em instantes` });
  }
  const estado = c1.est;
  if (!c1.notou) return responder({ success: false, modo: "evidencia_nao_gravada", erro: MSG_EVIDENCIA });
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
  // Referência do confronto (1.5-C2b-i §6): com Concluir no histórico, os itens da intenção de Concluir MAIS
  // RECENTE (o banco prova que são os do último Alterar — RCB22); sem Concluir, o último Alterar.
  const intencaoRef = historico.find((r) => r.operacao === "concluir_recebimento" && r.fase === "intencao") ??
    historico.find((r) => r.operacao === "alterar_recebimento" && r.fase === "intencao");
  // "O app escreveu" é PROVA no ledger (toda escrita nova grava intenção antes), não as flags: a
  // reconciliação — esta e a do cron — liga as 3 flags sem escrever nada (Codex código P1.1).
  const appJaEscreveu = historico.length > 0;
  const houveIntencao = historico.some((r) => r.fase === "intencao");
  // Identidade de TODAS as intenções de escrita (Codex código 1.5 P1.4): uma só intenção de outra
  // conta/recebimento/chave — de Alterar, Etapa ou Concluir — torna o histórico contraditório, e nada
  // dele é reaproveitado nem serve de prova para reconciliar.
  const identidadeContraditoria = historico.some((r) => r.fase === "intencao" && !mesmaIdentidadeDaIntencao(r.detalhe, identidade));
  const pretendidosConfiaveis = !identidadeContraditoria && intencaoRef ? pretendidosDaIntencao(intencaoRef.detalhe) : null;
  const MSG_SEM_INTENCAO_CONFIAVEL = identidadeContraditoria
    ? "o histórico tem intenção de escrita de outra conta/recebimento/chave"
    : "o app escreveu nesta NF, mas não há intenção legível para confrontar";
  // Flags de passo ligadas pela METADE e nenhuma escrita no ledger: histórico INCONCLUSIVO (o escritor
  // antigo gravava o ledger em best-effort). A reconciliação liga as 3 juntas — metade não é ela (Codex P1-A).
  const qtdFlags = [flags.alterarOk, flags.etapaOk, flags.concluirOk].filter(Boolean).length;
  const historicoInconclusivo = !appJaEscreveu && qtdFlags > 0 && qtdFlags < 3;

  // ── 3. Bifurcação pelo estado no Omie ──
  const situacao = decidirAcaoRecebimento(estado);
  if (situacao === "cancelada") {
    // Efetivada que é cancelada depois já contou estoque: não é esta saída.
    if (aceite || !["conferido", "falha_efetivacao", "efetivacao_parcial"].includes(nfe.status ?? "")) {
      return await recusar("cancelada", "NF cancelada no Omie — nada foi enviado", "cancelada");
    }
    // O rastro de recebimento vai na oferta: o estoque do Omie pode ter subido antes do cancelamento.
    const oferta = async () => ({ encerramento: {
      liberado_em: await liberadoEm("cancelada"), recebida_no_omie: estado.cRecebido === "S" || jaVistaRecebida, concluir_enviado: concluirPedidoHist,
    } });
    if (!pedidoEncerramento) {
      const r = await recusar("cancelada", "NF cancelada no Omie — nada foi enviado", "cancelada");
      return { ...r, body: { ...r.body, ...(await oferta()) } };
    }
    const recusarEncerramento = async (modo: string, erro: string): Promise<RespostaFluxo> => {
      await registrar({ operacao: "encerrar_cancelada", sucesso: false, erro, fase: "resultado", detalhe: { modo } });
      return responder({ success: false, modo, erro, ...(await oferta()) });
    };
    let r: Awaited<ReturnType<RepoEfetivacao["encerrarCancelada"]>>;
    try {
      r = await repo.encerrarCancelada(posse, tentativa, pedidoEncerramento);
    } catch (e) {
      console.error("[omie-nfe-recebimento] encerramento sem resposta do banco:", msgErro(e));
      return await recusarEncerramento("encerramento_nao_confirmado", "não sei se o encerramento foi gravado: espere 1 minuto e atualize a lista. Se a NF ainda aparecer, encerre de novo");
    }
    if (!r) return await recusarEncerramento("encerramento_recusado", "outra execução assumiu esta NF — tente de novo");
    if (r.tipo === "recusado") return await recusarEncerramento("encerramento_recusado", r.erro);
    return responder({ success: true, modo: "cancelada_encerrada" });
  }

  if (situacao === "recebida") {
    if (historicoInconclusivo) {
      return await recusar("historico_inconclusivo", "passos marcados pela metade sem registro de escrita no app — confira no Omie; nada foi alterado");
    }
    // Idempotente: já efetivada e o Omie confirma recebida → nada a mudar (nem o efetivado_at). Mas, com
    // intenção do app no ledger, o Omie ainda tem de bater com ela (Codex P1-B): divergência é sinalizada
    // (motivo gravado, status histórico preservado), nunca "reconciliado".
    if (aceite) {
      // NF aceita com divergência: compara com o que foi ACEITO, nunca com o pedido, e não grava `reconciliado`
      // (RCB33). Igual = sucesso, o que torna idempotente o aceite cuja resposta se perdeu.
      // Aceite de leitura incompleta compara pela impressão: nele o lido tem ausentes, que `mesmaLeitura` nunca iguala.
      const incompleta = leituraIncompleta(estado);
      const igual = asRecord(aceite.detalhe).leitura_incompleta === true
        ? incompleta !== null && (await impressaoIncompleta(incompleta)) === asRecord(aceite.detalhe).impressao
        : mesmaLeitura(lidoDoAceite(aceite.detalhe), leituraConclusiva(estado));
      if (igual) {
        return responder({ success: true, modo: "divergencia_aceita" });
      }
      const erro = "o Omie mudou, ou não mostrou todos os campos, depois que a divergência desta NF foi aceita — confira no Omie; nada foi alterado no app";
      await registrar({ operacao: "aceite_desatualizado", sucesso: false, erro, fase: "resultado" });
      return responder({ success: false, modo: "aceite_desatualizado", erro });
    }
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
    // Aceite só com pedido legível e identidade íntegra. Leitura incompleta tem oferta própria: a tela mostra o que
    // faltou, e o banco exige a ciência e a repetição (RCB29, RCB34). O banco confere tudo de novo.
    const lido = pretendidosConfiaveis ? leituraConclusiva(estado) : null;
    const lidoIncompleto = pretendidosConfiaveis ? leituraIncompleta(estado) : null;
    const montarOferta = async (avisos: string[]): Promise<PropostaAceite | null> => {
      if (!pretendidosConfiaveis || !(lido || lidoIncompleto)) return null;
      const semDesfecho = concluirPedidoHist && !historico.some((r) => r.operacao === "concluir_recebimento" && r.fase === "resultado" &&
        (r.sucesso === true || asRecord(r.detalhe).benigno === true));
      if (lido) return proposta(await impressaoDaLeitura(lido), pretendidosConfiaveis, lido, semDesfecho);
      const itens = lidoIncompleto ?? [];
      return propostaIncompleta(await impressaoIncompleta(itens), pretendidosConfiaveis, itens, semDesfecho, avisos, await liberadoEm("incompleta"));
    };
    const processarAceite = async (pedido: NonNullable<PedidoAceite>, oferta: PropostaAceite | null, divergencias: string[]): Promise<RespostaFluxo> => {
      const recusarAceite = async (modo: string, erro: string, extra: Record<string, unknown> = {}): Promise<RespostaFluxo> => {
        await registrar({ operacao: "aceitar_divergencia", sucesso: false, erro, fase: "resultado", detalhe: { modo } });
        return responder({ success: false, modo, erro, ...extra });
      };
      const lidoAceito = lido ?? lidoIncompleto;
      if (!oferta || !lidoAceito) return await recusarAceite("aceite_recusado", `a leitura do Omie não permite o aceite: ${divergencias.join(" | ")}`);
      if (oferta.impressao !== pedido.impressao) {
        return await recusarAceite("divergencia_mudou", "o Omie mostra números diferentes dos que você conferiu — confira de novo antes de aceitar", { aceite: oferta });
      }
      let r: Awaited<ReturnType<RepoEfetivacao["aceitarDivergencia"]>>;
      try {
        r = await repo.aceitarDivergencia(posse, tentativa, { justificativa: pedido.justificativa, impressao: oferta.impressao, impressaoVersao: oferta.impressao_versao, lido: lidoAceito, cienteIncompleta: pedido.cienteIncompleta });
      } catch (e) {
        console.error("[omie-nfe-recebimento] aceite sem resposta do banco:", msgErro(e));
        return await recusarAceite("aceite_nao_confirmado", `não sei se o aceite foi gravado: espere 1 minuto e atualize a lista. Se a NF não aparecer como "${oferta.incompleta ? "Efetivado sem conferência completa" : "Efetivado com divergência"}", aceite de novo`);
      }
      if (!r) return await recusarAceite("aceite_recusado", "outra execução assumiu esta NF — tente de novo");
      if (r.tipo === "recusado") return await recusarAceite("aceite_recusado", r.erro, oferta.incompleta ? { aceite: oferta } : {});
      return responder({ success: true, modo: "divergencia_aceita", concluir_sem_desfecho: r.concluirSemDesfecho });
    };
    /**
     * NF ARMADA (Concluir autorizado, 1.5-C2b-ii): o banco decide e grava, e a guarda RCB31 recusa o UPDATE direto.
     * A oferta de aceite segue o desfecho do BANCO, não o confronto da edge: se as duas réguas discordarem, a NF
     * divergente ainda tem saída (revisão Fable P1-1).
     */
    const armada = nfe.confirmacao_intencao_id;
    const julgarNoBanco = async (intencaoId: string): Promise<RespostaFluxo> => {
      let j: ResultadoJuiz | null;
      try {
        j = await repo.resolverConfirmacao(posse, tentativa, intencaoId, leituraParaJuiz(estado));
      } catch (e) {
        return estadoNaoGravado("NF recebida no Omie", e);
      }
      if (!j) return responder({ success: false, modo: "recusado", erro: "outra execução assumiu esta NF — tente de novo" });
      if (j.desfecho === "confirmada") return responder({ success: true, modo: "reconciliado" });
      const divergencias = [...j.diferencas, ...j.inconclusivos];
      // `inconclusiva` só tem saída pela leitura incompleta; com leitura completa, o que falta é no pedido.
      const oferta = j.desfecho === "divergente" || lidoIncompleto ? await montarOferta(divergencias) : null;
      if (pedidoAceite) return await processarAceite(pedidoAceite, oferta, divergencias);
      return responder({ success: false, modo: "efetivacao_parcial", divergencias, confirmacao: j.desfecho, ...(oferta ? { aceite: oferta } : {}) });
    };
    if (appJaEscreveu) {
      // O app escreveu nesta NF: "recebida" só vale com o que o app pediu.
      const conf = pretendidosConfiaveis
        ? confrontarComPretendidos(estado, { nIdReceb, chaveAcesso, pretendidos: pretendidosConfiaveis, recebido: "S" })
        : { confirmado: false, divergencias: [MSG_SEM_INTENCAO_CONFIAVEL] };
      if (!conf.confirmado) {
        const oferta = await montarOferta(conf.divergencias);
        if (pedidoAceite) return await processarAceite(pedidoAceite, oferta, conf.divergencias);
        if (armada) return await julgarNoBanco(armada);
        await registrar({ operacao: "reconciliado", sucesso: false, erro: conf.divergencias.join(" | "), fase: "resultado", detalhe: { com_intencao: true } });
        try {
          await repo.atualizarNfe(posse, { status: "efetivacao_parcial", efetivacao_erro: motivo(resumirErros(conf.divergencias.map((d) => ({ operacao: "reconsulta", erro: d })))) }, nfe.status ?? "");
        } catch (e) {
          return estadoNaoGravado("NF recebida no Omie com divergência", e);
        }
        return responder({ success: false, modo: "efetivacao_parcial", divergencias: conf.divergencias, ...(oferta ? { aceite: oferta } : {}) });
      }
    }
    if (armada) return await julgarNoBanco(armada);
    try {
      // Compare-and-update pelo status lido (Codex P1.4): se a conferência mudou a NF no meio (ex.: virou
      // divergencia), o UPDATE não pega e nada é sobrescrito.
      await repo.atualizarNfe(posse, {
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
    const erro = vista ? MSG_VISTA_ANTES : MSG_PENDENCIA_ALHEIA;
    await registrar({ operacao: "leitura_regressiva", sucesso: false, erro, fase: "resultado", detalhe: { situacao, ...(vista ? {} : { pendencia: true }) } });
    // Exceção (Codex 1.5-B P1.4 6ª rodada): um motivo persistido que ORIENTA receber no Omie ficou obsoleto
    // (a tela o exibe) e contradiz esta resposta. Ele, e só ele, é trocado — em geral já foi, antes da consulta.
    await gravarOrientacao(`leitura_regressiva: ${erro}`, vista ? PRECEDENCIA.recebidaVistaAntes : PRECEDENCIA.pendenciaAlheia);
    return responder({ success: false, modo: "recusado", erro });
  }
  // Retomada ENCERRADA pelo dono (§7): o app não escreve mais. `efetivar` recusa antes de ler itens (o motivo é
  // o mesmo que a RPC gravou); `reconciliar` volta a responder `aberta_no_omie` — receber no Omie agora é a
  // saída, e o "Já recebida no Omie?" confronta com a intenção quando o Omie mostrar recebida.
  if (encerrada && situacao === "aberta") {
    if (acao === "efetivar") return await recusar("recusa_retomada_encerrada", MSG_RETOMADA_ENCERRADA, "retomada_encerrada"); // `retomada_encerrada` no ledger é só da RPC do dono (RCB05)
    await registrar({ operacao: "reconciliar", sucesso: false, erro: "ainda aberta no Omie (retomada encerrada)", fase: "resultado" });
    return responder({ success: false, modo: "aberta_no_omie", retomada_encerrada: true, erro: "A NF-e ainda não foi recebida no Omie" });
  }
  if (!encerrada && (situacao === "inconsistente" || situacao === "desconhecido" || (situacao === "aberta" && acao !== "efetivar")) && concluirFoiPedido(historico)) {
    // O app JÁ pediu a conclusão (Codex 1.5-B P1.8, 2ª rodada: ANTES do ramo inconsistente, nas duas
    // ações): o Omie ainda não mostra recebida, e "receba no Omie" orientaria uma 2ª entrada manual de
    // estoque. `efetivar` para em parcial como o passo 4 (P2-A); `reconciliar` só consulta — status
    // intacto, e o motivo persistido troca para a orientação de esperar.
    const erro = MSG_CONCLUSAO_PEDIDA;
    if (acao === "efetivar") return await parar(flags, [{ operacao: "concluir_recebimento", erro }], true);
    await registrar({ operacao: "reconciliar", sucesso: false, erro, fase: "resultado", detalhe: { conclusao_pedida: true, situacao } });
    // Mesmo contrato da recusa (Codex código C1 P1.2): não rebaixa orientação mais forte desta execução, e só
    // sobrescreve o motivo que ainda é o observado no primário.
    if (precedenciaGravada < PRECEDENCIA.conclusaoPedida && motivoObservado !== undefined) {
      const novo = motivo(`concluir_recebimento: ${erro}`);
      try {
        await repo.atualizarNfe(posse, { efetivacao_erro: novo }, undefined, motivoObservado);
        motivoObservado = novo;
      } catch (e) {
        ledger.incompleto = true;
        console.error("[omie-nfe-recebimento] efetivacao_erro não gravou:", msgErro(e));
      }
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
    if (emRetomada()) {
      // §6: com intenção no histórico, `aberta_no_omie` (o toast "receba no Omie") seria a 2ª entrada — o app
      // está no meio da coreografia (SETs feitos, Concluir ainda não). Status intacto; motivo de retomada.
      const o = orientacaoRetomada();
      await orientarEmRetomada(o);
      return responder({ success: false, modo: "efetivacao_parcial", em_retomada: true, erro: o, causa: "ainda aberta no Omie" });
    }
    return responder({ success: false, modo: "aberta_no_omie", erro: "A NF-e ainda não foi recebida no Omie" });
  }

  // ── 4. Conclusão anterior ANTES de gates e itens (Codex P2-A) ──
  // Qualquer pedido anterior de Concluir: o Omie pode ter dado entrada e ainda não mostrar. Antes, uma
  // recusa de gate/itens saía primeiro e a NF ficava no status de antes, como se nada tivesse sido pedido.
  if (concluirFoiPedido(historico)) {
    return await parar(flags, [{ operacao: "concluir_recebimento", erro: MSG_CONCLUIR_SEM_DESFECHO }], true);
  }
  // Concluir anterior comprovadamente NÃO enviado (toda intenção com a SUA prova — §5): retomada do Concluir
  // numa época nova (1.5-C2b-i, E2). NENHUM SET é reenviado (RCB19 no banco; reenviar a Etapa desfazia uma
  // mudança humana no Omie — Codex 1.5-B P1.6 3ª rodada): exige a intenção legível igual, etapa 40 e itens
  // iguais na decisora posterior ao cadastro, e a conversão revalidada; qualquer diferença para em retomada.
  const retomadaConcluir = historico.some((r) => r.operacao === "concluir_recebimento" && r.fase === "intencao");
  /**
   * Recusa ANTES de escrever nesta chamada. Sem intenção no histórico, o status fica intacto. Com
   * intenção, o Omie pode ter o efeito de uma tentativa anterior: a recusa vira `efetivacao_parcial`
   * (Codex P2-A) — nunca o status "limpo" de antes.
   */
  const recusarAntesDeEscrever = async (operacao: string, erro: string, modo?: string): Promise<RespostaFluxo> =>
    houveIntencao ? await parar(flags, [{ operacao, erro }], true) : await recusar(operacao, erro, modo);

  // Escrita no Omie desligada por armazém (`ARMAZENS_COM_ESCRITA`: vazia desde a v2.10). Recusa
  // antes de ler itens. Sem intenção anterior o status não muda (a NF segue conferida, e "Já recebida
  // no Omie?" reconcilia); com intenção, vira parcial como toda recusa (Codex código 1.5 P2.1).
  // Trava do piloto: num armazém ligado, só as NFs de `NFS_COM_ESCRITA` escrevem. `undefined` (não `??`): `null` é "sem trava".
  const armazemLigado = escritaHabilitada(nfe.armazem, deps.armazensComEscrita ?? ARMAZENS_COM_ESCRITA);
  const nfLiberada = nfLiberadaParaEscrita(nfe.id, deps.nfsComEscrita === undefined ? NFS_COM_ESCRITA : deps.nfsComEscrita);
  if (!armazemLigado || !nfLiberada) {
    const onde = `${conta || "?"}${armazemLigado ? " (piloto restrito a outra NF)" : ""}`;
    // Em retomada (R8): nada de "receba no Omie" — a saída é o encerramento pelo dono (§7).
    if (emRetomada()) {
      return await parar(flags, [{ operacao: "escrita_desligada", erro: `escrita no Omie pelo app desligada para o armazém ${onde} com a NF em retomada` }], true, orientacaoRetomada(true));
    }
    return await recusarAntesDeEscrever("escrita_desligada", `escrita no Omie pelo app ainda desligada para o armazém ${onde} — receba a NF no Omie e use "Já recebida no Omie?"`, "escrita_desligada");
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
    const cs = await consultar({ cChaveNfe: chaveAcesso }, "reconsultar_antes_set");
    if (cs.tipo === "throttle") {
      await registrar({ operacao: "reconsultar_antes_set", sucesso: false, erro: cs.erro, fase: "resultado", detalhe: { tregua: true } });
      // Com intenção no histórico (P1.6), a reserva negada para em parcial — nunca o status "limpo".
      if (houveIntencao) return await parar(flags, [{ operacao: "reconsultar_antes_set", erro: `${cs.erro} — nada enviado; use Reprocessar em 1 minuto` }], true);
      return responder({ success: false, modo: "throttle", erro: `${cs.erro} — nada enviado; tente de novo em 1 minuto` });
    }
    const agoraOmie = cs.est;
    if (!cs.notou) return await recusarAntesDeEscrever("evidencia", MSG_EVIDENCIA);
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
  if (!retomadaConcluir && (!flags.alterarOk || !flags.etapaOk)) {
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
    const ehConcluir = operacao === "concluir_recebimento";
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
    // Intenção ANTES, pela RPC nova (1.5-C2b-i §3): posse (lock + época), prova quantitativa dos itens,
    // conversão sob SHARE lock e, na MESMA transação, a NF em parcial com o motivo de retomada. Se não gravar,
    // não escreve: o ledger é a prova do que foi pedido ao Omie.
    let gravada: IntencaoGravada | null;
    try {
      gravada = await repo.registrarIntencao(posse, { tentativa, operacao, sucesso: null, fase: "intencao", detalhe: { metodo, conta, nIdReceb, chave: chaveAcesso, ...detalhe } });
    } catch (e) {
      falhas.push({ operacao, erro: `intenção não gravada — nada enviado (${msgErro(e)})` });
      return { tipo: "falhou" };
    }
    if (!gravada) {
      return { tipo: "resposta", resposta: { http: 409, body: { ...base, success: false, modo: "lock_perdido", erro: `o lock expirou antes de ${operacao} — nada enviado neste passo; tente de novo`, ...extras() } } };
    }
    // O banco já gravou status e motivo (R2): são os observados daqui em diante — o CAS de um `parar` posterior
    // compara com eles, e a orientação de retomada vence qualquer erro bruto desta execução.
    const intencaoId = gravada.intencaoId;
    nfe.status = gravada.status;
    motivoObservado = gravada.efetivacaoErro;
    vistaPersistida = (gravada.efetivacaoErro ?? "").startsWith(MARCA_RECEBIDA_VISTA);
    precedenciaGravada = Math.max(precedenciaGravada, PRECEDENCIA.retomada);
    intencaoNestaExecucao = true;
    ultimaOpIntencao = operacao;
    if (ehConcluir) concluirNestaExecucao = "pedido";
    /** Todo resultado desta escrita aponta para a SUA intenção (a guarda de INSERT confere o vínculo no Concluir). */
    const vinculo = { intencao_id: intencaoId };
    // ── Portão ENTRE a intenção gravada e o envio (Codex 1.5-B P0.2/P1.6) ──
    const t = deps.agora().getTime();
    const naoEnviar = !decisoraVale(TREGUA_MS)
      ? "a consulta que decidiu a escrita envelheceu além da trégua antes do envio — nada enviado; use Reprocessar"
      : (inicio + TETO_SINCRONO_MS) - t < ENVIO_MIN_MS
        ? "sem tempo para enviar depois de gravar a intenção — nada enviado; use Reprocessar"
        : null;
    if (naoEnviar) {
      if (ehConcluir) {
        // ÚNICA prova de não envio do Concluir (§4): pela RPC, ANTES de qualquer autorização. Falhou → a
        // intenção fica órfã = pedido (seguro: nada sai, e o §7 é a saída).
        if (!ctx.evidenciaPerdida) {
          try {
            const ne = await repo.registrarConcluirNaoEnviado(posse, tentativa, intencaoId, naoEnviar);
            if (ne) {
              concluirNestaExecucao = "nao_enviado";
              motivoObservado = ne.efetivacaoErro;
              // R1: a RPC fechou a pendência desta execução — o fim da execução não tenta de novo.
              if (ne.pendenciaFechada) ctx.pendente = false;
            } else {
              ledger.incompleto = true;
              console.error("[omie-nfe-recebimento] não envio do Concluir não gravado: posse perdida (a intenção fica como pedido)");
            }
          } catch (e) {
            ledger.incompleto = true;
            console.error("[omie-nfe-recebimento] não envio do Concluir não gravado (a intenção fica como pedido):", msgErro(e));
          }
        }
      } else {
        await registrar({ operacao, sucesso: false, erro: naoEnviar, fase: "resultado", detalhe: { nao_enviado: true, ...vinculo } });
      }
      falhas.push({ operacao, erro: naoEnviar });
      return { tipo: "falhou" };
    }
    if (ehConcluir) {
      // Decisão PRIVADA no banco (§4): `true` só para quem a gravou. false/erro/resposta perdida → NÃO envia e
      // NÃO produz não envio (a decisão pode ter sido gravada): pedido possível, o §7 é a saída.
      let autorizado = false;
      try {
        autorizado = (await repo.autorizarEnvioConcluir(posse, intencaoId)) === true;
      } catch (e) {
        console.error("[omie-nfe-recebimento] autorização do Concluir sem resposta (fica como pedido):", msgErro(e));
      }
      if (!autorizado) {
        const erro = "a autorização do envio da conclusão não foi confirmada pelo banco — nada enviado; confira no Omie";
        await registrar({ operacao, sucesso: false, erro, fase: "resultado", detalhe: { envio: "nao_autorizado", ...vinculo } });
        falhas.push({ operacao, erro });
        return { tipo: "falhou" };
      }
      // ── ÚLTIMO PORTÃO (NOVO P0.1): SÍNCRONO, sem `await` entre ele e o envio. A autorização pode ter demorado
      // (D-AUT4): decisora mais velha que a trégua ou deadline curto → não envia, e já não há como provar não
      // envio (a decisão é `envio_autorizado`): pedido possível. ──
      const ultimoPortao = !decisoraVale(TREGUA_MS)
        ? "a consulta que decidiu a conclusão envelheceu além da trégua durante a autorização — nada enviado; confira no Omie"
        : deadline - deps.agora().getTime() < ENVIO_MIN_MS
          ? "sem tempo para enviar a conclusão depois da autorização — nada enviado; confira no Omie"
          : null;
      if (ultimoPortao) {
        await registrar({ operacao, sucesso: false, erro: ultimoPortao, fase: "resultado", detalhe: { envio: "ultimo_portao", ...vinculo } });
        falhas.push({ operacao, erro: ultimoPortao });
        return { tipo: "falhou" };
      }
    }
    escreveuNestaChamada = true;
    const res = await callReceb(metodo, param);
    if (res.error && res.naoEnviado) {
      // O transporte recusou ANTES do fetch: a chamada não foi feita. No SET, o resultado comum. No Concluir
      // (já autorizado), o texto/flag do transporte NÃO é prova (§2): `nao_enviado_transporte`, e fica pedido.
      const erro = `${asStr(asRecord(res.data).message) ?? "sem tempo para chamar o Omie"} — use Reprocessar`;
      await registrar({ operacao, sucesso: false, erro, fase: "resultado", detalhe: { ...(ehConcluir ? { nao_enviado_transporte: true } : { nao_enviado: true }), ...vinculo } });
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
      await registrar({ operacao, sucesso: false, erro: des.erro, omie_status: des.omieStatus, fase: "resultado", detalhe: { indeterminada: true, ...vinculo } });
      falhas.push({ operacao, erro: des.erro });
      efeitoPossivel = true;
      return { tipo: "falhou" };
    }
    const sucesso = des.tipo === "sucesso";
    if (des.tipo === "rejeitada") {
      // "Já está na etapa"/"já concluído" é REJEIÇÃO explícita (Codex 1.5-B P1.4): nunca liga a flag nem
      // vira sucesso — o ledger guarda a rejeição como foi, e quem confirma o efeito é a consulta.
      const benigno = erroBenigno(des.erro, operacao);
      await registrar({ operacao, sucesso: false, erro: des.erro, omie_status: des.omieStatus, fase: "resultado", detalhe: { ...(benigno ? { benigno: true } : {}), ...vinculo } });
      if (benigno) return { tipo: "benigno", erro: des.erro };
      falhas.push({ operacao, erro: des.erro });
      return { tipo: "falhou" };
    }
    await registrar({ operacao, sucesso, erro: null, omie_status: des.omieStatus, fase: "resultado", detalhe: vinculo });
    try {
      await repo.atualizarNfe(posse, { [flagCol]: true });
    } catch (e) {
      return { tipo: "resposta", resposta: estadoNaoGravado(`${metodo} aplicado no Omie`, e) };
    }
    return { tipo: "ok" };
  };

  if (!retomadaConcluir && !flags.alterarOk) {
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
  if (!retomadaConcluir && !flags.etapaOk && estadoVigente.cEtapa !== "40") {
    const r = await executarPasso("alterar_etapa", "alterar_etapa_ok", "AlterarEtapaRecebimento",
      { nIdReceb, cChaveNfe: chaveAcesso, cEtapa: "40" }, { cEtapa: "40", itens: pretendidos });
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
      const rv = await consultar({ nIdReceb }, "revalidar");
      if (rv.tipo === "throttle") {
        falhas.push({ operacao: "revalidar", erro: `${rv.erro} — conclusão adiada; use Reprocessar em 1 minuto` });
        return await parar(flags, falhas, efeitoPossivel);
      }
      estadoRevalidado = rv.est;
      if (!rv.notou) {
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
    // confronto com a intenção persistida) fecha como efetivada. O PR C torna o estado durável.
    try {
      await repo.atualizarNfe(posse, { status: "efetivacao_parcial", efetivacao_erro: motivo(`concluir_recebimento: ${MSG_AGUARDANDO_CONFIRMACAO}`) });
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
