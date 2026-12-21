// Vínculo conversa→cliente pela chave do telefone. A regra mora no banco — public.whatsapp_cliente_do_telefone
// (migration 20261221170000), a MESMA do inbound: titular ÚNICO, provado pela chave estrita do cadastro (só as
// variantes simétricas do 9), sem outro cliente nos vínculos largos, numa única consulta (um snapshot).
// Ambíguo/sem titular ⇒ { cliente: null } (sem vínculo: a proposta não sai). Falha de leitura ⇒ { erro } — quem
// chama devolve 500 ANTES de qualquer reserva ou POST; nunca vira "sem cliente".
export type ResultadoVinculo = { cliente: string | null } | { erro: string };
type Rpc = (fn: string, args: Record<string, unknown>) => PromiseLike<{ data: unknown; error: unknown }>;

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

export async function clienteDoTelefone(rpc: Rpc, chave: string): Promise<ResultadoVinculo> {
  // estrangeiro ('+…') nunca casa cadastro BR — nem consulta
  if (!/^\d{10,11}$/.test(chave)) return { cliente: null };
  let r: { data: unknown; error: unknown };
  try {
    r = await rpc("whatsapp_cliente_do_telefone", { p_chave: chave });
  } catch (e) {
    return { erro: `vínculo: ${e instanceof Error ? e.message : "exceção"}` };
  }
  if (r.error) return { erro: "vínculo: falha ao ler whatsapp_cliente_do_telefone" };
  if (r.data === null || r.data === undefined) return { cliente: null };
  // resposta fora do contrato (não-uuid) é falha, não "sem cliente" nem cliente inventado
  if (typeof r.data !== "string" || !UUID.test(r.data)) return { erro: "vínculo: resposta fora do contrato" };
  return { cliente: r.data };
}
