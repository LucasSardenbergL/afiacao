// src/lib/call-log/resolver-telefone.ts
import { consultarDonoDoTelefone } from '@/lib/call-session/resolve-customer';
import type { ResolucaoTelefone } from './nome-historico';

/**
 * Dono do número para o HISTÓRICO, pela mesma RPC da ligação (`consultarDonoDoTelefone`, o ponto único
 * de identificação — nunca `ILIKE` em telefone cru). Diferente do `resolveCustomerByPhone`, que degrada
 * erro para "desconhecido", aqui a falha volta como `{ estado: 'erro' }`: no histórico, dizer
 * "Desconhecido" para um número que não conseguimos consultar seria afirmar o que não se sabe.
 */
export async function resolverTelefoneParaHistorico(phoneNormalized: string): Promise<ResolucaoTelefone> {
  const digitos = phoneNormalized.replace(/\D/g, '');
  if (digitos.length < 8) return { estado: 'ok', customerUserId: null, candidatos: 0, contatoNome: null };
  const r = await consultarDonoDoTelefone(digitos);
  if (!r.ok) return { estado: 'erro' };
  if (!r.linha) return { estado: 'ok', customerUserId: null, candidatos: 0, contatoNome: null };
  return {
    estado: 'ok',
    customerUserId: r.linha.customer_user_id ?? null,
    candidatos: r.linha.candidatos ?? 1,
    contatoNome: r.linha.contato_nome ?? null,
  };
}
