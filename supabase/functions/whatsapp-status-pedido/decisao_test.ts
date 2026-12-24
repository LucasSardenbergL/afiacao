// Prova da decisão pura do aviso de status (PR-5). Roda: deno test supabase/functions/whatsapp-status-pedido/
import { type Candidato, decidir, dedupeKey, desfechoDoEnvio, IDADE_MAX_PEDIDO_DIAS, TEXTO_ESTADO } from "./decisao.ts";

function eq(atual: unknown, esperado: unknown, msg = "") {
  const a = JSON.stringify(atual);
  const e = JSON.stringify(esperado);
  if (a !== e) throw new Error(`${msg}\n  atual:    ${a}\n  esperado: ${e}`);
}

function campo(d: object): unknown {
  return "desfecho" in d ? (d as { desfecho: unknown }).desfecho : "manter";
}

const base: Candidato = {
  evento_id: "e1",
  reivindicacao_token: "t1",
  account: "oben",
  omie_pedido_id: 5158721103,
  estado: "faturado",
  observado_em: "2026-12-11T13:00:00Z",
  status_atual: "faturado",
  idade_pedido_dias: 0,
  numero_pedido: "12345",
  nome: "Marcenaria Exemplo",
  telefone: "(37) 99999-1234",
};

Deno.test("caminho feliz: envia com os 3 params e a chave de (account, PV, estado)", () => {
  eq(decidir(base), {
    acao: "enviar",
    dedupeKey: "status_pedido:oben:5158721103:faturado",
    bodyParams: ["Marcenaria Exemplo", "12345", "foi faturado"],
    telefone: "(37) 99999-1234",
  });
});

Deno.test("a chave é a do ledger — gêmeos (uuids diferentes) colidem de propósito", () => {
  eq(dedupeKey("colacor", "5158721103", "faturado"), dedupeKey("colacor", 5158721103, "faturado"));
  if (dedupeKey("colacor", 1, "faturado") === dedupeKey("oben", 1, "faturado")) {
    throw new Error("o mesmo nº de PV em contas diferentes NÃO é o mesmo pedido");
  }
});

Deno.test("texto do estado não promete NF, prazo nem entrega", () => {
  for (const t of Object.values(TEXTO_ESTADO)) {
    if (/nota|nf|entreg|amanh|prazo|rota/i.test(t)) throw new Error(`texto promete o que o estado não sustenta: ${t}`);
  }
});

Deno.test("estado fora do v0 é pulado (não fabrica marco sem fonte)", () => {
  for (const estado of ["confirmado", "rota_amanha", "entregue", ""]) {
    eq(decidir({ ...base, estado }), { acao: "pular", motivo: "estado_desconhecido" }, estado);
  }
});

Deno.test("pedido que saiu do estado, divergente entre gêmeos ou excluído: não afirma nada", () => {
  eq(decidir({ ...base, status_atual: "cancelado" }), { acao: "pular", motivo: "nao_esta_mais_no_estado" });
  eq(decidir({ ...base, status_atual: "divergente" }), { acao: "pular", motivo: "nao_esta_mais_no_estado" });
  eq(decidir({ ...base, status_atual: null }), { acao: "pular", motivo: "nao_esta_mais_no_estado" });
  eq(decidir({ ...base, status_atual: "excluido" }), { acao: "pular", motivo: "pedido_excluido" });
});

Deno.test("idade do pedido: ausente ≠ recente; borda do teto em pares", () => {
  eq(decidir({ ...base, idade_pedido_dias: null }), { acao: "pular", motivo: "sem_data_pedido" });
  eq(decidir({ ...base, idade_pedido_dias: Number.NaN }), { acao: "pular", motivo: "sem_data_pedido" });
  eq(decidir({ ...base, idade_pedido_dias: IDADE_MAX_PEDIDO_DIAS }).acao, "enviar");
  eq(decidir({ ...base, idade_pedido_dias: IDADE_MAX_PEDIDO_DIAS + 1 }), { acao: "pular", motivo: "pedido_antigo" });
});

Deno.test("sem consentimento vigente = não envia (telefone vem SÓ do consentimento)", () => {
  eq(decidir({ ...base, telefone: null }), { acao: "pular", motivo: "sem_consentimento" });
  eq(decidir({ ...base, telefone: "   " }), { acao: "pular", motivo: "sem_consentimento" });
  eq(decidir({ ...base, telefone: "3799" }), { acao: "pular", motivo: "telefone_invalido" });
});

Deno.test("nome/nº ausentes não viram placeholder", () => {
  eq(decidir({ ...base, nome: null }), { acao: "pular", motivo: "sem_nome" });
  eq(decidir({ ...base, nome: " \n " }), { acao: "pular", motivo: "sem_nome" });
  eq(decidir({ ...base, numero_pedido: "" }), { acao: "pular", motivo: "sem_numero_pedido" });
});

Deno.test("desfecho: 200 com wa_message_id = enviado; 200 sem id NÃO é enviado", () => {
  eq(desfechoDoEnvio(200, { ok: true, wa_message_id: "wamid.X" }), { desfecho: "enviado", motivo: "sent", waMessageId: "wamid.X" });
  eq(campo(desfechoDoEnvio(200, { ok: true })), "falhou");
});

Deno.test("desfecho: duplicata é terminal e NÃO conta como enviado", () => {
  eq(desfechoDoEnvio(409, { error: "duplicate", existing: { id: "s1", status: "queued" } }), {
    desfecho: "duplicata", motivo: "reserva_existente:queued", templateSendId: "s1",
  });
});

Deno.test("desfecho: só libera o que provadamente não saiu (teto, template inativo)", () => {
  eq(desfechoDoEnvio(429, { error: "teto_diario" }), { desfecho: null, motivo: "teto_diario" });
  // virada do dia na reserva: motivo PRÓPRIO, retentável (não fingir teto estourado)
  eq(desfechoDoEnvio(429, { error: "virada_do_dia" }), { desfecho: null, motivo: "virada_do_dia" });
  // falha antes da reserva, provada pela edge: o próximo ciclo tenta. Sem a marca, 500 segue terminal.
  eq(desfechoDoEnvio(500, { error: "falha ao ler carteira", nada_reservado: true }), { desfecho: null, motivo: "antes_da_reserva" });
  eq(desfechoDoEnvio(500, { error: "falha ao reservar envio" }), { desfecho: "falhou", motivo: "http_500: falha ao reservar envio" });
  eq(desfechoDoEnvio(500, { error: "x", nada_reservado: "true" }), { desfecho: "falhou", motivo: "http_500: x" });
  eq(desfechoDoEnvio(409, { error: "template inativo (aguardando aprovação Meta?)" }), { desfecho: null, motivo: "template_inativo" });
});

Deno.test("desfecho: opt_out pula; incerto/conflito/5xx falham sem reenvio; sem resposta mantém", () => {
  eq(desfechoDoEnvio(409, { error: "opt_out" }), { desfecho: "pulado", motivo: "opt_out" });
  eq(campo(desfechoDoEnvio(409, { error: "conflito_payload" })), "falhou");
  eq(campo(desfechoDoEnvio(502, { error: "send_incerto" })), "falhou");
  eq(campo(desfechoDoEnvio(500, null)), "falhou");
  eq(desfechoDoEnvio(null, null), { manter: true, motivo: "sem_resposta_do_envio" });
});
