// Aviso da tela de propostas: o cliente já recebeu uma proposta de OUTRA rota há pouco? O motor pula esse cliente
// (cadencia_proposta_dias); no envio manual a vendedora decide, mas precisa saber.

/** Igual ao default de whatsapp_disparo_rota_config.cadencia_proposta_dias (a tabela só o master lê). */
export const CADENCIA_PROPOSTA_DIAS = 14;

export interface EnvioDeProposta {
  dedupe_key: string;
  status: string;
  retry_seguro: boolean | null;
  created_at: string;
  reservado_em: string | null;
}

/**
 * O envio mais novo dentro da cadência, sem o desta própria rota. Mesma regra da CTE `tentativa` de
 * whatsapp_disparo_rota_elegibilidade: a recusa PROVADA não conta; o retry vale pelo instante da última reserva.
 */
export function propostaRecente(
  envios: readonly EnvioDeProposta[], dedupeDestaRota: string, agoraMs: number,
): { em: string; incerta: boolean } | null {
  const corte = agoraMs - CADENCIA_PROPOSTA_DIAS * 86_400_000;
  let achada: { em: string; incerta: boolean } | null = null;
  for (const e of envios) {
    if (e.dedupe_key === dedupeDestaRota || (e.status === 'failed' && e.retry_seguro === true)) continue;
    const em = e.reservado_em && Date.parse(e.reservado_em) > Date.parse(e.created_at) ? e.reservado_em : e.created_at;
    if (Date.parse(em) < corte || (achada && Date.parse(em) <= Date.parse(achada.em))) continue;
    achada = { em, incerta: e.status === 'failed' || e.status === 'queued' };
  }
  return achada;
}
