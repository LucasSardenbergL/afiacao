// Re-foto dirigida dos títulos PAGTO PARCIAL (v1.26) — docs/historico/pagto-parcial-pago-atestado-no-sync.md §P2-1.
//
// O pago atestado do sync (v1.24) e a A1 leem o aberto do Omie na foto mais recente de `fin_movimentacoes`
// e a recusam com mais de 7 dias SP (`foto_velha` → pago NULL, título fora da A1). O incremental de
// movimentos só grava `data_movimento` dos últimos 3 meses; um título cujo último pagamento é mais antigo
// nunca é relido e a foto vence (23 de 49 em 05/12/2026, todas do backfill de 27/11).
//
// Correção: quando um ciclo incremental do sync de movimentos FECHA (2×/dia por empresa), reler do Omie
// SÓ esses títulos com `ListarMovimentos` filtrado por `nCodTitulo`, e gravá-los pelo MESMO caminho do
// incremental (mesma linha, mesma chave, mesmo upsert). v1.29: no FIM do ciclo, não no início — cada
// título termina numa página vazia, o Omie trava o método por segundos depois dela, e no início a
// recusa ("Consumo redundante", 02/12 03:36Z na colacor_sc) caía na 1ª chamada do incremental e o
// derrubava. No fim, o incremental já está gravado; o pior caso é a re-foto parar. Nada de presumir que a foto velha "ainda vale":
// estorno de baixa antiga e alteração do documento aparecem porque a foto é lida de novo.
//
// Fail-closed: qualquer dúvida (Omie sem resposta, filtro ignorado, paginação além do teto) NÃO grava o
// título — a foto segue velha e a regra de 7 dias o degrada para NULL, como antes. Nunca grava parcial:
// as páginas de um título são juntadas e gravadas de uma vez. A 1ª FALHA encerra o passe (o resto conta
// em `adiados`): insistir com outro título dentro da trégua do Omie renova a trava e escala para bloqueio.
// Nunca LANÇA: o passe é auxiliar; o desfecho vai contado para o `fin_sync_log`.

import { mensagemDeErro } from "../_shared/erro-mensagem.ts";

/** Foto mais velha que isto (dias SP) é relida. < FOTO_MAX_DIAS (7) para sobrar ciclos de folga. */
export const REFOTO_APOS_DIAS = 2;
/** Teto de páginas por título (o Omie devolve 1–2 movimentos por página com o filtro). */
export const REFOTO_MAX_PAGINAS = 30;
/** Teto de títulos por passe (dimensionado com folga sobre os ~50 PAGTO PARCIAL de 12/2026). */
export const REFOTO_MAX_TITULOS = 60;

/** Movimento do ListarMovimentos (só o que o passe confere; o resto segue intacto para o gravador). */
export type MovimentoOmie = { detalhes?: { nCodTitulo?: unknown } | null };

export type DepsRefoto<M extends MovimentoOmie> = {
  /** Uma página do ListarMovimentos filtrada por título; null = Omie sem resposta após retries. */
  listarPagina: (codigo: number, pagina: number) => Promise<{ movimentos: M[] } | null>;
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
  paginas_demais: number;
  falhas: number;
  adiados: number;
};

function novoResumoRefoto(pedidos = 0): ResumoRefoto {
  return { pedidos, relidos: 0, linhas: 0, sem_movimento: 0, filtro_ignorado: 0, paginas_demais: 0, falhas: 0, adiados: 0 };
}

type Leitura<M> =
  | { ok: true; movimentos: M[] }
  | { ok: false; motivo: "sem_movimento" | "filtro_ignorado" | "paginas_demais" | "falhas" };

/** Todas as páginas de um título, até a 1ª página VAZIA (não se confia em nTotPaginas). */
async function lerTitulo<M extends MovimentoOmie>(codigo: number, deps: DepsRefoto<M>): Promise<Leitura<M>> {
  const movimentos: M[] = [];
  for (let pagina = 1; pagina <= REFOTO_MAX_PAGINAS; pagina++) {
    const r = await deps.listarPagina(codigo, pagina);
    if (r == null) return { ok: false, motivo: "falhas" };
    if (r.movimentos.length === 0) {
      return movimentos.length === 0 ? { ok: false, motivo: "sem_movimento" } : { ok: true, movimentos };
    }
    // O Omie ignorando o filtro devolveria a base inteira: um único movimento de OUTRO título invalida
    // a leitura (gravar daria a foto de hoje a linhas que não foram pedidas — e é fail-closed não gravar).
    if (r.movimentos.some((m) => Number(m?.detalhes?.nCodTitulo) !== codigo)) return { ok: false, motivo: "filtro_ignorado" };
    movimentos.push(...r.movimentos);
  }
  return { ok: false, motivo: "paginas_demais" };
}

/**
 * Relê e grava os títulos pedidos, em ordem, até `deveParar()` ou a 1ª falha. Os que sobrarem contam em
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
        if (leitura.motivo === "falhas") {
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
