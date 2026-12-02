// Passada por DATA DE INCLUSÃO do sync de movimentos (v1.31) — docs/historico/dre-mapa-proprio-nao-resultado.md, item 7.
//
// O incremental de `fin_movimentacoes` grava só `data_movimento >= hoje − 3 meses` (filtro no CLIENTE). Uma
// baixa LANÇADA hoje no Omie com data de pagamento mais antiga que isso é descartada em todo ciclo, para
// sempre. Medido em 02/12/2026: 3 baixas BAXR incluídas entre 29/11 e 02/12 com pagamento em agosto (oben
// 12217966548 e 12217967095 = R$ 2.039,50; colacor 5196594438 = R$ 175,00) — a conferência de saldo N1 de
// ago/26 acusou exatamente esses valores.
//
// Correção: quando um ciclo incremental FECHA, pedir ao Omie o que foi INCLUÍDO desde a última passada
// (`ListarMovimentos` com `dDtIncDe`/`dDtIncAte` — filtro do lado do Omie, provado: 29/11–02/12 na conta da
// oben devolveu 4 registros, entre eles as 2 baixas de agosto) e gravar tudo, SEM cortar por `data_movimento`,
// pelo MESMO caminho de escrita do incremental.
//
// Ausência: esta passada NUNCA marca ausência (não é varredura completa de janela nenhuma de data_movimento).
// Ela só grava linhas que o Omie acabou de devolver — o mecanismo de ausência do ciclo segue intocado.
//
// Marcador (`sync_state`, entity_type MARCADOR_INCLUSAO_OK, `last_cursor` = último dia SP de inclusão LIDO
// POR INTEIRO, `YYYY-MM-DD`). Próxima janela: [coberto − MARGEM_DIAS, min(hoje, início + JANELA_MAX_DIAS − 1)].
// A margem relê o próprio dia coberto (inclusões dele depois da leitura) e mais um (fuso do Omie). Sem
// marcador: começa em hoje − LOOKBACK_INICIAL_DIAS. Marcador atrasado anda em fatias de JANELA_MAX_DIAS por
// passe — nunca uma janela que não cabe no budget para sempre. O marcador SÓ avança com a janela lida por
// inteiro e gravada; qualquer dúvida mantém o marcador (a próxima passada relê — upsert idempotente).
//
// Paginação: até o FIM DECLARADO, sem pedir a vazia (que trava o método da conta — v1.30). A declaração só
// vale coerente em todas as páginas (nPagina, nRegistros, nTotPaginas/nTotRegistros constantes, Σ = total).
// Omie ignorando o filtro devolveria a base inteira: o teto de páginas recusa (fail-closed).
// Diferente da re-foto, aqui cada página é GRAVADA ao chegar: são linhas reais do Omie (gravação parcial não
// fabrica nada), e quem decide "lido por inteiro" é o marcador. Nunca LANÇA: o desfecho vai ao resumo.

import { mensagemDeErro } from "../_shared/erro-mensagem.ts";
import { somarDias } from "../_shared/hoje-sp.ts";
import { zeroDeclarado } from "./omie-chamada.ts";
import { inteiroDeclarado, type PaginaRefoto, SEM_TEMPO } from "./refoto-pagto-parcial.ts";

export const MARCADOR_INCLUSAO_OK = "fin_mov_inclusao_ok";
/** Dias relidos antes do último dia coberto (o próprio dia + 1 de folga de fuso). */
export const MARGEM_DIAS = 1;
/**
 * Primeira passada sem marcador: alcança as baixas de agosto incluídas a partir de 29/11/2026. O início é
 * SEMEADO no marcador antes da 1ª leitura (`sementeSemMarcador`): uma 1ª passada incompleta não pode deixar
 * a janela seguinte começar um dia depois e perder o início (Codex P1).
 */
export const LOOKBACK_INICIAL_DIAS = 7;
/** Maior janela de inclusão por passe (medido: 7 dias da oben = 393 linhas em 5 páginas). */
export const JANELA_MAX_DIAS = 7;
/** Teto de páginas (100/página): ~13× o medido. Acima disso é filtro ignorado/base inteira — recusa. */
export const INCLUSAO_MAX_PAGINAS = 50;

const DIA_ISO = /^\d{4}-\d{2}-\d{2}$/;

export type JanelaInclusao = { de: string; ate: string };

/**
 * Janela da passada. `coberto` = último dia lido por inteiro (null = nunca). Dia malformado LANÇA (marcador
 * ilegível não vira "começar de novo" calado — o caller transforma em `erro` e não grava marcador).
 */
export function janelaInclusao(coberto: string | null, hoje: string): JanelaInclusao {
  if (!DIA_ISO.test(hoje)) throw new RangeError(`janelaInclusao: hoje inválido (${hoje})`);
  if (coberto !== null && !DIA_ISO.test(coberto)) throw new RangeError(`janelaInclusao: marcador ilegível (${coberto})`);
  // Marcador no futuro (relógio/escrita manual) vale como HOJE: relê a margem inteira, não pula dias (Codex P2).
  const base = coberto !== null && coberto > hoje ? hoje : coberto;
  const de = base === null ? somarDias(hoje, -LOOKBACK_INICIAL_DIAS) : somarDias(base, -MARGEM_DIAS);
  const fimFatia = somarDias(de, JANELA_MAX_DIAS - 1);
  return { de, ate: fimFatia < hoje ? fimFatia : hoje };
}

/** Valor gravado no marcador ausente: a próxima janela (semente − MARGEM_DIAS) começa em hoje − LOOKBACK. */
export function sementeSemMarcador(hoje: string): string {
  return somarDias(hoje, -LOOKBACK_INICIAL_DIAS + MARGEM_DIAS);
}

/** Desfecho da gravação de UMA página: linhas enviadas ao upsert e movimentos descartados (sem data resolvível). */
export type GravacaoPagina = { linhas: number; descartados: number };

export type DepsInclusao<M> = {
  /** Último dia coberto (`YYYY-MM-DD`) ou null; erro de leitura LANÇA. */
  lerCoberto: () => Promise<string | null>;
  gravarCoberto: (dia: string) => Promise<void>;
  hoje: () => string;
  /** Uma página filtrada pela janela; null = Omie sem resposta após retries; SEM_TEMPO = não cabe no budget. */
  listarPagina: (janela: JanelaInclusao, pagina: number) => Promise<PaginaRefoto<M> | null | typeof SEM_TEMPO>;
  /**
   * Grava os movimentos da página pelo caminho do incremental. `descartados` > 0 (movimento sem data resolvível,
   * que não vira linha) impede o marcador de avançar: ele certifica "tudo que o Omie incluiu está gravado"
   * (Codex P1). LANÇA em erro de gravação.
   */
  gravar: (movimentos: M[], pagina: number) => Promise<GravacaoPagina>;
  log?: (msg: string) => void;
};

export type DesfechoInclusao =
  | "completo"
  | "sem_inclusao"
  | "sem_tempo"
  | "falha_omie"
  | "contagem_divergente"
  | "paginas_demais"
  | "repetido"
  | "sem_data"
  | "erro";

export type ResumoInclusao = {
  desfecho: DesfechoInclusao;
  janela: JanelaInclusao | null;
  paginas: number;
  registros: number;
  linhas: number;
  /** Movimentos que vieram mas não viraram linha (sem data resolvível) — com > 0 o marcador não avança. */
  descartados: number;
  /** Dia gravado no marcador nesta passada (null = não avançou). */
  coberto_ate: string | null;
  erro?: string;
};

export async function varrerIncluidos<M>(deps: DepsInclusao<M>): Promise<ResumoInclusao> {
  const resumo: ResumoInclusao = {
    desfecho: "erro", janela: null, paginas: 0, registros: 0, linhas: 0, descartados: 0, coberto_ate: null,
  };
  const log = deps.log ?? (() => {});
  try {
    const hoje = deps.hoje();
    let coberto = await deps.lerCoberto();
    if (coberto === null) {
      coberto = sementeSemMarcador(hoje);
      await deps.gravarCoberto(coberto);
    }
    const janela = janelaInclusao(coberto, hoje);
    resumo.janela = janela;
    // O MESMO registro em duas páginas (paginação que deslizou) com o total intacto esconderia um que ficou de
    // fora: repetição exata invalida a leitura (Codex P1).
    const vistos = new Set<string>();
    let declarado: { paginas: number; registros: number } | null = null;
    for (let pagina = 1; ; pagina++) {
      if (pagina > INCLUSAO_MAX_PAGINAS) {
        resumo.desfecho = "paginas_demais";
        return resumo;
      }
      const r = await deps.listarPagina(janela, pagina);
      if (r === SEM_TEMPO) {
        resumo.desfecho = "sem_tempo";
        return resumo;
      }
      if (r == null) {
        resumo.desfecho = "falha_omie";
        return resumo;
      }
      if (r.movimentos.length === 0) {
        // Zero EXPLÍCITO na p1 = nada incluído na janela (janela lida por inteiro). Vazia em qualquer outro
        // ponto, ou sem o zero declarado, é incoerente — não avança.
        // Vazia legítima = a declaração INTEIRA de vazio (medida: os quatro em 0): zero no total com
        // nRegistros/nTotPaginas dizendo outra coisa é incoerente (Codex P1).
        const totPaginas = inteiroDeclarado(r.nTotPaginas);
        if (
          pagina === 1 && zeroDeclarado(r.nTotRegistros) && inteiroDeclarado(r.nRegistros) === 0 &&
          (totPaginas === 0 || totPaginas === 1)
        ) {
          await deps.gravarCoberto(janela.ate);
          resumo.coberto_ate = janela.ate;
          resumo.desfecho = "sem_inclusao";
          return resumo;
        }
        resumo.desfecho = "contagem_divergente";
        return resumo;
      }
      const nPagina = inteiroDeclarado(r.nPagina);
      const nTotPaginas = inteiroDeclarado(r.nTotPaginas);
      const nRegistros = inteiroDeclarado(r.nRegistros);
      const nTotRegistros = inteiroDeclarado(r.nTotRegistros);
      if (nPagina !== pagina || nRegistros !== r.movimentos.length || nTotPaginas === null || nTotRegistros === null) {
        resumo.desfecho = "contagem_divergente";
        return resumo;
      }
      if (nTotPaginas > INCLUSAO_MAX_PAGINAS) {
        resumo.desfecho = "paginas_demais";
        return resumo;
      }
      if (declarado === null) declarado = { paginas: nTotPaginas, registros: nTotRegistros };
      if (declarado.paginas !== nTotPaginas || declarado.registros !== nTotRegistros || pagina > nTotPaginas) {
        resumo.desfecho = "contagem_divergente";
        return resumo;
      }
      // Só ENTRE páginas: dois itens idênticos na MESMA página podem ser legítimos (Codex 2ª rodada, P2).
      const chavesDaPagina = r.movimentos.map((m) => JSON.stringify(m));
      if (chavesDaPagina.some((c) => vistos.has(c))) {
        resumo.desfecho = "repetido";
        return resumo;
      }
      for (const c of chavesDaPagina) vistos.add(c);
      const g = await deps.gravar(r.movimentos, pagina);
      resumo.linhas += g.linhas;
      resumo.descartados += g.descartados;
      resumo.paginas = pagina;
      resumo.registros += r.movimentos.length;
      if (pagina === declarado.paginas) {
        if (resumo.registros !== declarado.registros) {
          resumo.desfecho = "contagem_divergente";
          return resumo;
        }
        if (resumo.descartados > 0) {
          resumo.desfecho = "sem_data";
          return resumo;
        }
        await deps.gravarCoberto(janela.ate);
        resumo.coberto_ate = janela.ate;
        resumo.desfecho = "completo";
        return resumo;
      }
    }
  } catch (e) {
    resumo.desfecho = "erro";
    resumo.erro = mensagemDeErro(e) ?? "erro sem mensagem";
    log(`inclusão: erro — marcador mantido: ${resumo.erro}`);
    return resumo;
  }
}
