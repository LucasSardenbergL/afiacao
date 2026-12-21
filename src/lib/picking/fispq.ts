// FISPQ por QR (Picking & Estoque, I1). Borda das RPCs `fispq_*` (migration 20261213201731).
// Desenho: docs/superpowers/specs/2026-12-13-i1-fispq-por-qr-design.md
//
// A forma do jsonb é lida campo a campo: chave AUSENTE ou tipo trocado LANÇA (cai no isError do
// react-query → a tela diz "não consegui verificar"), NUNCA vira "sem FISPQ". Ausente ≠ vazio:
// "sem FISPQ cadastrada" só aparece quando o servidor respondeu `fispq: null` explicitamente.
import { supabase } from "@/integrations/supabase/client";
import type { Json } from "@/integrations/supabase/types";
import { ilikeContainsPattern, ilikeOr } from "@/lib/postgrest";

export type ContaFispq = "oben" | "colacor";
export type OrigemFispq = "qr" | "separacao" | "admin";

export const CONTAS_FISPQ: readonly ContaFispq[] = ["oben", "colacor"] as const;
export const ROTULO_CONTA: Record<ContaFispq, string> = { oben: "Oben", colacor: "Colacor" };
/** Empresa padrão das telas de FISPQ: Oben (a Colacor SC não tem estoque físico — abrir em Colacor era armadilha). */
export const CONTA_PADRAO_FISPQ: ContaFispq = "oben";
export const chaveSku = (s: { conta: ContaFispq; omieCodigoProduto: number }) => `${s.conta}:${s.omieCodigoProduto}`;

/** Bucket PRIVADO onde o PDF vive (prefixo `fispq/`); abre só por signed URL. */
const BUCKET_FISPQ = "knowledge-base";
const VALIDADE_LINK_S = 10 * 60;

interface FispqVigente {
  id: string;
  vinculoId: string;
  arquivoPath: string;
  produtoNome: string;
  fabricante: string | null;
  revisaoEm: string;
}

interface ProdutoFispq {
  codigo: string | null;
  descricao: string | null;
  ativo: boolean;
}

/** O que a consulta de UM SKU pode dar. */
export type ConsultaFispq =
  | { tipo: "sku_inexistente" }
  | { tipo: "sem_fispq"; produto: ProdutoFispq }
  | { tipo: "com_fispq"; produto: ProdutoFispq; fispq: FispqVigente };

type Obj = { [k: string]: Json | undefined };
const ehObj = (v: Json | undefined): v is Obj => typeof v === "object" && v !== null && !Array.isArray(v);

function campo(o: Obj, k: string, onde: string): Json {
  const v = o[k];
  if (v === undefined) throw new Error(`${onde}: sem "${k}"`);
  return v;
}
function texto(o: Obj, k: string, onde: string): string {
  const v = campo(o, k, onde);
  if (typeof v !== "string") throw new Error(`${onde}: "${k}" não é texto`);
  return v;
}
function textoOuNulo(o: Obj, k: string, onde: string): string | null {
  const v = campo(o, k, onde);
  if (v !== null && typeof v !== "string") throw new Error(`${onde}: "${k}" não é texto`);
  return v;
}

/** Lê o jsonb de `fispq_consultar`. Forma desconhecida LANÇA. */
export function lerConsultaFispq(bruto: Json): ConsultaFispq {
  const onde = "fispq_consultar";
  if (!ehObj(bruto)) throw new Error(`${onde}: resposta não é objeto`);
  const p = campo(bruto, "produto", onde);
  const f = campo(bruto, "fispq", onde);
  if (p === null) {
    if (f !== null) throw new Error(`${onde}: FISPQ sem produto`);
    return { tipo: "sku_inexistente" };
  }
  if (!ehObj(p)) throw new Error(`${onde}: "produto" não é objeto`);
  const ativo = campo(p, "ativo", `${onde}.produto`);
  if (typeof ativo !== "boolean") throw new Error(`${onde}.produto: "ativo" não é booleano`);
  const produto: ProdutoFispq = {
    codigo: textoOuNulo(p, "codigo", `${onde}.produto`),
    descricao: textoOuNulo(p, "descricao", `${onde}.produto`),
    ativo,
  };
  if (f === null) return { tipo: "sem_fispq", produto };
  if (!ehObj(f)) throw new Error(`${onde}: "fispq" não é objeto`);
  const o = `${onde}.fispq`;
  return {
    tipo: "com_fispq",
    produto,
    fispq: {
      id: texto(f, "id", o),
      vinculoId: texto(f, "vinculo_id", o),
      arquivoPath: texto(f, "arquivo_path", o),
      produtoNome: texto(f, "produto_nome", o),
      fabricante: textoOuNulo(f, "fabricante", o),
      revisaoEm: texto(f, "revisao_em", o),
    },
  };
}

export function ehContaFispq(v: string | undefined): v is ContaFispq {
  return v === "oben" || v === "colacor";
}

/** Código Omie do produto vindo da URL: só inteiro positivo, senão null (rota inválida). */
export function lerCodigoProduto(v: string | undefined): number | null {
  if (!v || !/^\d{1,18}$/.test(v)) return null;
  const n = Number(v);
  return Number.isSafeInteger(n) && n > 0 ? n : null;
}

/** Caminho da tela da FISPQ de um SKU (o que o QR codifica, com a origem). */
export function caminhoFispq(conta: ContaFispq, omieCodigoProduto: number, origem: OrigemFispq = "qr"): string {
  return `/admin/estoque/fispq/${conta}/${omieCodigoProduto}?origem=${origem}`;
}

/** URL absoluta para o QR. Só conta + código Omie — nada interno além do que a rota já exige login para ver. */
export function urlQrFispq(origem: string, conta: ContaFispq, omieCodigoProduto: number): string {
  return `${origem.replace(/\/$/, "")}${caminhoFispq(conta, omieCodigoProduto, "qr")}`;
}

export function lerOrigem(v: string | null): OrigemFispq {
  return v === "separacao" || v === "admin" ? v : "qr";
}

/** Data de revisão (`YYYY-MM-DD`) em pt-BR sem passar por fuso. */
export function formatarRevisao(iso: string): string {
  const m = /^(\d{4})-(\d{2})-(\d{2})/.exec(iso);
  return m ? `${m[3]}/${m[2]}/${m[1]}` : iso;
}

// ── chamadas ────────────────────────────────────────────────────────────────

type RpcFn = (fn: string, args?: Record<string, unknown>) => Promise<{ data: Json | null; error: { message: string } | null }>;
const rpc = (fn: string, args?: Record<string, unknown>) => (supabase.rpc as unknown as RpcFn)(fn, args);

export async function consultarFispq(conta: ContaFispq, omieCodigoProduto: number, origem: OrigemFispq): Promise<ConsultaFispq> {
  const { data, error } = await rpc("fispq_consultar", {
    p_account: conta,
    p_omie_codigo_produto: omieCodigoProduto,
    p_origem: origem,
  });
  if (error) throw new Error(error.message);
  return lerConsultaFispq(data as Json);
}

export async function linkAssinadoFispq(arquivoPath: string): Promise<string> {
  const { data, error } = await supabase.storage.from(BUCKET_FISPQ).createSignedUrl(arquivoPath, VALIDADE_LINK_S);
  if (error || !data?.signedUrl) throw new Error(error?.message ?? "Não consegui gerar o link da FISPQ");
  return data.signedUrl;
}

export interface CoberturaFispq {
  conta: ContaFispq;
  skusAtivos: number;
  skusComFispq: number;
  consultas30d: number;
  consultasSemFispq30d: number;
}

function inteiro(o: Obj, k: string, onde: string): number {
  const v = campo(o, k, onde);
  const n = typeof v === "number" ? v : typeof v === "string" && /^\d+$/.test(v) ? Number(v) : NaN;
  if (!Number.isFinite(n)) throw new Error(`${onde}: "${k}" não é número`);
  return n;
}

export function lerCobertura(bruto: Json): CoberturaFispq[] {
  if (!Array.isArray(bruto)) throw new Error("fispq_cobertura: não é lista");
  return bruto.map((l) => {
    if (!ehObj(l)) throw new Error("fispq_cobertura: linha não é objeto");
    const conta = texto(l, "account", "fispq_cobertura");
    if (!ehContaFispq(conta)) throw new Error(`fispq_cobertura: conta desconhecida ${conta}`);
    return {
      conta,
      skusAtivos: inteiro(l, "skus_ativos", "fispq_cobertura"),
      skusComFispq: inteiro(l, "skus_com_fispq", "fispq_cobertura"),
      consultas30d: inteiro(l, "consultas_30d", "fispq_cobertura"),
      consultasSemFispq30d: inteiro(l, "consultas_sem_fispq_30d", "fispq_cobertura"),
    };
  });
}

export async function lerCoberturaFispq(): Promise<CoberturaFispq[]> {
  const { data, error } = await rpc("fispq_cobertura");
  if (error) throw new Error(error.message);
  return lerCobertura(data as Json);
}

export interface VinculoFispq {
  vinculoId: string;
  conta: ContaFispq;
  omieCodigoProduto: number;
  codigo: string | null;
  descricao: string | null;
  produtoNome: string;
  fabricante: string | null;
  revisaoEm: string;
}

export function lerVigentes(bruto: Json): VinculoFispq[] {
  if (!Array.isArray(bruto)) throw new Error("fispq_listar_vigentes: não é lista");
  const onde = "fispq_listar_vigentes";
  return bruto.map((l) => {
    if (!ehObj(l)) throw new Error(`${onde}: linha não é objeto`);
    const conta = texto(l, "account", onde);
    if (!ehContaFispq(conta)) throw new Error(`${onde}: conta desconhecida ${conta}`);
    return {
      vinculoId: texto(l, "vinculo_id", onde),
      conta,
      omieCodigoProduto: inteiro(l, "omie_codigo_produto", onde),
      codigo: textoOuNulo(l, "codigo", onde),
      descricao: textoOuNulo(l, "descricao", onde),
      produtoNome: texto(l, "produto_nome", onde),
      fabricante: textoOuNulo(l, "fabricante", onde),
      revisaoEm: texto(l, "revisao_em", onde),
    };
  });
}

export async function listarFispqVigentes(): Promise<VinculoFispq[]> {
  const { data, error } = await rpc("fispq_listar_vigentes");
  if (error) throw new Error(error.message);
  return lerVigentes(data as Json);
}

export interface SkuBusca {
  conta: ContaFispq;
  omieCodigoProduto: number;
  codigo: string | null;
  descricao: string | null;
}

/** Busca SKUs ativos por código/descrição (para cadastrar FISPQ ou imprimir etiqueta). */
export async function buscarSkus(conta: ContaFispq, termo: string): Promise<SkuBusca[]> {
  const t = termo.trim();
  if (t.length < 2) return [];
  const { data, error } = await supabase
    .from("omie_products")
    .select("omie_codigo_produto, codigo, descricao")
    .eq("account", conta)
    .eq("ativo", true)
    .or(ilikeOr(["codigo", "descricao"], t))
    .order("descricao", { ascending: true })
    .limit(50);
  if (error) throw new Error(error.message);
  return (data ?? []).map((p) => ({
    conta,
    omieCodigoProduto: Number(p.omie_codigo_produto),
    codigo: p.codigo,
    descricao: p.descricao,
  }));
}

/** Teto da busca por código: atingir o teto = conjunto incompleto → a tela trata como ambíguo. */
export const TETO_BUSCA_CODIGO = 200;

/**
 * SKUs ATIVOS cuja descrição contém o código lido da FISPQ (candidatos para `casarCodigoComSkus`).
 * O código já passou pelo padrão `[A-Z]+.\d+(.X)*` (sem `%`/`_`), então o ILIKE é literal.
 */
export async function buscarSkusPorCodigo(conta: ContaFispq, codigo: string): Promise<SkuBusca[]> {
  const padrao = /^[A-Z0-9.]+$/.test(codigo) ? ilikeContainsPattern(codigo) : null;
  if (!padrao) throw new Error("código fora do padrão");
  const { data, error } = await supabase
    .from("omie_products")
    .select("omie_codigo_produto, codigo, descricao")
    .eq("account", conta)
    .eq("ativo", true)
    .ilike("descricao", padrao)
    .order("descricao", { ascending: true })
    .limit(TETO_BUSCA_CODIGO);
  if (error) throw new Error(error.message);
  return (data ?? []).map((p) => ({
    conta,
    omieCodigoProduto: Number(p.omie_codigo_produto),
    codigo: p.codigo,
    descricao: p.descricao,
  }));
}

export interface RegistroFispq {
  arquivo: File;
  produtoNome: string;
  fabricante: string;
  revisaoEm: string;
  skus: Pick<SkuBusca, "conta" | "omieCodigoProduto">[];
}

/** Sobe o PDF para `fispq/` e registra (RPC master). Retorna quantos SKUs ficaram vinculados. */
export async function registrarFispq(r: RegistroFispq): Promise<number> {
  if (r.arquivo.type && r.arquivo.type !== "application/pdf") throw new Error("A FISPQ precisa ser um PDF");
  const path = `fispq/${crypto.randomUUID()}.pdf`;
  const { error: upErr } = await supabase.storage
    .from(BUCKET_FISPQ)
    .upload(path, r.arquivo, { contentType: "application/pdf", upsert: false });
  if (upErr) throw new Error(upErr.message);
  const { data, error } = await rpc("fispq_registrar", {
    p_arquivo_path: path,
    p_produto_nome: r.produtoNome,
    p_fabricante: r.fabricante,
    p_revisao_em: r.revisaoEm,
    p_produtos: r.skus.map((s) => ({ account: s.conta, omie_codigo_produto: s.omieCodigoProduto })),
  });
  if (error) throw new Error(error.message);
  if (!ehObj(data as Json)) throw new Error("fispq_registrar: resposta não é objeto");
  return inteiro(data as Obj, "skus", "fispq_registrar");
}

export async function desvincularFispq(vinculoId: string): Promise<boolean> {
  const { data, error } = await rpc("fispq_desvincular", { p_vinculo_id: vinculoId });
  if (error) throw new Error(error.message);
  if (typeof data !== "boolean") throw new Error("fispq_desvincular: resposta não é booleana");
  return data;
}
