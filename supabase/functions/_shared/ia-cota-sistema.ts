// Cota de IA para chamador de SISTEMA (cron, sem usuário) — cliente da RPC `ia_consumir_cota_sistema`.
//
// Mora fora de `ia-cota.ts` de propósito: seis edges importam aquele módulo, e o fingerprint servido delas é
// função do conteúdo de `_shared/`. Acrescentar aqui não muda nenhuma; acrescentar lá pediria seis deploys
// manuais sem mudança de comportamento.
import { type ClienteRpc, interpretarCota, type ResultadoCota } from "./ia-cota.ts";

/**
 * Consome uma unidade da cota GLOBAL da função. `chamador` é só rastro de quem gastou.
 *
 * Só para edge autenticada por segredo de cron: a cota é uma só para todos, e uma edge aberta a qualquer JWT
 * deixaria um usuário esgotá-la pelos demais (o gate `ia-paga-sem-cota-gate` reprova esse uso).
 *
 * FAIL-CLOSED: erro ou exceção da RPC NEGA. `rotulo` vai para log/registro, não para uma pessoa.
 */
export async function consumirCotaSistema(
  cliente: ClienteRpc,
  chamador: string,
  funcao: string,
  rotulo: string,
): Promise<ResultadoCota> {
  try {
    const { data, error } = await cliente.rpc("ia_consumir_cota_sistema", {
      p_chamador: chamador,
      p_funcao: funcao,
    });
    if (error) {
      console.error(`[ia-cota-sistema] RPC falhou para ${funcao}:`, error);
      return interpretarCota(null, rotulo);
    }
    return interpretarCota(data, rotulo);
  } catch (e: unknown) {
    console.error(`[ia-cota-sistema] erro ao consumir cota de ${funcao}:`, e);
    return interpretarCota(null, rotulo);
  }
}
