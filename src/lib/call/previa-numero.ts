/**
 * E4 (Fase 5): o texto da prévia de quem é o número, antes de ligar. Puro.
 *
 * Recebe o resultado de `consultarDonoDoTelefone` (o ponto único da RPC `resolver_cliente_por_telefone`)
 * porque ele devolve a falha EXPLÍCITA: o `resolveCustomerByPhone` degrada erro para "desconhecido",
 * que é o lado seguro para gravar, mas na prévia afirmaria o que não se sabe (D9).
 */
export interface LinhaDono {
  customer_user_id: string | null;
  candidatos: number | null;
  contato_nome: string | null;
  contato_cargo: string | null;
}

export type ConsultaDono = { ok: true; linha: LinhaDono | null } | { ok: false };

export interface Previa {
  tom: 'conhecido' | 'desconhecido' | 'erro';
  texto: string;
}

export function descreverPrevia(r: ConsultaDono, nomePorId: ReadonlyMap<string, string>): Previa {
  if (!r.ok) return { tom: 'erro', texto: 'Não consegui identificar o número' };
  const l = r.linha;
  if (!l) return { tom: 'desconhecido', texto: 'Número desconhecido' };
  if (!l.customer_user_id) {
    const n = l.candidatos ?? 0;
    return { tom: 'conhecido', texto: n > 1 ? `Telefone de ${n} clientes` : 'Cliente cadastrado' };
  }
  const cliente = nomePorId.get(l.customer_user_id) ?? 'Cliente cadastrado';
  const contato = l.contato_nome ? ` · ${l.contato_nome}${l.contato_cargo ? ` (${l.contato_cargo})` : ''}` : '';
  return { tom: 'conhecido', texto: cliente + contato };
}
