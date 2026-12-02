// Confirmação DIRIGIDA de ausência (v1.32) — revisão Codex de 02/12 (P0 de baixa VIVA tratada como ausente).
//
// Até a v1.31 a ausência era INFERIDA da varredura paginada: ao completar o ciclo, toda linha da janela com
// `updated_at` anterior ao arranque ganhava a falta. Toda falha de COBERTURA da varredura virava ausência:
// a mesma nCodBaixa mudando de data para fora da janela, a sonda que salta uma página quando o total declarado
// cresce, uma inserção que desloca X para uma página já lida, `filtro_data_ate` manual numa retomada, o `desde`
// que recua no fim do mês, a virada de meia-noite, a última página `[]`, a página repetida, a data ilegível.
// Cada uma é um jeito diferente de NÃO VER — e não ver não prova ausência (ausente ≠ zero).
//
// Agora a varredura só ELEGE candidatas. Ausente é só a candidata que uma releitura INDEPENDENTE do seu
// título (`ListarMovimentos` filtrado por `nCodTitulo`, com a régua estrita de `lerTitulo`) confirma que o
// Omie não tem mais. A RPC marca/remove só as chaves confirmadas aqui (db/2026-12-02-fin-movimentos-ausencia-
// confirmada.sql). Nenhum dos caminhos acima confirma: a releitura por título não depende de página, janela,
// data nem cursor da varredura.
//
// Fail-closed (precisão > recall): candidata sem título, título com leitura incoerente/recusada, chave
// ilegível no título, gravação que falha, falta de budget ⇒ NÃO confirmada (não marca neste ciclo; volta a
// ser candidata no próximo). Nunca lança.
//
// 2ª rodada Codex (02/12) — a marca JÁ tira a baixa da DRE-caixa (caixa-por-baixa.ts pula `ausente_omie_desde`),
// então a 1ª falta também é money-path:
// - o título é lido DUAS vezes e as duas leituras têm de devolver o MESMO conjunto de chaves (uma baixa que muda
//   de página entre p2 e p3 da mesma leitura passa por todas as contagens);
// - zero explícito na p1 ("título excluído") NÃO confirma — não há como distingui-lo de uma resposta degradada;
// - título com movimento que o gravador não grava (data ilegível) ou linha BANCÁRIA sem nCodBaixa é dúvida: a
//   baixa pode estar ali sob outra chave, que o caixa por baixa não lê;
// - candidata JÁ marcada que a releitura prova viva tem a marca limpa (senão segue fora do caixa).

import { mensagemDeErro } from "../_shared/erro-mensagem.ts";
import { type Leitura, type MovimentoOmie, SEM_TEMPO } from "./refoto-pagto-parcial.ts";

/** Teto de títulos relidos por fechamento de ciclo (medido: 1ª falta de 0–32 linhas por ciclo em 12/2026). */
export const CONFIRMACAO_MAX_TITULOS = 40;

/** Linha do espelho que a varredura não viu no ciclo (mesmo predicado da RPC). */
export type Candidata = {
  /** `omie_ncodmov` como TEXTO (bigint: hash > 2^53 não cabe em number). */
  chave: string;
  /** `omie_codigo_lancamento` (nCodTitulo); null = sem título ⇒ não há releitura dirigida possível. */
  titulo: number | null;
  /** Já tinha a 1ª falta (candidata à remoção) — vai DEPOIS das novas na fila. */
  marcada: boolean;
};

export type DepsConfirmacao<M extends MovimentoOmie> = {
  /** Todas as páginas de UM título pela régua estrita (`lerTitulo`). */
  lerTitulo: (codigo: number) => Promise<Leitura<M>>;
  /** Chaves pelas quais o espelho pode guardar o movimento (`chavesDoMovimentoOmie`); LANÇA se ilegível. */
  chavesDe: (mov: M) => string[];
  /** Por que o movimento relido impede negar ausência no título (null = nada). */
  duvida: (mov: M) => string | null;
  /** Grava o título relido pelo caminho do incremental (renova as vivas, inclusive data que mudou). */
  gravar: (codigo: number, movs: M[]) => Promise<void>;
  /** Limpa `ausente_omie_desde` das chaves marcadas que a releitura provou vivas. */
  limparMarcas: (chaves: string[]) => Promise<void>;
  /** true = não começar outro título (budget). */
  deveParar: () => boolean;
  log?: (msg: string) => void;
};

export type ResumoConfirmacao = {
  candidatas: number;
  titulos: number;
  titulos_relidos: number;
  /** Chaves que a releitura do título PROVOU ausentes — as únicas que a RPC pode marcar/remover. */
  confirmadas: string[];
  /** Título que o Omie declarou sem movimento (zero explícito na p1): NÃO confirma (degradado ≠ excluído). */
  titulos_sem_movimento: number;
  /** As duas leituras do título divergiram (o Omie mudou durante a releitura). */
  titulos_instaveis: number;
  /** Título com movimento não gravável ou linha bancária sem nCodBaixa. */
  titulos_duvidosos: number;
  /** Marcas limpas de candidatas provadas vivas. */
  marcas_limpas: number;
  /** Candidatas que a releitura encontrou VIVAS no Omie (a varredura falhou em vê-las). */
  vivas: number;
  sem_titulo: number;
  nao_conferidas: number;
  interrompido: boolean;
};

/** Rotação determinística pela semente (aleatória no index.ts): um título travado não fica sempre em 1º. */
function rotacionar<T>(lista: readonly T[], semente: number): T[] {
  if (lista.length === 0) return [];
  const k = ((Math.trunc(semente) % lista.length) + lista.length) % lista.length;
  return [...lista.slice(k), ...lista.slice(0, k)];
}

/**
 * Relê os títulos das candidatas e devolve as chaves PROVADAS ausentes. Títulos com candidata ainda sem
 * marca (1ª falta) vão primeiro; até `maxTitulos`, até `deveParar()` ou até a 1ª recusa/trava do Omie.
 */
export async function confirmarAusencias<M extends MovimentoOmie>(
  candidatas: readonly Candidata[],
  deps: DepsConfirmacao<M>,
  opcoes: { maxTitulos?: number; semente?: number } = {},
): Promise<ResumoConfirmacao> {
  const maxTitulos = opcoes.maxTitulos ?? CONFIRMACAO_MAX_TITULOS;
  const log = deps.log ?? (() => {});
  const resumo: ResumoConfirmacao = {
    candidatas: candidatas.length, titulos: 0, titulos_relidos: 0, confirmadas: [], titulos_sem_movimento: 0,
    titulos_instaveis: 0, titulos_duvidosos: 0, marcas_limpas: 0, vivas: 0, sem_titulo: 0, nao_conferidas: 0,
    interrompido: false,
  };

  const porTitulo = new Map<number, Candidata[]>();
  for (const c of candidatas) {
    if (c.titulo === null || !Number.isSafeInteger(c.titulo) || c.titulo <= 0) {
      resumo.sem_titulo++;
      continue;
    }
    const g = porTitulo.get(c.titulo);
    if (g) g.push(c);
    else porTitulo.set(c.titulo, [c]);
  }
  resumo.titulos = porTitulo.size;

  const semente = opcoes.semente ?? 0;
  const novos = [...porTitulo.keys()].filter((t) => porTitulo.get(t)!.some((c) => !c.marcada));
  const soMarcados = [...porTitulo.keys()].filter((t) => !porTitulo.get(t)!.some((c) => !c.marcada));
  const fila = [...rotacionar(novos, semente), ...rotacionar(soMarcados, semente)];

  let i = 0;
  for (; i < fila.length; i++) {
    const titulo = fila[i];
    const doTitulo = porTitulo.get(titulo)!;
    if (i >= maxTitulos || deps.deveParar()) break;

    // Duas leituras completas e coerentes do título, com o MESMO conjunto de chaves.
    const leituras: { movs: M[]; chaves: Set<string> }[] = [];
    let parar = false;
    let pular = false;
    for (let n = 0; n < 2 && !parar && !pular; n++) {
      let leitura: Leitura<M>;
      try {
        leitura = await deps.lerTitulo(titulo);
      } catch (e) {
        log(`ausência: título ${titulo} — erro na releitura, não confirma: ${mensagemDeErro(e) ?? "erro sem mensagem"}`);
        resumo.interrompido = true;
        parar = true;
        break;
      }
      if (!leitura.ok) {
        if (leitura.motivo === SEM_TEMPO) {
          parar = true;
          break;
        }
        if (leitura.motivo === "sem_movimento") resumo.titulos_sem_movimento++;
        log(`ausência: título ${titulo} — releitura ${leitura.motivo}, não confirma`);
        if (leitura.travou) {
          resumo.interrompido = true;
          parar = true;
        } else pular = true;
        break;
      }
      // Chaves do que o Omie TEM no título. Uma chave ilegível é dúvida sobre o título inteiro.
      const chaves = new Set<string>();
      try {
        for (const m of leitura.movimentos) for (const k of deps.chavesDe(m)) chaves.add(k);
      } catch (e) {
        log(`ausência: título ${titulo} — chave ilegível na releitura, não confirma: ${mensagemDeErro(e) ?? "erro sem mensagem"}`);
        pular = true;
        break;
      }
      leituras.push({ movs: leitura.movimentos, chaves });
    }
    if (parar) {
      // SEM_TEMPO (este título não foi lido até o fim) ou recusa/erro: este e os seguintes não conferem.
      break;
    }
    if (pular || leituras.length < 2) {
      resumo.nao_conferidas += doTitulo.length;
      continue;
    }
    const [l1, l2] = leituras;
    if (l1.chaves.size !== l2.chaves.size || [...l1.chaves].some((k) => !l2.chaves.has(k))) {
      log(`ausência: título ${titulo} — as duas releituras divergem (o Omie mudou no meio), não confirma`);
      resumo.titulos_instaveis++;
      resumo.nao_conferidas += doTitulo.length;
      continue;
    }

    // Renova as vivas ANTES de decidir (data que mudou para fora da janela passa a ter a data certa). Falha de
    // gravação = estado incerto: não confirma este título e encerra (como a re-foto).
    try {
      await deps.gravar(titulo, l2.movs);
    } catch (e) {
      log(`ausência: título ${titulo} — gravação falhou, não confirma: ${mensagemDeErro(e) ?? "erro sem mensagem"}`);
      resumo.interrompido = true;
      resumo.nao_conferidas += doTitulo.length;
      i++;
      break;
    }
    resumo.titulos_relidos++;

    const vivasMarcadas = doTitulo.filter((c) => c.marcada && l2.chaves.has(c.chave)).map((c) => c.chave);
    if (vivasMarcadas.length > 0) {
      try {
        await deps.limparMarcas(vivasMarcadas);
        resumo.marcas_limpas += vivasMarcadas.length;
      } catch (e) {
        log(`ausência: título ${titulo} — limpar marca de viva falhou: ${mensagemDeErro(e) ?? "erro sem mensagem"}`);
      }
    }

    const duvidas = l2.movs.map((m) => deps.duvida(m)).filter((d): d is string => d !== null);
    if (duvidas.length > 0) {
      log(`ausência: título ${titulo} — ${duvidas[0]} na releitura, não confirma`);
      resumo.titulos_duvidosos++;
      for (const c of doTitulo) {
        if (l2.chaves.has(c.chave)) resumo.vivas++;
        else resumo.nao_conferidas++;
      }
      continue;
    }

    for (const c of doTitulo) {
      if (l2.chaves.has(c.chave)) resumo.vivas++;
      else resumo.confirmadas.push(c.chave);
    }
  }
  for (; i < fila.length; i++) resumo.nao_conferidas += porTitulo.get(fila[i])!.length;

  return resumo;
}

/** Grupos da ótica BANCÁRIA do ListarMovimentos (a que o caixa por baixa lê). */
const GRUPO_BANCARIO = /^CONTA_CORRENTE/;

/**
 * Dúvida que um movimento relido impõe ao título (null = nenhuma). `dataResolvivel` = o gravador conseguiu
 * montar a linha (sem data, ele a descarta e a baixa sumiria do espelho sem substituta).
 */
export function duvidaDoMovimento(mov: MovimentoOmie, dataResolvivel: boolean): string | null {
  if (!dataResolvivel) return "movimento sem data resolvível (o gravador o descarta)";
  const d = (mov?.detalhes ?? {}) as { cGrupo?: unknown; nCodBaixa?: unknown };
  const id = d.nCodBaixa;
  const semId = id === undefined || id === null || id === 0 || id === "";
  if (semId && GRUPO_BANCARIO.test(String(d.cGrupo ?? ""))) return "linha bancária sem nCodBaixa";
  return null;
}
