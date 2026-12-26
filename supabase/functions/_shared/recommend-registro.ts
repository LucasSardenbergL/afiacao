// Gravação do `recommendation_log` (o sensor de desfecho da `recommend`) e leitura dos campos do
// corpo que chegam a ela. Mora em `_shared` para ser EXECUTADA em teste: a edge importa
// `npm:@supabase/supabase-js@2` e o `test:edges` roda com `--no-remote`.
import { escritaCritica, type RespostaEscrita } from "./escrita-critica.ts";

/** O mínimo do supabase-js que este módulo usa. */
export interface BancoRegistro {
  from(tabela: string): { insert(valor: unknown): PromiseLike<RespostaEscrita> };
}

export interface EventoRecomendacao {
  farmerId: string;
  customerId: string;
  productId: string;
  eventType: "accept" | "reject";
  quantityAccepted?: unknown;
  salesOrderId?: unknown;
}

/** Aceite/rejeição: gravar É o trabalho pedido, então a falha LANÇA (a edge responde 500). */
export async function registrarEvento(db: BancoRegistro, ev: EventoRecomendacao): Promise<{ logged: true }> {
  await escritaCritica(
    `recommendation_log.insert(${ev.eventType})`,
    db.from("recommendation_log").insert({
      farmer_id: ev.farmerId,
      customer_user_id: ev.customerId,
      product_id: ev.productId,
      event_type: ev.eventType,
      quantity_accepted: ev.quantityAccepted,
      sales_order_id: ev.salesOrderId,
      // Evento não carrega custo/margem (a impressão carregou): null EXPLÍCITO, senão o DEFAULT 0
      // do schema fabrica R$0.
      unit_cost: null,
      margin: null,
    }),
  );
  return { logged: true };
}

/**
 * Impressões: a recomendação já está calculada e é o que o vendedor pediu. Perder o registro não
 * pode tirá-la da tela, então a falha vai para o log da edge e volta como `false`.
 */
export async function registrarImpressoes(db: BancoRegistro, linhas: Record<string, unknown>[]): Promise<boolean> {
  if (linhas.length === 0) return true;
  try {
    await escritaCritica("recommendation_log.insert(impression)", db.from("recommendation_log").insert(linhas));
    return true;
  } catch (e) {
    console.error("[Recommend] impressões não registradas:", e);
    return false;
  }
}

export function textoObrigatorio(valor: unknown, campo: string): string {
  if (typeof valor !== "string" || valor.trim() === "") throw new Error(`${campo} obrigatório`);
  return valor;
}

/** Cesta ausente é cesta vazia; cesta malformada é erro, nunca vazia. */
export function lerCesta(valor: unknown): string[] {
  if (valor === undefined) return [];
  if (!Array.isArray(valor) || !valor.every((v) => typeof v === "string")) {
    throw new Error("basket_product_ids inválido");
  }
  return valor;
}
