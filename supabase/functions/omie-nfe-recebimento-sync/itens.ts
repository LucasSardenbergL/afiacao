// Mapeamento PURO dos itens do `ConsultarRecebimento` (Omie) → linhas de `nfe_recebimento_itens`.
// Separado do index.ts para ser testado no runtime real (itens_test.ts).

interface OmieItemCabec {
  nSequencia?: number;
  cCodigoProduto?: string | null;
  cDescricaoProduto?: string | null;
  cNCM?: string | null;
  cEAN?: string | null;
  cUnidadeNfe?: string | null;
  nQtdeNFe?: number | string | null;
  nPrecoUnit?: number | string | null;
  vTotalItem?: number | string | null;
  nIdProduto?: number | string | null;
  cIgnorarItem?: string | null;
  nFatorConversao?: number | string | null;
}

interface OmieItemAjustes {
  cUnidade?: string | null;
  nQtdeRecebida?: number | string | null;
  cNaoGerarMovEstoque?: string | null;
  nFatorConversao?: number | string | null;
}

export interface OmieRecebimentoItem {
  itensCabec?: OmieItemCabec;
  itensAjustes?: OmieItemAjustes;
  [key: string]: unknown;
}

/** O que o Omie disse sobre a conversão deste item, CRU (Recebimento 1.1). A RPC
 * `importar_nfe_recebimento` decide a quantidade esperada só quando esta evidência CONCORDA com a
 * regra versionada de `produto_conversao_fornecedor` (db/2026-12-14-recebimento-conversao-versionada.sql).
 * Nada aqui tem default: unidade ausente é `null` (nunca "UN"), número só se for número finito. */
export interface EvidenciaOmie {
  unidade_nfe: string | null;
  unidade_estoque: string | null;
  quantidade_recebida: number | null;
  fator: number | null;
  ignorar_item: string | null;
  nao_movimenta: string | null;
}

/** Linha do lote para a RPC `importar_nfe_recebimento`: sem `nfe_recebimento_id` (ela carimba o
 * cabeçalho que valer) e sem `quantidade_conferida`/`status_item` (ela força 0/pendente). */
export interface ItemRecebimentoRow {
  sequencia: number;
  codigo_produto: string | null;
  descricao: string;
  ncm: string | null;
  ean: string | null;
  unidade_nfe: string;
  quantidade_nfe: number;
  valor_unitario: number | null;
  valor_total: number | null;
  unidade_estoque: null;
  quantidade_convertida: null;
  /** LEGADO, ignorado pela RPC desde o 1.1 (ela decide pela conversão). Só existe para a RPC
   * ANTIGA (coluna NOT NULL) seguir importando se esta edge subir antes da migration. */
  quantidade_esperada: number;
  produto_omie_id: number | null;
  evidencia_omie: EvidenciaOmie;
}

function textoOuNulo(v: unknown): string | null {
  if (typeof v !== "string") return null;
  const t = v.trim().toUpperCase();
  return t === "" ? null : t;
}

/** Número JSON finito, ou string numérica do Omie ("3", "0.055556"); qualquer outra coisa é AUSENTE. */
function numeroOuNulo(v: unknown): number | null {
  if (typeof v === "number") return Number.isFinite(v) ? v : null;
  if (typeof v === "string" && /^-?\d+(\.\d+)?$/.test(v.trim())) return Number(v.trim());
  return null;
}

export function evidenciaOmie(item: OmieRecebimentoItem): EvidenciaOmie {
  const cab: OmieItemCabec = item.itensCabec ?? {};
  const aj: OmieItemAjustes = item.itensAjustes ?? {};
  return {
    unidade_nfe: textoOuNulo(cab.cUnidadeNfe),
    unidade_estoque: textoOuNulo(aj.cUnidade),
    quantidade_recebida: numeroOuNulo(aj.nQtdeRecebida),
    fator: numeroOuNulo(aj.nFatorConversao) ?? numeroOuNulo(cab.nFatorConversao),
    ignorar_item: textoOuNulo(cab.cIgnorarItem),
    nao_movimenta: textoOuNulo(aj.cNaoGerarMovEstoque),
  };
}

function smartRound(qty: number): number {
  const rounded = Math.round(qty);
  return Math.abs(qty - rounded) < 0.05 ? rounded : Math.ceil(qty);
}

// `normalizarNcm` mora em `_shared/ncm.ts` (o webhook também a usa, e import entre pastas de função
// não entra no bundle do Lovable); re-exportada aqui para quem já importava deste módulo.
export { normalizarNcm } from "../_shared/ncm.ts";
import { normalizarNcm } from "../_shared/ncm.ts";

export function mapearItensRecebimento(rawItems: OmieRecebimentoItem[]): ItemRecebimentoRow[] {
  return rawItems.map((item, idx) => {
    const iCabec: OmieItemCabec = item.itensCabec ?? (item as unknown as OmieItemCabec);
    const quantidadeNfe = parseFloat(String(iCabec.nQtdeNFe ?? 0));
    return {
      sequencia: iCabec.nSequencia ?? idx + 1,
      codigo_produto: iCabec.cCodigoProduto ?? null,
      descricao: iCabec.cDescricaoProduto ?? "Item",
      ncm: normalizarNcm(iCabec.cNCM),
      ean: iCabec.cEAN ?? null,
      unidade_nfe: iCabec.cUnidadeNfe ?? "UN",
      quantidade_nfe: quantidadeNfe,
      valor_unitario: iCabec.nPrecoUnit ? parseFloat(String(iCabec.nPrecoUnit)) : null,
      valor_total: iCabec.vTotalItem ? parseFloat(String(iCabec.vTotalItem)) : null,
      unidade_estoque: null,
      quantidade_convertida: null,
      quantidade_esperada: smartRound(quantidadeNfe),
      produto_omie_id: iCabec.nIdProduto ? parseInt(String(iCabec.nIdProduto)) : null,
      evidencia_omie: evidenciaOmie(item),
    };
  });
}
