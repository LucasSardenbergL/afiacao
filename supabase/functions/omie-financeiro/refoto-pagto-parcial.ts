// Re-foto dirigida dos títulos PAGTO PARCIAL (v1.26) — docs/historico/pagto-parcial-pago-atestado-no-sync.md §P2-1.
//
// O pago atestado do sync (v1.24) e a A1 leem o aberto do Omie na foto mais recente de `fin_movimentacoes`
// e a recusam com mais de 7 dias SP (`foto_velha` → pago NULL, título fora da A1). O incremental de
// movimentos só grava `data_movimento` dos últimos 3 meses; um título cujo último pagamento é mais antigo
// nunca é relido e a foto vence (23 de 49 em 05/12/2026, todas do backfill de 27/11).
//
// Correção: quando um ciclo incremental do sync de movimentos FECHA, reler do Omie SÓ esses títulos com
// `ListarMovimentos` filtrado por `nCodTitulo`, e gravá-los pelo MESMO caminho do incremental (mesma linha,
// mesma chave, mesmo upsert). Nada de presumir que a foto velha "ainda vale": estorno de baixa antiga e
// alteração do documento aparecem porque a foto é lida de novo.
//
// v1.30 — PARA NO FIM DECLARADO, sem pedir a página vazia. Medido no Omie da oben em 02/12 (disparo
// controlado, read-only): com `nCodTitulo`, a p1 traz o título e a p2 as baixas, com `nPagina = nTotPaginas
// = 2` e Σ`nRegistros` = `nTotRegistros` nos títulos lidos; a p3 volta `nTotRegistros: 0` e TRAVA o método
// da conta por 20–30 s (recusa "Já existe uma requisição" a +20 s, aceita a +30 s). Até a v1.29 cada título
// terminava nessa vazia, e o seguinte (ou o 1º, depois da sonda vazia do incremental) caía na trava → 0
// relidos por passe. A declaração só vale com TODA a coerência (`lerTitulo`) — dúvida não grava.
//
// Fail-closed: qualquer dúvida (Omie sem resposta, filtro ignorado, contagem incoerente, paginação além do
// teto) NÃO grava o título — a foto segue velha e a regra de 7 dias o degrada para NULL, como antes. Nunca
// grava parcial: as páginas de um título são juntadas e gravadas de uma vez. Falha do Omie OU resposta
// vazia (que arma a trava) encerra o passe (o resto conta em `adiados`): insistir dentro da trégua renova a
// trava e escala para bloqueio. Nunca LANÇA: o passe é auxiliar; o desfecho vai contado para o `fin_sync_log`.

import { mensagemDeErro } from "../_shared/erro-mensagem.ts";

/** Foto mais velha que isto (dias SP) é relida. < FOTO_MAX_DIAS (7) para sobrar ciclos de folga. */
export const REFOTO_APOS_DIAS = 2;
/** Teto de páginas por título (medido: 2 — título na p1, baixas na p2). */
export const REFOTO_MAX_PAGINAS = 30;
/** Teto de títulos por passe (dimensionado com folga sobre os ~50 PAGTO PARCIAL de 12/2026). */
export const REFOTO_MAX_TITULOS = 60;

/** Movimento do ListarMovimentos (só o que o passe confere; o resto segue intacto para o gravador). */
export type MovimentoOmie = { detalhes?: { nCodTitulo?: unknown } | null };

/** Uma página do ListarMovimentos: os movimentos e a declaração de paginação, crua (conferida aqui). */
export type PaginaRefoto<M> = {
  movimentos: M[];
  nPagina?: unknown;
  nTotPaginas?: unknown;
  nRegistros?: unknown;
  nTotRegistros?: unknown;
};

export type DepsRefoto<M extends MovimentoOmie> = {
  /** Uma página do ListarMovimentos filtrada por título; null = Omie sem resposta após retries. */
  listarPagina: (codigo: number, pagina: number) => Promise<PaginaRefoto<M> | null>;
  /** Grava os movimentos de UM título pelo caminho do incremental; devolve as linhas gravadas. */
  gravar: (codigo: number, movimentos: M[]) => Promise<number>;
  /** true = parar antes do próximo título (budget de tempo). */
  deveParar: () => boolean;
  log?: (msg: string) => void;
};

export type ResumoRefoto = {
  pedidos: number;
  relidos: number;
  linhas: number;
  sem_movimento: number;
  filtro_ignorado: number;
  contagem_divergente: number;
  paginas_demais: number;
  falhas: number;
  adiados: number;
};

function novoResumoRefoto(pedidos = 0): ResumoRefoto {
  return {
    pedidos, relidos: 0, linhas: 0, sem_movimento: 0, filtro_ignorado: 0, contagem_divergente: 0,
    paginas_demais: 0, falhas: 0, adiados: 0,
  };
}

type Motivo = "sem_movimento" | "filtro_ignorado" | "contagem_divergente" | "paginas_demais" | "falhas";
/** `travou` = a leitura recebeu resposta VAZIA (o Omie trava o método) ou foi recusada: encerra o passe. */
type Leitura<M> =
  | { ok: true; movimentos: M[] }
  | { ok: false; motivo: Motivo; travou: boolean };

/** Inteiro ≥ 0 declarado pelo Omie (número ou string numérica); ausente/lixo = null (ausente não é zero). */
export function inteiroDeclarado(v: unknown): number | null {
  if (typeof v !== "number" && typeof v !== "string") return null;
  if (typeof v === "string" && v.trim() === "") return null;
  const n = Number(v);
  return Number.isInteger(n) && n >= 0 ? n : null;
}

/**
 * Todas as páginas de um título até o FIM DECLARADO (`nPagina = nTotPaginas`), sem pedir a vazia.
 * A declaração só é aceita se for coerente em TODAS as páginas: `nPagina` = a pedida, `nRegistros` = o
 * tamanho da página, `nTotPaginas`/`nTotRegistros` iguais entre páginas e Σ`nRegistros` = `nTotRegistros`
 * no fim. Qualquer divergência → `contagem_divergente`, nada gravado.
 */
async function lerTitulo<M extends MovimentoOmie>(codigo: number, deps: DepsRefoto<M>): Promise<Leitura<M>> {
  const movimentos: M[] = [];
  let declarado: { paginas: number; registros: number } | null = null;
  for (let pagina = 1; pagina <= REFOTO_MAX_PAGINAS; pagina++) {
    const r = await deps.listarPagina(codigo, pagina);
    if (r == null) return { ok: false, motivo: "falhas", travou: true };
    if (r.movimentos.length === 0) {
      // Vazia arma a trava do Omie. Na p1 com zero EXPLÍCITO é título sem movimento; em qualquer outro
      // ponto é uma vazia dentro do intervalo declarado — incoerente.
      const semMovimento = pagina === 1 && inteiroDeclarado(r.nTotRegistros) === 0;
      return { ok: false, motivo: semMovimento ? "sem_movimento" : "contagem_divergente", travou: true };
    }
    const nPagina = inteiroDeclarado(r.nPagina);
    const nTotPaginas = inteiroDeclarado(r.nTotPaginas);
    const nRegistros = inteiroDeclarado(r.nRegistros);
    const nTotRegistros = inteiroDeclarado(r.nTotRegistros);
    if (nPagina !== pagina || nRegistros !== r.movimentos.length || nTotPaginas === null || nTotRegistros === null) {
      return { ok: false, motivo: "contagem_divergente", travou: false };
    }
    if (nTotPaginas > REFOTO_MAX_PAGINAS) return { ok: false, motivo: "paginas_demais", travou: false };
    if (declarado === null) declarado = { paginas: nTotPaginas, registros: nTotRegistros };
    if (declarado.paginas !== nTotPaginas || declarado.registros !== nTotRegistros || pagina > nTotPaginas) {
      return { ok: false, motivo: "contagem_divergente", travou: false };
    }
    // O Omie ignorando o filtro devolveria a base inteira: um único movimento de OUTRO título invalida
    // a leitura (gravar daria a foto de hoje a linhas que não foram pedidas — e é fail-closed não gravar).
    if (r.movimentos.some((m) => Number(m?.detalhes?.nCodTitulo) !== codigo)) {
      return { ok: false, motivo: "filtro_ignorado", travou: false };
    }
    movimentos.push(...r.movimentos);
    if (pagina === declarado.paginas) {
      return movimentos.length === declarado.registros
        ? { ok: true, movimentos }
        : { ok: false, motivo: "contagem_divergente", travou: false };
    }
  }
  return { ok: false, motivo: "paginas_demais", travou: false };
}

/**
 * Relê e grava os títulos pedidos, em ordem, até `deveParar()`, a 1ª falha ou a 1ª vazia. Os que sobrarem contam em
 * `adiados` (o próximo ciclo os seleciona de novo — a seleção vem da foto no banco). Nunca lança.
 */
export async function refotografarPagtoParcial<M extends MovimentoOmie>(
  codigos: readonly number[],
  deps: DepsRefoto<M>,
): Promise<ResumoRefoto> {
  const lista = [...new Set(codigos)];
  const resumo = novoResumoRefoto(lista.length);
  const log = deps.log ?? (() => {});
  for (let i = 0; i < lista.length; i++) {
    const codigo = lista[i];
    if (i >= REFOTO_MAX_TITULOS || deps.deveParar()) {
      resumo.adiados = lista.length - i;
      break;
    }
    try {
      const leitura = await lerTitulo(codigo, deps);
      if (!leitura.ok) {
        resumo[leitura.motivo]++;
        log(`refoto ${codigo}: ${leitura.motivo} — foto mantida`);
        if (leitura.travou) {
          resumo.adiados = lista.length - i - 1;
          break;
        }
        continue;
      }
      resumo.linhas += await deps.gravar(codigo, leitura.movimentos);
      resumo.relidos++;
    } catch (e) {
      resumo.falhas++;
      resumo.adiados = lista.length - i - 1;
      log(`refoto ${codigo}: erro — foto mantida, passe encerrado: ${mensagemDeErro(e) ?? "erro sem mensagem"}`);
      break;
    }
  }
  return resumo;
}
