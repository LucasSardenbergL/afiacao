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
import { centavosDoValor } from "../_shared/centavos-exato.ts";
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
}

export interface DepsReciboOs {
  registrarDespacho(reciboId: string): Promise<string>;
  concluirDespacho(despachoId: string, desfecho: "erro_transporte" | "recusado" | "duplicidade"): Promise<void>;
  /** Último despacho do recibo (a confirmação da releitura de um PID já gravado não abre despacho novo). */
  ultimoDespacho(reciboId: string): Promise<string | null>;
  incluirOS(payload: Record<string, unknown>): Promise<unknown>;
  consultarOS(chave: string): Promise<unknown>;
  /** Prova POSITIVA de que a OS consultada não existe (o `osAusenteNoOmie` da edge). */
  osAusente(erro: unknown): boolean;
  confirmarRecibo(args: ConfirmacaoOsArgs): Promise<{ ok?: boolean; estado?: string; erp_numero?: string | null; valor_observado?: number | string | null; total_enviado?: number | string | null }>;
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
  /** Esta chamada criou a OS (só ela manda o e-mail). */
  primeiro: boolean;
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
export function itensOsConferemComRecibo(
  itens: Array<{ omie_codigo_servico?: unknown; category?: unknown; quantity?: unknown; unitPrice?: unknown }>,
  linhas: LinhaRecibo[],
): boolean {
  const k = (codigo: string | null, descricao: string | null, q: unknown, u: number | null) =>
    [
      `c=${codigo ?? "-"}`,
      `d=${codigo === null ? encodeURIComponent((descricao ?? "").trim()) : "-"}`,
      `q=${decimalNormalizado(Number(q))}`,
      `u=${u === null ? "?" : decimalNormalizado(u)}`,
    ].join("|");
  try {
    if (!Array.isArray(itens) || !Array.isArray(linhas) || itens.length === 0) return false;
    return mesmoMulticonjunto(
      itens.map((i) => {
        const cod = typeof i.omie_codigo_servico === "number" && i.omie_codigo_servico > 0 ? String(i.omie_codigo_servico) : null;
        return k(cod, cod ? null : String(i.category ?? ""), i.quantity, precoDeclarado(i.unitPrice));
      }),
      linhas.map((l) => {
        const cod = l.codigo === null || String(l.codigo).trim() === "" ? null : String(l.codigo).trim();
        return k(cod, l.descricao, l.quantidade, precoDoRecibo(l.unitario));
      }),
    );
  } catch {
    return false;
  }
}

/** Forma de pagamento da OS congelada no recibo (`condicoes.payment_method`; ausente = à vista, o default do app). */
export function metodoPagamentoDoRecibo(recibo: Pick<ReciboEnvio, "condicoes">): string {
  const c = recibo.condicoes ?? {};
  const m = (c as Record<string, unknown>).payment_method;
  if (m === undefined || m === null || m === "") return "a_vista";
  if (typeof m !== "string") throw new Error(`forma de pagamento do recibo ilegível: ${JSON.stringify(m)}`);
  return m;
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
    if (recibo.account !== "afiacao" || recibo.os_order_id !== ctx.orderId) return "recibo de outra OS";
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
export function totalDoReciboEmCentavos(recibo: Pick<ReciboEnvio, "total_completo" | "total_enviado">): number | null {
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
 *  inconclusiva — pendente, nunca confirmada). Compara VALOR por parcela (o vencimento depende do dia do envio). */
export function conferirParcelasOs(recibo: ReciboEnvio, consulta: unknown): string | null {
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
  const esperadas = parcelasComValor(montarParcelasOS(metodo, new Date()).parcelas, total / 100)
    .map((p) => centavosDoValor(Number(p.nValor)));
  if (!Array.isArray(lidas) || lidas.length === 0) return "ConsultarOS sem Parcelas";
  if (cab.nQtdeParc !== undefined && Number(cab.nQtdeParc) !== esperadas.length) {
    return `nQtdeParc do ERP (${String(cab.nQtdeParc)}) ≠ ${esperadas.length} do recibo`;
  }
  if (lidas.length !== esperadas.length) return `ERP com ${lidas.length} parcela(s), recibo com ${esperadas.length}`;
  const ordenadas = [...lidas].map((p) => (p ?? {}) as Record<string, unknown>);
  if (ordenadas.some((p) => typeof p.nParcela !== "number")) return "parcela do ERP sem nParcela";
  ordenadas.sort((a, b) => Number(a.nParcela) - Number(b.nParcela));
  for (let i = 0; i < ordenadas.length; i++) {
    const v = ordenadas[i].nValor;
    if (typeof v !== "number" || !Number.isFinite(v)) return `parcela ${i + 1} do ERP sem valor legível`;
    const c = centavosDoValor(v);
    if (!Number.isSafeInteger(c) || c / 100 !== v) return `parcela ${i + 1} do ERP com fração de centavo`;
    if (c !== esperadas[i]) return `parcela ${i + 1} do ERP (${c} centavos) ≠ recibo (${esperadas[i]})`;
  }
  return null;
}

function lerOsComParcelas(recibo: ReciboEnvio, consulta: unknown): LeituraErp {
  const leitura = lerOsOmie(consulta);
  if (leitura.motivo) return leitura;
  const p = conferirParcelasOs(recibo, consulta);
  return p ? { linhas: null, valorCentavos: null, motivo: `parcelas: ${p}` } : leitura;
}

// ─────────────────────────────────────────────────────────────────────────────
// 6. OS já vinculada ao recibo: reconferir pelo MESMO PID (nunca reincluir)
// ─────────────────────────────────────────────────────────────────────────────

async function consultarVinculada(
  deps: DepsReciboOs, recibo: ReciboEnvio,
): Promise<{ nCodOS: number; cNumOS: string; consulta: unknown }> {
  const chave = recibo.chave_externa;
  const pid = Number(recibo.erp_id);
  const numero = recibo.erp_numero ?? null;
  let consulta: unknown;
  try {
    consulta = await deps.consultarOS(chave);
  } catch (e) {
    const m = mensagemDeErro(e) ?? "erro sem mensagem";
    if (deps.osAusente(e) && ausenciaDaOS(m)) {
      throw new OsAcaoNoOmieError(
        "os_excluida", numero,
        `A OS ${numero ?? ""} deste pedido não existe mais no Omie (foi excluída) — não recomponho o registro. Monte um pedido novo.`,
      );
    }
    throw new Error(`Não deu para conferir no Omie a OS ${numero ?? pid} já vinculada a este recibo (${m}). Nada foi alterado — tente de novo em instantes.`);
  }
  const lida = lerConsultaOS(consulta, chave, Number(recibo.cliente_conta));
  if (lida.tipo === "cancelada") {
    throw new OsAcaoNoOmieError(
      "os_cancelada", lida.cNumOS,
      `A OS ${lida.cNumOS} deste pedido foi CANCELADA no Omie — não recomponho o registro. Monte um pedido novo.`,
    );
  }
  if (lida.tipo !== "ok") {
    throw new Error(`O ConsultarOS(${chave}) não comprovou a OS ${pid} já vinculada (${lida.motivo}) — nada alterado.`);
  }
  if (lida.nCodOS !== pid) {
    throw new Error(`A OS vinculada ao recibo (${pid}) difere da que o Omie devolve pela chave (${lida.nCodOS}) — confira no Omie.`);
  }
  return { nCodOS: lida.nCodOS, cNumOS: lida.cNumOS, consulta };
}

// ─────────────────────────────────────────────────────────────────────────────
// Envio
// ─────────────────────────────────────────────────────────────────────────────

export async function enviarOsPorRecibo(
  deps: DepsReciboOs,
  args: { recibo: ReciboEnvio; payload: Record<string, unknown> },
): Promise<DesfechoOsRecibo> {
  const { recibo, payload } = args;
  const chave = recibo.chave_externa;
  const cliente = Number(recibo.cliente_conta);
  const cab = (payload.Cabecalho ?? {}) as Record<string, unknown>;
  if (cab.cCodIntOS !== chave) throw new Error(`Payload com chave ${String(cab.cCodIntOS)} ≠ chave do recibo ${chave} — envio recusado.`);
  if (Number(cab.nCodCli) !== cliente) throw new Error(`Payload com cliente ${String(cab.nCodCli)} ≠ cliente do recibo ${cliente} — envio recusado.`);

  const comPid = recibo.erp_id !== null && recibo.erp_id !== undefined && Number(recibo.erp_id) > 0;
  const terminal = recibo.estado === "confirmada" || recibo.estado === "divergente";

  // 6a. Terminal com PID: só reconfere que a OS SEGUE ativa (excluída/cancelada não se recompõe). Sem confirmação.
  if (terminal && comPid) {
    const v = await consultarVinculada(deps, recibo);
    return {
      nCodOS: v.nCodOS,
      cNumOS: recibo.erp_numero && recibo.erp_numero !== chave ? recibo.erp_numero : v.cNumOS,
      estado: recibo.estado,
      veredito_local: null,
      valor_observado: (recibo as { valor_observado?: number | string | null }).valor_observado ?? null,
      reconciliada: true,
      primeiro: false,
      payloadEnviado: null,
    };
  }
  if (terminal) throw new Error(`Recibo ${recibo.estado} sem OS vinculada — envio recusado.`);

  // 6b. Pendente com PID: a releitura pela chave, conferindo o MESMO PID. Nunca IncluirOS de novo.
  if (comPid) {
    const despacho = await deps.ultimoDespacho(recibo.id);
    if (!despacho) throw new Error(`Recibo ${recibo.id} com OS vinculada e sem despacho — envio recusado.`);
    const v = await consultarVinculada(deps, recibo);
    const leitura = lerOsComParcelas(recibo, v.consulta);
    return await confirmar(deps, recibo, despacho, { nCodOS: v.nCodOS, cNumOS: v.cNumOS }, "duplicidade", leitura,
      null, { releitura: true, consulta: v.consulta }, false);
  }

  // 1-3. Inclusão.
  const despacho = await deps.registrarDespacho(recibo.id);
  const fechar = (d: "erro_transporte" | "duplicidade") =>
    deps.concluirDespacho(despacho, d).catch((e) => deps.log?.(`[recibo-os] concluir_despacho falhou: ${mensagemDeErro(e) ?? "sem mensagem"}`));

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
      throw new Error(`A OS ${lida.cNumOS} da chave ${chave} existe e está CANCELADA no Omie — não vinculo como enviada.`);
    }
    if (lida.tipo !== "ok") {
      await fechar("erro_transporte");
      throw new Error(`IncluirOS falhou e o ConsultarOS(${chave}) não comprovou a OS (${lida.motivo}) — nada confirmado. Erro original: ${mensagemDeErro(erroInclusao) ?? "sem mensagem"}`);
    }
    os = { nCodOS: lida.nCodOS, cNumOS: lida.cNumOS };
    desfecho = "duplicidade";
    resposta = { reconciled: true, consulta };
  }

  // 4. Leitura do que o ERP TEM (valor, serviços e parcelas). Falhou → PID gravado, leitura inconclusiva: pendente.
  let consulta: unknown = null;
  let motivo: string | null = null;
  try {
    consulta = await deps.consultarOS(chave);
    const lida = lerConsultaOS(consulta, chave, cliente);
    if (lida.tipo !== "ok" || lida.nCodOS !== os.nCodOS) motivo = lida.tipo === "invalida" ? lida.motivo : `consulta ${lida.tipo}`;
    // Número comercial da consulta VALIDADA (a inclusão pode omiti-lo e cair na chave).
    else if (lida.cNumOS !== chave) os = { nCodOS: os.nCodOS, cNumOS: lida.cNumOS };
  } catch (e) {
    motivo = mensagemDeErro(e) ?? "erro sem mensagem";
  }
  const leitura = motivo === null ? lerOsComParcelas(recibo, consulta) : { linhas: null, valorCentavos: null, motivo };
  return await confirmar(deps, recibo, despacho, os, desfecho, leitura, payload,
    { ...(resposta && typeof resposta === "object" ? resposta as Record<string, unknown> : { resposta }), consulta },
    desfecho === "criado");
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
  primeiro: boolean,
): Promise<DesfechoOsRecibo> {
  const chave = recibo.chave_externa;
  const veredito = decidirVeredito(recibo, leitura);
  if (leitura.motivo) deps.log?.(`[recibo-os] ${chave}: leitura inconclusiva (${leitura.motivo}) — recibo fica pendente`);
  const conf = await deps.confirmarRecibo({
    p_recibo_id: recibo.id,
    p_despacho_id: despacho,
    p_erp_id: os.nCodOS,
    p_erp_numero: os.cNumOS,
    p_valor_observado: leitura.linhas !== null && leitura.valorCentavos !== null ? (leitura.valorCentavos / 100).toFixed(2) : null,
    p_linhas_erp: leitura.valorCentavos !== null ? leitura.linhas : null,
    p_prova: { chave_ecoada: chave, cliente: Number(recibo.cliente_conta), leitura: leitura.motivo ?? "ok", veredito_local: veredito },
    p_desfecho: desfecho,
    p_omie_payload: payload,
    p_omie_response: resposta,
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
    primeiro,
    payloadEnviado: payload,
  };
}

// ─────────────────────────────────────────────────────────────────────────────
// 7. Registro local (espelho omie_ordens_servico + reserva + orders)
// ─────────────────────────────────────────────────────────────────────────────

export interface DepsRegistroLocalOs {
  /** INSERT … ON CONFLICT (order_id) DO NOTHING no espelho. */
  inserirEspelho(linha: Record<string, unknown>): Promise<void>;
  /** UPDATE do espelho do MESMO PID (número/estado). Devolve quantas linhas casaram. */
  atualizarEspelho(orderId: string, pid: number, campos: Record<string, unknown>): Promise<number>;
  /** UPDATE do número na reserva afiacao_os_envio do MESMO PID e chave. */
  atualizarNumeroReserva(orderId: string, chave: string, pid: number, numero: string): Promise<number>;
  /** INSERT … ON CONFLICT (id) DO NOTHING em `orders`. */
  inserirPedido(linha: Record<string, unknown>): Promise<void>;
  /** UPDATE do total de `orders` (só o do titular do recibo). Devolve quantas linhas casaram. */
  atualizarTotalPedido(orderId: string, titularUserId: string, total: number): Promise<number>;
}

/** Total que vai a `orders`: o OBSERVADO no ERP quando a leitura vale; senão o congelado do recibo; "a orçar" sem
 *  leitura = 0, a semântica que `orders` sempre teve para OS sem preço. Nunca o total do corpo. */
export function totalLocalDaOs(recibo: ReciboEnvio, valorObservado: number | string | null): number {
  if (valorObservado !== null && valorObservado !== undefined && valorObservado !== "") {
    const v = Number(valorObservado);
    if (!Number.isFinite(v) || v < 0) throw new Error(`valor observado ilegível: ${JSON.stringify(valorObservado)}`);
    return v;
  }
  const c = totalDoReciboEmCentavos(recibo);
  return c === null ? 0 : c / 100;
}

/** Grava (ou completa) o registro local da OS do recibo — confirmada, PENDENTE com PID ou DIVERGENTE (Codex r2 #3: a
 *  OS existe no ERP; sem registro local ninguém a vê, nem `delete_order` a alcança). Insere o que falta e ATUALIZA o
 *  número e o total do MESMO PID (Codex r2 #2). `pedido` é a linha de `orders` sem o total. */
export async function registrarLocalOs(
  deps: DepsRegistroLocalOs,
  args: { orderId: string; recibo: ReciboEnvio; desfecho: DesfechoOsRecibo; pedido: Record<string, unknown> },
): Promise<{ total: number }> {
  const { orderId, recibo, desfecho: d, pedido } = args;
  // O estado do recibo (pendente/divergente) vive no recibo e na resposta; o `status` do espelho segue a máquina de
  // sempre ("enviado" → etapas da fila), que esta chamada não regride.
  await deps.inserirEspelho({
    order_id: orderId,
    omie_numero_os: d.cNumOS,
    omie_codigo_os: d.nCodOS,
    status: "enviado",
    payload_enviado: d.payloadEnviado,
    resposta_omie: { recibo_id: recibo.id, estado: d.estado, reconciliada: d.reconciliada, valor_observado: d.valor_observado },
  });
  const n = await deps.atualizarEspelho(orderId, d.nCodOS, { omie_numero_os: d.cNumOS });
  if (n !== 1) {
    throw new Error(`O registro local da OS deste pedido aponta para outra OS (esperada ${d.nCodOS}) — confira no Omie.`);
  }
  if (d.cNumOS !== recibo.chave_externa) {
    await deps.atualizarNumeroReserva(orderId, recibo.chave_externa, d.nCodOS, d.cNumOS);
  }
  const total = totalLocalDaOs(recibo, d.valor_observado);
  await deps.inserirPedido({ ...pedido, id: orderId, user_id: recibo.titular_user_id, total });
  const m = await deps.atualizarTotalPedido(orderId, recibo.titular_user_id, total);
  if (m !== 1) throw new Error(`O pedido ${orderId} gravado no app é de outro cliente — confira antes de reenviar.`);
  return { total };
}
