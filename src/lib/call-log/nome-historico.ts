// src/lib/call-log/nome-historico.ts
import type { CallLogRow } from '@/types/call-log';

/**
 * Nome de cada linha do histórico, resolvido na LEITURA (Fase 3, D3).
 *
 * `call_log.display_name` é a foto do instante da ligação — e a retenção LGPD (90 dias) o anula. A chave
 * do agrupamento é `phone_normalized` (que a retenção também anula após 90 dias). A ordem:
 *   1. `customer_user_id` da própria linha → nome do perfil;
 *   2. outra linha carregada do MESMO número já tem dono → esse dono (é o que faz o "associar" valer
 *      também para a ligação seguinte);
 *   2b. `prospect_id` da PRÓPRIA linha (Fase 3.5) → nome do prospect. Só da própria linha: inferir por outra
 *      linha do número misturaria vendedoras e mudaria com a paginação (parecer Codex). Cliente vence prospect;
 *   3. o que a RPC `resolver_cliente_por_telefone` disse (dono único, vários donos, ninguém);
 *   4. a RPC falhou → "Não identificado" — nunca "Desconhecido": falha de leitura não é número sem dono.
 */

/** O que a RPC respondeu para um número. `undefined` no mapa = ainda carregando. */
export type ResolucaoTelefone =
  | { estado: 'ok'; customerUserId: string | null; candidatos: number; contatoNome: string | null }
  | { estado: 'erro' };

type FonteNome =
  | 'cliente' // dono conhecido (pela linha, por outra linha do número ou pela RPC)
  | 'ambiguo' // o número é de vários clientes, nenhum escolhido
  | 'congelado' // só o display_name do instante da ligação
  | 'desconhecido' // a RPC respondeu: ninguém
  | 'prospect' // a linha foi vinculada a um prospect da vendedora (Fase 3.5)
  | 'erro' // a RPC falhou
  | 'carregando';

export interface NomeResolvido {
  rotulo: string;
  fonte: FonteNome;
  /** Dono efetivo (para "ver cliente"); null quando não há um único. */
  customerUserId: string | null;
  /** Nome a repassar ao discador no "religar": '' quando não há nome de verdade. */
  paraDiscagem: string;
  /** A linha ainda não tem dono gravado — candidata a "associar". */
  semDono: boolean;
}

export interface ContextoNomes {
  /** user_id → nome do perfil. Ausente = não carregado ou não visível. */
  nomesPorCliente: ReadonlyMap<string, string>;
  /** phone_normalized → resolução da RPC. Ausente = carregando (ou não pedida). */
  resolucaoPorTelefone: ReadonlyMap<string, ResolucaoTelefone>;
  /** phone_normalized → customer_user_id de alguma linha carregada desse número que já tem dono. */
  donoPorTelefone: ReadonlyMap<string, string>;
  /** prospect_id → nome/empresa; `null` = anonimizado pela retenção. Ausente = não carregado. */
  prospectsPorId?: ReadonlyMap<string, ProspectNome | null>;
}

export interface ProspectNome {
  nome: string;
  empresa: string | null;
}

type LinhaNome = Pick<CallLogRow, 'customer_user_id' | 'phone_normalized' | 'display_name' | 'prospect_id'>;

/** Mapa número → dono, a partir das linhas carregadas (a primeira com dono vence: lista vem da mais nova). */
export function donosPorTelefone(rows: readonly LinhaNome[]): Map<string, string> {
  const m = new Map<string, string>();
  for (const r of rows) {
    if (r.phone_normalized && r.customer_user_id && !m.has(r.phone_normalized)) {
      m.set(r.phone_normalized, r.customer_user_id);
    }
  }
  return m;
}

/** Números que precisam da RPC: sem dono na linha nem em outra linha carregada do mesmo número. */
export function telefonesParaResolver(rows: readonly LinhaNome[]): string[] {
  const donos = donosPorTelefone(rows);
  const out = new Set<string>();
  for (const r of rows) {
    if (!r.customer_user_id && !r.prospect_id && r.phone_normalized && !donos.has(r.phone_normalized)) out.add(r.phone_normalized);
  }
  return [...out];
}

function nomeDoCliente(id: string, ctx: ContextoNomes, contato?: string | null): string {
  const empresa = ctx.nomesPorCliente.get(id);
  if (empresa && contato) return `${contato} · ${empresa}`;
  return empresa ?? contato ?? 'Cliente';
}

export function resolverNomeDaLinha(row: LinhaNome, ctx: ContextoNomes): NomeResolvido {
  const semDono = !row.customer_user_id;
  const congelado = row.display_name?.trim() || null;

  if (!row.customer_user_id && row.prospect_id) {
    const p = ctx.prospectsPorId?.get(row.prospect_id);
    const rotulo = p ? (p.empresa ? `${p.nome} · ${p.empresa}` : p.nome) : p === null ? 'Prospect (anonimizado)' : 'Prospect';
    return { rotulo, fonte: 'prospect', customerUserId: null, paraDiscagem: p ? rotulo : '', semDono };
  }

  const dono = row.customer_user_id ?? (row.phone_normalized ? ctx.donoPorTelefone.get(row.phone_normalized) : undefined);
  if (dono) {
    const rotulo = nomeDoCliente(dono, ctx);
    return { rotulo, fonte: 'cliente', customerUserId: dono, paraDiscagem: rotulo === 'Cliente' ? '' : rotulo, semDono };
  }

  // Sem número (a retenção LGPD anula phone_normalized/phone_raw/display_name após 90 dias): não há o que
  // consultar — sem isto a linha ficaria "Identificando…" para sempre.
  if (!row.phone_normalized) {
    return { rotulo: congelado ?? 'Sem número registrado', fonte: congelado ? 'congelado' : 'desconhecido', customerUserId: null, paraDiscagem: congelado ?? '', semDono };
  }
  const res = ctx.resolucaoPorTelefone.get(row.phone_normalized);
  if (!res) {
    return { rotulo: congelado ?? 'Identificando…', fonte: 'carregando', customerUserId: null, paraDiscagem: congelado ?? '', semDono };
  }
  if (res.estado === 'erro') {
    return { rotulo: congelado ?? 'Não identificado', fonte: 'erro', customerUserId: null, paraDiscagem: congelado ?? '', semDono };
  }
  if (res.customerUserId) {
    const rotulo = nomeDoCliente(res.customerUserId, ctx, res.contatoNome);
    return { rotulo, fonte: 'cliente', customerUserId: res.customerUserId, paraDiscagem: rotulo === 'Cliente' ? '' : rotulo, semDono };
  }
  if (res.candidatos > 1) {
    return { rotulo: `Cliente (${res.candidatos} cadastros)`, fonte: 'ambiguo', customerUserId: null, paraDiscagem: congelado ?? '', semDono };
  }
  if (congelado) {
    return { rotulo: congelado, fonte: 'congelado', customerUserId: null, paraDiscagem: congelado, semDono };
  }
  return { rotulo: 'Desconhecido', fonte: 'desconhecido', customerUserId: null, paraDiscagem: '', semDono };
}

/**
 * A linha oferece "cadastrar prospect" (Fase 3.5)? Só quando a RPC respondeu NINGUÉM (desconhecido ou nome
 * congelado do instante), a linha tem número (não expurgada) e ainda não tem cliente nem prospect. Ambíguo
 * (vários clientes) → o caminho é "associar"; erro/carregando → falha de leitura não é ausência de dono.
 * Lente e "linha de outra vendedora" são decididas por quem chama.
 */
export function podeCadastrarProspect(row: LinhaNome, nome: Pick<NomeResolvido, 'fonte'>): boolean {
  return !row.customer_user_id && !row.prospect_id && !!row.phone_normalized
    && (nome.fonte === 'desconhecido' || nome.fonte === 'congelado');
}

/** Denominador do sensor: linhas candidatas (próprias, com número, sem cliente nem prospect). */
export function contarCandidatasProspect(rows: readonly (LinhaNome & Pick<CallLogRow, 'farmer_id'>)[], userId: string): number {
  return rows.filter((r) => r.farmer_id === userId && !r.customer_user_id && !r.prospect_id && !!r.phone_normalized).length;
}
