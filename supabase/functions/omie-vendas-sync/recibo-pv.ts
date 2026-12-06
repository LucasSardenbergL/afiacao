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
import { decidirVeredito, lerPedidoOmie, type ReciboEnvio, type Veredito } from "../_shared/recibo-conta.ts";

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
  write_back?: { ajuste_falhou?: unknown } | null;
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

/** Exclusão sem PID local que ACHOU o PV pela chave (B1a, P0-4): cancelado comprovado → grava o fato e segue para o
 *  DELETE (o PV cancelado não é venda; vincular gravaria 'enviado'); marca 'N' explícita → vincula e recusa (como
 *  antes); qualquer outra coisa (ausente/ilegível) → recusa sem vincular. */
export function decisaoExclusaoPvExistente(consulta: unknown): "cancelado" | "vincular" | "ilegivel" {
  if (provaDeCancelamento(consulta)) return "cancelado";
  const r = (consulta ?? {}) as Record<string, unknown>;
  const pv = (r.pedido_venda_produto ?? r) as { infoCadastro?: { cancelado?: unknown } };
  return pv?.infoCadastro?.cancelado === "N" ? "vincular" : "ilegivel";
}

/** Encerra a leitura registrada conforme o que ela VIU: cancelamento comprovado do documento identificado → grava o
 *  fato (e a leitura fecha como 'cancelado'); qualquer outra coisa → 'sem_cancelamento'. Falha ao gravar nunca some
 *  (log) e nunca libera: a leitura segue em aberto e barra a confirmação das outras abas por 10 minutos. */
async function encerrarLeitura(
  deps: DepsReciboPv,
  a: { leituraId: string; chave: string; consulta: unknown; pidIdentificado: number | null; origem: string },
): Promise<void> {
  const prova = a.pidIdentificado !== null ? deps.cancelamentoComprovado(a.consulta) : null;
  if (prova && a.pidIdentificado !== null) {
    await deps.registrarCancelamento({ chave: a.chave, erpId: a.pidIdentificado, prova: { ...prova, origem: a.origem }, leituraId: a.leituraId })
      .catch((err) =>
        deps.log?.(`[recibo-pv] ${a.chave}: cancelamento do PV ${a.pidIdentificado} VISTO e NÃO gravado (${mensagemDeErro(err) ?? "sem mensagem"}) — a leitura ${a.leituraId} segue em aberto e barra outras confirmações por 10 min`)
      );
    return;
  }
  await deps.concluirLeitura(a.leituraId).catch((err) =>
    deps.log?.(`[recibo-pv] ${a.chave}: concluir_leitura_recibo(${a.leituraId}) falhou (${mensagemDeErro(err) ?? "sem mensagem"}) — barra outras confirmações por até 10 min`)
  );
}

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
      // Sem prova de criação: o despacho fecha como transporte (o resolver só libera conteúdo com EOF + CAS).
      await deps.concluirDespacho(despacho, "erro_transporte").catch((err) =>
        deps.log?.(`[recibo-pv] concluir_despacho falhou: ${mensagemDeErro(err) ?? "sem mensagem"}`)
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
    encerrarLeitura(deps, { leituraId, chave, consulta, pidIdentificado, origem: `recibo:${desfecho}` });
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
  const leitura = consultaConfere ? lerPedidoOmie(consulta) : { linhas: null, valorCentavos: null, motivo: erroConsulta ?? "consulta não comprovou o PV" };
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
    p_valor_observado: leitura.linhas !== null && leitura.valorCentavos !== null
      ? (leitura.valorCentavos / 100).toFixed(2)
      : null,
    p_linhas_erp: leitura.valorCentavos !== null ? leitura.linhas : null,
    p_prova: {
      chave_ecoada: c.codigo_pedido_integracao ?? null,
      cliente: c.codigo_cliente ?? null,
      leitura: leitura.motivo ?? "ok",
      veredito_local: veredito,
      numero_fonte: numeroFonte,
      leitura_id: leituraId,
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
    aviso_estoque: conf.write_back?.ajuste_falhou
      ? `PV ${pid} vinculado, mas a reserva de estoque não foi ajustada ao que o Omie tem (${String(conf.write_back.ajuste_falhou)}) — confira o estoque reservado.`
      : null,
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
export async function reconciliarPvPorRecibo(deps: DepsReciboPv, recibo: ReciboEnvio): Promise<DesfechoPv | null> {
  const chave = recibo.chave_externa;
  // Leitura registrada ANTES do HTTP (B1a); sem ela, nada é consultado nem gravado.
  const leituraId = await deps.iniciarLeitura(recibo.id);
  let consulta: unknown;
  try {
    consulta = await deps.consultarPedido(chave);
  } catch (e) {
    await encerrarLeitura(deps, { leituraId, chave, consulta: null, pidIdentificado: null, origem: "recuperacao" });
    deps.log?.(`[recibo-pv] ${chave}: consulta de recuperação falhou (${mensagemDeErro(e) ?? "sem mensagem"}) — segue o envio normal`);
    return null;
  }
  const c = cab(consulta);
  const encerrar = (pidIdentificado: number | null) =>
    encerrarLeitura(deps, { leituraId, chave, consulta, pidIdentificado, origem: "recuperacao" });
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
    await encerrar(c.codigo_pedido);
    throw new Error(`Recuperação: o PV ${c.codigo_pedido} da chave ${chave} está CANCELADO (ou sem marca legível) no Omie — nada vinculado.`);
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
