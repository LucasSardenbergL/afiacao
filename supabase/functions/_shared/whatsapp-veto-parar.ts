// Última conferência do PARAR, colada no POST ao provedor. O veto é do banco (whatsapp_envio_veto, migration
// 20261231220000: os MESMOS da reserva); aqui só se decide o que conta como resposta. PURO de IO próprio.

/** A consulta ao banco não pode comer o prazo de quem chama: no template são 2 idas (3 + 3 s) + 15 s do
 * provedor, abaixo dos 30 s do motor de rota. */
export const PRAZO_VETO_MS = 3_000;

export type VetoParar =
  | { decisao: "livre" }
  | { decisao: "vetado"; motivo: string }
  | { decisao: "nao_conferido"; erro: string };

/** Só o texto 'livre' autoriza. Erro, nulo ou formato estranho = não conferido, e quem não conferiu não envia. */
export async function conferirVetoParar(
  consulta: PromiseLike<{ data: unknown; error: { code?: string } | null }>,
): Promise<VetoParar> {
  try {
    const { data, error } = await consulta;
    if (error) return { decisao: "nao_conferido", erro: error.code || "sem código" };
    if (data === "livre") return { decisao: "livre" };
    if (typeof data === "string" && data.trim() !== "") return { decisao: "vetado", motivo: data };
    return { decisao: "nao_conferido", erro: "resposta fora do contrato" };
  } catch (e) {
    return { decisao: "nao_conferido", erro: e instanceof Error ? e.name : "exceção" };
  }
}
