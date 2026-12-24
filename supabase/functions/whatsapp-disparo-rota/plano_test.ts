import {
  agruparPorCarteira, bloqueiosDeEnvio, classificarRespostaEnvio, dedupeKeyProposta, hhmmDeTime, hhmmSP,
  indexarElegibilidade, itensDoOrcamento, lerComando, motivoInelegivel, reservaParaTudo, telefoneDestino,
  violacaoInvariantes, rotaDoCliente, intercalarCarteiras,
  falhaTiraAVez,
} from "./plano.ts";
import type { CotacaoProposta, LinhaCotada } from "../_shared/wa-proposta-cotacao.ts";

// Roda com: deno test --no-remote supabase/functions/whatsapp-disparo-rota/plano_test.ts (sem dependência remota)
function assertEquals(a: unknown, b: unknown) {
  if (JSON.stringify(a) !== JSON.stringify(b)) throw new Error(`assertEquals: ${JSON.stringify(a)} !== ${JSON.stringify(b)}`);
}
/** Exige que lance COM a marca do ramo (não "lançou qualquer coisa"). */
function assertLancaCom(fn: () => unknown, marca: string) {
  try { fn(); } catch (e) {
    const msg = e instanceof Error ? e.message : String(e);
    if (!msg.includes(marca)) throw new Error(`lançou sem a marca [${marca}]: ${msg}`);
    return;
  }
  throw new Error(`não lançou (esperava [${marca}])`);
}

const linha = (over: Partial<LinhaCotada> = {}): LinhaCotada => ({
  omie_codigo_produto: 1, nome: "LIXA", qtd: 2, preco: 10, fonte: "praticado", estoque: 50, unidade: "UN",
  motivoTrava: null, product_id: "p1", codigo: "L1", descricao: "LIXA 80", ...over,
});
const cotacao = (over: Partial<CotacaoProposta> = {}): CotacaoProposta => ({
  linhas: [linha()], crossSellOk: [], crossSellRemovidos: [], travasGerais: [], travada: false, total: 20, render: "Olá", ...over,
});

Deno.test("dedupe_key é a MESMA do 1-toque (proposta:{cliente}:{rota})", () => {
  assertEquals(dedupeKeyProposta("c1", "2026-12-15"), "proposta:c1:2026-12-15");
});

Deno.test("hhmmSP usa o fuso de SP, não UTC", () => {
  assertEquals(hhmmSP(new Date("2026-12-11T12:05:00Z")), "09:05");
  assertEquals(hhmmSP(new Date("2026-12-11T02:30:00Z")), "23:30");
});

Deno.test("hhmmDeTime: coluna time → HH:MM; ilegível ⇒ null (janela ilegível não abre)", () => {
  assertEquals(hhmmDeTime("07:30:00"), "07:30");
  assertEquals(hhmmDeTime("15:30"), "15:30");
  assertEquals(hhmmDeTime(null), null);
  assertEquals(hhmmDeTime("25:00:00"), null);
});

Deno.test("bloqueios: dormente lista TODOS os motivos; tudo ok ⇒ vazio", () => {
  assertEquals(
    bloqueiosDeEnvio({ modoSimular: true, envioAtivo: false, templateAtivo: false, secretsOk: false, dentroDaJanela: false }),
    ["simulacao_pedida", "chave_desligada", "template_inativo", "sem_secret_d360", "fora_da_janela"],
  );
  assertEquals(bloqueiosDeEnvio({ modoSimular: false, envioAtivo: true, templateAtivo: true, secretsOk: true, dentroDaJanela: true }), []);
});

Deno.test("elegibilidade: precedência opt_out → humano → cadência → compra; limpo ⇒ null", () => {
  const e = { cliente_id: "c", comprou_recente: true, proposta_recente: true, opt_out: true, janela_aberta: true };
  assertEquals(motivoInelegivel(e), "opt_out");
  assertEquals(motivoInelegivel({ ...e, opt_out: false }), "janela_aberta_com_humano");
  assertEquals(motivoInelegivel({ ...e, opt_out: false, janela_aberta: false }), "cadencia_proposta");
  assertEquals(motivoInelegivel({ ...e, opt_out: false, janela_aberta: false, proposta_recente: false }), "comprou_recente");
  assertEquals(motivoInelegivel({ cliente_id: "c", comprou_recente: false, proposta_recente: false, opt_out: false, janela_aberta: false }), null);
});

Deno.test("elegibilidade sem linha para um cliente LANÇA (ausência ≠ elegível)", () => {
  const l = { cliente_id: "a", comprou_recente: false, proposta_recente: false, opt_out: false, janela_aberta: false };
  assertEquals(indexarElegibilidade(["a"], [l]).size, 1);
  assertLancaCom(() => indexarElegibilidade(["a", "b"], [l]), "fail-closed");
});

Deno.test("portão: caps e chave encerram a execução; ja_enviada/fora_do_piloto não", () => {
  for (const r of ["chave_desligada", "template_inativo", "config_ausente", "cap_meta", "cap_dia", "data_divergente"]) assertEquals(reservaParaTudo(r), true);
  for (const r of ["ja_enviada", "ja_reservado", "fora_do_piloto"]) assertEquals(reservaParaTudo(r), false);
});

Deno.test("resposta do envio: 200 ok COM recibo ⇒ enviado com conversationId", () => {
  const d = classificarRespostaEnvio(200, { ok: true, conversationId: "conv1", wa_message_id: "wamid.1" });
  assertEquals([d.decisao, d.conversationId, d.parar], ["enviado", "conv1", false]);
  if (d.decisao !== "enviado") throw new Error("esperado enviado");
  assertEquals([d.waMessageId, d.persistido], ["wamid.1", true]);
});

Deno.test("resposta do envio: 200 ok SEM wa_message_id ⇒ incerto e PARA (sem recibo não é envio)", () => {
  const d = classificarRespostaEnvio(200, { ok: true, conversationId: "conv1" });
  assertEquals([d.decisao, d.motivo, d.parar], ["incerto", "envio_2xx_fora_do_contrato", true]);
});

Deno.test("resposta do envio: persisted:false segue enviado (não reenvia), com a pendência marcada", () => {
  const d = classificarRespostaEnvio(200, { ok: true, conversationId: "c", wa_message_id: "w", persisted: false });
  if (d.decisao !== "enviado") throw new Error("esperado enviado");
  assertEquals(d.persistido, false);
});

Deno.test("telefone de destino: E.164 BR + variantes; ilegível ⇒ null", () => {
  assertEquals(telefoneDestino("(37) 99999-0001"), { e164: "+5537999990001", keys: ["37999990001", "3799990001"] });
  assertEquals(telefoneDestino("+55 37 9999-0001"), { e164: "+553799990001", keys: ["3799990001", "37999990001"] });
  assertEquals(telefoneDestino("1234"), null);
  assertEquals(telefoneDestino(null), null);
});

Deno.test("carteira: agrupa por farmer (ordem estável) e conta quem não tem dono", () => {
  const r = agruparPorCarteira([
    { id: 1, farmer_id: "b" }, { id: 2, farmer_id: null }, { id: 3, farmer_id: "a" }, { id: 4, farmer_id: "b" },
  ]);
  assertEquals(r.grupos.map(([f, g]) => [f, g.map((x) => x.id)]), [["a", [3]], ["b", [1, 4]]]);
  assertEquals(r.semDono, 1);
});

Deno.test("comando: só POST com objeto; simular booleano; ilegível RECUSA (nunca vira lote real)", () => {
  assertEquals(lerComando("POST", {}), { ok: true, simular: false });
  assertEquals(lerComando("POST", { simular: true }), { ok: true, simular: true });
  assertEquals(lerComando("POST", { simular: "true" }).ok, false);
  assertEquals(lerComando("POST", undefined).ok, false);
  assertEquals(lerComando("POST", [1]).ok, false);
  assertEquals(lerComando("GET", {}), { ok: false, erro: "use POST", status: 405 });
  // chave desconhecida (erro de grafia) NUNCA vira lote real; o comando do cron e a sonda passam
  assertEquals(lerComando("POST", { simulacao: true }).ok, false);
  assertEquals(lerComando("POST", { origem: "cron" }), { ok: true, simular: false });
  assertEquals(lerComando("POST", { origem: "cron", simular: true, probe: false }), { ok: true, simular: true });
  assertEquals(lerComando("POST", { origem: 1 }).ok, false);
});

Deno.test("telefone de destino: DDI explícito que não é +55 NÃO vira número BR", () => {
  assertEquals(telefoneDestino("+1 202 555 0100"), null);
  assertEquals(telefoneDestino("001 202 555 0100"), null);
  assertEquals(telefoneDestino("+55 (37) 99999-0001")?.e164, "+5537999990001");
});

Deno.test("telefone de destino: MESMA chave da tabela única de consentimento (r6)", () => {
  // 0055 é discagem internacional para o Brasil: a chave nacional, igual ao helper da edge e ao banco
  assertEquals(telefoneDestino("0055 37 99999-0001"), { e164: "+5537999990001", keys: ["37999990001", "3799990001"] });
  // +55 sem DDD não vira DDD 99; texto em volta (ramal) é ilegível; espaço/tab nas pontas não muda nada
  assertEquals(telefoneDestino("+55 99999-0001"), null);
  assertEquals(telefoneDestino("(37) 9999-0001 ramal 2"), null);
  assertEquals(telefoneDestino("\t(37) 99999-0001\n")?.e164, "+5537999990001");
});

Deno.test("resposta do envio: 2xx fora do contrato e 5xx/502 incerto PARAM (nunca reenvia)", () => {
  assertEquals(classificarRespostaEnvio(200, { ok: false }).decisao, "incerto");
  assertEquals(classificarRespostaEnvio(200, null).parar, true);
  const inc = classificarRespostaEnvio(502, { error: "send_incerto" });
  assertEquals([inc.decisao, inc.parar], ["incerto", true]);
  assertEquals(classificarRespostaEnvio(500, {}).decisao, "incerto");
});

Deno.test("resposta do envio: duplicate pula só o cliente, pelo status do envio existente", () => {
  assertEquals(classificarRespostaEnvio(409, { error: "duplicate", existing: { status: "sent" } }).motivo, "ja_enviada");
  assertEquals(classificarRespostaEnvio(409, { error: "duplicate", existing: { status: "queued" } }).motivo, "envio_em_andamento");
  assertEquals(classificarRespostaEnvio(409, { error: "duplicate", existing: { status: "failed" } }).motivo, "envio_anterior_incerto");
  // envio anterior INCERTO (failed/ilegível) ⇒ incerto e PARA: a vaga fica retida (P1 Codex r2)
  const incAnt = classificarRespostaEnvio(409, { error: "duplicate", existing: { status: "failed" } });
  assertEquals([incAnt.decisao, incAnt.parar], ["incerto", true]);
  assertEquals(classificarRespostaEnvio(409, { error: "duplicate" }).decisao, "incerto");
  assertEquals(classificarRespostaEnvio(409, { error: "duplicate", existing: { status: "sent" } }).parar, false);
});

Deno.test("resposta do envio: 408 e status fora do contrato são INCERTOS (retêm a vaga e param)", () => {
  for (const s of [408, 418, 302, 0]) {
    const d = classificarRespostaEnvio(s, {});
    assertEquals([s, d.decisao, d.parar], [s, "incerto", true]);
  }
});

Deno.test("resposta do envio: 500 com nada_reservado libera o cliente e só para o lote se repetir; sem a marca segue INCERTO", () => {
  const f = classificarRespostaEnvio(500, { error: "falha ao ler carteira", nada_reservado: true });
  assertEquals([f.decisao, f.motivo, f.parar], ["falhou", "antes_da_reserva:falha ao ler carteira", "se_repetir"]);
  // só o booleano true no 500 é prova; qualquer outra forma retém a vaga
  for (const corpo of [{ error: "falha ao reservar envio" }, { nada_reservado: "true" }, { nada_reservado: false }, null]) {
    assertEquals(classificarRespostaEnvio(500, corpo).decisao, "incerto");
  }
  for (const s of [502, 504]) assertEquals(classificarRespostaEnvio(s, { nada_reservado: true }).decisao, "incerto");
});

Deno.test("resposta do envio: wa_message_id só com espaços NÃO é recibo", () => {
  assertEquals(classificarRespostaEnvio(200, { ok: true, wa_message_id: "   " }).decisao, "incerto");
  const ok = classificarRespostaEnvio(200, { ok: true, wa_message_id: " wamid.X ", conversationId: "c" });
  assertEquals(ok.decisao === "enviado" ? ok.waMessageId : null, "wamid.X");
});

Deno.test("resposta do envio: recusa da reserva comum (vaga) pula — chave/template param o lote; tier cheio para", () => {
  const ch = classificarRespostaEnvio(409, { error: "vaga_recusada", motivo: "chave_desligada" });
  assertEquals([ch.decisao, ch.motivo, ch.parar], ["pulado", "vaga_recusada:chave_desligada", true]);
  const pi = classificarRespostaEnvio(409, { error: "vaga_recusada", motivo: "fora_do_piloto" });
  assertEquals([pi.decisao, pi.parar], ["pulado", false]);
  // o dia/prazo é do LOTE (dataRota e prazo únicos por execução): o próximo cliente recusaria igual
  for (const m of ["data_divergente", "prazo_divergente"]) {
    const d = classificarRespostaEnvio(409, { error: "vaga_recusada", motivo: m, reserva_liberada: true });
    assertEquals([d.decisao, d.motivo, d.parar], ["pulado", `vaga_recusada:${m}`, true]);
  }
  // whatsapp_inbound_pendencia devolve estes dois antes de olhar o telefone: valem para TODOS
  for (const m of ["inbound_nao_reconciliado", "parada_sem_telefone"]) {
    assertEquals(classificarRespostaEnvio(409, { error: "vaga_recusada", motivo: m }).parar, true);
    assertEquals(reservaParaTudo(m), true);
  }
  // recusas de UM cliente não param o lote
  for (const m of ["cliente_divergente", "conversa_sem_cliente", "conversa_divergente", "destino_divergente", "proposta_incerta_em_voo"]) {
    assertEquals(classificarRespostaEnvio(409, { error: "vaga_recusada", motivo: m }).parar, false);
  }
  // reserva não liberada: nada saiu (pulado, nunca enviado nem incerto), mas o ledger diz que ficou presa
  const presa = classificarRespostaEnvio(409, { error: "vaga_recusada", motivo: "data_divergente", reserva_liberada: false });
  assertEquals([presa.decisao, presa.motivo, presa.parar], ["pulado", "vaga_recusada:data_divergente:reserva_presa", true]);
  const cap = classificarRespostaEnvio(429, { error: "cap_meta" });
  assertEquals([cap.decisao, cap.motivo, cap.parar], ["pulado", "cap_meta", true]);
});

Deno.test("resposta do envio: opt_out pula; template inativo e teto PARAM; recusa do provedor para se repetir", () => {
  assertEquals(classificarRespostaEnvio(409, { error: "opt_out" }).decisao, "pulado");
  assertEquals(classificarRespostaEnvio(409, { error: "template inativo (aguardando aprovação Meta?)" }).parar, true);
  assertEquals(classificarRespostaEnvio(429, { error: "teto_diario" }).parar, true);
  // virada do dia na reserva: nada saiu (pulado, nunca incerto) e o lote para
  const virada = classificarRespostaEnvio(429, { error: "virada_do_dia" });
  assertEquals([virada.decisao, virada.motivo, virada.parar], ["pulado", "virada_do_dia", true]);
  // 409/429 com corpo ILEGÍVEL não identificam a recusa: incerto, a vaga fica retida (r3 P1)
  assertEquals(classificarRespostaEnvio(409, null).decisao, "incerto");
  assertEquals(classificarRespostaEnvio(429, null).decisao, "incerto");
  const rec = classificarRespostaEnvio(502, { error: "send_failed" });
  assertEquals([rec.decisao, rec.parar], ["falhou", "se_repetir"]);
  // 400 pode ser do cliente (nome vazio) ou do modelo da mensagem (nº de parâmetros): para só se repetir
  assertEquals(classificarRespostaEnvio(400, { error: "x" }).parar, "se_repetir");
  assertEquals(classificarRespostaEnvio(403, {}).parar, true);
});

Deno.test("invariantes: proposta íntegra passa; travada, total ou preço inválido NÃO", () => {
  assertEquals(violacaoInvariantes(cotacao()), null);
  assertEquals(violacaoInvariantes(cotacao({ travada: true })), "proposta travada");
  assertEquals(violacaoInvariantes(cotacao({ total: 0 })), "total inválido");
  assertEquals(violacaoInvariantes(cotacao({ total: Number.NaN })), "total inválido");
  assertEquals(violacaoInvariantes(cotacao({ linhas: [linha({ preco: null })] })), "preço inválido: LIXA");
  assertEquals(violacaoInvariantes(cotacao({ linhas: [linha({ qtd: 0 })] })), "quantidade inválida: LIXA");
  assertEquals(violacaoInvariantes(cotacao({ linhas: [] })), "cesta vazia");
  // 0,04 viraria "0×" no texto (1 casa) e R$ 4 no orçamento: o que o cliente lê ≠ o que grava ⇒ trava
  assertEquals(violacaoInvariantes(cotacao({ linhas: [linha({ qtd: 0.04 })] })), "quantidade nao representavel no texto: LIXA");
});

Deno.test("itens do orçamento: payload do 1-toque; linha sem preço ⇒ null (nunca R$ 0)", () => {
  assertEquals(itensDoOrcamento([linha()]), [{
    product_id: "p1", omie_codigo_produto: 1, codigo: "L1", descricao: "LIXA 80", unidade: "UN",
    quantidade: 2, valor_unitario: 10, valor_total: 20,
  }]);
  assertEquals(itensDoOrcamento([linha(), linha({ preco: null })]), null);
  assertEquals(itensDoOrcamento([linha({ preco: Number.NaN })]), null);
});

Deno.test("rota do cliente: a linha CRUA da agenda que casou a cidade (r6 P1-8)", () => {
  const cidades = [{ city: "FORMIGA", uf: "MG" }, { city: "PIMENTA", uf: "MG" }];
  assertEquals(rotaDoCliente("Formiga/MG", cidades), { city: "FORMIGA", uf: "MG" });
  assertEquals(rotaDoCliente("pimenta", cidades), { city: "PIMENTA", uf: "MG" });
  assertEquals(rotaDoCliente("Divinópolis/MG", cidades), null);
  assertEquals(rotaDoCliente(null, cidades), null);
});

Deno.test("rodízio: a carteira que abre a fila gira com a data da rota", () => {
  const fila = ["a1", "a2", "b1", "b2", "c1"].map((id) => ({ id, farmerId: id[0] }));
  const ordem = (dia: string) => intercalarCarteiras(fila, dia).map((c) => c.id).join(" ");
  const tres = ["2026-12-22", "2026-12-23", "2026-12-24"].map(ordem);
  assertEquals([...tres].sort(), ["a1 b1 c1 a2 b2", "b1 c1 a1 b2 a2", "c1 a1 b1 a2 b2"]);
  assertEquals(ordem("2026-12-25"), tres[0]);
});

Deno.test("falha que tira a vez: só a que pode ser do cliente; a de simulação, só entre simulações", () => {
  const tira = (motivo: string | null, simulacao: string | null = null, real = true) => falhaTiraAVez({ motivo, simulacao }, real);
  for (const m of ["edge_envio_http_401", "teto_diario_templates", "vaga sem envio liberada", "reserva: resposta ambígua",
    "reserva: resposta ambígua (vaga não conferida)", "reserva: erro ?", "reserva: erro 40001", "reserva: erro 57014 (vaga não conferida)"]) {
    assertEquals([m, tira(m)], [m, false]);
  }
  for (const m of ["reserva: erro 22023", "reserva: erro 22023 (vaga não conferida)", "recusa_do_provedor", "leitura: x",
    "conflito_payload", "parametro_recusado:x", null]) assertEquals([m, tira(m)], [m, true]);
  assertEquals([tira("leitura: x", "true"), tira("leitura: x", "true", false)], [false, true]);
});
