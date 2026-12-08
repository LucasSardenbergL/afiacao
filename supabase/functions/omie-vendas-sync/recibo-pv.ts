// Caminho NOVO do criar_pedido: envio do PV a partir do RECIBO por conta (PR-A do 2.2, migration 20261203230000).
// Dependências injetadas (banco e Omie) para cada ramo ser testado no runtime real com um ERP SIMULADO que retém
// documentos por chave mesmo quando a resposta se perde (recibo-pv_test.ts). A edge (`index.ts`) só liga as pontas.
//
// Ordem dos irreversíveis:
//   1. registrar_despacho (commit próprio) ANTES de cada IncluirPedido HTTP real — falhou, nada vai ao Omie;
//      o reenvio interno do rate-limit fecha o despacho anterior ('recusado') e grava outro antes de reenviar;
//   2. IncluirPedido com a chave FIXA do recibo (PV_<sales_order_id>);
//   3. iniciar_leitura_recibo (commit próprio, B1a) e só então ConsultarPedido pela chave — o valor confirmado é o
//      LIDO do ERP (na duplicidade, é a própria consulta). A leitura registrada é o que impede outra aba de confirmar
//      com uma leitura mais velha que esta: viu cancelado='S'/etapa 80 → registrar_cancelamento_observado; não viu →
//      concluir_leitura_recibo; morreu no meio → a leitura em aberto barra as outras por 10 minutos;
//   4. confirmar_recibo: leitura + cancelamento + edição + versão do pedido conferidos sob os locks, ANTES do ATP;
//      write-back ATP + vínculo + veredito do recibo + total observado, numa transação só. Recusou → o despacho fecha
//      como documento existente ('duplicidade') e a leitura se encerra: o reenvio relê.
//      Sem a RPC (PGRST202) LANÇA — não há fallback legado para recibo (o deploy é migration → edge).
// Chave ecoada ≠, cliente ≠ ou cancelado na DUPLICIDADE → nada confirmado (lança, como o caminho antigo).
import { mensagemDeErro } from "../_shared/erro-mensagem.ts";
import {
  avisoPrevisaoEntregaPv,
  classificarConsultaExclusao,
  classificarErroConsultaExclusao,
  compararPrevisaoEntregaPv,
} from "../_shared/atp-pv-omie.ts";
import { decidirVeredito, type LeituraErp, lerPedidoOmie, type ReciboEnvio, type Veredito } from "../_shared/recibo-conta.ts";
import { FaultDefinitivoOmie } from "./edicao-omie.ts";

export interface ConfirmacaoArgs {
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

export interface ResultadoConfirmacao {
  ok?: boolean;
  estado?: string;
  valor_observado?: number | string | null;
  total_enviado?: number | string | null;
  ja_resolvida?: boolean;
  erp_numero?: string | null;
  write_back?: { ajuste_falhou?: unknown; sem_cobertura?: unknown } | null;
}

/** B1b: o aviso de estoque de um PV vinculado. A reserva FIRMA sempre (o PV existe no Omie); o que se avisa é o que
 *  ela não cobria — `sem_cobertura` (a unidade pode ter sido prometida a outro pedido no intervalo) — ou o ajuste
 *  que não pôde ser feito. `null` quando não há nada a dizer. Também vale para o replay (`ja_resolvida`). */
export function avisoEstoqueRecibo(pid: number, wb: ResultadoConfirmacao["write_back"]): string | null {
  if (!wb) return null;
  const falhou = typeof wb.ajuste_falhou === "string" && wb.ajuste_falhou !== "" ? wb.ajuste_falhou : null;
  const sem = Array.isArray(wb.sem_cobertura) ? wb.sem_cobertura : [];
  const partes: string[] = [];
  if (falhou) partes.push(`a reserva de estoque não foi ajustada ao que o Omie tem (${falhou})`);
  // Cada `tipo` tem a SUA causa (P2-3 da revisão): só "vencida"/"ajuste_ao_pv" são falta de saldo medida.
  const itens = sem.map((x) => (x && typeof x === "object" ? (x as { sku?: unknown; tipo?: unknown }) : {}));
  const faltas = itens.filter((x) => x.tipo !== "medicao_falhou" && x.tipo !== "todas_expiradas");
  if (faltas.length > 0) {
    const skus = faltas.map((x) => (x.sku !== undefined && x.sku !== null ? String(x.sku) : String(x.tipo ?? "?")));
    partes.push(`o saldo não cobria a reserva de ${faltas.length} item(ns) (${skus.join(", ")}) — pode haver venda acima do estoque`);
  }
  if (itens.some((x) => x.tipo === "todas_expiradas")) {
    partes.push("as reservas do pedido já tinham expirado — o PV ficou sem estoque reservado");
  }
  if (itens.some((x) => x.tipo === "medicao_falhou")) {
    partes.push("não foi possível medir se o saldo cobria a reserva");
  }
  return partes.length === 0 ? null : `PV ${pid} vinculado, mas ${partes.join("; e ")} — confira o estoque reservado.`;
}

export interface DepsReciboPv {
  /** RPC registrar_despacho (transação própria). Lança em erro — e então NADA é chamado no Omie. */
  registrarDespacho(reciboId: string): Promise<string>;
  /** RPC concluir_despacho. */
  concluirDespacho(despachoId: string, desfecho: "erro_transporte" | "recusado" | "duplicidade"): Promise<void>;
  /** IncluirPedido; `antesDeReenviar` roda antes de CADA reenvio HTTP interno (rate-limit). */
  incluirPedido(payload: Record<string, unknown>, antesDeReenviar: () => Promise<void>): Promise<unknown>;
  consultarPedido(chave: string): Promise<unknown>;
  confirmarRecibo(args: ConfirmacaoArgs): Promise<ResultadoConfirmacao>;
  /** RPC iniciar_leitura_recibo (transação própria) ANTES de cada ConsultarPedido. Lança em erro — e então não há HTTP. */
  iniciarLeitura(reciboId: string): Promise<string>;
  /** RPC concluir_leitura_recibo: esta leitura NÃO viu cancelamento (marca 'N', ilegível, outra chave, HTTP falhou). */
  concluirLeitura(leituraId: string): Promise<void>;
  /** RPC registrar_cancelamento_observado (fecha a leitura como 'cancelado'). */
  registrarCancelamento(a: { chave: string; erpId: number; prova: Record<string, unknown>; leituraId: string | null }): Promise<void>;
  ehDuplicidade(e: unknown): boolean;
  /** B6 (P2-1): o Omie RESPONDEU recusando o IncluirPedido e nenhuma tentativa anterior foi ambígua — nada foi criado.
   *  Só o `FaultDefinitivoOmie` do callOmieVendasApi (fault SOAP-ENV:Client-N de resposta RECEBIDA). Timeout, rede, 5xx,
   *  transitório e `codigo_status` ≠ 0 NUNCA são recusa: seguem `erro_transporte` (o resolver espera o PV tardio). */
  ehRecusaDefinitiva(e: unknown): boolean;
  /** O PV reconciliado está cancelado (ou sem a marca 'N' legível)? Barra a confirmação — não prova nada. */
  cancelado(consulta: unknown): boolean;
  /** Cancelamento COMPROVADO (cancelado='S' explícito ou etapa 80): a prova a gravar; senão `null` (ilegível ≠ fato). */
  cancelamentoComprovado(consulta: unknown): Record<string, unknown> | null;
  /** omie_payload a gravar quando o PV veio da duplicidade (o que o Omie TEM, não o que esta chamada mandou). */
  payloadReconciliado(consulta: unknown): Record<string, unknown> | null;
  log?(m: string): void;
}

export interface DesfechoPv {
  omie_pedido_id: number;
  omie_numero_pedido: string | number;
  estado: string;
  veredito_local: Veredito;
  valor_observado: number | string | null;
  total_enviado: number | string | null;
  reconciliado: boolean;
  /** O ATP vinculou o PV mas não ajustou a reserva (o estoque reservado pode estar desatualizado). */
  aviso_estoque: string | null;
  /** B1c: o PV que já existia (duplicidade) tem outra previsão de entrega que a deste envio. */
  aviso_previsao: string | null;
  /** B1c: a parcela que o Omie TEM não é a congelada no recibo (`condicoes.codigo_parcela`). */
  aviso_parcela: string | null;
}

export type ConferenciaParcela =
  | { estado: "igual"; recibo: string }
  | { estado: "divergente"; recibo: string; omie: string }
  | { estado: "nao_conferivel"; motivo: string };

function parcelaLegivel(v: unknown): string | null {
  if (typeof v === "number" && Number.isSafeInteger(v) && v >= 0) return String(v).padStart(3, "0");
  if (typeof v !== "string") return null;
  const t = v.trim();
  return t === "" ? null : t;
}

/** B1c — parcela EFETIVA do PV (`cabecalho.codigo_parcela` da consulta VALIDADA) × a congelada no recibo. Só AVISA:
 *  a revisão de crédito pode trocar a parcela de propósito, e o veredito do recibo é sobre linhas e total.
 *  `condicoes.codigo_parcela` null/"" = o envio mandou o padrão "999" (`codigoParcela || "999"`); chave AUSENTE ou
 *  valor ilegível (dos dois lados) = não conferível — ausente nunca vira "igual" nem "divergente". */
export function conferirParcelaRecibo(condicoes: unknown, consulta: unknown): ConferenciaParcela {
  if (!condicoes || typeof condicoes !== "object" || Array.isArray(condicoes)) {
    return { estado: "nao_conferivel", motivo: "recibo sem condicoes" };
  }
  // Chave ausente (undefined) cai em ilegível: só null/"" explícitos são o padrão 999.
  const bruto = (condicoes as Record<string, unknown>).codigo_parcela;
  const doRecibo = bruto === null || bruto === "" ? "999" : parcelaLegivel(bruto);
  if (doRecibo === null) return { estado: "nao_conferivel", motivo: "parcela do recibo ausente ou ilegível" };
  const c = cab(consulta);
  if (!Object.prototype.hasOwnProperty.call(c, "codigo_parcela")) {
    return { estado: "nao_conferivel", motivo: "consulta sem codigo_parcela" };
  }
  const doOmie = parcelaLegivel(c.codigo_parcela);
  if (doOmie === null) return { estado: "nao_conferivel", motivo: "parcela do Omie ilegível" };
  return doOmie === doRecibo ? { estado: "igual", recibo: doRecibo } : { estado: "divergente", recibo: doRecibo, omie: doOmie };
}

export function avisoParcelaRecibo(pid: number, p: ConferenciaParcela): string | null {
  if (p.estado !== "divergente") return null;
  return `PV ${pid}: a parcela no Omie (${p.omie}) não é a do pedido (${p.recibo}) — confira a condição de pagamento no Omie.`;
}

function cab(consulta: unknown): Record<string, unknown> {
  const r = (consulta ?? {}) as Record<string, unknown>;
  const pv = (r.pedido_venda_produto ?? r) as Record<string, unknown>;
  return (pv.cabecalho ?? {}) as Record<string, unknown>;
}

/** Prova de cancelamento COMPROVADO na consulta: `infoCadastro.cancelado === 'S'` (forma exata) ou etapa 80. Marca
 *  ausente ou ilegível é "não sei" → `null`: barra a confirmação desta invocação, mas nunca vira fato permanente
 *  (o servidor exige o mesmo — registrar_cancelamento_observado recusa prova sem S/80). */
export function provaDeCancelamento(consulta: unknown): Record<string, unknown> | null {
  const r = (consulta ?? {}) as Record<string, unknown>;
  const pv = (r.pedido_venda_produto ?? r) as { cabecalho?: { etapa?: unknown }; infoCadastro?: { cancelado?: unknown } };
  const marca = pv?.infoCadastro?.cancelado;
  const etapa = pv?.cabecalho?.etapa;
  if (marca !== "S" && String(etapa ?? "") !== "80") return null;
  return { cancelado: typeof marca === "string" ? marca : null, etapa: etapa === undefined || etapa === null ? null : String(etapa) };
}

/** Tentativa do recibo do pedido, como a exclusão a lê (pedido_recibo_conta). */
interface ReciboDoPedido {
  account: string;
  chave_externa: string;
  cliente_conta: number | string;
  erp_id: number | string | null;
}

export interface DepsExclusaoPv {
  /** Recibos do pedido. Lança se a leitura falhar (a exclusão é recusada). */
  recibosDoPedido(): Promise<ReciboDoPedido[]>;
  /** O vínculo do caminho LEGADO (atp_confirmar_pv, exatamente como em origin/main). Devolve a mensagem do erro, ou null. */
  vincularLegado(): Promise<string | null>;
  /** RPC registrar_cancelamento_observado. Lança em erro. */
  registrarCancelamento(a: { chave: string; erpId: number; prova: Record<string, unknown> }): Promise<void>;
}

/** Exclusão de pedido SEM PID local cujo PV a consulta pela chave ACHOU. Devolve "apagar" (segue para o DELETE
 *  conferido) ou LANÇA a recusa.
 *  - Pedido SEM recibo: o legado de origin/main, idêntico — vincula e recusa (Codex r1 do código, P0-1: com a flag
 *    desligada nenhum pedido tem recibo, e o comportamento de produção não muda).
 *  - Pedido COM recibo: nunca vincula daqui (P0-3: vincular sem o lock do recibo atropelaria um cancelamento gravado
 *    por outra aba entre a leitura e o vínculo; o vínculo do recibo é do reenvio, que confere tudo sob os locks).
 *    Cancelamento comprovado (S/80) do documento com a identidade ECOADA — chave, PID e cliente do recibo (P0-2) —
 *    vira fato e libera o DELETE; 'N' ou marca ilegível recusam sem gravar nada. */
export async function exclusaoComPvAchado(
  deps: DepsExclusaoPv,
  a: { account: string; chave: string; codigoPedido: number; consulta: unknown },
): Promise<"apagar"> {
  const recibos = await deps.recibosDoPedido();
  if (recibos.length === 0) {
    const vincErr = await deps.vincularLegado();
    throw new Error(
      `Exclusão recusada: o pedido existe no Omie (PV ${a.codigoPedido}). ` +
        (vincErr
          ? `O vínculo com o app NÃO pôde ser gravado (${vincErr}) — avise o responsável. `
          : `O vínculo com o app foi recuperado. `) +
        `Cancele o pedido no Omie e depois exclua aqui.`,
    );
  }
  const alvo = recibos.filter((r) => r.account === a.account && r.chave_externa === a.chave);
  const c = cab(a.consulta);
  const confere = alvo.length > 0 && alvo.every((r) =>
    identidadeEcoada(a.consulta, { chave: a.chave, pid: a.codigoPedido, cliente: r.cliente_conta }) &&
    (r.erp_id === null || Number(r.erp_id) === a.codigoPedido)
  );
  if (!confere) {
    throw new Error(
      `Exclusão recusada: a consulta pela chave ${a.chave} devolveu um documento (PV ${String(c.codigo_pedido)}, chave ${String(c.codigo_pedido_integracao ?? "não ecoada")}) que não confere com o recibo do pedido — nada gravado nem apagado. Confira no Omie.`,
    );
  }
  const prova = provaDeCancelamento(a.consulta);
  if (!prova) {
    const r = (a.consulta ?? {}) as Record<string, unknown>;
    const pv = (r.pedido_venda_produto ?? r) as { infoCadastro?: { cancelado?: unknown } };
    if (pv?.infoCadastro?.cancelado === "N") {
      throw new Error(
        `Exclusão recusada: o pedido existe no Omie (PV ${a.codigoPedido}) e não está cancelado. Cancele o pedido no Omie e depois exclua aqui (para gravar o vínculo no app, reenvie o pedido).`,
      );
    }
    throw new Error(`Exclusão recusada: o pedido existe no Omie (PV ${a.codigoPedido}) e não deu para ler se está cancelado. Tente de novo em instantes.`);
  }
  try {
    await deps.registrarCancelamento({
      chave: a.chave,
      erpId: a.codigoPedido,
      prova: provaComIdentidade(prova, { chave: a.chave, pid: a.codigoPedido, cliente: alvo[0].cliente_conta, origem: "exclusao" }),
    });
  } catch (e) {
    throw new Error(`Exclusão recusada: o PV ${a.codigoPedido} está cancelado no Omie, mas não consegui registrar isso (${mensagemDeErro(e) ?? "sem mensagem"}). Tente de novo em instantes.`);
  }
  return "apagar";
}

/** Identidade ECOADA pelo Omie (Codex r1 do código, P0-2): a consulta devolveu EXPLICITAMENTE esta chave, este PID e
 *  este cliente. Só assim um cancelamento visto vira fato — a consulta de PV_A que devolve o PV de B não libera A. */
function identidadeEcoada(consulta: unknown, a: { chave: string; pid: number; cliente: number | string }): boolean {
  const c = cab(consulta);
  return typeof c.codigo_pedido === "number" && c.codigo_pedido === a.pid && a.pid > 0 &&
    c.codigo_pedido_integracao === a.chave &&
    c.codigo_cliente !== undefined && c.codigo_cliente !== null && String(c.codigo_cliente) !== "" &&
    Number(c.codigo_cliente) === Number(a.cliente);
}

/** A prova a gravar: a marca (S/80) mais a identidade ecoada — o servidor confere as duas (CHECK + RPC). */
function provaComIdentidade(prova: Record<string, unknown>, a: { chave: string; pid: number; cliente: number | string; origem: string }) {
  return { ...prova, chave_ecoada: a.chave, pid: String(a.pid), cliente: String(Number(a.cliente)), origem: a.origem };
}

/** Encerra a leitura registrada conforme o que ela VIU: cancelamento comprovado do documento identificado (identidade
 *  ecoada) → grava o fato (e a leitura fecha como 'cancelado'); qualquer outra coisa → 'sem_cancelamento'. Falha ao
 *  gravar nunca some (log) e nunca libera: a leitura segue em aberto e barra a confirmação das outras abas por 10 min.
 *  Devolve se o cancelamento virou FATO (gravado). */
async function encerrarLeitura(
  deps: DepsReciboPv,
  a: { leituraId: string; chave: string; cliente: number | string; consulta: unknown; pidIdentificado: number | null; origem: string },
): Promise<boolean> {
  const pid = a.pidIdentificado;
  const prova = pid !== null && identidadeEcoada(a.consulta, { chave: a.chave, pid, cliente: a.cliente })
    ? deps.cancelamentoComprovado(a.consulta)
    : null;
  if (prova && pid !== null) {
    return await deps.registrarCancelamento({
      chave: a.chave, erpId: pid, prova: provaComIdentidade(prova, { chave: a.chave, pid, cliente: a.cliente, origem: a.origem }), leituraId: a.leituraId,
    }).then(() => true, (err) => {
      deps.log?.(`[recibo-pv] ${a.chave}: cancelamento do PV ${pid} VISTO e NÃO gravado (${mensagemDeErro(err) ?? "sem mensagem"}) — a leitura ${a.leituraId} segue em aberto e barra outras confirmações por 10 min`);
      return false;
    });
  }
  await deps.concluirLeitura(a.leituraId).catch((err) =>
    deps.log?.(`[recibo-pv] ${a.chave}: concluir_leitura_recibo(${a.leituraId}) falhou (${mensagemDeErro(err) ?? "sem mensagem"}) — barra outras confirmações por até 10 min`)
  );
  return false;
}

/** B5 (P2-1 da revisão Fable): total 0 de PV para um recibo que mandou total > 0 não é leitura válida — é resposta
 *  truncada/ilegível. Ausente ≠ zero: vira leitura inconclusiva (o recibo fica pendente), nunca "valor 0" que divergiria
 *  em terminal e zeraria sales_orders.total. O banco tem a mesma régua (B5_VALOR_ZERO: só com total_enviado > 0).
 *  B6 (P3-1): o recibo de total 0 existe — a gramática aceita desconto igual à linha (desconto de 100%) — e o 0 lido do
 *  ERP é então o valor CERTO. Só se mantém o 0 com o total enviado LEGÍVEL e igual a 0; ilegível descarta (inconclusiva).
 *  Fica AQUI, e não no `_shared/recibo-conta.ts`, de propósito: lá mudaria o bundle da omie-sync. */
export function leituraSemTotalZero(l: LeituraErp, totalEnviado: number | string | null | undefined): LeituraErp {
  if (l.valorCentavos !== 0) return l;
  const enviado = totalEnviado === null || totalEnviado === undefined || String(totalEnviado).trim() === "" ? NaN : Number(totalEnviado);
  if (enviado === 0) return l;
  return { linhas: l.linhas, valorCentavos: null, motivo: l.motivo ?? "ConsultarPedido com valor_total_pedido 0" };
}

/** B6 (P2-1): a recusa definitiva do IncluirPedido — a classe que só o callOmieVendasApi lança, para fault de resposta
 *  RECEBIDA sem tentativa anterior ambígua. Pela CLASSE, nunca pela mensagem: um texto com "Client-103" num Error comum
 *  (timeout, rede, escrita indeterminada) segue transporte. */
export function ehRecusaDefinitivaOmie(e: unknown): boolean {
  if (!(e instanceof FaultDefinitivoOmie)) return false;
  // Revisão adversarial do B6 (P1 plausível): a denylist de transitório do callOmieVendasApi é por substring com caixa.
  // Uma fault Client-N cujo TEXTO soa transitório (tempo limite, tente novamente, indisponível...) não prova que nada
  // foi gravado — aqui, na dúvida, segue transporte (o resolver espera o PV tardio). Precisão antes de recall.
  // NFC: "requisição" decomposta (NFD) escaparia de `[cç]`/`[aá]` — o acento viria como caractere à parte.
  return !TEXTO_TRANSITORIO.test(e.message.normalize("NFC"));
}
// B7 (P3-a da revisão do B6): o vocabulário de COTA do Omie (o mesmo do `_shared/omie-cota.ts`) também é transitório —
// "Consumo redundante", "Já existe uma requisição desse método", "API bloqueada por consumo indevido" sem "Aguarde"
// virariam recusa e apagariam a espera do resolver. `bloquead` só ancorado em "api"/"por consumo indevido": "Cliente bloqueado"
// é recusa de NEGÓCIO definitiva (P2-1 do B5) e segue recusa. "duplicad" fica de fora: "pedido duplicado" é duplicidade.
const TEXTO_TRANSITORIO =
  /time\s*-?\s*out|tempo\s+(limite|esgotado)|tente\s+(novamente|de\s+novo|mais\s+tarde)|indispon[ií]vel|tempor[aá]ri|aguarde|sobrecarg|sobrecarr|soap-error|broken\s+response|application\s+server|try\s+again|unavailable|timed\s+out|bad\s+gateway|consumo\s+redundan|\bredundant\b|requisi[cç](?:[aã]o|[oõ]es)\s+(?:desse|deste)\s+m[eé]todo|consumo\s+indevido|uso\s+indevido|\bapi\s+(?:\S+\s+){0,2}bloquead|bloquead[ao]\s+por\s+(?:consumo|uso)\s+indevido|excesso\s+de\s+requisi|limite\s+de\s+requisi|muitas\s+requisi|\brate\s*-?\s*limit|\btoo\s+many\b|\bthrottl/i;

export async function enviarPvPorRecibo(
  deps: DepsReciboPv,
  args: { recibo: ReciboEnvio; payload: Record<string, unknown> },
): Promise<DesfechoPv> {
  const { recibo, payload } = args;
  const chave = recibo.chave_externa;
  const cabPayload = (payload.cabecalho ?? {}) as Record<string, unknown>;
  if (cabPayload.codigo_pedido_integracao !== chave) {
    throw new Error(`Payload com chave ${String(cabPayload.codigo_pedido_integracao)} ≠ chave do recibo ${chave} — envio recusado.`);
  }
  if (Number(cabPayload.codigo_cliente) !== Number(recibo.cliente_conta)) {
    throw new Error(`Payload com cliente ${String(cabPayload.codigo_cliente)} ≠ cliente do recibo ${recibo.cliente_conta} — envio recusado.`);
  }

  // 1. Despacho ANTES do HTTP.
  let despacho = await deps.registrarDespacho(recibo.id);

  // 2. Inclusão.
  let pid: number | null = null;
  let numero: string | number | null = null;
  let resposta: unknown = null;
  let desfecho: "criado" | "duplicidade";
  try {
    resposta = await deps.incluirPedido(payload, async () => {
      await deps.concluirDespacho(despacho, "recusado");
      despacho = await deps.registrarDespacho(recibo.id);
    });
    const r = (resposta ?? {}) as Record<string, unknown>;
    if (typeof r.codigo_pedido !== "number" || !Number.isSafeInteger(r.codigo_pedido) || r.codigo_pedido <= 0) {
      throw new Error(`Omie retornou sucesso sem codigo_pedido válido (${JSON.stringify(r.codigo_pedido)}).`);
    }
    pid = r.codigo_pedido;
    numero = r.numero_pedido !== undefined && r.numero_pedido !== null && String(r.numero_pedido) !== "" ? r.numero_pedido as string | number : null;
    desfecho = "criado";
  } catch (e) {
    if (!deps.ehDuplicidade(e)) {
      // B6 (P2-1): o Omie RESPONDEU recusando (produto inativo, cliente bloqueado) → 'recusado': nada foi criado e o
      // resolver libera com o EOF, sem os 10 min de espera do PV tardio. Qualquer outra falha não prova ausência de
      // criação: fecha como transporte (o resolver só libera conteúdo com EOF + CAS, depois da espera).
      // A duplicidade é testada ANTES: "Pedido já cadastrado" também chega como fault de resposta recebida.
      const falha = deps.ehRecusaDefinitiva(e) ? "recusado" : "erro_transporte";
      await deps.concluirDespacho(despacho, falha).catch((err) =>
        deps.log?.(`[recibo-pv] concluir_despacho(${falha}) falhou — despacho ${despacho} segue aberto (com a migration do B6, o resolver o trata como órfão depois de 10 min): ${mensagemDeErro(err) ?? "sem mensagem"}`)
      );
      throw e;
    }
    desfecho = "duplicidade";
  }

  // Fecho do despacho que falhou: a falha NUNCA some (o resolver lê despacho aberto como "em voo" e não decide).
  const fecharDuplicidade = () =>
    deps.concluirDespacho(despacho, "duplicidade").catch((err) =>
      deps.log?.(`[recibo-pv] concluir_despacho(duplicidade) falhou — despacho ${despacho} segue em voo: ${mensagemDeErro(err) ?? "sem mensagem"}`)
    );

  // 3. Leitura do que o ERP TEM, pela chave — registrada ANTES do HTTP (B1a).
  let leituraId: string;
  try {
    leituraId = await deps.iniciarLeitura(recibo.id);
  } catch (e) {
    // O documento existe (criado ou duplicidade): o despacho fecha como tal — o resolver nunca o lê como ausência.
    await fecharDuplicidade();
    throw new Error(`PV da chave ${chave} existe no Omie, mas não consegui registrar a leitura (${mensagemDeErro(e) ?? "sem mensagem"}) — nada confirmado; reenvie para concluir.`);
  }
  let consulta: unknown = null;
  let erroConsulta: string | null = null;
  try {
    consulta = await deps.consultarPedido(chave);
  } catch (e) {
    erroConsulta = mensagemDeErro(e) ?? "erro sem mensagem";
  }
  const c = cab(consulta);
  const encerrar = (pidIdentificado: number | null) =>
    encerrarLeitura(deps, { leituraId, chave, cliente: recibo.cliente_conta, consulta, pidIdentificado, origem: `recibo:${desfecho}` });
  if (desfecho === "duplicidade") {
    // O documento existe (o Omie disse) — o despacho fecha como duplicidade mesmo se a leitura falhar abaixo:
    // assim o resolver nunca o confunde com ausência.
    if (consulta === null || typeof c.codigo_pedido !== "number" || c.codigo_pedido <= 0) {
      await encerrar(null);
      await fecharDuplicidade();
      throw new Error(`Omie reportou pedido duplicado mas ConsultarPedido(${chave}) não retornou o pedido${erroConsulta ? ` (${erroConsulta})` : ""} — reconciliação falhou; nada confirmado.`);
    }
    if (c.codigo_pedido_integracao !== undefined && c.codigo_pedido_integracao !== chave) {
      await encerrar(null);
      await fecharDuplicidade();
      throw new Error(`ConsultarPedido(${chave}) ecoou outra chave (${String(c.codigo_pedido_integracao)}) — nada confirmado.`);
    }
    if (Number(c.codigo_cliente) !== Number(recibo.cliente_conta)) {
      await encerrar(null);
      await fecharDuplicidade();
      throw new Error(`O PV ${c.codigo_pedido} da chave ${chave} é de outro cliente no Omie — nada confirmado.`);
    }
    if (deps.cancelado(consulta)) {
      await encerrar(c.codigo_pedido);
      await fecharDuplicidade();
      throw new Error(`O PV ${c.codigo_pedido} da chave ${chave} já existe e está CANCELADO (ou sem marca legível) no Omie — não vinculo como enviado.`);
    }
    pid = c.codigo_pedido;
    numero = null;                       // o número vem da consulta validada abaixo (nunca o código interno)
  }
  // Inclusão aceita e a consulta comprova o MESMO documento já CANCELADO: nunca vira venda ativa ('enviado', reserva
  // firmada). O despacho fecha como documento existente (o resolver nunca o libera como ausência) e o vendedor sabe.
  if (desfecho === "criado" && consulta !== null && c.codigo_pedido === pid &&
      (c.codigo_pedido_integracao === undefined || c.codigo_pedido_integracao === chave) &&
      Number(c.codigo_cliente) === Number(recibo.cliente_conta) && deps.cancelado(consulta)) {
    await encerrar(pid);
    await fecharDuplicidade();
    throw new Error(`O PV ${pid} da chave ${chave} foi criado, mas o Omie o mostra CANCELADO (ou sem marca legível) — nada confirmado como enviado; confira no Omie.`);
  }
  // Inclusão aceita com consulta que não comprova o pedido (outra chave/cliente, cancelado): o PID existe e é
  // gravado, mas a leitura é tratada como inconclusiva — fica PENDENTE, nunca confirmada.
  const consultaConfere = consulta !== null && c.codigo_pedido === pid &&
    (c.codigo_pedido_integracao === undefined || c.codigo_pedido_integracao === chave) &&
    Number(c.codigo_cliente) === Number(recibo.cliente_conta) && !deps.cancelado(consulta);
  // Número comercial: o da consulta VALIDADA vence (preserva zeros à esquerda); a chave só como último recurso legado.
  if (consultaConfere && c.numero_pedido !== undefined && c.numero_pedido !== null && String(c.numero_pedido) !== "") {
    numero = c.numero_pedido as string | number;
  }
  let numeroFonte = numero === null ? "chave" : "erp";
  // Número já conhecido do MESMO PID (uma inclusão anterior o devolveu, e a consulta de agora não o repete) vence
  // a chave: nunca trocar "00317" por "PV_…".
  if (numero === null && recibo.erp_numero && recibo.erp_numero !== chave && Number(recibo.erp_id) === pid) {
    numero = recibo.erp_numero;
    numeroFonte = "recibo";
  }
  if (numero === null) numero = chave;
  const leitura = consultaConfere ? leituraSemTotalZero(lerPedidoOmie(consulta), recibo.total_enviado) : { linhas: null, valorCentavos: null, motivo: erroConsulta ?? "consulta não comprovou o PV" };
  // B1c: avisos sobre o documento VALIDADO (nunca sobre consulta que não o comprova).
  const parcela: ConferenciaParcela = consultaConfere
    ? conferirParcelaRecibo(recibo.condicoes, consulta)
    : { estado: "nao_conferivel", motivo: "consulta não comprovou o PV" };
  // Previsão: só o PV que JÁ EXISTIA (duplicidade) pode ter outra data — a do 'criado' é a que acabou de ir.
  const frete = (payload.frete ?? {}) as Record<string, unknown>;
  const previsao = desfecho === "duplicidade" && consultaConfere
    ? compararPrevisaoEntregaPv(typeof frete.previsao_entrega === "string" ? frete.previsao_entrega : null, consulta)
    : null;
  const veredito = decidirVeredito(recibo, leitura);
  if (leitura.motivo) deps.log?.(`[recibo-pv] ${chave}: leitura inconclusiva (${leitura.motivo}) — recibo fica pendente`);

  // A reserva do ATP segue o que o Omie TEM sempre que a IDENTIDADE do documento foi validada (PID, chave, cliente,
  // não cancelado), também no 'criado' e mesmo com o recibo pendente por outra razão (cor, desconto): com o payload,
  // um PV divergente na 1ª inclusão deixaria a reserva no carrinho e o excedente livre. O ATP valida SKU e quantidade.
  // `payload_origem` diz à edição que o payload gravado é o ENVIADO (âncora de cliente independente).
  const reconciliado = desfecho === "duplicidade";
  const omieResponse = reconciliado || consultaConfere
    ? { ...(reconciliado ? {} : resposta as Record<string, unknown>), reconciled: true, consulta,
        payload_origem: reconciliado ? "consulta" : "enviado" }
    : { ...(resposta as Record<string, unknown>), consulta };
  const confirmacao: ConfirmacaoArgs = {
    p_recibo_id: recibo.id,
    p_despacho_id: despacho,
    p_erp_id: pid!,
    p_erp_numero: String(numero),
    // B1b (P0-3c): valor e linhas vão de forma INDEPENDENTE — o total legível do documento validado chega ao banco
    // mesmo com as linhas inconclusivas (o banco grava o total só se > 0 e mantém o recibo pendente).
    // Sem det[] o documento veio sem corpo (resposta truncada?): o total dele não é prova de nada — não vai.
    p_valor_observado: leitura.valorCentavos !== null && !(leitura.linhas === null && leitura.motivo === "ConsultarPedido sem det[]")
      ? (leitura.valorCentavos / 100).toFixed(2)
      : null,
    p_linhas_erp: leitura.linhas,
    p_prova: {
      chave_ecoada: c.codigo_pedido_integracao ?? null,
      cliente: c.codigo_cliente ?? null,
      leitura: leitura.motivo ?? "ok",
      veredito_local: veredito,
      numero_fonte: numeroFonte,
      leitura_id: leituraId,
      parcela,
    },
    p_desfecho: desfecho,
    p_omie_payload: desfecho === "duplicidade" ? deps.payloadReconciliado(consulta) : payload,
    p_omie_response: omieResponse,
  };
  // Recusa ou falha da confirmação: o PV EXISTE — o despacho fecha como documento existente (o resolver diz
  // 'consultar', nunca 'despacho_em_voo' para sempre) e esta leitura, que não viu cancelamento, se encerra.
  const recusada = async () => {
    await encerrar(null);
    await fecharDuplicidade();
  };
  let conf: ResultadoConfirmacao;
  try {
    conf = await deps.confirmarRecibo(confirmacao);
  } catch (e) {
    await recusada();
    throw new Error(`PV ${pid} existe no Omie, mas a confirmação do recibo recusou (${mensagemDeErro(e) ?? "sem mensagem"}) — nada confirmado; reenvie para concluir.`);
  }
  if (conf?.ok !== true || typeof conf.estado !== "string") {
    await recusada();
    throw new Error(`PV ${pid} existe no Omie, mas a confirmação do recibo não respondeu (${JSON.stringify(conf)}) — reenvie para concluir.`);
  }
  if (conf.estado !== "despachada" && conf.estado !== (veredito === "pendente" ? "despachada" : veredito)) {
    deps.log?.(`[recibo-pv] ${chave}: veredito do banco (${conf.estado}) ≠ espelho local (${veredito}) — vale o banco`);
  }
  return {
    omie_pedido_id: pid!,
    // O banco escolhe o número sob o lock do recibo (o já gravado do mesmo PID vence a chave).
    omie_numero_pedido: typeof conf.erp_numero === "string" && conf.erp_numero !== "" ? conf.erp_numero : numero!,
    estado: conf.estado,
    veredito_local: veredito,
    valor_observado: conf.valor_observado ?? null,
    total_enviado: conf.total_enviado ?? recibo.total_enviado,
    reconciliado,
    aviso_estoque: avisoEstoqueRecibo(pid!, conf.write_back ?? null),
    aviso_previsao: avisoPrevisaoEntregaPv(previsao, pid!),
    aviso_parcela: avisoParcelaRecibo(pid!, parcela),
  };
}

/** Duplicata do IncluirPedido: só a chave do PRÓPRIO pedido já cadastrada ("Pedido já cadastrado para o Código de
 *  Integração [...]"). Produto/cliente/item (já cadastrado ou não) é recusa: na dúvida, desfecho ambíguo e a
 *  recuperação pela consulta decide — nunca uma duplicata presumida. */
export function ehDuplicidadeDoPedido(e: unknown): boolean {
  const m = (e instanceof Error ? e.message : typeof e === "string" ? e : "").toLowerCase();
  if (!m || /n[aã]o cadastrad|produto|cliente/.test(m)) return false;
  // "Item já cadastrado neste pedido" não casa: o sujeito do "já cadastrado" tem de ser o próprio pedido.
  return /\bpedido j[aá] cadastrad/.test(m);
}

/** Recuperação do recibo JÁ despachado (PR-A do 2.2, Codex r1): roda ANTES dos gates de venda nova — com o PID
 *  gravado, SKU inativado ou crédito travado, esses gates barrariam o reenvio que só precisa CONCLUIR. Consulta pela
 *  chave congelada; achou → um despacho novo + a mesma confirmação da duplicidade (validação de chave, cliente e
 *  cancelado inclusas). Não achou ou a consulta falhou → `null` (segue o fluxo normal; nada foi gravado). */
/** Registra que o documento da chave EXISTE no Omie (despacho fechado como 'duplicidade'), sem HTTP. Devolve o
 *  complemento da mensagem: vazio se gravou; o motivo se não (log também — a falha nunca some). */
async function registrarDocumentoExistente(deps: DepsReciboPv, reciboId: string): Promise<string> {
  try {
    const d = await deps.registrarDespacho(reciboId);
    await deps.concluirDespacho(d, "duplicidade");
    return "";
  } catch (err) {
    const m = mensagemDeErro(err) ?? "sem mensagem";
    deps.log?.(`[recibo-pv] recibo ${reciboId}: documento existente NÃO registrado (${m})`);
    return ` (e não consegui registrar que ele existe: ${m})`;
  }
}

export async function reconciliarPvPorRecibo(
  deps: DepsReciboPv,
  recibo: ReciboEnvio,
  /** B5: a leitura JÁ registrada e a consulta JÁ feita por quem chama (resolver_recibo) — sem 2ª consulta. */
  lido?: { leituraId: string; consulta: unknown },
): Promise<DesfechoPv | null> {
  const chave = recibo.chave_externa;
  let leituraId: string;
  let consulta: unknown;
  if (lido) {
    leituraId = lido.leituraId;
    consulta = lido.consulta;
  } else {
    // Leitura registrada ANTES do HTTP (B1a); sem ela, nada é consultado nem gravado.
    leituraId = await deps.iniciarLeitura(recibo.id);
    try {
      consulta = await deps.consultarPedido(chave);
    } catch (e) {
      await encerrarLeitura(deps, { leituraId, chave, cliente: recibo.cliente_conta, consulta: null, pidIdentificado: null, origem: "recuperacao" });
      deps.log?.(`[recibo-pv] ${chave}: consulta de recuperação falhou (${mensagemDeErro(e) ?? "sem mensagem"}) — segue o envio normal`);
      return null;
    }
  }
  const c = cab(consulta);
  const encerrar = (pidIdentificado: number | null) =>
    encerrarLeitura(deps, { leituraId, chave, cliente: recibo.cliente_conta, consulta, pidIdentificado, origem: "recuperacao" });
  if (typeof c.codigo_pedido !== "number" || c.codigo_pedido <= 0) {
    await encerrar(null);
    return null;
  }
  // Valida o documento ANTES de abrir despacho: uma consulta que não comprova o PV (outra chave/cliente, cancelado)
  // não pode virar um despacho fechado como duplicidade — isso travaria a liberação por um EOF posterior.
  if (c.codigo_pedido_integracao !== undefined && c.codigo_pedido_integracao !== chave) {
    await encerrar(null);
    throw new Error(`Recuperação: ConsultarPedido(${chave}) ecoou outra chave (${String(c.codigo_pedido_integracao)}) — nada registrado.`);
  }
  if (Number(c.codigo_cliente) !== Number(recibo.cliente_conta)) {
    await encerrar(null);
    throw new Error(`Recuperação: o PV ${c.codigo_pedido} da chave ${chave} é de outro cliente no Omie — nada registrado.`);
  }
  if (deps.cancelado(consulta)) {
    // Cancelamento comprovado vira FATO por (conta, chave) — sobrevive ao terminal e à troca de tentativa (B1a).
    const virouFato = await encerrar(c.codigo_pedido);
    if (!virouFato) {
      // O documento IDENTIFICADO (chave e cliente conferidos acima) EXISTE, e nada o registrou: marca ilegível, ou 'S'
      // cuja gravação falhou ou cuja chave não veio ecoada. Sem registrar, um EOF levaria o recibo a 'sem_efeito', o
      // DELETE apagaria a linha com o PV vivo e o reenvio passaria pelo trigger do despacho sobre a chave cancelada
      // (Codex r1 do código, P0-4; revisão independente do r2, P1-a). O despacho fechado como 'duplicidade' é essa
      // prova (resolver → 'consultar'; exclusão → recusada); nada vai ao Omie.
      const prova = await registrarDocumentoExistente(deps, recibo.id);
      const motivo = deps.cancelamentoComprovado(consulta) ? "foi visto CANCELADO, mas isso não ficou registrado" : "a marca de cancelamento veio ilegível";
      throw new Error(`Recuperação: o PV ${c.codigo_pedido} da chave ${chave} existe no Omie e ${motivo} — nada vinculado${prova}; tente de novo.`);
    }
    throw new Error(`Recuperação: o PV ${c.codigo_pedido} da chave ${chave} está CANCELADO no Omie — nada vinculado.`);
  }
  const DUP = "recuperação do recibo: o PV da chave já existe";
  // Falha ANTES da leitura ser usada (ex.: registrar_despacho) não deixa a leitura em aberto barrando as outras abas
  // (ela não viu cancelamento — o 'S' já lançou acima). Depois de usada/encerrada, concluir é no-op.
  const naoViuCancelamento = () =>
    deps.concluirLeitura(leituraId).catch((err) =>
      deps.log?.(`[recibo-pv] ${chave}: concluir_leitura_recibo(${leituraId}) falhou (${mensagemDeErro(err) ?? "sem mensagem"})`)
    );
  return await enviarPvPorRecibo(
    {
      ...deps,
      incluirPedido: () => Promise.reject(new Error(DUP)),
      ehDuplicidade: (e) => e instanceof Error && e.message === DUP,
      ehRecusaDefinitiva: () => false,
      // A MESMA leitura (registrada antes desta consulta) segue até a confirmação.
      iniciarLeitura: () => Promise.resolve(leituraId),
      consultarPedido: () => Promise.resolve(consulta),
    },
    {
      recibo,
      payload: { cabecalho: { codigo_pedido_integracao: recibo.chave_externa, codigo_cliente: recibo.cliente_conta } },
    },
  ).catch(async (e) => {
    await naoViuCancelamento();
    throw e;
  });
}

// ─────────────────────────────────────────────────────────────────────────────
// B5 (P1-1 da revisão Fable de 2026-12-07): a SAÍDA do resolver_antes / contas_mudaram.
// O único escritor de `sem_efeito` é o resolver_recibo (service_role), e ele não tinha chamador: uma tentativa que
// falhou depois do preparo (gate, recusa, timeout) prendia o pedido para sempre quando o vendedor mudava o carrinho.
// ─────────────────────────────────────────────────────────────────────────────

/** ConsultarPedido pela chave, classificado. Só a ausência AFIRMADA (EOF do contrato ou fault "não cadastrado", o
 *  classificador da exclusão) é `ausente`; transitório, ilegível ou erro desconhecido é `indeterminado`. */
export type ConsultaPorChave =
  | { tipo: "ausente" }
  | { tipo: "existe"; consulta: unknown }
  | { tipo: "indeterminado"; detalhe: string };

/** B6 (P3-2): o ConsultarPedido pela chave (chamado com `throwOnTransient`) classificado pelo MESMO classificador da
 *  exclusão — antes inline no index.ts, sem teste. `null` = EOF do contrato ("Não existem registros") → ausente; fault
 *  que afirma a ausência DO PEDIDO → ausente; documento com codigo_pedido válido → existe; todo o resto (timeout,
 *  OMIE_TRANSIENT, `{}`, `codigo_status` ≠ 0, HTTP, fault de outra entidade) → indeterminado. */
export async function consultaPorChaveClassificada(consultar: () => Promise<unknown>): Promise<ConsultaPorChave> {
  try {
    const c = classificarConsultaExclusao(await consultar());
    return c.tipo === "existe" ? { tipo: "existe", consulta: c.consulta } : c;
  } catch (e) {
    const c = classificarErroConsultaExclusao(e);
    return c.tipo === "ausente" ? c : { tipo: "indeterminado", detalhe: c.tipo === "indeterminado" ? c.detalhe : "consulta ilegível" };
  }
}

export interface DepsResolverRecibo {
  /** RPC resolver_recibo (CAS por versão e nº de despachos). Lança em erro. */
  resolver(a: { reciboId: string; versao: number; despachos: number; consulta: "ausente_eof" | "inconclusiva" | "nao_consultada" }): Promise<{ resultado?: unknown; estado?: unknown }>;
  consultarPorChave(chave: string): Promise<ConsultaPorChave>;
  iniciarLeitura(reciboId: string): Promise<string>;
  concluirLeitura(leituraId: string): Promise<void>;
  /** A reconciliação do reenvio (reconciliarPvPorRecibo) sobre a leitura e a consulta já feitas. */
  reconciliar(recibo: ReciboEnvio, lido: { leituraId: string; consulta: unknown }): Promise<DesfechoPv | null>;
  log?(m: string): void;
}

export interface ResolucaoRecibo {
  /** sem_efeito | reconciliada | cancelado_no_erp | nao_aplica | consultar | despacho_em_voo | leitura_em_aberto |
   *  cas_falhou | inconclusiva | os_despachada */
  resultado: string;
  estado: string;
  /** Para o vendedor quando a tentativa NÃO saiu do caminho (null = destravou: o preparar_envio decide de novo). */
  mensagem: string | null;
}

function mensagemDoResultado(resultado: string, estado: string, detalhe: string | null): string | null {
  switch (resultado) {
    case "sem_efeito":
    case "cancelado_no_erp":
    case "nao_aplica":
      return null;
    case "reconciliada":
      return estado === "despachada"
        ? "A tentativa anterior está no Omie, mas a leitura do pedido não fechou (itens ou valor ilegíveis). Confira o pedido no Omie antes de enviar de novo — nada foi enviado agora."
        : null;
    case "aguardar_omie":
      // B6: também o despacho órfão (a tentativa não terminou de falar com o Omie), até 20 min depois do envio.
      return "A tentativa anterior deste pedido não terminou de falar com o Omie há poucos minutos — ele ainda pode estar gravando o pedido. Aguarde 10 minutos e tente de novo — nada foi enviado agora.";
    case "despacho_em_voo":
      return "Uma tentativa anterior deste pedido ainda está em envio ao Omie. Aguarde alguns minutos e tente de novo — nada foi enviado agora.";
    case "leitura_em_aberto":
      return "Outra conferência deste pedido no Omie está em andamento. Tente de novo em alguns minutos — nada foi enviado agora.";
    case "cas_falhou":
      return "O pedido mudou durante a conferência no Omie. Tente de novo — nada foi enviado agora.";
    case "os_despachada":
      return "A OS de afiação de uma tentativa anterior pode ter chegado ao Omie. Volte o carrinho ao que era na 1ª tentativa e reenvie para concluí-la, ou confira no Omie — nada foi enviado agora.";
    default:
      return `Não consegui confirmar no Omie se a tentativa anterior chegou lá${detalhe ? ` (${detalhe})` : ""}. Tente de novo em instantes — nada foi enviado agora.`;
  }
}

/** B6 (P3-2): a action `resolver_recibo` da edge — antes inline no index.ts, sem teste. Lê o recibo e só o DONO do
 *  rascunho (o vendedor do recibo) resolve; a conta do Omie é a do RECIBO (nunca a do corpo da requisição). Tudo o que
 *  recusa LANÇA antes de qualquer RPC de escrita ou HTTP. */
export async function acaoResolverRecibo(
  deps: {
    lerRecibo(reciboId: string): Promise<{ data: unknown; error: { code?: string; message: string } | null }>;
    resolver(recibo: ReciboEnvio, conta: "oben" | "colacor"): Promise<ResolucaoRecibo>;
  },
  a: { reciboId: unknown; userId: string | null | undefined },
): Promise<ResolucaoRecibo & { success: true; recibo_id: string }> {
  const reciboId = a.reciboId;
  if (typeof reciboId !== "string" || reciboId === "") throw new Error("Resolução recusada: recibo_id inválido.");
  const { data: rec, error: recErr } = await deps.lerRecibo(reciboId);
  if (recErr) throw new Error(`Resolução recusada: não consegui ler o recibo ${reciboId} (${recErr.code ?? "sem código"}: ${recErr.message}).`);
  if (!rec || typeof rec !== "object") throw new Error(`Resolução recusada: recibo ${reciboId} não encontrado.`);
  const recibo = rec as ReciboEnvio;
  if (!a.userId || typeof recibo.vendedor_id !== "string" || recibo.vendedor_id !== a.userId) {
    throw new Error(`Resolução recusada: o recibo ${reciboId} é de outro vendedor.`);
  }
  // A conta do Omie é a do RECIBO (o `account` do corpo é ignorado); a OS (afiacao) nunca chega ao HTTP aqui.
  const conta = recibo.account === "colacor" ? "colacor" : "oben";
  const resolucao = await deps.resolver(recibo, conta);
  return { success: true, recibo_id: reciboId, ...resolucao };
}

/** Resolve a tentativa ANTERIOR (aberta/despachada) que prende o preparo do pedido:
 *  - 0 despachos: nada foi ao Omie → resolver_recibo('nao_consultada') → sem_efeito, sem HTTP (o PID local de uma aba
 *    legada faz o banco responder 'consultar', e então vale a consulta abaixo);
 *  - PV com despacho: leitura registrada ANTES do HTTP (B1a) e ConsultarPedido pela chave congelada. Ausência
 *    AFIRMADA → resolver_recibo('ausente_eof') (o banco só dá sem_efeito com todos os despachos concluídos sem
 *    documento); documento achado → a MESMA reconciliação do reenvio (confirmada/divergente/despachada); qualquer
 *    outra coisa → resolver_recibo('inconclusiva'), que não muda o estado;
 *  - OS com despacho: esta edge não fala com o Omie de serviços — não resolve (o vendedor volta o carrinho e reenvia,
 *    que conclui pelo omie-sync, ou confere no Omie).
 *  Nunca IncluirPedido. Erro de RPC/leitura LANÇA (nada mudou). */
export async function resolverReciboAnterior(deps: DepsResolverRecibo, recibo: ReciboEnvio): Promise<ResolucaoRecibo> {
  const fim = (resultado: string, estado: string, detalhe: string | null = null): ResolucaoRecibo =>
    ({ resultado, estado, mensagem: mensagemDoResultado(resultado, estado, detalhe) });
  const doBanco = (r: { resultado?: unknown; estado?: unknown }, detalhe: string | null = null): ResolucaoRecibo => {
    if (typeof r?.resultado !== "string" || typeof r?.estado !== "string") {
      throw new Error(`resolver_recibo não respondeu (${JSON.stringify(r)}) — nada mudou.`);
    }
    return fim(r.resultado, r.estado, detalhe);
  };
  if (recibo.estado !== "aberta" && recibo.estado !== "despachada") return fim("nao_aplica", recibo.estado);
  const versao = Number(recibo.versao);
  const despachos = Number(recibo.despachos);
  if (!Number.isSafeInteger(versao) || !Number.isSafeInteger(despachos) || despachos < 0) {
    throw new Error(`Recibo ${recibo.id} com versão/despachos ilegíveis — nada mudou.`);
  }
  if (despachos === 0) {
    const r = await deps.resolver({ reciboId: recibo.id, versao, despachos, consulta: "nao_consultada" });
    if (r?.resultado !== "consultar" || recibo.account === "afiacao") return doBanco(r);
  }
  if (recibo.account === "afiacao") return fim("os_despachada", recibo.estado);

  const chave = recibo.chave_externa;
  const leituraId = await deps.iniciarLeitura(recibo.id);
  let c: ConsultaPorChave;
  try {
    c = await deps.consultarPorChave(chave);
  } catch (e) {
    c = { tipo: "indeterminado", detalhe: mensagemDeErro(e) ?? "erro sem mensagem" };
  }
  if (c.tipo === "existe") {
    const d = await deps.reconciliar(recibo, { leituraId, consulta: c.consulta });
    if (!d) return fim("inconclusiva", recibo.estado, "a consulta não identificou o pedido");
    return fim("reconciliada", d.estado);
  }
  // A leitura não viu cancelamento: encerra ANTES do resolver (leitura em aberto barra a decisão por 10 min).
  await deps.concluirLeitura(leituraId).catch((err) =>
    deps.log?.(`[recibo-pv] ${chave}: concluir_leitura_recibo(${leituraId}) falhou (${mensagemDeErro(err) ?? "sem mensagem"})`)
  );
  if (c.tipo === "ausente") {
    return doBanco(await deps.resolver({ reciboId: recibo.id, versao, despachos, consulta: "ausente_eof" }));
  }
  return doBanco(await deps.resolver({ reciboId: recibo.id, versao, despachos, consulta: "inconclusiva" }), c.detalhe);
}
