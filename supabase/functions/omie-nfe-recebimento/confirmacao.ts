/**
 * Modo CRON (1.5-C2b-ii): confere no Omie, sozinho, a NF cujo Concluir foi autorizado. Caminho separado do
 * `fluxo.ts` de propósito: as dependências só têm UMA chamada ao Omie, de leitura, e RPCs. Não existe aqui
 * método que escreva no Omie nem que faça UPDATE em `nfe_recebimentos` — a garantia é do tipo.
 */
import { mensagemDeErro } from "../_shared/erro-mensagem.ts";
import { impressaoDaEvidencia } from "./aceite.ts";
import { LOCK_TTL_MIN, TETO_SINCRONO_MS, type LinhaLedger, type OmieCallResult, type Posse, type RespostaFluxo } from "./fluxo.ts";
import { type LeituraJuiz, leituraParaJuiz, type ResultadoJuiz } from "./juiz.ts";
import { classificarRespostaOmie, type Credenciais, decidirAcaoRecebimento, ehRedundante, extrairEstadoConsulta, validarIdentidade } from "./regras.ts";

/** Como o despacho termina quando a NF não chega ao juiz. O banco limita a classe (RCB32). */
export type DesfechoDespacho = "nao_recebida" | "sem_verificacao" | "cancelada";

export type Reserva =
  | { ok: true; epoca: number; tentativa: number; nIdReceb: number; chaveAcesso: string | null; armazem: string | null }
  | { ok: false; motivo: "obsoleto" | "lock" };

export interface RepoConfirmacao {
  /** Consome o despacho e pega lock + época na mesma transação. Lock ocupado NÃO consome. */
  reservar(lockTs: string, cutoff: string): Promise<Reserva>;
  registrar(linha: LinhaLedger): Promise<void>;
  treguaReservar(conta: string, metodo: string, param: Record<string, unknown>, chamada: string): Promise<{ ok: boolean; esperaMs: number }>;
  treguaLiberar(conta: string, metodo: string, param: Record<string, unknown>, chamada: string, chamou: boolean, redundant: boolean): Promise<boolean>;
  resolver(posse: Posse, tentativa: number, leitura: LeituraJuiz): Promise<ResultadoJuiz | null>;
  /** Fecha o despacho pelo próprio id; `false` = já não era o da vez. */
  fechar(desfecho: DesfechoDespacho, erro: string): Promise<boolean>;
  liberar(posse: Posse): Promise<void>;
}

export interface DepsConfirmacao {
  execucaoId: string;
  repo: RepoConfirmacao;
  /** A ÚNICA chamada ao Omie deste modo. */
  consultarRecebimento(param: Record<string, unknown>, creds: Credenciais, conta: string, deadline: number): Promise<OmieCallResult>;
  credenciais(armazem: string | null): Credenciais | null;
  inicio: number;
  agora(): Date;
}

export interface PedidoCron { nfeId: string; intencaoId: string; despacho: string; }

const RE_UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;
const uuid = (v: unknown): v is string => typeof v === "string" && RE_UUID.test(v);
const msgErro = (e: unknown): string => mensagemDeErro(e) ?? "erro sem mensagem";

/** Corpo que `recebimento_confirmacao_despachar()` envia. Estrito: só `reconciliar`, só estas chaves. */
export function lerPedidoCron(corpo: Record<string, unknown>): PedidoCron | null {
  const chaves = Object.keys(corpo).sort().join(",");
  if (chaves !== "acao,despacho,intencao_id,nfe_recebimento_id,origem" || corpo.origem !== "cron" || corpo.acao !== "reconciliar") return null;
  if (!uuid(corpo.nfe_recebimento_id) || !uuid(corpo.intencao_id) || !uuid(corpo.despacho)) return null;
  return { nfeId: corpo.nfe_recebimento_id, intencaoId: corpo.intencao_id, despacho: corpo.despacho };
}

/**
 * Porta do modo cron. `null` = não é cron (segue para o JWT). Com `origem:"cron"` a resposta é SEMPRE daqui: sem o
 * segredo é 401, mesmo com JWT de staff, e corpo fora do contrato é 400.
 */
export function portaDoCron(corpo: unknown, temSegredo: () => boolean): { tipo: "pedido"; pedido: PedidoCron } | { tipo: "recusa"; http: 400 | 401; erro: string } | null {
  if (!corpo || typeof corpo !== "object" || Array.isArray(corpo)) return null;
  const c = corpo as Record<string, unknown>;
  if (c.origem !== "cron") return null;
  if (!temSegredo()) return { tipo: "recusa", http: 401, erro: "Unauthorized" };
  const pedido = lerPedidoCron(c);
  return pedido ? { tipo: "pedido", pedido } : { tipo: "recusa", http: 400, erro: 'corpo do cron fora do contrato (só acao "reconciliar")' };
}

export async function confirmarNfe(pedido: PedidoCron, deps: DepsConfirmacao): Promise<RespostaFluxo> {
  const { repo } = deps;
  const base = { nfe_recebimento_id: pedido.nfeId, acao: "reconciliar", origem: "cron" };
  const responder = (modo: string, extra: Record<string, unknown> = {}, http = 200): RespostaFluxo =>
    ({ http, body: { ...base, success: modo === "confirmada", modo, ...extra } });
  /** Falha ao fechar só loga: a coleta fecha o despacho vencido e conta a falha. */
  const fechar = async (desfecho: DesfechoDespacho, erro: string): Promise<RespostaFluxo> => {
    try {
      if (!(await repo.fechar(desfecho, erro))) console.warn("[omie-nfe-recebimento] cron: o despacho já não era o da vez ao fechar");
    } catch (e) {
      console.error("[omie-nfe-recebimento] cron: despacho não fechado (a coleta conta a falha):", msgErro(e));
    }
    return responder(desfecho, { erro });
  };

  const lockTs = deps.agora().toISOString();
  const cutoff = new Date(deps.agora().getTime() - LOCK_TTL_MIN * 60_000).toISOString();
  let reserva: Reserva;
  try {
    reserva = await repo.reservar(lockTs, cutoff);
  } catch (e) {
    // Não sei se consumiu: nada foi consultado, e a coleta fecha o despacho.
    console.error("[omie-nfe-recebimento] cron: reserva sem resposta:", msgErro(e));
    return responder("reserva_falhou", { erro: "não consegui reservar a conferência — nada foi consultado" }, 500);
  }
  if (!reserva.ok) {
    if (reserva.motivo === "obsoleto") return responder("obsoleto");
    return await fechar("sem_verificacao", "outra execução está com esta NF");
  }

  const posse: Posse = { lockTs, epoca: reserva.epoca };
  const { tentativa, nIdReceb } = reserva;
  const registrar = (operacao: string, detalhe: Record<string, unknown> = {}) =>
    repo.registrar({ tentativa, operacao, sucesso: true, fase: "resultado", epoca: posse.epoca, detalhe: { ...detalhe, execucao: deps.execucaoId, epoca: posse.epoca } });
  /** A pendência desta execução pode ser fechada? Falso se uma consulta viu `S` e nada durável ficou. */
  let fecharPendencia = false;

  const conferir = async (): Promise<RespostaFluxo> => {
    const creds = deps.credenciais(reserva.armazem);
    if (!creds) return await fechar("sem_verificacao", `sem credencial Omie para o armazém "${reserva.armazem ?? "?"}"`);
    const conta = (reserva.armazem ?? "").toUpperCase();
    try {
      await registrar("consulta_pendente");
    } catch (e) {
      return await fechar("sem_verificacao", `não consegui registrar a consulta — nada foi consultado (${msgErro(e)})`);
    }
    fecharPendencia = true;

    // Trégua SEM espera: o próximo ciclo tenta de novo. O parâmetro é o MESMO da consulta inicial do clique humano:
    // a trégua é por parâmetro, e outra forma não serializaria os dois.
    const param = reserva.chaveAcesso ? { nIdReceb, cChaveNfe: reserva.chaveAcesso } : { nIdReceb };
    const chamada = crypto.randomUUID();
    try {
      if (!(await repo.treguaReservar(conta, "ConsultarRecebimento", param, chamada)).ok) return await fechar("sem_verificacao", "trégua do Omie ocupada por outra consulta");
    } catch (e) {
      return await fechar("sem_verificacao", `trégua do Omie não reservada (${msgErro(e)})`);
    }
    const r = await deps.consultarRecebimento(param, creds, conta, deps.inicio + TETO_SINCRONO_MS);
    const cls = classificarRespostaOmie({ httpOk: !r.error, status: r.error ? r.status : 200, body: r.data });
    const est = extrairEstadoConsulta(r.data);
    const ident = validarIdentidade(est, { nIdReceb, chaveAcesso: reserva.chaveAcesso });

    // Viu `S` com identidade válida → evidência ANTES de liberar a trégua e de qualquer decisão, mesmo com
    // resposta recusada depois. Não gravou → para aqui, com a pendência aberta (a mesma regra do fluxo humano).
    let evidenciaPerdida = false;
    if (est.cRecebido === "S" && ident.ok) {
      try {
        await registrar("omie_recebida_vista", { origem: "cron", etapa: est.cEtapa, ...(await impressaoDaEvidencia(est, cls.sucesso)) });
      } catch (e) {
        console.error("[omie-nfe-recebimento] cron: evidência de recebida não gravou:", msgErro(e));
        evidenciaPerdida = true;
        fecharPendencia = false;
      }
    }
    try {
      await repo.treguaLiberar(conta, "ConsultarRecebimento", param, chamada, true, !cls.sucesso && ehRedundante(cls.erro));
    } catch (e) {
      console.error("[omie-nfe-recebimento] cron: trégua não liberada (a posse vence em 180 s):", msgErro(e));
    }
    if (evidenciaPerdida) return await fechar("sem_verificacao", "o Omie mostra a NF recebida e o app não gravou a evidência");
    if (!cls.sucesso) return await fechar("sem_verificacao", `consulta ao Omie falhou: ${cls.erro ?? "erro"}`);
    if (!ident.ok) return await fechar("sem_verificacao", ident.erro ?? "identidade não confere");

    const situacao = decidirAcaoRecebimento(est);
    // A saída de NF cancelada conta quanto tempo o Omie a mostra assim SEM leitura diferente no meio
    // (`nfe_leitura_omie_desde`): a cancelada deixa a evidência, e a que não é cancelada nem recebida deixa `consultar`.
    if (situacao !== "recebida") {
      try {
        if (situacao === "cancelada") await registrar("omie_cancelada_vista", { origem: "cron", chave: reserva.chaveAcesso, nIdReceb, recebido: est.cRecebido, etapa: est.cEtapa });
        else await registrar("consultar", { origem: "cron", situacao });
      } catch (e) {
        return await fechar("sem_verificacao", `o app não registrou o que o Omie mostrou (${msgErro(e)})`);
      }
    }
    if (situacao === "cancelada") return await fechar("cancelada", "NF cancelada no Omie");
    if (situacao !== "recebida") return await fechar("nao_recebida", `o Omie ainda não mostra recebida (${situacao})`);
    try {
      const j = await repo.resolver(posse, tentativa, leituraParaJuiz(est));
      if (!j) return responder("posse_perdida");
      return responder(j.desfecho, { diferencas: j.diferencas, inconclusivos: j.inconclusivos });
    } catch (e) {
      // Recusa do banco ou resposta perdida. Se o juiz chegou a gravar, o despacho já fechou e isto não conta.
      return await fechar("sem_verificacao", `o banco não decidiu a confirmação (${msgErro(e)})`);
    }
  };

  try {
    return await conferir();
  } finally {
    if (fecharPendencia) {
      try {
        await registrar("consulta_resolvida");
      } catch (e) {
        console.error("[omie-nfe-recebimento] cron: pendência não fechada (a próxima execução trava a NF):", msgErro(e));
      }
    }
    try {
      await repo.liberar(posse);
    } catch (e) {
      console.error("[omie-nfe-recebimento] cron: lock não liberado (expira no TTL):", msgErro(e));
    }
  }
}
