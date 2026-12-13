// Testa o CÓDIGO REAL de edicao-omie.ts no runtime real (Deno).
// Roda com: deno test --no-remote --allow-read=supabase/functions supabase/functions/omie-vendas-sync/edicao-omie_test.ts
import {
  type CabecalhoLido,
  cabecalhoDaEdicao,
  codigoClienteDoPayload,
  freteDaEdicao,
  informacoesAdicionaisDaEdicao,
  lerCabecalhoParaEdicao,
  type VereditoEdicao,
  vereditoClienteEdicao,
  vereditoEtapaEdicao,
  vereditoGemeoEdicao,
  vereditoParcelaEdicao,
  vereditoPedidoLocalEdicao,
  corpoDoErro,
  notasDaEdicao,
  observacaoParaOmie,
  MOTIVO_EDICAO_DIVERGENTE,
  MOTIVO_EDICAO_EM_CURSO,
  recusaDaExclusao,
  CHAVE_EDICAO_DESLIGADA,
  MOTIVO_EDICAO_DESLIGADA,
  recusaDaChaveDeEdicao,
  recusaDaReivindicacao,
  recusaDoDespacho,
  tokenDaEdicao,
  versaoDaEdicao,
  faultDefinitivoOmie,
  faultMudoOmie,
  exigirObjetoOmie,
  planoCfopDaReinclusao,
  desfechoDaLiberacao,
  FaultDefinitivoOmie,
  recusaDaQuantidade,
  assinaturaDosItensLocais,
  assinaturaDosItensVivos,
  vereditoItensVivosEdicao,
  vereditoParcelaReleitura,
  itensIguaisAoRecibo,
  baselineLegivel,
  itensVivosLegiveis,
} from "./edicao-omie.ts";

function igual(veio: unknown, esperado: unknown, ctx: string) {
  const v = JSON.stringify(veio);
  const e = JSON.stringify(esperado);
  if (v !== e) throw new Error(`${ctx}: esperava ${e}, veio ${v}`);
}

/** Recusa com a MARCA do ramo e um trecho do motivo — nunca só "recusou". */
function recusa(v: VereditoEdicao, bloqueio: string, trecho: string, ctx: string) {
  if (v.permitido) throw new Error(`${ctx}: deveria recusar (${bloqueio})`);
  if (v.bloqueio !== bloqueio) throw new Error(`${ctx}: marca ${bloqueio} esperada, veio ${v.bloqueio}`);
  if (!v.motivo.includes(trecho)) throw new Error(`${ctx}: motivo sem "${trecho}": ${v.motivo}`);
}

const OK = { permitido: true };

// ── pedido local ──────────────────────────────────────────────────────────

Deno.test("pedido local: conta desconhecida recusa (antes virava 'oben' por omissão)", () => {
  recusa(vereditoPedidoLocalEdicao({ account: "colacor_sc", hashPayload: null, status: "enviado" }), "conta_desconhecida", "colacor_sc", "conta");
});

Deno.test("pedido local: linha importada (omie_*) recusa na edge, não só no React", () => {
  recusa(vereditoPedidoLocalEdicao({ account: "oben", hashPayload: "omie_oben_123", status: "separacao" }), "origem_omie", "importado do Omie", "origem");
});

Deno.test("pedido local: status bloqueado ou ausente recusa", () => {
  for (const status of ["faturado", "importado", "cancelado", "entregue", null]) {
    recusa(vereditoPedidoLocalEdicao({ account: "colacor", hashPayload: null, status }), "status_pedido", "não pode ser editado", `status ${status}`);
  }
});

Deno.test("pedido local: recibo do app enviado é editável", () => {
  igual(vereditoPedidoLocalEdicao({ account: "oben", hashPayload: null, status: "enviado" }), OK, "enviado");
});

// ── gêmeo importado ───────────────────────────────────────────────────────

Deno.test("gêmeo em separacao: recibo do app é RECUSADO pelo avanço", () => {
  recusa(vereditoGemeoEdicao({ status: "separacao" }), "gemeo_omie", '"separacao"', "separacao");
});

Deno.test("gêmeo faturado ou cancelado: recusa (o caso medido: 19 recibos em prod)", () => {
  recusa(vereditoGemeoEdicao({ status: "faturado" }), "gemeo_omie", "já avançou no Omie", "faturado");
  recusa(vereditoGemeoEdicao({ status: "cancelado" }), "gemeo_omie", "já avançou no Omie", "cancelado");
});

Deno.test("gêmeo com status ausente: recusa (desconhecido não é editável)", () => {
  recusa(vereditoGemeoEdicao({ status: null }), "gemeo_omie", '"desconhecido"', "status null");
});

Deno.test("sem gêmeo: o recibo do app continua editável", () => {
  igual(vereditoGemeoEdicao(null), OK, "sem gemeo");
});

Deno.test("gêmeo importado/enviado: editável (o cliente é provado pelo codigo_cliente vivo)", () => {
  igual(vereditoGemeoEdicao({ status: "importado" }), OK, "importado");
  igual(vereditoGemeoEdicao({ status: "enviado" }), OK, "enviado");
});

// ── cliente vivo × âncora do recibo ───────────────────────────────────────

Deno.test("âncora: codigo_cliente que o app mandou ao criar o PV", () => {
  igual(codigoClienteDoPayload({ cabecalho: { codigo_cliente: 8812345 } }), 8812345, "numero");
  igual(codigoClienteDoPayload({ cabecalho: { codigo_cliente: "8812345" } }), 8812345, "texto");
  igual(codigoClienteDoPayload({ cabecalho: {} }), null, "sem campo");
  igual(codigoClienteDoPayload({ det: [] }), null, "payload de edição antiga, sem cabeçalho");
  igual(codigoClienteDoPayload(null), null, "null");
  igual(codigoClienteDoPayload({ cabecalho: { codigo_cliente: 0 } }), null, "zero não é cliente");
});

Deno.test("PV reaproveitado: cliente vivo ≠ âncora recusa", () => {
  recusa(vereditoClienteEdicao({ codigoClienteAncora: 100, codigoClienteVivo: 200, ancoraIndependente: true }), "cliente_omie", "PV reaproveitado", "reaproveitado");
});

Deno.test("sem âncora ou sem cliente vivo: recusa (não dá para provar de quem é o PV)", () => {
  recusa(vereditoClienteEdicao({ codigoClienteAncora: null, codigoClienteVivo: 200, ancoraIndependente: true }), "cliente_omie", "não há registro do cliente", "sem ancora");
  recusa(vereditoClienteEdicao({ codigoClienteAncora: 100, codigoClienteVivo: null, ancoraIndependente: true }), "cliente_omie", "veio sem o cliente", "sem vivo");
});

Deno.test("prazo: sem escolha e sem parcela viva recusa (não cai no 999); com qualquer uma passa", () => {
  recusa(vereditoParcelaEdicao({ informada: undefined, viva: null }), "leitura_omie_incompleta", "sem a condição de pagamento", "sem ambas");
  recusa(vereditoParcelaEdicao({ informada: "  ", viva: "" }), "leitura_omie_incompleta", "sem a condição de pagamento", "brancos");
  recusa(vereditoParcelaEdicao({ informada: undefined, viva: 28 }), "leitura_omie_incompleta", "sem a condição de pagamento", "viva nao-texto");
  igual(vereditoParcelaEdicao({ informada: undefined, viva: "028" }), OK, "herda a viva");
  igual(vereditoParcelaEdicao({ informada: "042", viva: null }), OK, "escolhida");
});

Deno.test("mesmo cliente: editável", () => {
  igual(vereditoClienteEdicao({ codigoClienteAncora: 100, codigoClienteVivo: 100, ancoraIndependente: true }), OK, "mesmo");
});

Deno.test("PV vinculado por duplicidade (reconciled): âncora não é independente — recusa mesmo com cliente igual", () => {
  recusa(
    vereditoClienteEdicao({ codigoClienteAncora: 100, codigoClienteVivo: 100, ancoraIndependente: false }),
    "cliente_omie", "vinculado a um PV que já existia", "reconciliado",
  );
});

// ── leitura do cabeçalho / etapa viva ─────────────────────────────────────

const FRETE_OMIE = { modalidade: "1", codigo_transportadora: 987, quantidade_volumes: 3, especie_volumes: "CX", valor_frete: 45.5, previsao_entrega: "05/12/2026" };
const LIDO_OK: CabecalhoLido = {
  etapa: "10", dataPrevisao: "01/12/2026", cancelado: "N", faturado: "N", frete: {},
  categoria: "1.01.01", contaCorrente: 8693825504, codVend: null,
};

Deno.test("lê etapa/previsão/frete/marcas/classificação aninhados e no topo (drift de shape)", () => {
  const aninhado = lerCabecalhoParaEdicao({
    pedido_venda_produto: {
      cabecalho: { etapa: "20", data_previsao: "28/11/2026" },
      frete: FRETE_OMIE,
      infoCadastro: { cancelado: "N", faturado: "N" },
      informacoes_adicionais: { codigo_categoria: "1.01.03", codigo_conta_corrente: 123, codVend: 456 },
    },
  });
  igual(aninhado, {
    etapa: "20", dataPrevisao: "28/11/2026", cancelado: "N", faturado: "N", frete: FRETE_OMIE,
    categoria: "1.01.03", contaCorrente: 123, codVend: 456, observacaoViva: null,
  }, "aninhado");
  const topo = lerCabecalhoParaEdicao({ cabecalho: { etapa: 10, data_previsao: "01/12/2026" }, frete: FRETE_OMIE });
  igual(topo, {
    etapa: "10", dataPrevisao: "01/12/2026", cancelado: null, faturado: null, frete: FRETE_OMIE,
    categoria: null, contaCorrente: null, codVend: null, observacaoViva: null,
  }, "topo");
});

Deno.test("etapa 50 viva: recusa com a marca etapa_omie", () => {
  recusa(vereditoEtapaEdicao({ ...LIDO_OK, etapa: "50" }), "etapa_omie", "etapa 50", "etapa 50");
});

Deno.test("cancelado ou faturado no Omie em etapa 10: recusa com a marca etapa_omie", () => {
  recusa(vereditoEtapaEdicao({ ...LIDO_OK, cancelado: "S" }), "etapa_omie", "cancelado", "cancelado");
  recusa(vereditoEtapaEdicao({ ...LIDO_OK, faturado: "S" }), "etapa_omie", "faturado", "faturado");
});

Deno.test("cancelamento ilegível (sem 'N' explícito) em etapa 20: recusa como leitura incompleta", () => {
  recusa(vereditoEtapaEdicao({ ...LIDO_OK, etapa: "20", cancelado: null }), "leitura_omie_incompleta", "situação de cancelamento", "cancelado null");
});

Deno.test("leitura sem etapa, previsão ou frete: recusa com a marca leitura_omie_incompleta", () => {
  recusa(vereditoEtapaEdicao({ ...LIDO_OK, etapa: null }), "leitura_omie_incompleta", "etapa", "sem etapa");
  recusa(vereditoEtapaEdicao({ ...LIDO_OK, dataPrevisao: null }), "leitura_omie_incompleta", "data de previsão", "sem previsao");
  recusa(vereditoEtapaEdicao({ ...LIDO_OK, frete: null }), "leitura_omie_incompleta", "frete", "sem frete");
});

Deno.test("etapas 10 e 20 com leitura completa: editável", () => {
  igual(vereditoEtapaEdicao({ ...LIDO_OK, etapa: "10" }), OK, "etapa 10");
  igual(vereditoEtapaEdicao({ ...LIDO_OK, etapa: "20" }), OK, "etapa 20");
});

// ── o que vai no AlterarPedidoVenda ───────────────────────────────────────

Deno.test("salvar só observação: cabeçalho reenvia etapa e previsão LIDAS, nunca 10/hoje", () => {
  const lido = lerCabecalhoParaEdicao({ cabecalho: { etapa: "20", data_previsao: "28/11/2026" }, frete: FRETE_OMIE });
  igual(
    cabecalhoDaEdicao({ codigoPedido: 555, lido, codigoParcela: "028" }),
    { codigo_pedido: 555, data_previsao: "28/11/2026", etapa: "20", codigo_parcela: "028" },
    "cabecalho",
  );
});

Deno.test("salvar só observação: frete sai IDÊNTICO ao lido (transportadora, volumes, valor, previsão)", () => {
  const lido = lerCabecalhoParaEdicao({ cabecalho: { etapa: "10", data_previsao: "28/11/2026" }, frete: FRETE_OMIE });
  igual(freteDaEdicao({ lido }), FRETE_OMIE, "frete intacto");
  igual(freteDaEdicao({ lido, quantidadeVolumes: 0 }), FRETE_OMIE, "volumes 0 não sobrescreve");
});

Deno.test("volumes mandados pelo caller sobrescrevem só quantidade_volumes", () => {
  const lido = lerCabecalhoParaEdicao({ cabecalho: { etapa: "10", data_previsao: "28/11/2026" }, frete: FRETE_OMIE });
  igual(freteDaEdicao({ lido, quantidadeVolumes: 7 }), { ...FRETE_OMIE, quantidade_volumes: 7 }, "volumes 7");
});

Deno.test("classificação: vai a LIDA; vendedor ausente vai ausente (não restaura o da criação)", () => {
  igual(
    informacoesAdicionaisDaEdicao({ ...LIDO_OK, categoria: "1.01.03", contaCorrente: 77, codVend: 9 }),
    { codigo_categoria: "1.01.03", codigo_conta_corrente: 77, codVend: 9 },
    "lida",
  );
  igual(
    informacoesAdicionaisDaEdicao({ ...LIDO_OK, codVend: null }),
    { codigo_categoria: "1.01.01", codigo_conta_corrente: 8693825504 },
    "sem codVend",
  );
});

Deno.test("leitura sem categoria ou conta corrente: recusa antes de mutar (não cai no default da conta)", () => {
  recusa(vereditoEtapaEdicao({ ...LIDO_OK, categoria: null }), "leitura_omie_incompleta", "categoria", "sem categoria");
  recusa(vereditoEtapaEdicao({ ...LIDO_OK, contaCorrente: null }), "leitura_omie_incompleta", "conta corrente", "sem cc");
  let msg = "";
  try { informacoesAdicionaisDaEdicao({ ...LIDO_OK, categoria: null }); } catch (e) { msg = (e as Error).message; }
  if (!msg.includes("informacoesAdicionaisDaEdicao: leitura sem categoria")) throw new Error(`não lançou o ramo certo: ${msg}`);
});

Deno.test("cabecalho/frete sem leitura aprovada: lança com a marca do ramo", () => {
  const vazio: CabecalhoLido = { ...LIDO_OK, etapa: null, dataPrevisao: null, frete: null };
  let msg = "";
  try { cabecalhoDaEdicao({ codigoPedido: 1, lido: vazio, codigoParcela: "000" }); } catch (e) { msg = (e as Error).message; }
  if (!msg.includes("cabecalhoDaEdicao: leitura sem etapa")) throw new Error(`cabecalho não lançou o ramo certo: ${msg}`);
  msg = "";
  try { freteDaEdicao({ lido: vazio }); } catch (e) { msg = (e as Error).message; }
  if (!msg.includes("freteDaEdicao: leitura sem frete")) throw new Error(`frete não lançou o ramo certo: ${msg}`);
});

// ── leva 1 da revisão /sales: #6 exclusão, #7 versão, #17 observação, #30 corpo do erro ──

Deno.test("pedido excluído do app: recusa antes de qualquer leitura do Omie (#6)", () => {
  recusa(
    vereditoPedidoLocalEdicao({ account: "oben", hashPayload: null, status: "enviado", excluido: true }),
    "pedido_excluido", "excluído", "excluído",
  );
  igual(vereditoPedidoLocalEdicao({ account: "oben", hashPayload: null, status: "enviado", excluido: false }), { permitido: true }, "vivo");
});

Deno.test("versão da edição: a da TELA, ausente recusa, ilegível recusa (#7)", () => {
  igual(versaoDaEdicao({ presente: true, informada: "2026-10-05T12:00:00.1+00:00" }), { ok: true, valor: "2026-10-05T12:00:00.1+00:00" }, "vista");
  igual(versaoDaEdicao({ presente: true, informada: null }), { ok: true, valor: null }, "null explícito");
  const ausente = versaoDaEdicao({ presente: false, informada: undefined });
  if (ausente.ok || !ausente.motivo.includes("Atualize o app")) throw new Error("versão ausente não recusou com a instrução");
  for (const ruim of [123, "", "  ", {}, true]) {
    const v = versaoDaEdicao({ presente: true, informada: ruim });
    if (v.ok || !v.motivo.includes("versão do pedido enviada pela tela")) throw new Error(`aceitou versão ${JSON.stringify(ruim)}`);
  }
});

Deno.test("observação: vazio limpa, ausente mantém (#17)", () => {
  igual(notasDaEdicao({ presente: true, informada: "", atuais: "antiga" }), null, "vazio limpa");
  igual(notasDaEdicao({ presente: true, informada: "   ", atuais: "antiga" }), null, "só espaço limpa");
  igual(notasDaEdicao({ presente: true, informada: "nova", atuais: "antiga" }), "nova", "texto novo");
  igual(notasDaEdicao({ presente: false, informada: undefined, atuais: "antiga" }), "antiga", "ausente mantém");
  igual(notasDaEdicao({ presente: true, informada: 5, atuais: "antiga" }), "antiga", "tipo errado mantém");
});

Deno.test("corpo do 500: precisa_recarregar só depois da reserva (#30)", () => {
  igual(corpoDoErro({ mensagem: "m", edicao: "depois" }), { error: "m", precisa_recarregar: true }, "após reserva");
  igual(corpoDoErro({ mensagem: "m", edicao: "antes" }), { error: "m", precisa_recarregar: false }, "antes: false explícito");
  igual(corpoDoErro({ mensagem: "m", edicao: "fora" }), { error: "m" }, "outra action: sem a chave");
});

Deno.test("obs_venda ao Omie: limpar volta o padrão, omitir preserva a viva (#17)", () => {
  const base = { padraoDaConta: "PADRAO", viva: "viva do PV", notaLocal: null };
  igual(observacaoParaOmie({ ...base, presente: true, informada: "nova" }), "nova", "texto");
  igual(observacaoParaOmie({ ...base, presente: true, informada: "" }), "PADRAO", "vazio → padrão");
  igual(observacaoParaOmie({ ...base, presente: true, informada: "   " }), "PADRAO", "espaços → padrão, nunca espaços");
  igual(observacaoParaOmie({ ...base, presente: false, informada: undefined }), "viva do PV", "omitida → viva");
  igual(observacaoParaOmie({ ...base, viva: null, presente: false, informada: undefined }), "PADRAO", "omitida sem viva nem local → padrão");
  igual(observacaoParaOmie({ ...base, viva: null, notaLocal: "sinal R$ 500", presente: false, informada: undefined }), "sinal R$ 500", "leitura sem obs → a nota local, nunca o padrão");
  igual(observacaoParaOmie({ ...base, viva: "viva", notaLocal: "local", presente: false, informada: undefined }), "viva", "viva vence a local");
  igual(lerCabecalhoParaEdicao({ pedido_venda_produto: { observacoes: { obs_venda: "x" } } }).observacaoViva, "x", "lê a viva");
  igual(lerCabecalhoParaEdicao({ pedido_venda_produto: { observacoes: { obs_venda: "  " } } }).observacaoViva, null, "viva em branco = ausente");
});

// ── Posse durável (leva 1 PR 2) ──
const UUID_TELA = "0F8FAD5B-D9CB-469F-A165-70867728950E";

Deno.test("tokenDaEdicao: tela manda UUID → usa o dela, minúsculo", () => {
  igual(tokenDaEdicao({ presente: true, informado: UUID_TELA, gerar: () => "x" }),
    { ok: true, valor: UUID_TELA.toLowerCase(), daTela: true }, "uuid da tela");
});

Deno.test("tokenDaEdicao: tela antiga (sem chave) → a edge gera", () => {
  igual(tokenDaEdicao({ presente: false, informado: undefined, gerar: () => "gerado" }),
    { ok: true, valor: "gerado", daTela: false }, "sem chave");
});

Deno.test("tokenDaEdicao: malformado RECUSA (não troca por um gerado)", () => {
  for (const ruim of ["", "abc", 42, "0f8fad5b-d9cb-469f-a165-70867728950", { a: 1 }]) {
    const t = tokenDaEdicao({ presente: true, informado: ruim, gerar: () => "gerado" });
    if (t.ok) throw new Error(`token ${JSON.stringify(ruim)}: deveria recusar`);
    if (!t.motivo.includes("identificador do salvamento")) throw new Error(`motivo errado: ${t.motivo}`);
  }
});

Deno.test("recusaDaReivindicacao: cada desfecho com a MARCA do ramo", () => {
  igual(recusaDaReivindicacao("reivindicado"), null, "reivindicado segue");
  for (const d of ["pedido_alterado", "excluido", "ausente", "sem_pv", "token_encerrado"]) {
    igual(recusaDaReivindicacao(d)?.bloqueio, "edicao_concorrente", d);
  }
  igual(recusaDaReivindicacao("em_edicao"), { bloqueio: "edicao_em_curso", motivo: MOTIVO_EDICAO_EM_CURSO }, "em_edicao");
  igual(recusaDaReivindicacao("divergente"), { bloqueio: "edicao_divergente", motivo: MOTIVO_EDICAO_DIVERGENTE }, "divergente");
});

Deno.test("recusaDaReivindicacao: resposta desconhecida LANÇA (nunca segue por omissão)", () => {
  for (const d of [null, undefined, "REIVINDICADO", true, { desfecho: "reivindicado" }]) {
    let msg = "";
    try { recusaDaReivindicacao(d); } catch (e) { msg = e instanceof Error ? e.message : String(e); }
    if (!msg.includes("resposta inesperada ao reservar")) throw new Error(`${JSON.stringify(d)}: deveria lançar a marca do ramo, veio [${msg}]`);
  }
});

Deno.test("recusaDoDespacho: só 'despachado' segue; recusas conhecidas; desconhecida LANÇA", () => {
  igual(recusaDoDespacho("despachado"), null, "despachado");
  for (const d of ["pedido_alterado", "gemeo_alterado", "excluido", "ausente", "perdeu_posse"]) {
    igual(recusaDoDespacho(d)?.bloqueio, "edicao_concorrente", d);
  }
  let msg = "";
  try { recusaDoDespacho("reivindicado"); } catch (e) { msg = e instanceof Error ? e.message : String(e); }
  if (!msg.includes("resposta inesperada ao confirmar a reserva")) throw new Error(`deveria lançar, veio [${msg}]`);
});

Deno.test("recusaDaExclusao: excluido/ausente seguem; edição em curso e identidade trocada recusam", () => {
  igual(recusaDaExclusao("excluido"), null, "excluido");
  igual(recusaDaExclusao("ausente"), null, "ausente");
  const casos: Array<[string, string]> = [
    ["edicao_em_curso", "edição em curso"],
    ["envio_em_curso", "sendo enviado ao Omie"],
    ["nao_e_orcamento", "não é mais um orçamento"],
    ["pedido_alterado", "mudou (conta ou PV)"],
    ["gemeo_alterado", "o cancelamento não vale mais"],
    ["xyz", "resposta inesperada"],
  ];
  for (const [d, trecho] of casos) {
    const m = recusaDaExclusao(d);
    if (!m || !m.includes(trecho)) throw new Error(`${d}: esperava [${trecho}], veio [${m}]`);
  }
});

// ── Leva 7 ─────────────────────────────────────────────────────────────────────────────────────────────

Deno.test("P2-5: quantidade 0, negativa, NaN, texto ou ausente RECUSA antes de reservar; positiva passa", () => {
  igual(recusaDaQuantidade([{ quantidade: 1 }, { quantidade: 0.5 }]), null, "positivas");
  for (const q of [0, -1, Number.NaN, Number.POSITIVE_INFINITY, "2", null, undefined]) {
    const m = recusaDaQuantidade([{ quantidade: 1 }, { quantidade: q, descricao: "Verniz" }]);
    if (m === null) throw new Error(`quantidade ${String(q)} deveria recusar`);
    if (!m.includes("item 2 (Verniz)") || !m.includes("Nada foi alterado no Omie")) throw new Error(`mensagem sem item/estado: ${m}`);
  }
});

Deno.test("P1-3: SKU existente leva o CFOP DELE; SKU novo, o CFOP único do PV; misto/ambíguo RECUSA", () => {
  const det = (pares: Array<[number, string | undefined]>) => pares.map(([sku, cfop]) => ({ produto: { codigo_produto: sku, cfop } }));
  // PV homogêneo: item novo herda o do PV
  igual(planoCfopDaReinclusao({ skuNovoHerdaCfopDoPv: true, det: det([[11, "6102"], [12, "6102"]]), itens: [{ omie_codigo_produto: 12 }, { omie_codigo_produto: 99 }] }),
    { ok: true, cfops: ["6102", "6102"] }, "homogêneo");
  // PV misto: o SKU existente leva o DELE (nada de homogeneizar)
  igual(planoCfopDaReinclusao({ skuNovoHerdaCfopDoPv: true, det: det([[11, "5405"], [12, "5102"]]), itens: [{ omie_codigo_produto: 11 }, { omie_codigo_produto: 12 }] }),
    { ok: true, cfops: ["5405", "5102"] }, "misto, só existentes");
  // CFOP via `imposto`
  igual(planoCfopDaReinclusao({ skuNovoHerdaCfopDoPv: true, det: [{ produto: { codigo_produto: 14 }, imposto: { cfop: "5101" } }], itens: [{ omie_codigo_produto: 14 }] }),
    { ok: true, cfops: ["5101"] }, "imposto.cfop");
  const recusa = (r: ReturnType<typeof planoCfopDaReinclusao>, trecho: string, diagnostico: string, ctx: string) => {
    if (r.ok) throw new Error(`${ctx}: deveria recusar`);
    if (!r.motivo.includes(trecho) || !r.motivo.includes("Nada foi alterado no Omie")) throw new Error(`${ctx}: motivo ${r.motivo}`);
    if (r.diagnostico !== diagnostico) throw new Error(`${ctx}: diagnostico ${r.diagnostico}, esperado ${diagnostico}`);
  };
  recusa(planoCfopDaReinclusao({ skuNovoHerdaCfopDoPv: true, det: det([[11, "5405"], [12, "5102"]]), itens: [{ omie_codigo_produto: 99, descricao: "Verniz" }] }),
    "item 1 (Verniz) é novo", "pv_misto", "novo em PV misto");
  recusa(planoCfopDaReinclusao({ skuNovoHerdaCfopDoPv: true, det: det([[13, "5102"], [13, "6102"]]), itens: [{ omie_codigo_produto: 13 }] }), "CFOPs diferentes", "sku_ambiguo", "SKU ambíguo");
  recusa(planoCfopDaReinclusao({ skuNovoHerdaCfopDoPv: true, det: det([[15, "5102"], [15, undefined]]), itens: [{ omie_codigo_produto: 15 }] }), "CFOPs diferentes", "sku_ambiguo", "um com, outro sem");
  // N4: o Omie não trouxe CFOP em NENHUM item → motivo e diagnóstico próprios, para SKU novo E existente
  recusa(planoCfopDaReinclusao({ skuNovoHerdaCfopDoPv: true, det: det([[11, undefined], [12, ""]]), itens: [{ omie_codigo_produto: 99 }] }),
    "o Omie não informou o CFOP", "pv_sem_cfop", "novo em PV sem CFOP");
  recusa(planoCfopDaReinclusao({ skuNovoHerdaCfopDoPv: true, det: det([[11, undefined], [12, " "]]), itens: [{ omie_codigo_produto: 11, descricao: "Seladora" }] }),
    "(item 1 (Seladora))", "pv_sem_cfop", "existente em PV sem CFOP");
  // N5 (2026-12-04): sem herança (Colacor, CFOP por produto), SKU novo RECUSA mesmo em PV homogêneo...
  recusa(planoCfopDaReinclusao({ skuNovoHerdaCfopDoPv: false, det: det([[11, "5102"], [12, "5102"]]), itens: [{ omie_codigo_produto: 11 }, { omie_codigo_produto: 99, descricao: "Catalisador" }] }),
    "item 2 (Catalisador) é novo", "sku_novo_cfop_por_produto", "novo sem herança, PV homogêneo");
  recusa(planoCfopDaReinclusao({ skuNovoHerdaCfopDoPv: false, det: det([[11, "5405"], [12, "5102"]]), itens: [{ omie_codigo_produto: 99 }] }),
    "depende do produto", "sku_novo_cfop_por_produto", "novo sem herança, PV misto");
  // ...e o PV sem CFOP nenhum continua com o diagnóstico próprio (N4 vem antes do N5)
  recusa(planoCfopDaReinclusao({ skuNovoHerdaCfopDoPv: false, det: det([[11, undefined]]), itens: [{ omie_codigo_produto: 99 }] }),
    "o Omie não informou o CFOP", "pv_sem_cfop", "novo sem herança, PV sem CFOP");
  // SKUs que JÁ estavam no PV seguem com o CFOP deles, com ou sem herança (o PV misto real da Colacor edita)
  igual(planoCfopDaReinclusao({ skuNovoHerdaCfopDoPv: false, det: det([[11, "5.101"], [12, "5.405"]]), itens: [{ omie_codigo_produto: 12 }, { omie_codigo_produto: 11 }] }),
    { ok: true, cfops: ["5.405", "5.101"] }, "existentes sem herança");
});

Deno.test("P2-4: só fault de CLIENTE sem tentativa ambígua antes é definitivo (allowlist)", () => {
  igual(faultDefinitivoOmie({ faultcode: "SOAP-ENV:Client-103", envioAnteriorAmbiguo: false }), true, "client");
  igual(faultDefinitivoOmie({ faultcode: "SOAP-ENV:Client-103", envioAnteriorAmbiguo: true }), false, "client após ambíguo");
  for (const fc of ["SOAP-ENV:Server", "SOAP-ENV:Server-500", "Internal Server Error", "", null, undefined, 5113, "SOAP-ENV:Client"]) {
    igual(faultDefinitivoOmie({ faultcode: fc, envioAnteriorAmbiguo: false }), false, `não definitivo: ${String(fc)}`);
  }
});

Deno.test("P2-4: FaultDefinitivoOmie é Error com a mesma mensagem (os chamadores antigos leem .message)", () => {
  const e = new FaultDefinitivoOmie("Erro Omie Vendas (oben): campo X inválido");
  if (!(e instanceof Error) || !(e instanceof FaultDefinitivoOmie)) throw new Error("hierarquia");
  igual([e.message, e.name], ["Erro Omie Vendas (oben): campo X inválido", "FaultDefinitivoOmie"], "mensagem");
});

Deno.test("P1-1: desfecho da liberação — só as duas formas conhecidas; o resto LANÇA", () => {
  igual(desfechoDaLiberacao({ resultado: "resolvida", sales_order_id: "x" }), "resolvida", "resolvida");
  igual(desfechoDaLiberacao({ resultado: "nada_a_resolver" }), "nada_a_resolver", "nada");
  for (const r of [null, "resolvida", { resultado: "liberada" }, {}]) {
    let lancou = "";
    try { desfechoDaLiberacao(r); } catch (e) { lancou = (e as Error).message; }
    if (!lancou.includes("resposta inesperada ao gravar o recibo")) throw new Error(`deveria lançar a marca para ${JSON.stringify(r)}: ${lancou}`);
  }
});

// ── Leva 11 (revisão final Codex, P1): itens VIVOS do PV × baseline local, antes da 1ª mutação ──────────────
const baselineR100 = [{ omie_codigo_produto: 111, quantidade: 2, valor_unitario: 50 }];
const vivoDe = (sku: number, q: number, p: number) => ({ ide: { codigo_item: 9 }, produto: { codigo_produto: sku, quantidade: q, valor_unitario: p } });

Deno.test("itens vivos: iguais ao baseline local → permitido (editar só a observação segue)", () => {
  igual(vereditoItensVivosEdicao({ baseline: baselineR100, vivos: [vivoDe(111, 2, 50)] }), { permitido: true }, "igual");
});

Deno.test("itens vivos: preço corrigido no Omie (R$ 100 → R$ 120) recusa ANTES de mutar — não desfaz a correção", () => {
  recusa(vereditoItensVivosEdicao({ baseline: baselineR100, vivos: [vivoDe(111, 2, 60)] }), "pv_mudou_no_omie", "mudou no Omie", "preço");
});

Deno.test("itens vivos: quantidade, SKU a mais ou a menos no Omie recusam", () => {
  recusa(vereditoItensVivosEdicao({ baseline: baselineR100, vivos: [vivoDe(111, 3, 50)] }), "pv_mudou_no_omie", "mudou no Omie", "qtd");
  recusa(vereditoItensVivosEdicao({ baseline: baselineR100, vivos: [vivoDe(111, 2, 50), vivoDe(222, 1, 5)] }), "pv_mudou_no_omie", "mudou no Omie", "sku a mais");
  recusa(vereditoItensVivosEdicao({ baseline: [...baselineR100, { omie_codigo_produto: 222, quantidade: 1, valor_unitario: 5 }], vivos: [vivoDe(111, 2, 50)] }), "pv_mudou_no_omie", "mudou no Omie", "sku a menos");
});

Deno.test("itens vivos: baseline ilegível (não-array, vazio, item sem preço/SKU) recusa — ausente não é 'igual'", () => {
  for (const [ctx, b] of [["null", null], ["objeto", {}], ["vazio", []], ["sem preço", [{ omie_codigo_produto: 111, quantidade: 2 }]], ["sem sku", [{ quantidade: 2, valor_unitario: 50 }]], ["qtd texto", [{ omie_codigo_produto: 111, quantidade: "x", valor_unitario: 50 }]]] as const) {
    recusa(vereditoItensVivosEdicao({ baseline: b, vivos: [vivoDe(111, 2, 50)] }), "pv_mudou_no_omie", "não consegui ler", ctx);
  }
});

Deno.test("itens vivos: ordem não importa; preço com mais casas compara na 4ª casa (a mesma régua da conferência final)", () => {
  const base = [{ omie_codigo_produto: 2, quantidade: 1, valor_unitario: 1.23456 }, { omie_codigo_produto: 1, quantidade: 1, valor_unitario: 10 }];
  igual(vereditoItensVivosEdicao({ baseline: base, vivos: [vivoDe(1, 1, 10), vivoDe(2, 1, 1.2346)] }), { permitido: true }, "4 casas");
  igual(assinaturaDosItensLocais(base), assinaturaDosItensVivos([vivoDe(1, 1, 10), vivoDe(2, 1, 1.2346)]), "mesma régua");
});

Deno.test("itens vivos: leitura viva ilegível recusa — booleano, null, vazio não viram 1/0 (Codex, desenho leva 11)", () => {
  const vivoCru = (produto: Record<string, unknown>) => ({ ide: { codigo_item: 9 }, produto });
  const casos: Array<[string, Record<string, unknown>]> = [
    ["qtd true", { codigo_produto: 111, quantidade: true, valor_unitario: 50 }],
    ["preço null", { codigo_produto: 111, quantidade: 2, valor_unitario: null }],
    ["preço vazio", { codigo_produto: 111, quantidade: 2, valor_unitario: "" }],
    ["sku ausente", { quantidade: 2, valor_unitario: 50 }],
  ];
  for (const [ctx, prod] of casos) {
    recusa(vereditoItensVivosEdicao({ baseline: baselineR100, vivos: [vivoCru(prod) as never] }), "pv_mudou_no_omie", "legível", ctx);
  }
  recusa(vereditoItensVivosEdicao({ baseline: [{ omie_codigo_produto: 111, quantidade: 1, valor_unitario: 0 }], vivos: [vivoCru({ codigo_produto: 111, quantidade: 1, valor_unitario: null }) as never] }), "pv_mudou_no_omie", "legível", "preço 0 × null");
  recusa(vereditoItensVivosEdicao({ baseline: baselineR100, vivos: [] }), "pv_mudou_no_omie", "legível", "sem itens vivos");
  // SKU repetido: a multiplicidade conta
  const dois = [{ omie_codigo_produto: 1, quantidade: 1, valor_unitario: 5 }, { omie_codigo_produto: 1, quantidade: 1, valor_unitario: 5 }];
  recusa(vereditoItensVivosEdicao({ baseline: dois, vivos: [vivoDe(1, 1, 5)] }), "pv_mudou_no_omie", "mudou no Omie", "sku repetido faltando");
  igual(vereditoItensVivosEdicao({ baseline: dois, vivos: [vivoDe(1, 1, 5), vivoDe(1, 1, 5)] }), { permitido: true }, "sku repetido inteiro");
});

Deno.test("itensIguaisAoRecibo: só cabeçalho quando SKU/qtd/preço/cor são os do recibo; cor trocada ou ilegível reinclui", () => {
  const recibo = [{ omie_codigo_produto: 1, quantidade: 2, valor_unitario: 5, tint_cor_id: "c1", tint_nome_cor: "Azul" }, { omie_codigo_produto: 2, quantidade: 1, valor_unitario: 3 }];
  igual(itensIguaisAoRecibo({ tela: [recibo[1], recibo[0]], recibo }), true, "mesma lista em outra ordem");
  igual(itensIguaisAoRecibo({ tela: [recibo[0], { ...recibo[1], valor_unitario: 4 }], recibo }), false, "preço mudou");
  igual(itensIguaisAoRecibo({ tela: [{ ...recibo[0], tint_nome_cor: "Verde" }, recibo[1]], recibo }), false, "cor mudou");
  igual(itensIguaisAoRecibo({ tela: [recibo[0]], recibo }), false, "item removido");
  igual(itensIguaisAoRecibo({ tela: recibo, recibo: null }), false, "recibo ilegível");
  igual(itensIguaisAoRecibo({ tela: [{ ...recibo[0], quantidade: true as never }, recibo[1]], recibo }), false, "tela ilegível");
});

Deno.test("itens vivos: a 4ª casa do preço não esconde centavos da LINHA (Codex, diff leva 11)", () => {
  // 1000 × 1,23456 = 1.234,56 no recibo; 1000 × 1,2346 = 1.234,60 no Omie — mesmo preço a 4 casas, linha diferente.
  recusa(vereditoItensVivosEdicao({ baseline: [{ omie_codigo_produto: 7, quantidade: 1000, valor_unitario: 1.23456 }], vivos: [vivoDe(7, 1000, 1.2346)] }),
    "pv_mudou_no_omie", "mudou no Omie", "linha difere em centavos");
  igual(itensIguaisAoRecibo({ tela: [{ omie_codigo_produto: 7, quantidade: 1000, valor_unitario: 1.23456 }], recibo: [{ omie_codigo_produto: 7, quantidade: 1000, valor_unitario: 1.2346 }] }),
    false, "só-cabeçalho também olha a linha");
});

Deno.test("itensIguaisAoRecibo: tela SEM cor (item sem tint_cor_id) não é troca de cor (Codex, diff leva 11)", () => {
  const recibo = [{ omie_codigo_produto: 1, quantidade: 2, valor_unitario: 5, tint_nome_cor: "Azul" }];
  igual(itensIguaisAoRecibo({ tela: [{ omie_codigo_produto: 1, quantidade: 2, valor_unitario: 5 }], recibo }), true, "tela omite a cor");
  igual(itensIguaisAoRecibo({ tela: [{ omie_codigo_produto: 1, quantidade: 2, valor_unitario: 5, tint_nome_cor: "Azul" }], recibo }), true, "mesma cor");
  igual(itensIguaisAoRecibo({ tela: [{ omie_codigo_produto: 1, quantidade: 2, valor_unitario: 5, tint_nome_cor: "Verde" }], recibo }), false, "cor diferente");
  // SKU repetido com cores diferentes: cada item da tela consome um do recibo com a MESMA cor
  const dois = [{ omie_codigo_produto: 1, quantidade: 1, valor_unitario: 5, tint_nome_cor: "Azul" }, { omie_codigo_produto: 1, quantidade: 1, valor_unitario: 5, tint_nome_cor: "Verde" }];
  igual(itensIguaisAoRecibo({ tela: [dois[1], dois[0]], recibo: dois }), true, "repetido, cores casadas");
  igual(itensIguaisAoRecibo({ tela: [dois[0], dois[0]], recibo: dois }), false, "repetido, uma cor some");
});

Deno.test("legibilidade exportada: baseline {} / [null] e leitura com booleano são ilegíveis (Codex, diff leva 11)", () => {
  igual([baselineLegivel({}), baselineLegivel([null]), baselineLegivel([]), baselineLegivel(baselineR100)], [false, false, false, true], "baseline");
  igual(itensVivosLegiveis([{ produto: { codigo_produto: 1, quantidade: true as never, valor_unitario: 5 } }]), false, "qtd true");
  igual(itensVivosLegiveis([vivoDe(1, 1, 5)]), true, "legível");
});

Deno.test("kill switch: chave ausente ou 'false' mantém a edição ligada; 'true' (ou JSON-quoted) desliga", () => {
  igual(CHAVE_EDICAO_DESLIGADA, "edicao_pedido_omie_desligada", "nome da chave");
  igual(recusaDaChaveDeEdicao({ erro: null, valor: null }), null, "ausente");
  igual(recusaDaChaveDeEdicao({ erro: null, valor: "false" }), null, "false");
  igual(recusaDaChaveDeEdicao({ erro: null, valor: " FALSE " }), null, "FALSE com espaço");
  igual(recusaDaChaveDeEdicao({ erro: null, valor: "true" }), MOTIVO_EDICAO_DESLIGADA, "true");
  igual(recusaDaChaveDeEdicao({ erro: null, valor: '"true"' }), MOTIVO_EDICAO_DESLIGADA, "JSON-quoted");
});

Deno.test("kill switch: FAIL-CLOSED — erro de leitura ou valor estranho recusa (decisão do founder, 2026-12-03)", () => {
  const erro = recusaDaChaveDeEdicao({ erro: "connection refused", valor: null });
  igual(erro !== null && erro.startsWith(MOTIVO_EDICAO_DESLIGADA) && erro.includes("connection refused"), true, "erro de leitura");
  for (const valor of ["", "sim", "1", "desligada", 1, true]) {
    const r = recusaDaChaveDeEdicao({ erro: null, valor });
    igual(r !== null && r.startsWith(MOTIVO_EDICAO_DESLIGADA), true, `valor ${JSON.stringify(valor)}`);
  }
});

Deno.test("#4427 releitura: parcela relida DIVERGENTE da enviada falha fechado (ramo parcela_releitura_divergente)", () => {
  const r = vereditoParcelaReleitura({ enviada: "A30", relida: "999" });
  igual(r.confirmada, false, "não confirma");
  if (r.confirmada) throw new Error("ramo errado");
  igual(r.ramo, "parcela_releitura_divergente", "marca do ramo");
  igual(r.motivo.includes("(999)") && r.motivo.includes("(A30)"), true, "motivo nomeia as duas parcelas");
  // Sem normalizar zeros: "001" ≠ "1" é divergência, não igualdade presumida.
  const z = vereditoParcelaReleitura({ enviada: "001", relida: "1" });
  igual(z.confirmada ? "confirmada" : z.ramo, "parcela_releitura_divergente", "001 vs 1");
});

Deno.test("#4427 releitura: parcela ausente/ilegível falha fechado (ramo parcela_releitura_ausente); igual confirma", () => {
  for (const relida of [undefined, null, "", "   ", 30, {}]) {
    const r = vereditoParcelaReleitura({ enviada: "A30", relida });
    igual(r.confirmada ? "confirmada" : r.ramo, "parcela_releitura_ausente", `relida ${JSON.stringify(relida ?? null)}`);
  }
  igual(vereditoParcelaReleitura({ enviada: "A30", relida: "A30" }), { confirmada: true }, "igual");
  igual(vereditoParcelaReleitura({ enviada: " A30", relida: "A30 " }), { confirmada: true }, "igual com espaço");
});

// ── Fatia dos escritores (Codex, follow-ups do #4426) ──────────────────────────────────────────────────────
Deno.test("assinatura: preço que só difere na 6ª casa mas muda o centavo da linha NÃO assina igual (Codex P1)", () => {
  // 1,0229 × 1,080262 = R$ 1,10 e 1,0229 × 1,080263 = R$ 1,11: na 4ª casa os dois são 1.0803.
  const tela = assinaturaDosItensLocais([{ omie_codigo_produto: 1, quantidade: 1.0229, valor_unitario: 1.080262 }]);
  const relida = assinaturaDosItensVivos([{ produto: { codigo_produto: 1, quantidade: 1.0229, valor_unitario: 1.080263 } }]);
  if (tela === relida) throw new Error(`assinaram igual: ${tela}`);
  const mesma = assinaturaDosItensVivos([{ produto: { codigo_produto: 1, quantidade: 1.0229, valor_unitario: 1.080262 } }]);
  igual(mesma, tela, "a mesma linha assina igual");
});

Deno.test("itens vivos: linhas que ninguém sabe valorar (NaN) não casam entre si (Codex P2)", () => {
  recusa(
    vereditoItensVivosEdicao({
      baseline: [{ omie_codigo_produto: 111, quantidade: 1e12, valor_unitario: 100.00001 }],
      vivos: [vivoDe(111, 1e12, 100.00002)],
    }),
    "pv_mudou_no_omie", "mudou no Omie", "NaN = NaN",
  );
});

Deno.test("faultMudoOmie: faultcode sem faultstring é fault mudo; com texto ou sem código não é", () => {
  igual(faultMudoOmie({ faultcode: "SOAP-ENV:Server" }), "SOAP-ENV:Server", "mudo");
  igual(faultMudoOmie({ faultcode: " SOAP-ENV:Client-6 ", faultstring: "" }), "SOAP-ENV:Client-6", "faultstring vazia");
  // com texto o ramo é o textual do wrapper (EOF/transitório/definitivo), não este
  igual(faultMudoOmie({ faultcode: "SOAP-ENV:Client-5113", faultstring: "Não existem registros para a página [2]" }), null, "com texto");
  igual(faultMudoOmie({ faultcode: "x", faultstring: "   " }), null, "texto em branco segue o ramo textual (lança lá)");
  for (const r of [{}, { faultcode: "" }, { faultcode: null }, { faultcode: "  " }, { pedido_venda_produto: [] }]) {
    igual(faultMudoOmie(r as never), null, `não é fault mudo: ${JSON.stringify(r)}`);
  }
});

Deno.test("exigirObjetoOmie: só objeto JSON passa", () => {
  for (const r of [null, undefined, 0, "x", [], [{}]]) {
    let lancou = "";
    try { exigirObjetoOmie(r, "oben"); } catch (e) { lancou = (e as Error).message; }
    igual(lancou.includes("resposta sem objeto JSON"), true, `lança: ${JSON.stringify(r)}`);
  }
  for (const r of [{}, { faultstring: "x" }, { pedido_venda_produto: [] }]) exigirObjetoOmie(r, "oben"); // controle: não lança
});

// Guarda de FORMA do wrapper (cada asserção falsificada isoladamente em 2026-12-13):
Deno.test("callOmieVendasApi: corpo não-objeto lança, fault mudo lança fora dos classificadores textuais", async () => {
  const src = await Deno.readTextFile(new URL("./index.ts", import.meta.url));
  const ini = src.indexOf("async function callOmieVendasApi(");
  igual(ini > 0, true, "achou o wrapper");
  const corpo = src.slice(ini, src.indexOf("\n}\n", ini));
  const iCorpo = corpo.indexOf("exigirObjetoOmie(result, account);");
  igual(iCorpo > 0, true, "corpo não-objeto lança");
  igual(iCorpo < corpo.indexOf("if (result.faultstring) {"), true, "checado antes de ler result.faultstring");
  const iMudo = corpo.indexOf("faultMudoOmie(result)");
  igual(iMudo > 0, true, "wrapper consulta o fault mudo");
  // o mudo é decidido DEPOIS do ramo textual e ANTES de qualquer `return result` — nunca entra nos includes()
  igual(iMudo > corpo.indexOf("if (result.faultstring) {"), true, "mudo fora do ramo textual");
  igual(iMudo < corpo.indexOf("return result;"), true, "mudo antes do retorno do resultado");
  const fimMudo = corpo.indexOf("codigo_status", iMudo);
  igual(fimMudo > iMudo, true, "bloco do mudo delimitado");
  const blocoMudo = corpo.slice(iMudo, fimMudo);
  igual(/FaultDefinitivoOmie|faultDefinitivoOmie|includes\(|return null/.test(blocoMudo), false, "mudo nunca é definitivo, EOF nem null");
  igual(/throw erroEscritaAmbigua\(/.test(blocoMudo) && /throw new Error\(/.test(blocoMudo), true, "escrita indeterminada, leitura lança");
});
