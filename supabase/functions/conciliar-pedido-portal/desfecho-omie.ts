// Veredito do disparo do Omie chamado pela conciliação manual.
//
// Antes: `ok = HTTP 2xx`. Mas `disparar-pedidos-aprovados` responde 200 em TODO desfecho de
// negócio — inclusive falha de envio e `disparado_sem_registro` (PO real no Omie sem registro
// local). A conciliação dizia "Omie disparado" nesses casos (achado Codex, revisão de 2026-12-19).
//
// Agora o veredito lê o CORPO: só é `true` com prova positiva (disparados > 0 e nenhum desfecho
// ruim). Ausência de prova é `null` ("confira no Omie"), nunca sucesso.

export type DesfechoOmie =
  | "disparado"
  | "http_erro"
  | "corpo_ilegivel"
  | "falha"
  | "sem_registro"
  | "nao_disparado"
  | "nada_disparado";

export interface VereditoOmie {
  ok: boolean | null;
  desfecho: DesfechoOmie;
}

function contagem(v: unknown): number {
  return typeof v === "number" && Number.isFinite(v) ? v : 0;
}

export function vereditoDisparoOmie(httpStatus: number, corpo: string): VereditoOmie {
  if (httpStatus < 200 || httpStatus >= 300) return { ok: false, desfecho: "http_erro" };
  let json: Record<string, unknown>;
  try {
    const parsed: unknown = JSON.parse(corpo);
    if (parsed === null || typeof parsed !== "object") return { ok: null, desfecho: "corpo_ilegivel" };
    json = parsed as Record<string, unknown>;
  } catch {
    return { ok: null, desfecho: "corpo_ilegivel" };
  }
  // Ordem = custo: o PO que existe no Omie sem registro local é o pior desfecho.
  if (contagem(json.disparados_sem_registro) > 0) return { ok: false, desfecho: "sem_registro" };
  if (contagem(json.falhas) > 0) return { ok: false, desfecho: "falha" };
  if (contagem(json.nao_disparados) > 0) return { ok: false, desfecho: "nao_disparado" };
  if (contagem(json.disparados) > 0) return { ok: true, desfecho: "disparado" };
  return { ok: null, desfecho: "nada_disparado" };
}
