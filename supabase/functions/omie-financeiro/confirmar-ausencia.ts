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
  /** Grava o título relido pelo caminho do incremental (renova as vivas, inclusive data que mudou). */
  gravar: (codigo: number, movs: M[]) => Promise<void>;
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
  /** Título que o Omie declarou sem movimento algum (zero explícito na p1): suas candidatas confirmam. */
  titulos_sumidos: number;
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
    candidatas: candidatas.length, titulos: 0, titulos_relidos: 0, confirmadas: [], titulos_sumidos: 0,
    vivas: 0, sem_titulo: 0, nao_conferidas: 0, interrompido: false,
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

    let leitura: Leitura<M>;
    try {
      leitura = await deps.lerTitulo(titulo);
    } catch (e) {
      log(`ausência: título ${titulo} — erro na releitura, não confirma: ${mensagemDeErro(e) ?? "erro sem mensagem"}`);
      resumo.nao_conferidas += doTitulo.length;
      resumo.interrompido = true;
      i++;
      break;
    }

    if (!leitura.ok) {
      if (leitura.motivo === SEM_TEMPO) break;
      if (leitura.motivo === "sem_movimento") {
        // Zero EXPLÍCITO na p1: o título inteiro saiu do Omie (estorno/exclusão) — o caso real do mecanismo.
        resumo.titulos_relidos++;
        resumo.titulos_sumidos++;
        for (const c of doTitulo) resumo.confirmadas.push(c.chave);
        continue;
      }
      log(`ausência: título ${titulo} — releitura ${leitura.motivo}, não confirma`);
      resumo.nao_conferidas += doTitulo.length;
      if (leitura.travou) {
        resumo.interrompido = true;
        i++;
        break;
      }
      continue;
    }

    // Chaves do que o Omie TEM no título. Uma chave ilegível é dúvida sobre o título inteiro.
    const vivas = new Set<string>();
    try {
      for (const m of leitura.movimentos) for (const k of deps.chavesDe(m)) vivas.add(k);
    } catch (e) {
      log(`ausência: título ${titulo} — chave ilegível na releitura, não confirma: ${mensagemDeErro(e) ?? "erro sem mensagem"}`);
      resumo.nao_conferidas += doTitulo.length;
      continue;
    }

    // Renova as vivas ANTES de decidir (data que mudou para fora da janela passa a ter a data certa). Falha de
    // gravação = estado incerto: não confirma este título e encerra (como a re-foto).
    try {
      await deps.gravar(titulo, leitura.movimentos);
    } catch (e) {
      log(`ausência: título ${titulo} — gravação falhou, não confirma: ${mensagemDeErro(e) ?? "erro sem mensagem"}`);
      resumo.nao_conferidas += doTitulo.length;
      resumo.interrompido = true;
      i++;
      break;
    }

    resumo.titulos_relidos++;
    for (const c of doTitulo) {
      if (vivas.has(c.chave)) resumo.vivas++;
      else resumo.confirmadas.push(c.chave);
    }
  }
  for (; i < fila.length; i++) resumo.nao_conferidas += porTitulo.get(fila[i])!.length;

  return resumo;
}
