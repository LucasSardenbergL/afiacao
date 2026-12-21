// Virada do dia de negócio (America/Sao_Paulo) entre a autorização final e o POST tarifado.
//
// A reserva (whatsapp_template_reservar) reconfere o dia da rota dentro da transação. Mas a resposta da
// RPC pode chegar DEPOIS da meia-noite de SP: sem esta conferência, a proposta de ontem sairia hoje.
// Só vale para a origem 'proposta' (a do motor e a do 1-toque) — status de pedido e manual não têm dia.
import { hojeSP } from "../_shared/wa-sp-day.ts";

/** Dia de SP no instante ANTES da reserva — `null` quando a origem não depende do dia. */
export function diaDaAutorizacao(origem: string, agora: Date = new Date()): string | null {
  return origem === "proposta" ? hojeSP(agora) : null;
}

/** true ⇒ o dia virou desde a autorização: NÃO postar (nada saiu, a recusa é provada). */
export function viradaAntesDoPost(dia: string | null, agora: Date = new Date()): boolean {
  return dia !== null && hojeSP(agora) !== dia;
}
