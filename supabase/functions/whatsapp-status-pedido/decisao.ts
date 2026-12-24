// Decisão PURA do aviso de status de pedido por WhatsApp (PR-5 do programa Canal WhatsApp).
// Zero Deno/DB: provada por `decisao_test.ts` (test:edges). A edge `index.ts` só faz IO em volta.
//
// Divisão de responsabilidade (1 dono por regra):
//  • SQL (RPC whatsapp_status_pedido_reivindicar, migration 20261211140000): corte de ativação,
//    janela de 24h, carência de 15 min, reivindicação atômica e o estado ATUAL do pedido somando
//    os gêmeos (account, omie_pedido_id).
//  • Aqui: o que o dado do candidato permite dizer ao cliente — e o que a resposta do envio vira.
//
// Estados do v0 — só o que tem fonte DETERMINÍSTICA no banco (docs/historico/programa-canal-whatsapp.md):
//  • faturado: `sales_orders.status` entra em 'faturado' (etapa Omie 60/70).
// Fora do v0 (sem fonte honesta): 'confirmado', 'sai na rota de amanhã', 'entregue'.

export const TEMPLATE_NOME = "colacor_status_pedido";

const ESTADOS = ["faturado"] as const;
export type Estado = typeof ESTADOS[number];

/** Texto do `{{3}}` de "Olá, {{1}}! Atualização do seu pedido {{2}}: {{3}}.".
 *  Só o que a etapa 60/70 sustenta — sem prometer NF, prazo ou entrega (parecer Codex 2026-12-11). */
export const TEXTO_ESTADO: Record<Estado, string> = {
  faturado: "foi faturado",
};

/** Pedido mais antigo que isso (pela data do pedido, em dias de SP) que "vira faturado" é quase
 *  sempre reconciliação/backfill, não faturamento de agora — precisão > recall. */
export const IDADE_MAX_PEDIDO_DIAS = 7;

/** Chave de idempotência do envio: a MESMA identidade do ledger (os gêmeos têm uuids diferentes). */
export function dedupeKey(account: string, omiePedidoId: number | string, estado: Estado): string {
  return `status_pedido:${account}:${omiePedidoId}:${estado}`;
}

/** Linha devolvida pela RPC `whatsapp_status_pedido_reivindicar`. */
export interface Candidato {
  evento_id: string;
  reivindicacao_token: string;
  account: string;
  omie_pedido_id: number | string;
  estado: string;
  observado_em: string;
  status_atual: string | null; // 'faturado' | 'divergente' | 'excluido'
  idade_pedido_dias: number | null;
  numero_pedido: string | null;
  nome: string | null;
  telefone: string | null; // do consentimento vigente
}

type MotivoPulo =
  | "estado_desconhecido"
  | "pedido_excluido"
  | "nao_esta_mais_no_estado"
  | "sem_data_pedido"
  | "pedido_antigo"
  | "sem_consentimento"
  | "telefone_invalido"
  | "sem_nome"
  | "sem_numero_pedido";

export type Decisao =
  | { acao: "enviar"; dedupeKey: string; bodyParams: [string, string, string]; telefone: string }
  | { acao: "pular"; motivo: MotivoPulo };

function limpo(v: string | null | undefined): string | null {
  if (v === null || v === undefined) return null;
  const t = String(v).replace(/\s+/g, " ").trim();
  return t.length > 0 ? t : null;
}

export function decidir(c: Candidato): Decisao {
  if (!(ESTADOS as readonly string[]).includes(c.estado)) return { acao: "pular", motivo: "estado_desconhecido" };
  const estado = c.estado as Estado;

  if (c.status_atual === "excluido") return { acao: "pular", motivo: "pedido_excluido" };
  // 'divergente' (um gêmeo saiu do estado), null (sem linha) ou outro: não afirmo nada.
  if (c.status_atual !== estado) return { acao: "pular", motivo: "nao_esta_mais_no_estado" };
  // Ausente ≠ recente: sem data não dá para descartar backfill.
  if (c.idade_pedido_dias === null || c.idade_pedido_dias === undefined || !Number.isFinite(c.idade_pedido_dias)) {
    return { acao: "pular", motivo: "sem_data_pedido" };
  }
  if (c.idade_pedido_dias > IDADE_MAX_PEDIDO_DIAS) return { acao: "pular", motivo: "pedido_antigo" };

  const telefone = limpo(c.telefone);
  if (!telefone) return { acao: "pular", motivo: "sem_consentimento" };
  const digitos = telefone.replace(/\D/g, "");
  if (digitos.length < 10 || digitos.length > 13) return { acao: "pular", motivo: "telefone_invalido" };
  const nome = limpo(c.nome);
  if (!nome) return { acao: "pular", motivo: "sem_nome" };
  const numero = limpo(c.numero_pedido);
  if (!numero) return { acao: "pular", motivo: "sem_numero_pedido" };

  return {
    acao: "enviar",
    dedupeKey: dedupeKey(c.account, c.omie_pedido_id, estado),
    bodyParams: [nome, numero, TEXTO_ESTADO[estado]],
    telefone,
  };
}

/** O que gravar no ledger depois da chamada à edge `whatsapp-send-template`.
 *  `desfecho: null` = LIBERA a reivindicação (provadamente não saiu e pode sair no próximo ciclo).
 *  `manter: true` = não toca a linha: a reivindicação expira sozinha (10 min) e o próximo ciclo
 *  chama de novo com a MESMA dedupeKey — a reserva atômica do envio garante no máximo 1 POST. */
export type Desfecho =
  | { desfecho: "enviado"; motivo: string; waMessageId: string }
  | { desfecho: "duplicata"; motivo: string; templateSendId: string | null }
  | { desfecho: "pulado" | "falhou"; motivo: string }
  | { desfecho: null; motivo: string }
  | { manter: true; motivo: string };

export function desfechoDoEnvio(httpStatus: number | null, corpo: unknown): Desfecho {
  // Sem resposta (rede/timeout no salto edge→edge): não sei se reservou. Não decido nada.
  if (httpStatus === null) return { manter: true, motivo: "sem_resposta_do_envio" };
  const b = (typeof corpo === "object" && corpo !== null ? corpo : {}) as {
    ok?: unknown; error?: unknown; wa_message_id?: unknown; nada_reservado?: unknown; existing?: { id?: unknown; status?: unknown };
  };
  const erro = typeof b.error === "string" ? b.error : "";
  if (httpStatus === 200 && b.ok === true && typeof b.wa_message_id === "string" && b.wa_message_id !== "") {
    return { desfecho: "enviado", motivo: "sent", waMessageId: b.wa_message_id };
  }
  if (httpStatus === 409 && erro === "duplicate") {
    // A reserva já existe: NÃO conto como enviado (pode estar 'queued' ou incerta). Terminal: nunca
    // repete o POST; quem concilia é o log whatsapp_template_sends pelo id.
    const st = typeof b.existing?.status === "string" ? b.existing.status : "desconhecido";
    const id = typeof b.existing?.id === "string" ? b.existing.id : null;
    return { desfecho: "duplicata", motivo: `reserva_existente:${st}`, templateSendId: id };
  }
  if (httpStatus === 409 && erro === "opt_out") return { desfecho: "pulado", motivo: "opt_out" };
  if (httpStatus === 409 && erro.startsWith("template inativo")) return { desfecho: null, motivo: "template_inativo" };
  // virada do dia durante a reserva: nada reservado; retentável (o próximo ciclo tenta de novo)
  if (httpStatus === 429 && erro === "virada_do_dia") return { desfecho: null, motivo: "virada_do_dia" };
  if (httpStatus === 429) return { desfecho: null, motivo: "teto_diario" };
  if (httpStatus === 400) return { desfecho: "pulado", motivo: `invalido: ${erro}`.slice(0, 200) };
  // a edge falhou ANTES de chamar a reserva e disse isso: não saiu. O próximo ciclo tenta (o evento expira em 24h).
  if (httpStatus === 500 && b.nada_reservado === true) return { desfecho: null, motivo: "antes_da_reserva" };
  // conflito_payload, send_incerto, send_failed, 5xx, 200 fora do contrato: terminal, sem reenvio.
  return { desfecho: "falhou", motivo: `http_${httpStatus}${erro ? `: ${erro}` : ""}`.slice(0, 200) };
}
