// Troca de preço de OS DE RECIBO (2.2 · B4-pré) — "Omie aceitou e o app não gravou" deixa de ser só um log.
//
// Antes: o admin mandava o AlterarOS e só DEPOIS gravava `orders` direto (RLS). Se a gravação falhasse, o Omie ficava
// com o preço novo e o app com o velho, e o próximo save "sem mudança" mandava só a etapa.
// Agora (migration 20261206140000): a edge grava a INTENÇÃO antes do HTTP (`os_recibo_preparar_alteracao`, que confere
// a base contra `orders.items` — a fonte do servidor, que nem titular nem staff gravam mais em OS de recibo) e a
// resolve depois (`os_recibo_resolver_alteracao`): aplicada grava `orders` na MESMA transação; descartada não toca.
// Intenção pendente bloqueia a próxima troca de preço e o registro local até a reconciliação abaixo.
//
// RECONCILIAÇÃO (precisão > recall): ConsultarOS pelo PID e as linhas do Omie comparadas (multiconjunto, com unitário
// e desconto) às linhas ESPERADAS da intenção e da base:
//   = intenção → aplicada (o Omie tem o preço novo);
//   = base     → descartada, só quando o desfecho do AlterarOS é CONHECIDO: carência vencida (outra requisição,
//                15 min — a RPC confere no relógio do banco) ou falha PERMANENTE do Omie na própria requisição.
//                Falha indeterminada (timeout, 5xx, transitória) pode aterrissar depois da consulta: fica pendente;
//   senão / leitura ilegível → divergente: fica pendente, e a saída é conferir no Omie (founder, SQL Editor).
import { classificarFaultstring } from "../_shared/omie-falha.ts";
import { chaveDaLinha, type LeituraErp, type LinhaEntrada, lerOsOmie, mesmoMulticonjunto, type LinhaRecibo } from "../_shared/recibo-conta.ts";
import { type ItemAlterarOs, pareamentoComRecibo } from "./servicos-alterar-os.ts";

/** Marca ASCII das recusas da troca de preço (o update_order a devolve como erro; os testes casam por ela). */
export const ALTERACAO_OS_RECUSADA = "ALTERACAO_OS_RECUSADA";

export type DesfechoReconciliacao = "aplicada" | "descartada" | "divergente";

export interface AlteracaoPendente {
  id: string;
  itens: ItemAlterarOs[];
  itens_base: ItemAlterarOs[];
  criada_em: string;
}

/** Linhas que o Omie teria se os itens fossem os enviados: a linha do recibo PAREADA (código, descrição, quantidade,
 *  desconto) com o unitário do item. null = não pareia (nunca linha inventada). */
export function linhasEsperadas(itens: ItemAlterarOs[], linhas: LinhaRecibo[]): LinhaEntrada[] | null {
  const pares = pareamentoComRecibo(itens, linhas);
  if (pares === null) return null;
  const out: LinhaEntrada[] = [];
  for (const [i, l] of pares.entries()) {
    const u = itens[i].unitPrice as unknown;
    if (typeof u !== "number" || !Number.isFinite(u)) return null;
    out.push({ codigo: l.codigo, descricao: l.descricao, quantidade: l.quantidade, unitario: u, desconto: l.desconto ?? 0 });
  }
  return out;
}

function confere(lidas: LinhaEntrada[], esperadas: LinhaEntrada[] | null): boolean {
  if (esperadas === null) return false;
  try {
    return mesmoMulticonjunto(lidas.map((l) => chaveDaLinha(l, true)), esperadas.map((l) => chaveDaLinha(l, true)));
  } catch {
    return false; // número ilegível numa das pontas = não confere (nunca vira 0)
  }
}

/** A decisão, pura. `podeDescartar` = o desfecho do AlterarOS é conhecido (ver o cabeçalho). */
export function decidirReconciliacao(
  leitura: LeituraErp,
  intencao: ItemAlterarOs[],
  base: ItemAlterarOs[],
  linhas: LinhaRecibo[],
  podeDescartar: boolean,
): DesfechoReconciliacao {
  if (leitura.linhas === null) return "divergente";
  if (confere(leitura.linhas, linhasEsperadas(intencao, linhas))) return "aplicada";
  if (podeDescartar && confere(leitura.linhas, linhasEsperadas(base, linhas))) return "descartada";
  return "divergente";
}

/** Falha do AlterarOS cujo desfecho é conhecido: o Omie RESPONDEU recusando (permanente). Timeout, HTTP, transitória
 *  ou desconhecida = indeterminada (o Omie pode ter gravado). */
export function falhaPermanenteDoOmie(e: unknown): boolean {
  const m = e instanceof Error ? e.message : typeof e === "string" ? e : "";
  if (!m.startsWith("Erro Omie: ") || /^Erro Omie: (HTTP \d|faultcode )/.test(m)) return false;
  return classificarFaultstring(m.slice("Erro Omie: ".length)) === "permanente";
}

export interface DepsAlteracaoOs {
  /** A intenção `preparada` do pedido (no máximo uma — índice único), ou null. Erro de leitura LANÇA. */
  lerPendente(orderId: string): Promise<AlteracaoPendente | null>;
  preparar(args: { orderId: string; itensBase: unknown; itens: unknown; total: unknown }): Promise<{ alteracao_id: string; itens: ItemAlterarOs[] }>;
  resolver(id: string, desfecho: "aplicada" | "descartada", reconciliacao: boolean): Promise<void>;
  consultarOS(pid: number): Promise<unknown>;
  agora(): number;
}

/** Carência da reconciliação por OUTRA requisição (espelho da RPC: 15 min no relógio do banco, que decide). */
export const CARENCIA_RECONCILIACAO_MS = 15 * 60 * 1000;

/** Reconcilia UMA intenção pendente. Devolve o desfecho; "divergente" não resolve nada (fica pendente). */
export async function reconciliarAlteracao(
  deps: DepsAlteracaoOs,
  pend: AlteracaoPendente,
  linhas: LinhaRecibo[],
  pid: number,
  modo: "outra_requisicao" | "falha_permanente" | "falha_indeterminada",
): Promise<DesfechoReconciliacao> {
  const leitura = lerOsOmie(await deps.consultarOS(pid));
  const desfecho = decidirReconciliacao(leitura, pend.itens, pend.itens_base, linhas, modo !== "falha_indeterminada");
  if (desfecho !== "divergente") await deps.resolver(pend.id, desfecho, modo === "outra_requisicao");
  return desfecho;
}

/** Passo 1 do update_order em OS de recibo: há troca pendente? Recente = em voo (recusa sem consultar); vencida =
 *  reconcilia. Devolve null quando pode seguir, ou a mensagem de recusa (nada foi ao Omie). */
export async function liberarPendente(
  deps: DepsAlteracaoOs, orderId: string, linhas: LinhaRecibo[], pid: number, cNumOS: string,
): Promise<string | null> {
  const pend = await deps.lerPendente(orderId);
  if (pend === null) return null;
  const criada = Date.parse(pend.criada_em);
  if (!Number.isFinite(criada) || deps.agora() - criada < CARENCIA_RECONCILIACAO_MS) {
    return `${ALTERACAO_OS_RECUSADA}: a troca de preço anterior da OS ${cNumOS} ainda está em andamento — tente de novo em alguns minutos. Nada enviado ao Omie.`;
  }
  const desfecho = await reconciliarAlteracao(deps, pend, linhas, pid, "outra_requisicao");
  if (desfecho === "divergente") {
    return `${ALTERACAO_OS_RECUSADA}: a troca de preço anterior da OS ${cNumOS} não confere com o Omie (nem a nova, nem a antiga) — confira a OS no Omie antes de editar. Nada enviado.`;
  }
  // Reconciliada: a base mudou (aplicada) ou não (descartada) — a tela que abriu antes recarrega pelo preparar (40001).
  return null;
}

/** Cliente mínimo (o SupabaseClient da service_role cabe aqui; o teste injeta um falso que CAPTURA os argumentos). */
export interface ClienteAlteracao {
  rpc(fn: string, args: Record<string, unknown>): PromiseLike<{ data: unknown; error: { code?: string; message?: string } | null }>;
  from(tabela: string): {
    select(cols: string): {
      eq(col: string, v: unknown): {
        eq(col: string, v: unknown): {
          maybeSingle(): PromiseLike<{ data: unknown; error: { code?: string; message?: string } | null }>;
        };
      };
    };
  };
}

function erroRpc(fn: string, error: { code?: string; message?: string }): Error {
  return new Error(`${fn} recusou (${error.code ?? "sem código"}: ${error.message ?? "sem mensagem"})`);
}

export function depsAlteracaoOs(
  supabase: ClienteAlteracao, consultarOS: (pid: number) => Promise<unknown>, agora: () => number = Date.now,
): DepsAlteracaoOs {
  return {
    lerPendente: async (orderId) => {
      const { data, error } = await supabase.from("os_recibo_alteracao").select("id, itens, itens_base, criada_em")
        .eq("order_id", orderId).eq("estado", "preparada").maybeSingle();
      if (error) throw new Error(`não consegui ler a troca de preço pendente (${error.code ?? "sem código"}: ${error.message})`);
      if (data === null || data === undefined) return null;
      const p = data as Record<string, unknown>;
      if (typeof p.id !== "string" || !Array.isArray(p.itens) || !Array.isArray(p.itens_base) || typeof p.criada_em !== "string") {
        throw new Error("troca de preço pendente ilegível");
      }
      return { id: p.id, itens: p.itens as ItemAlterarOs[], itens_base: p.itens_base as ItemAlterarOs[], criada_em: p.criada_em };
    },
    preparar: async ({ orderId, itensBase, itens, total }) => {
      const { data, error } = await supabase.rpc("os_recibo_preparar_alteracao", {
        p_order_id: orderId, p_itens_base: itensBase ?? null, p_itens: itens, p_total: total,
      });
      if (error) throw erroRpc("os_recibo_preparar_alteracao", error);
      const d = (data ?? {}) as Record<string, unknown>;
      if (typeof d.alteracao_id !== "string" || !Array.isArray(d.itens)) {
        throw new Error(`os_recibo_preparar_alteracao não devolveu a intenção (${JSON.stringify(data)})`);
      }
      return { alteracao_id: d.alteracao_id, itens: d.itens as ItemAlterarOs[] };
    },
    resolver: async (id, desfecho, reconciliacao) => {
      const { error } = await supabase.rpc("os_recibo_resolver_alteracao", {
        p_alteracao_id: id, p_desfecho: desfecho, p_reconciliacao: reconciliacao,
      });
      if (error) throw erroRpc("os_recibo_resolver_alteracao", error);
    },
    consultarOS,
    agora,
  };
}
