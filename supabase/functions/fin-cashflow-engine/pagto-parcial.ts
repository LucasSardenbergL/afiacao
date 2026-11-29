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
// Resolvido → o título entra como 'PARCIAL' (o status de baixa parcial que a A1 já trata como aberto)
// com saldo = aberto do Omie. Sem foto legível, foto velha ou aberto fora de (0, valor_documento) → o
// título continua FORA (nunca pelo saldo cheio) e é CONTADO: a confiança cai com o motivo escrito.
import type { SupabaseClient } from "npm:@supabase/supabase-js@2";
import { fetchAllKeyset } from "../_shared/paginate.ts";
import { diaSP, somarDias } from "../_shared/hoje-sp.ts";

export const STATUS_PAGTO_PARCIAL = "PAGTO PARCIAL";
/** O status de baixa parcial que a A1 já conta como aberto (OPEN_TITLE_STATUSES). */
export const STATUS_RESOLVIDO = "PARCIAL";
/** Foto mais velha que isto não é atestado do aberto de hoje — o sync relê o resumo todo dia. */
export const FOTO_MAX_DIAS = 7;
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

export type MotivoNaoResolvido = "sem_codigo" | "sem_foto" | "foto_velha" | "aberto_fora_da_faixa";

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
  const categoria = CATEGORIA[tipo];
  const porCodigo = new Map<number, FotoTitulo[]>();
  for (const f of fotos) {
    if (f.categoria_descricao !== categoria) continue;
    const l = porCodigo.get(f.omie_codigo_lancamento);
    if (l) l.push(f);
    else porCodigo.set(f.omie_codigo_lancamento, [f]);
  }
  const limiteFoto = somarDias(hoje, -FOTO_MAX_DIAS);
  const resumo: ResumoPagtoParcial = {
    titulos: 0,
    resolvidos: 0,
    nao_resolvidos: 0,
    por_motivo: { sem_codigo: 0, sem_foto: 0, foto_velha: 0, aberto_fora_da_faixa: 0 },
  };
  const naoResolvido = (m: MotivoNaoResolvido) => {
    resumo.nao_resolvidos++;
    resumo.por_motivo[m]++;
  };
  const saida = titulos.map((t) => {
    if (t.status_titulo !== STATUS_PAGTO_PARCIAL) return t;
    resumo.titulos++;
    if (t.omie_codigo_lancamento == null) { naoResolvido("sem_codigo"); return t; }
    const foto = fotoVigente(porCodigo.get(t.omie_codigo_lancamento) ?? []);
    if (foto == null) { naoResolvido("sem_foto"); return t; }
    // `+00` (texto do Postgres) → `+00:00`: o Date do JS só aceita o offset com minutos.
    const lido = new Date(foto.resumo_lido_em!.replace(/([+-]\d{2})$/, "$1:00"));
    // Dia de SP da leitura (não o dia UTC do texto): a borda dos 7 dias é a do relógio da empresa.
    if (Number.isNaN(lido.getTime()) || diaSP(lido) < limiteFoto) { naoResolvido("foto_velha"); return t; }
    const aberto = foto.resumo_val_aberto!;
    // Aberto ≈ documento num título 'PAGTO PARCIAL' é CONTRADIÇÃO (houve pagamento, mas a foto diz que nada
    // foi pago): estorno não refletido no status, ou foto inconsistente. Entraria pelo saldo cheio sem aviso
    // — o que este módulo existe para impedir (revisão Caminho B, P2-1). Fica fora e é contado.
    if (!(aberto > 0) || !(t.valor_documento > 0) || aberto >= t.valor_documento - FOLGA) {
      naoResolvido("aberto_fora_da_faixa");
      return t;
    }
    resumo.resolvidos++;
    const saldo = aberto;
    return { ...t, status_titulo: STATUS_RESOLVIDO, saldo, [campoPago]: t.valor_documento - saldo };
  });
  return { titulos: saida, resumo };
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
