// Caminho NOVO da OS de Afiação: envio a partir do RECIBO por conta (2.2, migration 20261203230000 — PR-A1).
// Espelho do `omie-vendas-sync/recibo-pv.ts`, com as regras da OS do caminho antigo (`os-idempotente.ts`):
//   0. ANTES de qualquer efeito (inclusive syncCliente / register_carteira_member): vendedor = dono do rascunho,
//      titular = o do recibo, conta/estado/OS/cliente/serviços/pagamento = os do recibo (`validarReciboOs`);
//   1. registrar_despacho (commit próprio; garante a reserva em afiacao_os_envio com a chave DO RECIBO) ANTES do
//      IncluirOS — falhou, nada vai ao Omie;
//   2. IncluirOS com a chave FIXA do recibo; serviços, desconto e PARCELAS saem do recibo (o total congelado rateado
//      em centavos e conferido antes do HTTP — nunca o total do corpo);
//   3. QUALQUER falha ou resposta que não prova a criação → ConsultarOS pela chave: achou a NOSSA ativa → reconcilia;
//      cancelada → nada confirmado; não achou → relança o ORIGINAL;
//   4. ConsultarOS de novo após a criação: valor, serviços E parcelas lidos do ERP; parcela que não confere = leitura
//      inconclusiva (pendente), nunca confirmada;
//   5. confirmar_recibo: vínculo em afiacao_os_envio + veredito + total observado, numa transação só. Sem a RPC
//      (PGRST202) LANÇA — não há fallback legado para recibo (o deploy é migration → edge);
//   6. PID já gravado no recibo (pendente ou terminal) NUNCA reinclui: ConsultarOS confere o MESMO PID ativo; OS
//      ausente (excluída) ou cancelada não é recomposta (`OsAcaoNoOmieError`);
//   7. registro local (espelho + `orders`) também na DIVERGENTE e na releitura: insere se falta e ATUALIZA número e
//      total observados do mesmo PID (o upsert que ignora duplicata preservava a chave e o total 0).
import { mensagemDeErro } from "../_shared/erro-mensagem.ts";
import { centavosDaLinhaExata, centavosDoValor } from "../_shared/centavos-exato.ts";
import {
  conferirReciboParaEnvio,
  decidirVeredito,
  decimalNormalizado,
  type LeituraErp,
  lerOsOmie,
  type LinhaRecibo,
  mesmoMulticonjunto,
  type ReciboEnvio,
  type Veredito,
} from "../_shared/recibo-conta.ts";
import { ausenciaDaOS, inclusaoValida, lerConsultaOS } from "./chave-os.ts";
import { OsAcaoNoOmieError } from "./os-idempotente.ts";
import { metodoPagamentoOsConhecido, montarParcelasOS, parcelasComValor } from "./parcelas-os.ts";

export interface ConfirmacaoOsArgs {
  p_recibo_id: string;
  p_despacho_id: string;
  p_erp_id: number;
  p_erp_numero: string;
  p_valor_observado: string | null;
  p_linhas_erp: unknown[] | null;
  p_prova: Record<string, unknown>;
  p_desfecho: "criado" | "duplicidade";
  p_omie_payload: Record<string, unknown> | null;
  p_omie_response: unknown;
  /** Versão do recibo lida ANTES da consulta ao Omie: a RPC confirmar_recibo_na_versao recusa se outra chamada
   *  confirmou no meio (Codex pós-migration #3 — leitura velha nunca ganha versão nova). */
  p_versao_esperada: number;
}

export interface DepsReciboOs {
  registrarDespacho(reciboId: string): Promise<string>;
  concluirDespacho(despachoId: string, desfecho: "erro_transporte" | "recusado" | "duplicidade"): Promise<void>;
  /** Último despacho do recibo (a confirmação da releitura de um PID já gravado não abre despacho novo). */
  ultimoDespacho(reciboId: string): Promise<string | null>;
  /** Instantes de TODOS os despachos do recibo (o vencimento das parcelas é contado do dia do envio). */
  instantesDosDespachos(reciboId: string): Promise<Date[]>;
  /** Quando a RESERVA da OS ganhou o PID (`afiacao_os_envio.confirmado_em`). A OS legada adotada pelo recibo foi
   *  criada ali — o vencimento das parcelas dela conta desse dia (Codex r3 P1); só vale se for ANTERIOR ao 1º despacho
   *  do recibo (senão é a confirmação do próprio recibo, e o dia do preparo não é o da cobrança — Codex r4 #8). */
  confirmacaoDaReserva(orderId: string): Promise<Date | null>;
  /** O recibo como o banco o tem AGORA (relido depois do registrar_despacho: outra aba pode ter vinculado o PID). */
  releRecibo(reciboId: string): Promise<ReciboEnvio>;
  /** PID já gravado na reserva afiacao_os_envio da OS (o legado pode ter vinculado antes do recibo adotá-la). */
  pidDaReserva(orderId: string): Promise<number | null>;
  /** A OS do pedido tem LÁPIDE (afiacao_os_exclusao — o delete_order a excluiu): nada de despacho novo. */
  osExcluida(orderId: string): Promise<boolean>;
  incluirOS(payload: Record<string, unknown>): Promise<unknown>;
  consultarOS(chave: string): Promise<unknown>;
  /** ConsultarOS pelo PID (nCodOS): a ausência AFIRMADA é deste documento, não da chave. */
  consultarOSPorPid(pid: number): Promise<unknown>;
  /** Prova POSITIVA de que a OS consultada não existe (o `osAusenteNoOmie` da edge). */
  osAusente(erro: unknown): boolean;
  confirmarRecibo(args: ConfirmacaoOsArgs): Promise<{ ok?: boolean; estado?: string; erp_numero?: string | null; valor_observado?: number | string | null; total_enviado?: number | string | null; ja_resolvida?: boolean }>;
  log?(m: string): void;
}

export interface DesfechoOsRecibo {
  nCodOS: number;
  cNumOS: string;
  /** Estado do recibo no BANCO depois desta chamada (`despachada` com PID = pendente). */
  estado: string;
  veredito_local: Veredito | null;
  valor_observado: number | string | null;
  reconciliada: boolean;
  /** Esta chamada vinculou a OS ao recibo pela 1ª vez (só ela manda o e-mail). */
  primeiro: boolean;
  /** Esta chamada mudou o recibo no banco (confirmação não já resolvida): só então o local ATUALIZA número/total. */
  gravouNoBanco: boolean;
  payloadEnviado: Record<string, unknown> | null;
}

// ─────────────────────────────────────────────────────────────────────────────
// 0. Conferência ANTES de qualquer efeito
// ─────────────────────────────────────────────────────────────────────────────

/** O preço do item como o pedido o declara: ausente = desconhecido ("a orçar"); número ≥ 0 = esse preço (0 é
 *  gratuidade EXPLÍCITA, nunca "a orçar"). Qualquer outra coisa lança (o chamador recusa). */
function precoDeclarado(u: unknown): number | null {
  if (u === undefined || u === null) return null;
  if (typeof u === "number" && Number.isFinite(u) && u >= 0) return u;
  throw new Error(`preço ilegível: ${JSON.stringify(u)}`);
}

function precoDoRecibo(u: unknown): number | null {
  if (u === undefined || u === null) return null;
  const n = Number(u);
  if (!Number.isFinite(n) || n < 0) throw new Error(`unitário do recibo ilegível: ${JSON.stringify(u)}`);
  return n;
}

/** Os itens do pedido (o `orderData.items` que vai a `orders`) são os do recibo? Serviço com código compara pelo
 *  código; avulso, pela descrição (`category`). O unitário compara SEMPRE: ausente só casa com o "a orçar" do recibo
 *  (null), e 0 só com 0 — preço desconhecido ≠ gratuidade (Codex r2 #8). O desconto é do RECIBO (o item da OS do
 *  app não o carrega): o payload o leva do recibo e não entra nesta comparação (Codex r2 P1). */
type ItemOs = { omie_codigo_servico?: unknown; category?: unknown; quantity?: unknown; unitPrice?: unknown };
function chaveDeConferencia(codigo: string | null, descricao: string | null, q: unknown, u: number | null): string {
  return [
    `c=${codigo ?? "-"}`,
    `d=${codigo === null ? encodeURIComponent((descricao ?? "").trim()) : "-"}`,
    `q=${decimalNormalizado(Number(q))}`,
    `u=${u === null ? "?" : decimalNormalizado(u)}`,
  ].join("|");
}
function chaveDoItem(i: ItemOs): string {
  const cod = typeof i.omie_codigo_servico === "number" && i.omie_codigo_servico > 0 ? String(i.omie_codigo_servico) : null;
  return chaveDeConferencia(cod, cod ? null : String(i.category ?? ""), i.quantity, precoDeclarado(i.unitPrice));
}
function chaveDaLinha(l: LinhaRecibo): string {
  const cod = l.codigo === null || String(l.codigo).trim() === "" ? null : String(l.codigo).trim();
  return chaveDeConferencia(cod, l.descricao, l.quantidade, precoDoRecibo(l.unitario));
}

export function itensOsConferemComRecibo(itens: ItemOs[], linhas: LinhaRecibo[]): boolean {
  try {
    if (!Array.isArray(itens) || !Array.isArray(linhas) || itens.length === 0) return false;
    return mesmoMulticonjunto(itens.map(chaveDoItem), linhas.map(chaveDaLinha));
  } catch {
    return false;
  }
}

/** Forma de pagamento da OS congelada no recibo (`condicoes.payment_method`; ausente = à vista, o default do app). */
function metodoPagamentoDoRecibo(recibo: Pick<ReciboEnvio, "condicoes">): string {
  const c = recibo.condicoes ?? {};
  const m = (c as Record<string, unknown>).payment_method;
  if (m === undefined || m === null || m === "") return "a_vista";
  if (typeof m !== "string") throw new Error(`forma de pagamento do recibo ilegível: ${JSON.stringify(m)}`);
  return m;
}

/** Desconto da linha do recibo (R$ da LINHA inteira): número finito ≥ 0, ou lança. Ausente no recibo não existe — a
 *  normalização do SQL (`private.recibo_normalizar_linha`) materializa `desconto` com COALESCE 0. */
function descontoDaLinha(l: Pick<LinhaRecibo, "desconto">): number {
  const d = (l as { desconto?: unknown }).desconto;
  const n = typeof d === "number" ? d : typeof d === "string" && d.trim() !== "" ? Number(d) : Number.NaN;
  if (!Number.isFinite(n) || n < 0) throw new Error(`desconto do recibo ilegível: ${JSON.stringify(d)}`);
  return n;
}

/** O desconto de cada linha cabe nela? (2.2 · B2) `null` = sim. Desconto > 0 em serviço "a orçar" (unitário null — o
 *  SQL aceita) é recusado: sem preço não há linha para descontar, e o admin que precificar depois poderia descontar de
 *  um valor que o cliente nunca viu. Linha com centavos < 0 (q × u − desconto) também — defesa além do SQL. */
export function motivoDoDescontoDasLinhas(linhas: LinhaRecibo[]): string | null {
  for (let i = 0; i < linhas.length; i++) {
    const l = linhas[i];
    let d: number;
    try {
      d = descontoDaLinha(l);
    } catch (e) {
      return mensagemDeErro(e) ?? "desconto do recibo ilegível";
    }
    if (l.unitario === null || l.unitario === undefined) {
      if (d > 0) return `a linha ${i + 1} do recibo tem desconto num serviço a orçar — precifique antes de descontar`;
      continue;
    }
    const c = centavosDaLinhaExata(Number(l.quantidade), Number(l.unitario), d);
    if (!Number.isSafeInteger(c)) return `a linha ${i + 1} do recibo tem valor ilegível`;
    if (c < 0) return `a linha ${i + 1} do recibo tem desconto maior que a linha`;
  }
  return null;
}

export interface ContextoEnvioOs {
  /** Staff autenticado que chama (null = cron/service: recibo exige o vendedor). */
  userId: string | null;
  /** Titular pedido pelo corpo (`staffContext.customerUserId`). */
  titularUserId: string;
  orderId: string;
  /** Código Omie do cliente que o corpo declara (`staffContext.customerOmieCode`), se declarou. */
  clienteDeclarado: unknown;
  itens: Array<{ omie_codigo_servico?: unknown; category?: unknown; quantity?: unknown; unitPrice?: unknown }>;
  metodoPagamento: unknown;
}

/** Tudo que se confere do recibo ANTES de qualquer efeito (Codex r2 #9: antes do syncCliente, que grava vínculo).
 *  `null` = pode seguir; string = motivo da recusa. Terminal com OS vinculada passa (só completa/reconfere). */
export function validarReciboOs(recibo: ReciboEnvio, ctx: ContextoEnvioOs): string | null {
  if (!ctx.userId) return "o envio por recibo exige o vendedor autenticado";
  // Só o dono do rascunho despacha (o gate do preparar_envio): a política de leitura deixa outro staff VER o recibo.
  if (recibo.vendedor_id !== ctx.userId) return `o recibo ${recibo.id} é de outro vendedor`;
  // O titular é o CONGELADO no rascunho: o vínculo atual do código Omie pode ter passado a outro cliente.
  if (!recibo.titular_user_id || recibo.titular_user_id !== ctx.titularUserId) {
    return `o titular do pedido não é o do recibo ${recibo.id}`;
  }
  const comPid = recibo.erp_id !== null && recibo.erp_id !== undefined && Number(recibo.erp_id) > 0;
  const terminal = recibo.estado === "confirmada" || recibo.estado === "divergente";
  if (terminal && comPid) {
    // Recomposição do registro local a partir do CONGELADO (Codex r1 #6: o carrinho atual pode ter mudado — o
    // `ja_enviado_diverge` — e a OS do ERP é a do recibo). Itens e pagamento do corpo não entram.
    if (recibo.account !== "afiacao" || recibo.os_order_id !== ctx.orderId) return "recibo de outra OS";
    const c = Number(recibo.cliente_conta);
    if (!Number.isSafeInteger(c) || c <= 0) return "recibo sem cliente da conta";
    return null;
  } else {
    const r = conferirReciboParaEnvio(recibo, { account: "afiacao", osOrderId: ctx.orderId });
    if (r) return r;
  }
  const cliente = Number(recibo.cliente_conta);
  if (!Number.isSafeInteger(cliente) || cliente <= 0) return "recibo sem cliente da conta";
  if (ctx.clienteDeclarado !== undefined && ctx.clienteDeclarado !== null && ctx.clienteDeclarado !== "" &&
      Number(ctx.clienteDeclarado) !== cliente) {
    return `o cliente da OS (${String(ctx.clienteDeclarado)}) não é o do recibo (${recibo.cliente_conta})`;
  }
  if (!itensOsConferemComRecibo(ctx.itens, recibo.linhas)) {
    return `os serviços do pedido não são os do recibo ${recibo.id} — reabra o pedido`;
  }
  const descontoRuim = motivoDoDescontoDasLinhas(recibo.linhas);
  if (descontoRuim) return descontoRuim;
  let metodo: string;
  try {
    metodo = metodoPagamentoDoRecibo(recibo);
  } catch (e) {
    return mensagemDeErro(e) ?? "forma de pagamento do recibo ilegível";
  }
  if (!metodoPagamentoOsConhecido(metodo)) return `forma de pagamento ${metodo} do recibo desconhecida`;
  const pedido = ctx.metodoPagamento === undefined || ctx.metodoPagamento === null || ctx.metodoPagamento === ""
    ? "a_vista"
    : ctx.metodoPagamento;
  if (pedido !== metodo) return `a forma de pagamento do pedido (${String(pedido)}) não é a do recibo (${metodo})`;
  return null;
}

// ─────────────────────────────────────────────────────────────────────────────
// 1-2. Payload a partir do recibo
// ─────────────────────────────────────────────────────────────────────────────

/** ServicosPrestados A PARTIR do recibo (Codex r1): o unitário congelado vai ao ERP — o montador legado mandava
 *  `nValUnit: 0` para todo avulso, mesmo com preço. Serviço cadastrado sem unitário = "a orçar" (campo omitido, como
 *  o legado); unitário 0 congelado vai como 0 EXPLÍCITO (gratuidade). Avulso sem unitário segue com 0 (o Omie exige
 *  o campo) — o recibo dele é total incompleto e nunca confirma. O desconto em VALOR vai do recibo. */
export function servicosDoRecibo(linhas: LinhaRecibo[]): Record<string, unknown>[] {
  return linhas.map((l) => {
    const x = l.x ?? {};
    if (l.codigo !== null) {
      const svc: Record<string, unknown> = { nCodServico: Number(l.codigo), nQtde: l.quantidade };
      if (l.unitario !== null) svc.nValUnit = l.unitario;
      if (l.desconto) Object.assign(svc, { cTpDesconto: "V", nValorDesconto: l.desconto });
      return svc;
    }
    const marca = typeof x.brandModel === "string" ? x.brandModel : "";
    const notas = typeof x.notes === "string" ? x.notes : "";
    return {
      cCodServLC116: "14.01",
      cCodServMun: "01015",
      cDescServ: l.descricao,
      cDadosAdicItem: marca ? `Marca/Modelo: ${marca}${notas ? ` | Obs: ${notas}` : ""}` : notas,
      cRetemISS: "N",
      cTribServ: "01",
      nQtde: l.quantidade,
      nValUnit: l.unitario ?? 0,
      cTpDesconto: "V",
      nValorDesconto: l.desconto ?? 0,
    };
  });
}

/** Total congelado do recibo em centavos; `null` = incompleto ("a orçar") ou ilegível. */
function totalDoReciboEmCentavos(recibo: Pick<ReciboEnvio, "total_completo" | "total_enviado">): number | null {
  if (!recibo.total_completo || recibo.total_enviado === null || recibo.total_enviado === undefined) return null;
  const n = Number(recibo.total_enviado);
  if (!Number.isFinite(n) || n < 0) return null;
  const c = centavosDoValor(n);
  return Number.isSafeInteger(c) && c / 100 === n ? c : null;
}

/** Aplica o recibo ao payload do montador legado (cabeçalho/infos ficam): serviços, nº de parcelas e PARCELAS saem do
 *  recibo (Codex r2 #1 — o corpo pedia R$ 300 em 30/60 para um serviço de R$ 30). Total incompleto ou zero → SEM
 *  valores de parcela (o Omie exige nValor > 0; "a orçar" não tem valor a ratear). Soma conferida em centavos ANTES
 *  do HTTP: lança se não fecha. */
export function aplicarReciboNoPayload(
  base: Record<string, unknown>,
  recibo: ReciboEnvio,
  agora: Date,
): Record<string, unknown> {
  const metodo = metodoPagamentoDoRecibo(recibo);
  if (!metodoPagamentoOsConhecido(metodo)) throw new Error(`Forma de pagamento ${metodo} do recibo desconhecida — envio recusado.`);
  const { parcelas, nQtdeParc } = montarParcelasOS(metodo, agora);
  const payload: Record<string, unknown> = {
    ...base,
    Cabecalho: { ...(base.Cabecalho as Record<string, unknown> ?? {}), nQtdeParc },
    ServicosPrestados: servicosDoRecibo(recibo.linhas),
  };
  delete payload.Parcelas;
  const total = totalDoReciboEmCentavos(recibo);
  if (total !== null && total > 0) {
    const comValor = parcelasComValor(parcelas, total / 100);
    const soma = comValor.reduce((s, p) => s + centavosDoValor(Number(p.nValor)), 0);
    if (soma !== total || comValor.length !== nQtdeParc) {
      throw new Error(`Parcelas da OS somam ${soma} centavos, recibo congelou ${total} — envio recusado.`);
    }
    payload.Parcelas = comValor;
  }
  return payload;
}

// ─────────────────────────────────────────────────────────────────────────────
// 4. Releitura: parcelas
// ─────────────────────────────────────────────────────────────────────────────

/** As parcelas que o ERP TEM conferem com as que o recibo manda? `null` = conferem; string = motivo (a leitura fica
 *  inconclusiva — pendente, nunca confirmada). Valor, nº (1..n, sem repetir) e VENCIMENTO de cada parcela (Codex r1
 *  #5): o vencimento é contado do dia de UM dos envios (`instantes`), com os prazos da forma congelada. */
export function conferirParcelasOs(recibo: ReciboEnvio, consulta: unknown, instantes: Date[]): string | null {
  const raiz = consulta !== null && typeof consulta === "object" ? consulta as Record<string, unknown> : {};
  const lidas = raiz.Parcelas;
  const total = totalDoReciboEmCentavos(recibo);
  if (total === null) return null;   // "a orçar": nunca confirma pelo SQL; o Omie rateia o que tiver
  const cab = (raiz.Cabecalho ?? {}) as Record<string, unknown>;
  if (total === 0) {
    if (Array.isArray(lidas) && lidas.some((p) => Number((p as Record<string, unknown>)?.nValor ?? 0) !== 0)) {
      return "a OS do ERP tem parcela com valor e o recibo é de R$ 0,00";
    }
    return null;
  }
  let metodo: string;
  try {
    metodo = metodoPagamentoDoRecibo(recibo);
  } catch {
    return "forma de pagamento do recibo ilegível";
  }
  if (!metodoPagamentoOsConhecido(metodo)) return `forma de pagamento ${metodo} desconhecida`;
  const esperadas = parcelasComValor(montarParcelasOS(metodo, new Date()).parcelas, total / 100)
    .map((p) => centavosDoValor(Number(p.nValor)));
  if (!Array.isArray(lidas) || lidas.length === 0) return "ConsultarOS sem Parcelas";
  if (cab.nQtdeParc !== undefined && Number(cab.nQtdeParc) !== esperadas.length) {
    return `nQtdeParc do ERP (${String(cab.nQtdeParc)}) ≠ ${esperadas.length} do recibo`;
  }
  if (lidas.length !== esperadas.length) return `ERP com ${lidas.length} parcela(s), recibo com ${esperadas.length}`;
  const ordenadas = [...lidas].map((p) => (p ?? {}) as Record<string, unknown>);
  ordenadas.sort((a, b) => Number(a.nParcela) - Number(b.nParcela));
  for (let i = 0; i < ordenadas.length; i++) {
    if (ordenadas[i].nParcela !== i + 1) return `parcelas do ERP sem a numeração 1..${esperadas.length}`;
    const v = ordenadas[i].nValor;
    if (typeof v !== "number" || !Number.isFinite(v)) return `parcela ${i + 1} do ERP sem valor legível`;
    const c = centavosDoValor(v);
    if (!Number.isSafeInteger(c) || c / 100 !== v) return `parcela ${i + 1} do ERP com fração de centavo`;
    if (c !== esperadas[i]) return `parcela ${i + 1} do ERP (${c} centavos) ≠ recibo (${esperadas[i]})`;
  }
  const vencLidos = ordenadas.map((p) => (typeof p.dDtVenc === "string" ? p.dDtVenc.trim() : null));
  if (vencLidos.some((d) => d === null)) return "parcela do ERP sem vencimento legível";
  const algumDia = instantes.some((t) => {
    const venc = montarParcelasOS(metodo, t).parcelas.map((p) => String(p.dDtVenc));
    return venc.length === vencLidos.length && venc.every((d, i) => d === vencLidos[i]);
  });
  return algumDia ? null : "vencimentos das parcelas do ERP não são os da forma congelada a partir do dia do envio";
}

function lerOsComParcelas(recibo: ReciboEnvio, consulta: unknown, instantes: Date[]): LeituraErp {
  const leitura = lerOsOmie(consulta);
  if (leitura.motivo) return leitura;
  const p = conferirParcelasOs(recibo, consulta, instantes);
  // Parcelas divergentes: PENDENTE (linhas nulas), mas o total LIDO segue (Codex pós-migration #4) — descartá-lo faria
  // o registro local cair no congelado com o ERP mostrando outro valor.
  return p ? { linhas: null, valorCentavos: leitura.valorCentavos, motivo: `parcelas: ${p}` } : leitura;
}

// ─────────────────────────────────────────────────────────────────────────────
// 6. OS já vinculada (PID conhecido): reconferir pelo MESMO PID (nunca reincluir)
// ─────────────────────────────────────────────────────────────────────────────

/** ConsultarOS pelo PID (Codex r1 #8): a ausência afirmada é DESTE documento; o PID é conferido antes de qualquer
 *  classificação (cancelada de outro PID não vale como "a nossa foi cancelada"); chave e cliente ecoados. */
async function consultarVinculada(
  deps: DepsReciboOs, recibo: ReciboEnvio, pid: number,
): Promise<{ nCodOS: number; cNumOS: string; consulta: unknown }> {
  const chave = recibo.chave_externa;
  const numero = recibo.erp_numero && recibo.erp_numero !== chave ? recibo.erp_numero : null;
  let consulta: unknown;
  try {
    consulta = await deps.consultarOSPorPid(pid);
  } catch (e) {
    const m = mensagemDeErro(e) ?? "erro sem mensagem";
    if (deps.osAusente(e) && ausenciaDaOS(m)) {
      throw new OsAcaoNoOmieError(
        "os_excluida", numero,
        `A OS ${numero ?? pid} deste pedido não existe mais no Omie (foi excluída) — não recomponho o registro. Monte um pedido novo.`,
      );
    }
    throw new Error(`Não deu para conferir no Omie a OS ${numero ?? pid} já vinculada a este recibo (${m}). Nada foi alterado — tente de novo em instantes.`);
  }
  const cab = (consulta !== null && typeof consulta === "object" ? (consulta as Record<string, unknown>).Cabecalho : null) as Record<string, unknown> | null;
  if (Number(cab?.nCodOS) !== pid) {
    throw new Error(`O Omie devolveu outra OS (${String(cab?.nCodOS)}) para o PID ${pid} vinculado ao recibo — confira no Omie.`);
  }
  const lida = lerConsultaOS(consulta, chave, Number(recibo.cliente_conta));
  if (lida.tipo === "invalida") {
    throw new Error(`O ConsultarOS(${pid}) não comprovou a OS vinculada (${lida.motivo}) — nada alterado.`);
  }
  if (lida.tipo === "cancelada") {
    throw new OsAcaoNoOmieError(
      "os_cancelada", lida.cNumOS,
      `A OS ${lida.cNumOS} deste pedido foi CANCELADA no Omie — não recomponho o registro. Monte um pedido novo.`,
    );
  }
  return { nCodOS: lida.nCodOS, cNumOS: lida.cNumOS, consulta };
}

// ─────────────────────────────────────────────────────────────────────────────
// Envio
// ─────────────────────────────────────────────────────────────────────────────

function pidDe(v: unknown): number | null {
  const n = Number(v);
  return v !== null && v !== undefined && Number.isSafeInteger(n) && n > 0 ? n : null;
}

export async function enviarOsPorRecibo(
  deps: DepsReciboOs,
  args: { recibo: ReciboEnvio; payload: Record<string, unknown>; agora?: Date },
): Promise<DesfechoOsRecibo> {
  const { recibo, payload } = args;
  const agora = args.agora ?? new Date();
  const chave = recibo.chave_externa;
  const cliente = Number(recibo.cliente_conta);
  const cab = (payload.Cabecalho ?? {}) as Record<string, unknown>;
  if (cab.cCodIntOS !== chave) throw new Error(`Payload com chave ${String(cab.cCodIntOS)} ≠ chave do recibo ${chave} — envio recusado.`);
  if (Number(cab.nCodCli) !== cliente) throw new Error(`Payload com cliente ${String(cab.nCodCli)} ≠ cliente do recibo ${cliente} — envio recusado.`);
  // Pedido já excluído (lápide): um reenvio atrasado não cria OS nova nem recompõe a excluída (Codex r1 #3).
  if (recibo.os_order_id !== null && await deps.osExcluida(recibo.os_order_id)) {
    throw new OsAcaoNoOmieError("os_excluida", null, "A OS deste pedido foi excluída — refaça o pedido.");
  }

  const pid = pidDe(recibo.erp_id);
  const terminal = recibo.estado === "confirmada" || recibo.estado === "divergente";

  // 6a. Terminal com PID: só reconfere que a OS SEGUE ativa (excluída/cancelada não se recompõe). Sem confirmação.
  if (terminal && pid !== null) {
    const v = await consultarVinculada(deps, recibo, pid);
    return {
      nCodOS: v.nCodOS,
      cNumOS: recibo.erp_numero && recibo.erp_numero !== chave ? recibo.erp_numero : v.cNumOS,
      estado: recibo.estado,
      veredito_local: null,
      valor_observado: (recibo as { valor_observado?: number | string | null }).valor_observado ?? null,
      reconciliada: true,
      primeiro: false,
      gravouNoBanco: false,
      payloadEnviado: null,
    };
  }
  if (terminal) throw new Error(`Recibo ${recibo.estado} sem OS vinculada — envio recusado.`);

  // 6b. Pendente com PID: releitura pelo PID, no último despacho. Nunca IncluirOS de novo.
  if (pid !== null) {
    const despacho = await deps.ultimoDespacho(recibo.id);
    if (!despacho) throw new Error(`Recibo ${recibo.id} com OS vinculada e sem despacho — envio recusado.`);
    return await reconfirmarVinculada(deps, recibo, despacho, pid, recibo.erp_id === null);
  }

  // 1. Despacho; depois RELÊ o recibo e a reserva (Codex r1 #4): outra aba pode ter vinculado um PID entre a leitura
  //    e o despacho, e o legado pode ter vinculado a reserva antes de o recibo adotá-la. PID conhecido → sem IncluirOS.
  const despacho = await deps.registrarDespacho(recibo.id);
  const fechar = (d: "erro_transporte" | "duplicidade") =>
    deps.concluirDespacho(despacho, d).catch((e) => deps.log?.(`[recibo-os] concluir_despacho falhou: ${mensagemDeErro(e) ?? "sem mensagem"}`));
  let atual: ReciboEnvio;
  let pidReserva: number | null;
  try {
    atual = await deps.releRecibo(recibo.id);
    pidReserva = recibo.os_order_id ? await deps.pidDaReserva(recibo.os_order_id) : null;
  } catch (e) {
    await fechar("erro_transporte");
    throw new Error(`Não consegui reler o recibo antes do IncluirOS (${mensagemDeErro(e) ?? "erro sem mensagem"}) — nada enviado ao Omie.`);
  }
  const pidAtual = pidDe(atual.erp_id) ?? pidReserva;
  if (pidAtual !== null) {
    try {
      return await reconfirmarVinculada(deps, atual, despacho, pidAtual, pidDe(atual.erp_id) === null);
    } catch (e) {
      // Sem confirmação, o despacho aberto prenderia o resolver_recibo em `despacho_em_voo` (Codex pós-migration r2 P1).
      if (pidDe(atual.erp_id) === null) await fechar("erro_transporte");
      throw e;
    }
  }

  // 2-3. Inclusão.
  let os: { nCodOS: number; cNumOS: string };
  let desfecho: "criado" | "duplicidade";
  let resposta: unknown = null;
  try {
    resposta = await deps.incluirOS(payload);
    const ok = inclusaoValida(resposta, chave);
    if (!ok) throw new Error(`IncluirOS sem prova de criação (resposta ${JSON.stringify(resposta)?.slice(0, 200)})`);
    os = ok;
    desfecho = "criado";
  } catch (erroInclusao) {
    let consulta: unknown;
    try {
      consulta = await deps.consultarOS(chave);
    } catch {
      // Ausência (ou leitura que falhou): sem prova de que a OS existe — o resolver só libera conteúdo com EOF + CAS.
      await fechar("erro_transporte");
      throw erroInclusao;
    }
    const lida = lerConsultaOS(consulta, chave, cliente);
    if (lida.tipo === "cancelada") {
      await fechar("duplicidade");
      throw new OsAcaoNoOmieError("os_cancelada", lida.cNumOS, `A OS ${lida.cNumOS} da chave ${chave} existe e está CANCELADA no Omie — não vinculo como enviada.`);
    }
    if (lida.tipo !== "ok") {
      await fechar("erro_transporte");
      throw new Error(`IncluirOS falhou e o ConsultarOS(${chave}) não comprovou a OS (${lida.motivo}) — nada confirmado. Erro original: ${mensagemDeErro(erroInclusao) ?? "sem mensagem"}`);
    }
    os = { nCodOS: lida.nCodOS, cNumOS: lida.cNumOS };
    desfecho = "duplicidade";
    resposta = { reconciled: true, consulta };
  }

  // 4. Leitura do que o ERP TEM (valor, serviços e parcelas), pelo PID. Falhou → PID gravado, leitura inconclusiva.
  //    Cancelada logo depois de criar NÃO é sucesso (Codex r1 #8): vincula o PID (a OS existe) e devolve a ação.
  let consulta: unknown = null;
  let motivo: string | null = null;
  let cancelada: string | null = null;
  try {
    consulta = await deps.consultarOSPorPid(os.nCodOS);
    const cabC = ((consulta ?? {}) as Record<string, unknown>).Cabecalho as Record<string, unknown> | undefined;
    const lida = Number(cabC?.nCodOS) === os.nCodOS ? lerConsultaOS(consulta, chave, cliente) : null;
    if (lida === null) motivo = `consulta devolveu outra OS (${String(cabC?.nCodOS)})`;
    else if (lida.tipo === "invalida") motivo = lida.motivo;
    else if (lida.tipo === "cancelada") cancelada = lida.cNumOS;
    // Número comercial da consulta VALIDADA (a inclusão pode omiti-lo e cair na chave).
    else if (lida.cNumOS !== chave) os = { nCodOS: os.nCodOS, cNumOS: lida.cNumOS };
  } catch (e) {
    motivo = mensagemDeErro(e) ?? "erro sem mensagem";
  }
  if (cancelada !== null) motivo = "OS cancelada no ERP logo após a inclusão";
  const instantes = [agora, ...(await deps.instantesDosDespachos(recibo.id).catch(() => [] as Date[]))];
  const leitura = motivo === null ? lerOsComParcelas(recibo, consulta, instantes) : { linhas: null, valorCentavos: null, motivo };
  const d = await confirmar(deps, atual, despacho, os, desfecho, leitura, payload,
    { ...(resposta && typeof resposta === "object" ? resposta as Record<string, unknown> : { resposta }), consulta },
    true);
  if (cancelada !== null) {
    throw new OsAcaoNoOmieError("os_cancelada", cancelada, `A OS ${cancelada} deste pedido aparece CANCELADA no Omie logo após a criação — confira no Omie.`);
  }
  return d;
}

/** Confirmação por releitura de um PID já conhecido (do recibo ou da reserva): ConsultarOS pelo PID, leitura com as
 *  parcelas contadas dos dias dos despachos, `confirmar_recibo` com desfecho `duplicidade`. */
async function reconfirmarVinculada(
  deps: DepsReciboOs, recibo: ReciboEnvio, despacho: string, pid: number, primeiraVinculacao: boolean,
): Promise<DesfechoOsRecibo> {
  const v = await consultarVinculada(deps, recibo, pid);
  const despachos = await deps.instantesDosDespachos(recibo.id);
  const legado = recibo.os_order_id !== null ? await deps.confirmacaoDaReserva(recibo.os_order_id) : null;
  const primeiroDespacho = despachos.length > 0 ? Math.min(...despachos.map((x) => x.getTime())) : Infinity;
  const instantes = legado !== null && legado.getTime() < primeiroDespacho ? [...despachos, legado] : despachos;
  const leitura = lerOsComParcelas(recibo, v.consulta, instantes);
  return await confirmar(deps, recibo, despacho, { nCodOS: v.nCodOS, cNumOS: v.cNumOS }, "duplicidade", leitura,
    null, { releitura: true, consulta: v.consulta }, primeiraVinculacao);
}

async function confirmar(
  deps: DepsReciboOs,
  recibo: ReciboEnvio,
  despacho: string,
  os: { nCodOS: number; cNumOS: string },
  desfecho: "criado" | "duplicidade",
  leitura: LeituraErp,
  payload: Record<string, unknown> | null,
  resposta: unknown,
  /** O recibo ainda não tinha PID quando esta chamada começou: se a confirmação não estava resolvida, esta vinculou. */
  podeSerPrimeiro: boolean,
): Promise<DesfechoOsRecibo> {
  const chave = recibo.chave_externa;
  const veredito = decidirVeredito(recibo, leitura);
  // Releitura SEM total de um recibo pendente que já tem valor observado: não confirma (o confirmar_recibo trocaria o
  // valor por NULL e o registro local cairia em 0 — Codex pós-migration r2 #3). Fica pendente com o último comprovado.
  const jaObservado = (recibo as { valor_observado?: number | string | null }).valor_observado ?? null;
  if (leitura.valorCentavos === null && jaObservado !== null && recibo.estado === "despachada" && pidDe(recibo.erp_id) === os.nCodOS) {
    deps.log?.(`[recibo-os] ${chave}: releitura sem total (${leitura.motivo ?? "sem motivo"}) — mantém o valor já observado, sem confirmar`);
    return {
      nCodOS: os.nCodOS, cNumOS: recibo.erp_numero && recibo.erp_numero !== chave ? recibo.erp_numero : os.cNumOS,
      estado: recibo.estado, veredito_local: veredito, valor_observado: jaObservado, reconciliada: true,
      primeiro: false, gravouNoBanco: false, payloadEnviado: payload,
    };
  }
  if (leitura.motivo) deps.log?.(`[recibo-os] ${chave}: leitura inconclusiva (${leitura.motivo}) — recibo fica pendente`);
  const conf = await deps.confirmarRecibo({
    p_recibo_id: recibo.id,
    p_despacho_id: despacho,
    p_erp_id: os.nCodOS,
    p_erp_numero: os.cNumOS,
    p_valor_observado: leitura.valorCentavos !== null ? (leitura.valorCentavos / 100).toFixed(2) : null,
    p_linhas_erp: leitura.valorCentavos !== null ? leitura.linhas : null,
    p_prova: { chave_ecoada: chave, cliente: Number(recibo.cliente_conta), leitura: leitura.motivo ?? "ok", veredito_local: veredito },
    p_desfecho: desfecho,
    p_omie_payload: payload,
    p_omie_response: resposta,
    p_versao_esperada: recibo.versao,
  });
  if (conf?.ok !== true || typeof conf.estado !== "string") {
    throw new Error(`OS ${os.cNumOS} existe no Omie, mas a confirmação do recibo não respondeu (${JSON.stringify(conf)}) — reenvie para concluir.`);
  }
  return {
    nCodOS: os.nCodOS,
    // O número que o BANCO gravou (preserva um número comercial já conhecido do mesmo PID).
    cNumOS: typeof conf.erp_numero === "string" && conf.erp_numero !== "" ? conf.erp_numero : os.cNumOS,
    estado: conf.estado,
    veredito_local: veredito,
    valor_observado: conf.valor_observado ?? null,
    reconciliada: desfecho === "duplicidade",
    // E-mail de OS nova também na reconciliação (resposta perdida) — Codex r1 P2 — mas uma vez só.
    primeiro: podeSerPrimeiro && conf.ja_resolvida !== true,
    gravouNoBanco: conf.ja_resolvida !== true,
    payloadEnviado: payload,
  };
}

// ─────────────────────────────────────────────────────────────────────────────
// 7. Registro local (espelho omie_ordens_servico + reserva + orders)
// ─────────────────────────────────────────────────────────────────────────────

export interface DepsRegistroLocalOs {
  /** RPC gravar_local_os_recibo: espelho + número da reserva + `orders` numa transação, sob os locks reserva → recibo,
   *  com PID, número, total e dono LIDOS do recibo (nunca desta edge). Devolve o total de `orders`. */
  gravarLocal(args: { orderId: string; reciboId: string; pedido: Record<string, unknown>; payload: Record<string, unknown> | null }): Promise<{ total: number; estado: string; numero: string }>;
}

/** Adaptador da RPC `gravar_local_os_recibo` (aqui, e não no index.ts, para o teste capturar o ARGUMENTO da RPC — Codex
 *  r2 #7: a prova do registro local terminava antes dela e um adaptador que entregasse `items` vazio passava verde). */
export interface ClienteRpc {
  rpc(fn: string, args: Record<string, unknown>): PromiseLike<{ data: unknown; error: { code?: string; message?: string } | null }>;
}
export function depsRegistroLocalOs(supabase: ClienteRpc): DepsRegistroLocalOs {
  return {
    gravarLocal: async ({ orderId, reciboId, pedido, payload }) => {
      const { data, error } = await supabase.rpc("gravar_local_os_recibo", {
        p_order_id: orderId, p_recibo_id: reciboId, p_pedido: pedido, p_payload: payload,
      });
      if (error) {
        // Lápide (delete_order): a OS foi excluída — desfecho do vendedor, não falha de gravação.
        if (/^(GRAVAR_LOCAL_OS_EXCLUIDA|OS_RECIBO_EXCLUIDA)\b/.test(error.message ?? "")) {
          throw new OsAcaoNoOmieError("os_excluida", null, "A OS deste pedido foi excluída — refaça o pedido.");
        }
        throw new Error(`A OS existe no Omie, mas o registro local falhou (${error.code ?? "sem código"}: ${error.message}). Reenvie para concluir — a OS não duplica.`);
      }
      const total = Number((data as { total?: unknown } | null)?.total);
      if ((data as { total?: unknown } | null)?.total == null || !Number.isFinite(total)) {
        throw new Error(`gravar_local_os_recibo não devolveu o total (${JSON.stringify(data)}).`);
      }
      const estado = (data as { estado?: unknown }).estado;
      const numero = (data as { omie_numero_os?: unknown }).omie_numero_os;
      if (typeof estado !== "string" || typeof numero !== "string" || numero === "") {
        throw new Error(`gravar_local_os_recibo não devolveu estado/número (${JSON.stringify(data)}).`);
      }
      return { total, estado, numero };
    },
  };
}

/** Itens de `orders` a partir do recibo CONGELADO (recomposição terminal quando o carrinho atual mudou — Codex r1
 *  #6). Mesma forma do item do app: código do serviço, descrição como `category`, preço só quando congelado. */
export function itensDoRecibo(linhas: LinhaRecibo[]): Array<Record<string, unknown>> {
  return linhas.map((l) => {
    const x = l.x ?? {};
    const item: Record<string, unknown> = {
      // Avulso (sem código) confere pela DESCRIÇÃO: a `category` é a do recibo, senão a próxima conferência recusa
      // até o save de status (Codex r2 #5). Com código, o rótulo do carrinho (`x.category`) segue valendo.
      category: l.codigo === null ? (l.descricao ?? "") : typeof x.category === "string" ? x.category : (l.descricao ?? ""),
      quantity: l.quantidade,
    };
    if (l.codigo !== null) item.omie_codigo_servico = Number(l.codigo);
    if (l.unitario !== null) item.unitPrice = l.unitario;
    if (typeof x.brandModel === "string") item.brandModel = x.brandModel;
    if (typeof x.notes === "string") item.notes = x.notes;
    // O desconto da linha SEMPRE materializado (inclusive 0): item de recibo sem a chave seria lido como legado (2.2 · B2).
    item.desconto = descontoDaLinha(l);
    return item;
  });
}

/** Chaves de DINHEIRO que o item do corpo pode trazer e que nunca sobrevivem ao registro local: o desconto e o
 *  unitário gravados são os da linha do recibo (2.2 · B2 — "desconto vindo do corpo nunca sobrevive"). */
const CHAVES_DE_DINHEIRO_DO_CORPO = ["desconto", "discount", "desconto_valor", "lineTotal", "unitPrice"] as const;

/** Itens de `orders` do registro local (2.2 · B2). Corpo que confere com o recibo: cada item é PAREADO a uma linha pela
 *  chave de conferência (código/descrição, q, u — sem desconto), CONSUMINDO a linha (multiconjunto: duas linhas iguais
 *  nunca dão o mesmo desconto a dois itens, nem um desconto se perde). Dentro de um grupo de chave repetida o par segue
 *  a ordem (corpo × recibo): q e u são iguais no grupo, então qualquer permutação dá as MESMAS linhas em centavos e o
 *  mesmo total — só muda em qual ferramenta o desconto aparece. O item gravado = o do corpo (fotos, ferramenta) SEM as
 *  chaves de dinheiro + unitário e desconto DA LINHA. Não confere (ou não pareia) → os itens do recibo congelado. */
export function itensParaRegistroLocal(corpo: unknown, linhas: LinhaRecibo[]): Array<Record<string, unknown>> {
  const itens = Array.isArray(corpo) ? corpo as ItemOs[] : [];
  if (!itensOsConferemComRecibo(itens, linhas)) return itensDoRecibo(linhas);
  const fila = new Map<string, LinhaRecibo[]>();
  for (const l of linhas) {
    const k = chaveDaLinha(l);
    const q = fila.get(k);
    if (q) q.push(l);
    else fila.set(k, [l]);
  }
  const saida: Array<Record<string, unknown>> = [];
  for (const i of itens) {
    const l = fila.get(chaveDoItem(i))?.shift();
    if (!l) return itensDoRecibo(linhas);
    const item: Record<string, unknown> = { ...(i as Record<string, unknown>) };
    for (const k of CHAVES_DE_DINHEIRO_DO_CORPO) delete item[k];
    const u = precoDoRecibo(l.unitario);
    if (u !== null) item.unitPrice = u;
    item.quantity = Number(l.quantidade);   // a do recibo (a chave aceita "2" do corpo; a régua da linha não)
    // O serviço é o da LINHA (Codex r1 do B2, P2): um código textual "501" do corpo conferia como avulso e saía
    // cadastrado no AlterarOS.
    if (l.codigo !== null && String(l.codigo).trim() !== "") item.omie_codigo_servico = Number(l.codigo);
    else delete item.omie_codigo_servico;
    item.desconto = descontoDaLinha(l);
    saida.push(item);
  }
  if ([...fila.values()].some((q) => q.length > 0)) return itensDoRecibo(linhas);
  return saida;
}

/** Grava (ou completa) o registro local da OS do recibo — confirmada, PENDENTE com PID ou DIVERGENTE (Codex r2 #3: a
 *  OS existe no ERP; sem registro local ninguém a vê, nem `delete_order` a alcança). O conteúdo vem do RECIBO sob
 *  lock (Codex r1 #7: a resposta velha de uma edge concorrente não regride número/total — a RPC só atualiza quando o
 *  (seq, versao) do recibo avançou sobre o carimbo do espelho; a recomposição não desfaz ajuste posterior) e a
 *  lápide do delete_order recusa a gravação (Codex r1 #3). `pedido` = `orders` sem dinheiro nem dono. */
export async function registrarLocalOs(
  deps: DepsRegistroLocalOs,
  args: { orderId: string; recibo: ReciboEnvio; desfecho: DesfechoOsRecibo; pedido: Record<string, unknown> },
): Promise<{ total: number; estado: string; numero: string }> {
  const { orderId, recibo, desfecho: d, pedido } = args;
  const r = await deps.gravarLocal({ orderId, reciboId: recibo.id, pedido, payload: d.payloadEnviado });
  if (!Number.isFinite(r.total) || r.total < 0) throw new Error(`gravar_local_os_recibo devolveu total ilegível (${r.total}).`);
  // Estado e número EFETIVOS da transação (Codex pós-migration P1): outra chamada pode ter resolvido o recibo no meio.
  return { total: r.total, estado: r.estado, numero: r.numero };
}

// ─────────────────────────────────────────────────────────────────────────────
// Exclusão (delete_order) com a flag LIGADA: só com a ausência PROVADA no Omie — e SEM ExcluirOS
// ─────────────────────────────────────────────────────────────────────────────
// Founder, 2026-12-04: com o recibo por conta ligado o app não exclui a OS no Omie. O operador a exclui lá; o app só
// CONSULTA e apaga o pedido quando TODO PID e TODA chave que o banco conhece estão provados ausentes. Sem efeito
// remoto, a exclusão não concorre com a adoção da OS por outra aba (raiz dos P0 das rodadas r1–r3 da A3).

export interface DepsConsultaExclusaoOs {
  consultarOS(chave: string): Promise<unknown>;
  consultarOSPorPid(pid: number): Promise<unknown>;
  osAusente(erro: unknown): boolean;
}

/** A chave do espelho como a lápide a lê sob lock (`private.os_exclusao_conferir`): a do payload
 *  (`Cabecalho.cCodIntOS`) ou, sem ela, o `omie_numero_os` NÃO numérico — o legado sem reserva gravava ali a chave quando o
 *  IncluirOS vinha sem número comercial, e o `update_order` antigo trocava o payload por um AlterarOS sem chave (Codex r5
 *  da A3, P0 #4). Número só de dígitos é número comercial, não chave. */
export function chaveDoEspelho(chavePayload: unknown, numero: unknown): string | null {
  if (typeof chavePayload === "string" && chavePayload !== "") return chavePayload;
  if (typeof numero === "string" && numero !== "" && !/^[0-9]+$/.test(numero)) return numero;
  return null;
}

/** O que precisa estar provado ausente — o MESMO conjunto que a lápide exige sob lock
 *  (`private.os_exclusao_conferir`): todo PID (recibos, reserva, espelho) e TODA chave conhecida, com ou sem PID —
 *  a da reserva, a do espelho (payload_enviado.Cabecalho.cCodIntOS) e a de cada recibo com PID ou despachado. Espelho sem PID e sem chave
 *  = ninguém prova nada (Codex r3 da A3, P0 #5): `motivo`. */
export function alvosDaExclusaoOs(entrada: {
  recibos: Array<{ chave_externa: string; erp_id: number | string | null; despachos: number }>;
  espelho: { existe: boolean; pid: number | null; chave: string | null };
  reserva: { existe: boolean; pid: number | null; chave: string | null };
}): { pids: number[]; chaves: string[]; motivo: string | null } {
  const pids = new Set<number>();
  const chaves = new Set<string>();
  for (const r of entrada.recibos) {
    const p = pidDe(r.erp_id);
    if (p !== null) pids.add(p);
    // A chave entra MESMO com PID (Codex r4 da A3, P0 #1): o PID 7001 ausente não prova nada sobre a OS 7002 que um
    // reenvio criou sob a mesma chave.
    if (p !== null || Number(r.despachos) > 0) chaves.add(r.chave_externa);
  }
  for (const local of [entrada.espelho, entrada.reserva]) {
    if (!local.existe) continue;
    if (local.pid !== null) pids.add(local.pid);
    if (local.chave) chaves.add(local.chave);
  }
  const motivo = entrada.espelho.existe && entrada.espelho.pid === null && !entrada.espelho.chave
    ? "o registro local da OS não tem o número nem a chave da OS no Omie — confira no Omie"
    : null;
  return { pids: [...pids], chaves: [...chaves], motivo };
}

/** Consulta cada PID e cada chave. Só a ausência AFIRMADA entra na prova; QUALQUER resposta que mostre uma OS —
 *  ativa, cancelada ou faturada, desta ou de outra leitura — recusa (Codex r3 da A3, P0 #4: nada que apareça vivo
 *  vira prova); falha de consulta = "não sei", recusa. Para no primeiro motivo (o teto de parede da edge). */
export async function provarAusenciaDaOs(
  deps: DepsConsultaExclusaoOs,
  alvos: { pids: number[]; chaves: string[] },
): Promise<{ ausentes: number[]; chaves: string[]; motivo: string | null }> {
  const ausente = (e: unknown) => ausenciaAfirmadaDaOS(deps.osAusente, e);
  const ausentes: number[] = [];
  const chaves: string[] = [];
  for (const pid of alvos.pids) {
    try {
      await deps.consultarOSPorPid(pid);
    } catch (e) {
      if (ausente(e)) {
        ausentes.push(pid);
        continue;
      }
      return { ausentes, chaves, motivo: `não deu para conferir no Omie a OS ${pid} (${mensagemDeErro(e) ?? "erro sem mensagem"})${dicaRepetida(e)}` };
    }
    return { ausentes, chaves, motivo: `a OS ${pid} existe no Omie — exclua-a no Omie e tente de novo` };
  }
  for (const chave of alvos.chaves) {
    let consulta: unknown;
    try {
      consulta = await deps.consultarOS(chave);
    } catch (e) {
      if (ausente(e)) {
        chaves.push(chave);
        continue;
      }
      return { ausentes, chaves, motivo: `não deu para conferir no Omie a OS da chave ${chave} (${mensagemDeErro(e) ?? "erro sem mensagem"})${dicaRepetida(e)}` };
    }
    const cab = ((consulta ?? {}) as Record<string, unknown>).Cabecalho as Record<string, unknown> | undefined;
    const pid = pidDe(cab?.nCodOS);
    return { ausentes, chaves, motivo: `a chave ${chave} tem uma OS no Omie${pid !== null ? ` (${pid})` : ""} — exclua-a no Omie e tente de novo` };
  }
  return { ausentes, chaves, motivo: null };
}

/** O Omie recusa a MESMA consulta repetida em menos de 60 s (REDUNDANT) — a tela consulta no check_os_exists e o
 *  delete_order consulta de novo logo depois (Codex r4 da A3, P1 #1): a recusa diz quando tentar. */
function dicaRepetida(e: unknown): string {
  return /redundant|consumo redundante/i.test(mensagemDeErro(e) ?? "") ? " — o Omie limita consultas repetidas da mesma OS: tente de novo em 1 minuto" : "";
}

/** Ausência AFIRMADA da OS consultada: o predicado da edge (`osAusenteNoOmie`) E a mensagem do Omie falando da OS
 *  como a entidade ausente (Codex r1/r3 da A3 — "não existe" de outra entidade não prova nada). */
export function ausenciaAfirmadaDaOS(osAusente: (e: unknown) => boolean, e: unknown): boolean {
  return osAusente(e) && ausenciaDaOS(mensagemDeErro(e) ?? "");
}

/** A prova que a lápide confere sob lock (registrar_exclusao_os[_legado](uuid, jsonb)): os recibos, o nº de
 *  despachos e a VERSÃO de cada um COMO LIDOS ANTES de consultar o Omie, os PIDs provados ausentes, as chaves
 *  provadas e o instante (relógio do BANCO, do exclusao_os_modo) em que as consultas começaram — a RPC mede a janela
 *  de voo contra ele (Codex r3 da A3, P0 #3). Qualquer diferença = a RPC recusa (40001) e nada local é apagado. */
export function provaDaExclusaoOs(
  recibos: Array<{ id: string; despachos: number; versao: number }>,
  ausentes: number[],
  chaves: string[],
  consultadoDesde: string,
): {
  recibos: Array<{ id: string; despachos: number; versao: number }>;
  ausentes: number[];
  chaves: string[];
  consultado_desde: string;
} {
  return {
    recibos: recibos.map((r) => ({ id: r.id, despachos: Number(r.despachos), versao: Number(r.versao) })),
    ausentes: [...new Set(ausentes)],
    chaves: [...new Set(chaves)],
    consultado_desde: consultadoDesde,
  };
}
