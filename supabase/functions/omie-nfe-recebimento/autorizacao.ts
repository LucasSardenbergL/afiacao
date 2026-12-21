// Gate de ARMAZÉM na fronteira da edge (Recebimento 1.5-C2a). Pré-requisito do PR D (escrita OB).
//
// A edge roda como service_role e passava por cima da RLS do 1.7 (`receb_armazem_*`): qualquer staff
// efetivava/consultava NF de qualquer armazém. Agora, antes de QUALQUER leitura no Omie (diagnóstico
// incluído) e de qualquer escrita, a edge pergunta ao banco — com o JWT de QUEM CHAMA, para que
// `auth.uid()` seja o usuário — se ele pode a NF: `recebimento_pode_nfe(p_nfe_id)` (master sempre;
// employee só com vínculo em `recebimento_staff_armazens`; NF inexistente = armazém NULL = só master).
// Fail-closed: erro, exceção ou resposta fora do contrato = recusa, nada lido nem enviado ao Omie.

import { mensagemDeErro } from "../_shared/erro-mensagem.ts";

/**
 * `recebimento_pode_nfe` chamada pelo cliente do USUÁRIO. O nome da RPC fica LITERAL no call-site do index.ts
 * (`supabaseAuth.rpc("recebimento_pode_nfe", args)`): o `preflight:rpcs` do deploy só enxerga nome literal.
 */
export type PodeNfeDoUsuario = (args: { p_nfe_id: string }) => PromiseLike<{ data: unknown; error: unknown }>;

export type DecisaoArmazem = { ok: true } | { ok: false; http: number; error: string };

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

export async function autorizarArmazemDaNf(podeNfe: PodeNfeDoUsuario, nfeId: string): Promise<DecisaoArmazem> {
  if (!UUID.test(nfeId)) return { ok: false, http: 400, error: "nfe_recebimento_id inválido (uuid)" };
  let r: { data: unknown; error: unknown };
  try {
    r = await podeNfe({ p_nfe_id: nfeId });
  } catch (e) {
    return { ok: false, http: 500, error: `Não consegui verificar o vínculo com o armazém da NF-e (${mensagemDeErro(e) ?? "erro sem mensagem"}) — nada foi lido nem enviado ao Omie` };
  }
  if (r.error) {
    return { ok: false, http: 500, error: `Não consegui verificar o vínculo com o armazém da NF-e (${mensagemDeErro(r.error) ?? "erro sem mensagem"}) — nada foi lido nem enviado ao Omie` };
  }
  if (r.data === true) return { ok: true };
  if (r.data === false) return { ok: false, http: 403, error: "Sem vínculo com o armazém desta NF-e — nada foi lido nem enviado ao Omie" };
  return { ok: false, http: 500, error: "recebimento_pode_nfe: resposta fora do contrato (booleano) — nada foi lido nem enviado ao Omie" };
}
