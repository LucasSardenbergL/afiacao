// Títulos com status_titulo 'PAGTO PARCIAL' (A1 v2.12).
//
// O furo: o Omie marca o título pago em parte como 'PAGTO PARCIAL', mas o ListarContas* não manda o
// valor já pago — o sync grava `valor_recebido`/`valor_pago` = 0 e o `saldo` (coluna GERADA,
// valor_documento − pago) sai CHEIO. Por isso o status ficou fora de OPEN_TITLE_STATUSES de propósito
// (somar o saldo cheio superestima). Só que fora do conjunto o título SUMIA da projeção e da NCG:
// 48 CRs e 3 CPs em prod em 28/11, nas três empresas.
//
// A verdade do valor aberto está em `fin_movimentacoes`: cada linha da ótica de título
// (categoria CONTA_A_RECEBER / CONTA_A_PAGAR) traz o resumo do Omie lido em `resumo_lido_em`
// (`resumo_val_pago` acumulado + `resumo_val_aberto`). A foto que vale é a lida por ÚLTIMO; as
// antigas (da emissão, 100% aberto) são o estado de antes do pagamento. Medido em prod (28/11): nas 51,
// pago + aberto = valor do documento, e "último lido" = "último movimento".
//
// Desde a v1.24 do `omie-financeiro` o SYNC grava o pago atestado na origem com esta mesma regra
// (`aplicarPagoAtestado`); a A1 segue resolvendo pela foto — o resultado é o mesmo, sem desconto duplo.
//
// Resolvido → o título entra como 'PARCIAL' (o status de baixa parcial que a A1 já trata como aberto)
// com saldo = aberto do Omie. Sem foto legível, foto velha ou aberto fora de (0, valor_documento) → o
// título continua FORA (nunca pelo saldo cheio) e é CONTADO: a confiança cai com o motivo escrito.
import type { SupabaseClient } from "npm:@supabase/supabase-js@2";
import { fetchAllKeyset } from "./paginate.ts";
import { diaSP, somarDias } from "./hoje-sp.ts";

export const STATUS_PAGTO_PARCIAL = "PAGTO PARCIAL";
/** O status de baixa parcial que a A1 já conta como aberto (OPEN_TITLE_STATUSES). */
export const STATUS_RESOLVIDO = "PARCIAL";
/** Foto mais velha que isto não é atestado do aberto de hoje — o sync relê o resumo todo dia. */
const FOTO_MAX_DIAS = 7;
/** Folga de centavos: aberto a menos de 1 centavo do documento conta como "nada pago" (contradição). */
const FOLGA = 0.01;
/** Códigos por requisição no `.in()` — mantém a URL curta. */
const LOTE_CODIGOS = 100;

export type TipoTitulo = "CR" | "CP";
const CATEGORIA: Record<TipoTitulo, string> = { CR: "CONTA_A_RECEBER", CP: "CONTA_A_PAGAR" };

export type FotoTitulo = {
  omie_codigo_lancamento: number;
  categoria_descricao: string | null;
  resumo_val_aberto: number | null;
  resumo_lido_em: string | null;
  data_movimento: string | null;
};

type TituloBase = {
  status_titulo: string;
  saldo: number;
  valor_documento: number;
  omie_codigo_lancamento: number | null;
};

type MotivoNaoResolvido = "sem_codigo" | "sem_foto" | "foto_velha" | "aberto_fora_da_faixa";

export type ResumoPagtoParcial = {
  titulos: number;
  resolvidos: number;
  nao_resolvidos: number;
  por_motivo: Record<MotivoNaoResolvido, number>;
};

/** Códigos Omie dos títulos 'PAGTO PARCIAL' (sem repetição). */
export function codigosPagtoParcial(titulos: readonly TituloBase[]): number[] {
  const s = new Set<number>();
  for (const t of titulos) {
    if (t.status_titulo === STATUS_PAGTO_PARCIAL && t.omie_codigo_lancamento != null) s.add(t.omie_codigo_lancamento);
  }
  return [...s];
}

/** A foto lida por último (desempate: o movimento mais recente) com aberto numérico finito. */
function fotoVigente(fotos: readonly FotoTitulo[]): FotoTitulo | null {
  let melhor: FotoTitulo | null = null;
  for (const f of fotos) {
    if (f.resumo_lido_em == null || typeof f.resumo_val_aberto !== "number" || !Number.isFinite(f.resumo_val_aberto)) continue;
    if (
      melhor == null ||
      f.resumo_lido_em > melhor.resumo_lido_em! ||
      (f.resumo_lido_em === melhor.resumo_lido_em && (f.data_movimento ?? "") > (melhor.data_movimento ?? ""))
    ) melhor = f;
  }
  return melhor;
}

/**
 * Devolve os títulos com os 'PAGTO PARCIAL' resolvidos (status 'PARCIAL', saldo = aberto do Omie,
 * pago = documento − aberto). Risco residual aceito: um 2º pagamento parcial ainda não relido pelo sync deixa
 * a foto com o aberto anterior (maior) por até FOTO_MAX_DIAS. Os não resolvidos ficam como estão — fora do conjunto aberto.
 * `hoje` = dia de SP (YYYY-MM-DD). Não muta a entrada.
 */
export function resolverPagtoParcial<T extends TituloBase>(
  titulos: readonly T[],
  fotos: readonly FotoTitulo[],
  tipo: TipoTitulo,
  hoje: string,
  campoPago: keyof T & ("valor_recebido" | "valor_pago"),
): { titulos: T[]; resumo: ResumoPagtoParcial } {
  const porCodigo = fotosPorCodigo(fotos, tipo);
  const limiteFoto = somarDias(hoje, -FOTO_MAX_DIAS);
  const resumo = novoResumoPagtoParcial();
  const saida = titulos.map((t) => {
    if (t.status_titulo !== STATUS_PAGTO_PARCIAL) return t;
    const a = avaliarPagtoParcial(t, porCodigo, limiteFoto);
    contar(resumo, a);
    if (!a.ok) return t;
    const saldo = a.aberto;
    return { ...t, status_titulo: STATUS_RESOLVIDO, saldo, [campoPago]: t.valor_documento - saldo };
  });
  return { titulos: saida, resumo };
}

export function novoResumoPagtoParcial(): ResumoPagtoParcial {
  return {
    titulos: 0,
    resolvidos: 0,
    nao_resolvidos: 0,
    por_motivo: { sem_codigo: 0, sem_foto: 0, foto_velha: 0, aberto_fora_da_faixa: 0 },
  };
}

/** Acumula `r` em `acc` (o sync soma as páginas de um run). Muta `acc`. */
export function somarResumoPagtoParcial(acc: ResumoPagtoParcial, r: ResumoPagtoParcial): ResumoPagtoParcial {
  acc.titulos += r.titulos;
  acc.resolvidos += r.resolvidos;
  acc.nao_resolvidos += r.nao_resolvidos;
  for (const m of Object.keys(acc.por_motivo) as MotivoNaoResolvido[]) acc.por_motivo[m] += r.por_motivo[m];
  return acc;
}

type Avaliacao = { ok: true; aberto: number } | { ok: false; motivo: MotivoNaoResolvido };

function contar(resumo: ResumoPagtoParcial, a: Avaliacao): void {
  resumo.titulos++;
  if (a.ok) { resumo.resolvidos++; return; }
  resumo.nao_resolvidos++;
  resumo.por_motivo[a.motivo]++;
}

function fotosPorCodigo(fotos: readonly FotoTitulo[], tipo: TipoTitulo): Map<number, FotoTitulo[]> {
  const categoria = CATEGORIA[tipo];
  const porCodigo = new Map<number, FotoTitulo[]>();
  for (const f of fotos) {
    if (f.categoria_descricao !== categoria) continue;
    const l = porCodigo.get(f.omie_codigo_lancamento);
    if (l) l.push(f);
    else porCodigo.set(f.omie_codigo_lancamento, [f]);
  }
  return porCodigo;
}

/** Dia SP da leitura da foto (`+00` do Postgres → `+00:00`), ou null se ilegível. */
function diaSPDaLeitura(resumoLidoEm: string): string | null {
  // `+00` (texto do Postgres) → `+00:00`: o Date do JS só aceita o offset com minutos.
  const lido = new Date(resumoLidoEm.replace(/([+-]\d{2})$/, "$1:00"));
  return Number.isNaN(lido.getTime()) ? null : diaSP(lido);
}

/**
 * Re-foto (`omie-financeiro` v1.26): os códigos cuja foto vigente é mais velha que `aposDias` dias SP
 * (ou que não têm foto legível) — os que o passe dirigido do sync de movimentos relê do Omie por título.
 *
 * Por quê: o incremental de `syncMovimentacoes` só grava movimentos com `data_movimento` nos últimos 3
 * meses. Um PAGTO PARCIAL cujo último pagamento é mais antigo que isso nunca tem a foto relida, e com
 * FOTO_MAX_DIAS ela vence — o pago vira NULL no sync e o título sai da A1 (23 de 49 em 05/12/2026).
 * A regra `foto_velha` NÃO muda: a foto volta a ser fresca porque foi LIDA de novo, não por presunção.
 * `aposDias` < FOTO_MAX_DIAS deixa folga para ciclos que falharem. Sem repetição; não muta a entrada.
 */
export function codigosComFotoVencendo(
  codigos: readonly number[],
  fotos: readonly FotoTitulo[],
  tipo: TipoTitulo,
  hoje: string,
  aposDias: number,
): number[] {
  if (!(aposDias >= 0 && aposDias < FOTO_MAX_DIAS)) throw new Error(`aposDias fora de [0, ${FOTO_MAX_DIAS}): ${aposDias}`);
  const porCodigo = fotosPorCodigo(fotos, tipo);
  const limite = somarDias(hoje, -aposDias);
  const saida = new Set<number>();
  for (const cod of codigos) {
    const foto = fotoVigente(porCodigo.get(cod) ?? []);
    const dia = foto == null ? null : diaSPDaLeitura(foto.resumo_lido_em!);
    if (dia == null || dia < limite) saida.add(cod);
  }
  return [...saida];
}

/** A regra única (A1 e sync): o aberto atestado do título 'PAGTO PARCIAL', ou o motivo de não haver. */
function avaliarPagtoParcial(
  t: { valor_documento: number | null; omie_codigo_lancamento: number | null },
  porCodigo: ReadonlyMap<number, FotoTitulo[]>,
  limiteFoto: string,
): Avaliacao {
  if (t.omie_codigo_lancamento == null) return { ok: false, motivo: "sem_codigo" };
  const foto = fotoVigente(porCodigo.get(t.omie_codigo_lancamento) ?? []);
  if (foto == null) return { ok: false, motivo: "sem_foto" };
  // Dia de SP da leitura (não o dia UTC do texto): a borda dos 7 dias é a do relógio da empresa.
  const diaLido = diaSPDaLeitura(foto.resumo_lido_em!);
  if (diaLido == null || diaLido < limiteFoto) return { ok: false, motivo: "foto_velha" };
  const aberto = foto.resumo_val_aberto!;
  const doc = t.valor_documento;
  // Aberto ≈ documento num título 'PAGTO PARCIAL' é CONTRADIÇÃO (houve pagamento, mas a foto diz que nada
  // foi pago): estorno não refletido no status, ou foto inconsistente. Entraria pelo saldo cheio sem aviso
  // — o que este módulo existe para impedir (revisão Caminho B, P2-1). Fica fora e é contado.
  if (!(aberto > 0) || typeof doc !== "number" || !(doc > 0) || aberto >= doc - FOLGA) {
    return { ok: false, motivo: "aberto_fora_da_faixa" };
  }
  return { ok: true, aberto };
}

/**
 * SYNC (`omie-financeiro` v1.24): o valor pago dos 'PAGTO PARCIAL' de UMA página, gravado na origem pelo
 * próprio sync — o escritor único de `valor_recebido`/`valor_pago` (um 2º writer seria sobrescrito pelo
 * upsert seguinte). Resolvido → pago = documento − aberto, em centavos (o `saldo` GERADO fica = aberto).
 * Não resolvido → `null` = "indeterminado", nunca 0 ("nada pago", o que o status desmente). O `saldo` gerado
 * faz COALESCE(pago, 0) e continua CHEIO nesse caso, como antes — por isso o STATUS fica 'PAGTO PARCIAL' no
 * espelho: é por ele que a trava de crédito e o painel seguram o valor como desconhecido.
 * Omitir a coluna no não resolvido deixaria o pago de uma foto VENCIDA valendo para sempre.
 * Títulos de outro status passam intactos. Não muta a entrada.
 */
/** O mínimo que uma linha do sync precisa ter para o atestado. */
export type LinhaSyncPagtoParcial = { status_titulo: string; valor_documento: number | null; omie_codigo_lancamento?: unknown };

export function aplicarPagoAtestado<T extends LinhaSyncPagtoParcial>(
  rows: readonly T[],
  fotos: readonly FotoTitulo[],
  tipo: TipoTitulo,
  hoje: string,
  campoPago: "valor_recebido" | "valor_pago",
): { rows: T[]; resumo: ResumoPagtoParcial } {
  const porCodigo = fotosPorCodigo(fotos, tipo);
  const limiteFoto = somarDias(hoje, -FOTO_MAX_DIAS);
  const resumo = novoResumoPagtoParcial();
  const saida = rows.map((r) => {
    if (r.status_titulo !== STATUS_PAGTO_PARCIAL) return r;
    const cod = r.omie_codigo_lancamento == null ? null : Number(r.omie_codigo_lancamento);
    const a = avaliarPagtoParcial(
      { valor_documento: r.valor_documento, omie_codigo_lancamento: cod != null && Number.isFinite(cod) ? cod : null },
      porCodigo,
      limiteFoto,
    );
    contar(resumo, a);
    // `a.ok` garante documento numérico > 0.
    const pago = a.ok ? Math.round(((r.valor_documento as number) - a.aberto) * 100) / 100 : null;
    return { ...r, [campoPago]: pago };
  });
  return { rows: saida, resumo };
}

/** Códigos dos 'PAGTO PARCIAL' de linhas do sync (código pode chegar como string do Omie). */
export function codigosPagtoParcialSync(
  rows: readonly { status_titulo: string; omie_codigo_lancamento?: unknown }[],
): number[] {
  const s = new Set<number>();
  for (const r of rows) {
    const c = Number(r.omie_codigo_lancamento);
    if (r.status_titulo === STATUS_PAGTO_PARCIAL && r.omie_codigo_lancamento != null && Number.isFinite(c)) s.add(c);
  }
  return [...s];
}

/** Frase para `confianca_dados.motivos`, ou null quando todos resolveram. */
export function motivoPagtoParcial(tipo: TipoTitulo, r: ResumoPagtoParcial): string | null {
  if (r.nao_resolvidos === 0) return null;
  const nome = tipo === "CR" ? "a receber" : "a pagar";
  return `${r.nao_resolvidos} de ${r.titulos} título(s) ${nome} com pagamento parcial sem valor aberto atestado pelo Omie ficaram FORA da projeção e da NCG.`;
}

/**
 * Lê as fotos de resumo dos códigos pedidos. Erro LANÇA (FalhaLeituraCritica via fetchAllKeyset):
 * tratar falha como "sem foto" tiraria os títulos em silêncio — é o furo que este módulo fecha.
 */
export async function carregarFotosPagtoParcial(
  supabase: SupabaseClient,
  company: string,
  codigos: readonly number[],
): Promise<FotoTitulo[]> {
  const out: FotoTitulo[] = [];
  for (let i = 0; i < codigos.length; i += LOTE_CODIGOS) {
    const lote = codigos.slice(i, i + LOTE_CODIGOS);
    const linhas = await fetchAllKeyset<Record<string, unknown>, string>((cursor, limite) => {
      const base = supabase.from("fin_movimentacoes")
        .select("id, omie_codigo_lancamento, categoria_descricao, resumo_val_aberto, resumo_lido_em, data_movimento")
        .eq("company", company)
        .in("omie_codigo_lancamento", lote)
        .not("resumo_val_aberto", "is", null)
        .order("id", { ascending: true })
        .limit(limite);
      return cursor === null ? base : base.gt("id", cursor);
    }, (l) => l.id as string, "fin_movimentacoes (pagto parcial)");
    for (const l of linhas) {
      out.push({
        omie_codigo_lancamento: Number(l.omie_codigo_lancamento),
        categoria_descricao: (l.categoria_descricao as string | null) ?? null,
        resumo_val_aberto: l.resumo_val_aberto == null ? null : Number(l.resumo_val_aberto),
        resumo_lido_em: (l.resumo_lido_em as string | null) ?? null,
        data_movimento: (l.data_movimento as string | null) ?? null,
      });
    }
  }
  return out;
}
