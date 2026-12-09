/**
 * Carga dos POs ENCERRADOS no Omie sem NF (pedido 4557) — publicação, espelho e NFs órfãs. Saiu do `index.ts` na v1.17
 * (revisão Fable P2 #3) para a FIAÇÃO das consultas ter teste que a execute: sabotar o `.lt(0)` das órfãs ou a prova
 * da publicação deixava a suíte verde, porque só a função pura `encerradosSemNf` era testada.
 *
 * Fail-closed: erro de leitura LANÇA (o `fetchAll` lança `FalhaLeituraCritica`); sem prova da publicação o conjunto
 * volta, mas `pedidosAReconciliar` não age sem `prova`.
 */
import { fetchAll } from "../_shared/paginate.ts";
import type { ErroPostgrest } from "../_shared/leitura-critica.ts";
import { encerradosSemNf, type NfOrfaLida, type PoEspelhoLido, type PublicacaoEncerrados } from "./varredura.ts";

/** O recorte do query builder do supabase-js que esta carga usa — estrutural, para o teste passar um dublê. */
export interface ConsultaLeitura {
  select(colunas: string): ConsultaLeitura;
  eq(coluna: string, valor: unknown): ConsultaLeitura;
  in(coluna: string, valores: readonly unknown[]): ConsultaLeitura;
  not(coluna: string, operador: string, valor: unknown): ConsultaLeitura;
  lt(coluna: string, valor: unknown): ConsultaLeitura;
  order(coluna: string, opcoes: { ascending: boolean }): ConsultaLeitura;
  range(de: number, ate: number): PromiseLike<{ data: unknown[] | null; error: ErroPostgrest | null }>;
  maybeSingle(): PromiseLike<{ data: unknown; error: { message: string } | null }>;
}
export interface DbLeitura {
  from(tabela: string): ConsultaLeitura;
}

export interface CargaEncerrados {
  encerrados: Set<string>;
  prova: { seq: number; publicado_em: string } | null;
}

/** A prova que a trilha grava: `seq` inteiro positivo e `publicado_em` presente. `Number(null)`/`Number("")` é 0 —
 *  número fabricado na auditoria (Fable P2 #1) —, então ausente/vazio/não inteiro/≤0 ⇒ sem prova. */
export function provaDaPublicacao(p: PublicacaoEncerrados | null): CargaEncerrados["prova"] {
  if (!p || p.seq === null || p.seq === undefined || String(p.seq).trim() === "") return null;
  const seq = Number(p.seq);
  if (!Number.isInteger(seq) || seq <= 0) return null;
  if (!p.publicado_em || String(p.publicado_em).trim() === "") return null;
  return { seq, publicado_em: p.publicado_em };
}

export async function carregarEncerrados(db: DbLeitura, poIds: readonly string[], agoraMs: number): Promise<CargaEncerrados> {
  const { data: pub, error: errPub } = await db.from("reposicao_encerrados_omie_publicacao")
    .select("seq, status, habilitado, publicado_em").eq("empresa", "OBEN").maybeSingle();
  if (errPub) throw new Error(`Leitura da publicação de encerrados: ${errPub.message}`);
  const espelho = poIds.length === 0 ? [] : await fetchAll<PoEspelhoLido>(
    (de, ate) => db.from("purchase_orders_tracking")
      .select("omie_codigo_pedido, fornecedor_codigo_omie, t1_data_pedido, encerrado_omie_em, t2_data_faturamento, t4_data_recebimento, nfe_numero")
      .eq("empresa", "OBEN").in("omie_codigo_pedido", poIds).not("encerrado_omie_em", "is", null)
      .order("omie_codigo_pedido", { ascending: true }).range(de, ate) as PromiseLike<{ data: PoEspelhoLido[] | null; error: ErroPostgrest | null }>,
    "varrer-portal:po-encerrados",
  );
  // v1.16: NFs ÓRFÃS (sem vínculo a PO: `omie_codigo_pedido < 0`) dos fornecedores desses POs — a mercadoria pode ter
  // vindo por elas.
  const fornecedores = [...new Set(espelho.map((l) => l.fornecedor_codigo_omie).filter((f) => f !== null).map(String))];
  const orfas = fornecedores.length === 0 ? [] : await fetchAll<NfOrfaLida>(
    (de, ate) => db.from("purchase_orders_tracking")
      .select("omie_codigo_pedido, fornecedor_codigo_omie, t2_data_faturamento, t4_data_recebimento")
      .eq("empresa", "OBEN").lt("omie_codigo_pedido", 0).in("fornecedor_codigo_omie", fornecedores)
      .order("omie_codigo_pedido", { ascending: true }).range(de, ate) as PromiseLike<{ data: NfOrfaLida[] | null; error: ErroPostgrest | null }>,
    "varrer-portal:nf-orfas",
  );
  const p = pub as PublicacaoEncerrados | null;
  return { encerrados: encerradosSemNf(p, espelho, agoraMs, orfas), prova: provaDaPublicacao(p) };
}
