// Tarefas `interrompida_externa` do picking v2 (lacuna L9 do runbook `picking-excecoes-piloto.md`).
// A coleta (`picking_coleta_aplicar`, migration 20261011140000) leva a tarefa a esse status quando o
// pedido saiu da etapa no Omie com a tarefa ainda aberta (a edge v0.9 manda os cancelados) e grava UM
// evento `interrompida_externa` com `de_status` = o status anterior. Esse evento é o "quando" e o
// "estava em quê"; a tarefa sozinha não guarda isso (`atualizado_em` muda em outras escritas).
//
// Fora da fila e dos KPIs POR CONSTRUÇÃO: o painel lê isto numa query própria, nunca da fila.
// Puro — testável sem cliente.
import type { Conta } from "./borda-rpc";

export interface LinhaInterrompida {
  id: string;
  account: Conta;
  numero_pedido: string | null;
  omie_codigo_pedido: number;
  cliente_nome: string | null;
  operador_id: string | null;
  operador_nome: string | null;
}

export interface EventoInterrupcao {
  tarefa_id: string;
  criado_em: string;
  de_status: string | null;
}

export interface TarefaInterrompida extends LinhaInterrompida {
  /** Quando a coleta interrompeu. `null` = evento não encontrado (nunca inventar data). */
  interrompida_em: string | null;
  /** Status antes da interrupção; `null` = desconhecido. */
  estava: string | null;
}

/** Estava em separação = pode haver peça bipada no volume, sem pendência registrada (E2 do runbook). */
export function tinhaPecaNoVolume(t: Pick<TarefaInterrompida, "estava">): boolean {
  return t.estava === "em_separacao";
}

const ROTULO_ESTAVA: Record<string, string> = {
  aguardando: "Aguardando",
  em_separacao: "Em separação",
  aguardando_ajuste: "Aguardando ajuste",
  suspensa_alteracao: "Suspensa (alteração)",
  bloqueado_dado: "Bloqueada (dado)",
};

export function rotuloEstava(estava: string | null): string {
  if (estava == null) return "—";
  return ROTULO_ESTAVA[estava] ?? estava;
}

/**
 * Junta tarefa + evento mais recente de interrupção. Ordena da interrupção mais recente para a mais
 * antiga; sem evento vai para o fim (ordem estável por id).
 */
export function montarInterrompidas(
  tarefas: LinhaInterrompida[],
  eventos: EventoInterrupcao[],
): TarefaInterrompida[] {
  const ultimo = new Map<string, EventoInterrupcao>();
  for (const e of eventos) {
    const atual = ultimo.get(e.tarefa_id);
    if (!atual || Date.parse(e.criado_em) > Date.parse(atual.criado_em)) ultimo.set(e.tarefa_id, e);
  }
  const lista = tarefas.map((t) => {
    const e = ultimo.get(t.id);
    return { ...t, interrompida_em: e?.criado_em ?? null, estava: e?.de_status ?? null };
  });
  return lista.sort((a, b) => {
    if (a.interrompida_em && b.interrompida_em) {
      const d = Date.parse(b.interrompida_em) - Date.parse(a.interrompida_em);
      if (d !== 0) return d;
    } else if (a.interrompida_em) return -1;
    else if (b.interrompida_em) return 1;
    return a.id < b.id ? -1 : a.id > b.id ? 1 : 0;
  });
}

/** Contagem por conta — as duas contas sempre presentes (0 aqui é contagem LIDA, não ausência). */
export function contarPorConta(lista: Pick<TarefaInterrompida, "account">[]): Record<Conta, number> {
  const r: Record<Conta, number> = { oben: 0, colacor: 0 };
  for (const t of lista) r[t.account] += 1;
  return r;
}
