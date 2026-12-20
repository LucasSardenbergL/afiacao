// Resolver o incidente "cancelado no portal, mas com pedido de compra no Omie" (RPC
// `sayerlack_resolver_incidente_cancelado_com_po`, 20261110120000). Quem DECIDE é o banco (só master, justificativa de
// 10 a 1000 caracteres); aqui só se lê a resposta sem inventar desfecho.

export type DesfechoResolucao = 'resolvido' | 'ja_resolvido' | 'recusado' | 'erro';

export interface ResultadoResolucao {
  desfecho: DesfechoResolucao;
  mensagem: string;
}

/** Mesma régua da RPC — evita oferecer o envio onde ele certamente seria recusado. */
export function justificativaValida(j: string): boolean {
  const n = j.trim().length;
  return n >= 10 && n <= 1000;
}

/**
 * `data` = jsonb `{ resolvido: boolean }`; `erro` = o erro do PostgREST (code = SQLSTATE).
 * `resolvido:false` é corrida benigna: outro master resolveu antes (o UPDATE exige `resolvido_em IS NULL`).
 * Sem contrato reconhecido = "não sei" — nunca "resolvido".
 */
export function interpretarResolucaoIncidente(
  data: unknown,
  erro: { code?: string; message?: string } | null,
): ResultadoResolucao {
  if (erro) {
    if (erro.code === '42501') return { desfecho: 'recusado', mensagem: 'Só um usuário master resolve este alerta.' };
    if (erro.code === '22023') return { desfecho: 'recusado', mensagem: 'A justificativa precisa ter de 10 a 1000 caracteres.' };
    return { desfecho: 'erro', mensagem: `Não consegui resolver: ${erro.message ?? 'erro sem mensagem'}. Recarregue e confira.` };
  }
  const b = data && typeof data === 'object' && !Array.isArray(data) ? (data as Record<string, unknown>) : null;
  if (b?.resolvido === true) return { desfecho: 'resolvido', mensagem: 'Alerta resolvido — fica registrado quem resolveu e por quê.' };
  if (b?.resolvido === false) return { desfecho: 'ja_resolvido', mensagem: 'Este alerta já tinha sido resolvido por outra pessoa.' };
  return { desfecho: 'erro', mensagem: 'Resposta do servidor sem contrato reconhecível. Recarregue e confira se o alerta saiu.' };
}
