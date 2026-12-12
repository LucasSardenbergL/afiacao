// src/lib/call-log/resolver-telefone.ts
import { supabase } from '@/integrations/supabase/client';
import type { ResolucaoTelefone } from './nome-historico';

interface LinhaRpc {
  customer_user_id: string | null;
  contato_nome: string | null;
  candidatos: number | null;
}

/**
 * Dono do número para o HISTÓRICO, pela mesma RPC `resolver_cliente_por_telefone` da ligação (o ponto
 * único de identificação — nunca `ILIKE` em telefone cru). Diferente do `resolveCustomerByPhone`, que
 * degrada erro para "desconhecido" (na hora de ligar, gravar menos é o lado seguro), aqui a falha volta
 * como `{ estado: 'erro' }`: no histórico, dizer "Desconhecido" para um número que não conseguimos
 * consultar seria afirmar o que não se sabe.
 */
export async function resolverTelefoneParaHistorico(phoneNormalized: string): Promise<ResolucaoTelefone> {
  const digitos = phoneNormalized.replace(/\D/g, '');
  if (digitos.length < 8) return { estado: 'ok', customerUserId: null, candidatos: 0, contatoNome: null };
  try {
    const { data, error } = await supabase.rpc('resolver_cliente_por_telefone', { p_telefone: digitos });
    if (error) return { estado: 'erro' };
    const linha = ((data ?? []) as LinhaRpc[])[0];
    if (!linha) return { estado: 'ok', customerUserId: null, candidatos: 0, contatoNome: null };
    return {
      estado: 'ok',
      customerUserId: linha.customer_user_id ?? null,
      candidatos: linha.candidatos ?? 1,
      contatoNome: linha.contato_nome ?? null,
    };
  } catch {
    return { estado: 'erro' };
  }
}
