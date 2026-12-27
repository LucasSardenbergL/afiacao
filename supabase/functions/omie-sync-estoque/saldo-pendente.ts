// "A caminho" da COLACOR pelo ListarSaldoPendente — puro: o transporte entra por parâmetro. Morava no index.ts, e o teste
// recortava a função por texto. Codex retroativo do #4847 (2026-12-26): a varredura aceitava como completa a resposta
// truncada, repetida ou `{}`, e a quantidade ausente virava 0. Tudo aqui é fail-closed: na dúvida LANÇA, e o run não
// publica nada (o par anterior fica). Dormente: em 25/12/2026 a COLACOR tinha 0 SKU habilitado.
import { avaliarPagina, proximoTotalPaginas } from "../_shared/omie-paginacao.ts";

// Teto anti-runaway: 200 × 500/pág = 100k linhas de saldo >> realidade COLACOR.
const MAX_PAGINAS_SALDO_PENDENTE = 200;

export interface OmieSaldoPendenteItem {
  id_prod?: number | string;
  qtde_entrada?: number | string | null;
  [k: string]: unknown;
}

export interface OmieSaldoPendenteResponse {
  pagina?: number;
  total_de_paginas?: number;
  registros?: number;
  total_de_registros?: number;
  saldo_pendente_lista?: OmieSaldoPendenteItem[];
  faultcode?: string;
  faultstring?: string;
}

export interface SaldoPendente {
  pendente: Map<string, number>;
  pendenteMembros: Map<string, number>;
  /** Membro de grupo com quantidade inválida: fica sem par, nunca barra os habilitados. */
  membrosPendenteIlegiveis: string[];
}

const inteiro = (v: unknown, minimo: number): number | null =>
  typeof v === "number" && Number.isSafeInteger(v) && v >= minimo ? v : null;

export async function lerSaldoPendente(
  lerPagina: (pagina: number) => Promise<OmieSaldoPendenteResponse>,
  habilitado: (sku: string) => boolean,
  membro: (sku: string) => boolean,
  parseQtd: (v: unknown) => number,
): Promise<SaldoPendente> {
  const recusar = (marca: string, detalhe: string): never => {
    throw new Error(`ListarSaldoPendente: ${marca} — ${detalhe}`);
  };
  const pendente = new Map<string, number>();
  const pendenteMembros = new Map<string, number>();
  const ilegiveis = new Set<string>();
  const vistas = new Set<string>();
  let pagina = 1, paginas = 1, lidos = 0, declarados = -1;
  while (pagina <= paginas) {
    const resp = await lerPagina(pagina);
    const lista = resp?.saldo_pendente_lista;
    if (!Array.isArray(lista)) return recusar("RESPOSTA_SEM_LISTA", `página ${pagina} sem saldo_pendente_lista`);
    if (resp.pagina !== undefined && Number(resp.pagina) !== pagina) {
      return recusar("PAGINA_TROCADA", `pedida a ${pagina}, veio a ${resp.pagina}`);
    }
    // Sem os dois totais não há prova de completude: um retrato curto passaria por inteiro.
    const total = inteiro(resp.total_de_registros, 0);
    if (inteiro(resp.total_de_paginas, 0) === null || total === null) {
      return recusar("SEM_TOTAL", `página ${pagina} sem total_de_paginas/total_de_registros`);
    }
    if (declarados !== -1 && total !== declarados) {
      return recusar("TOTAL_VARIOU", `${declarados} → ${total} registros na página ${pagina}`);
    }
    declarados = total;
    paginas = proximoTotalPaginas(paginas, resp.total_de_paginas, MAX_PAGINAS_SALDO_PENDENTE);
    if (avaliarPagina(lista.length, pagina, paginas) === "anomalia") {
      return recusar("PAGINA_VAZIA", `página ${pagina}/${paginas} veio vazia antes do fim`);
    }
    if (lista.length > 0) {
      const impressao = JSON.stringify(lista);
      if (vistas.has(impressao)) return recusar("PAGINA_REPETIDA", `página ${pagina}/${paginas}`);
      vistas.add(impressao);
    }
    lidos += lista.length;
    for (const item of lista) {
      const codigo = String(item?.id_prod ?? "").trim();
      if (!codigo) return recusar("ITEM_SEM_PRODUTO", `página ${pagina}`);
      const ehHabilitado = habilitado(codigo);
      if (!ehHabilitado && !membro(codigo)) continue;
      const qtde = parseQtd(item.qtde_entrada);
      if (!Number.isFinite(qtde) || qtde < 0) {
        if (ehHabilitado) return recusar("QUANTIDADE_INVALIDA", `sku ${codigo}, qtde_entrada=${item.qtde_entrada}`);
        ilegiveis.add(codigo);
        continue;
      }
      const destino = ehHabilitado ? pendente : pendenteMembros;
      destino.set(codigo, (destino.get(codigo) ?? 0) + qtde);
    }
    pagina++;
  }
  if (lidos !== declarados) return recusar("RETRATO_PARCIAL", `${lidos} de ${declarados} registros`);
  for (const sku of ilegiveis) pendenteMembros.delete(sku);
  return { pendente, pendenteMembros, membrosPendenteIlegiveis: [...ilegiveis] };
}
