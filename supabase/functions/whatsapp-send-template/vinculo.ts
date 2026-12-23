// Vínculo conversa→cliente pela chave do telefone. A regra mora no banco — public.whatsapp_cliente_do_telefone
// (migration 20261221170000), a MESMA do inbound: titular ÚNICO, provado pela chave estrita do cadastro (só as
// variantes simétricas do 9; na série 6, que é de fixo, só a chave EXATA — migration 20261222130000), sem outro cliente nos vínculos largos, numa única consulta (um snapshot).
// Ambíguo/sem titular ⇒ { cliente: null } (sem vínculo: a proposta não sai). Falha de leitura ⇒ { erro } — quem
// chama devolve 500 ANTES de qualquer reserva ou POST; nunca vira "sem cliente".
export type ResultadoVinculo = { cliente: string | null } | { erro: string };
// A leitura vem MONTADA pelo call-site (`(chave) => supabase.rpc("whatsapp_cliente_do_telefone", { p_chave: chave })`):
// o nome da RPC fica LITERAL na edge, que é o que o pré-flight de deploy (scripts/edge-rpcs.ts) enxerga. A chave é
// entregue DAQUI: a que passou no guard abaixo é a mesma que vai ao banco.
// A RPC aceita o cadastro de QUALQUER usuário, inclusive funcionário (que também compra): aceito pelo founder em
// 2026-12-23 — a unicidade do titular é a proteção, não o papel.
type Leitura = (chave: string) => PromiseLike<{ data: unknown; error: unknown }>;

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

export async function clienteDoTelefone(ler: Leitura, chave: string): Promise<ResultadoVinculo> {
  // estrangeiro ('+…') nunca casa cadastro BR — nem consulta
  if (!/^\d{10,11}$/.test(chave)) return { cliente: null };
  let r: { data: unknown; error: unknown };
  try {
    r = await ler(chave);
  } catch (e) {
    return { erro: `vínculo: ${e instanceof Error ? e.message : "exceção"}` };
  }
  if (r.error) {
    const codigo = (r.error as { code?: unknown }).code;
    return { erro: `vínculo: falha ao ler whatsapp_cliente_do_telefone (${typeof codigo === "string" && codigo ? codigo : "?"})` };
  }
  if (r.data === null || r.data === undefined) return { cliente: null };
  // resposta fora do contrato (não-uuid) é falha, não "sem cliente" nem cliente inventado
  if (typeof r.data !== "string" || !UUID.test(r.data)) return { erro: "vínculo: resposta fora do contrato" };
  return { cliente: r.data };
}
