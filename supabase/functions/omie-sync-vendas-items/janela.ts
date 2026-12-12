// Janela de emissão do run de `omie-sync-vendas-items` — função PURA (testável com `--no-remote`).
//
// POR QUE EXISTE (2026-12-12, Fase 0 fiscal — docs/historico/fiscal-fase0-medicao.md §PR0.1): os dias
// 2026-05-11, 15, 18, 19 e 20 ficaram com 0 NF no espelho, embora o ListarNF de hoje as devolva
// (61 NFs de venda, ~R$ 73 mil no CR). O cron chama a edge com `dias=3`: um dia que falhou por mais
// de 3 dias nunca mais era revisto, e a janela móvel `dias=N` não alcança um intervalo antigo sem
// varrer tudo até hoje. A janela EXPLÍCITA (`data_inicial`/`data_final`) é o backfill cirúrgico.
//
// Contrato:
// - `data_inicial` e `data_final` vêm JUNTOS (um só = erro, nunca "completa com hoje" calado).
// - formato `YYYY-MM-DD`, data de calendário real (2026-02-30 é erro, não 2026-03-02).
// - `inicio <= fim <= hoje` e no máximo `MAX_DIAS_JANELA_EXPLICITA` dias corridos — o run tem guard
//   de 25s; janela larga demais termina `completo:false` e engana quem esperava o intervalo inteiro.
// - sem os dois campos, vale o comportamento de sempre: `dias` (default 180) até hoje — `dias` presente
//   precisa ser inteiro em [0, 366] (antes, `-1` invertia a janela e `"3"` virava 180 calado).

import { hojeSP, paraDataOmie, somarDias } from "../_shared/hoje-sp.ts";

export const MAX_DIAS_JANELA_EXPLICITA = 31;
const DIAS_PADRAO = 180;
const MAX_DIAS = 366;

export interface Janela {
  /** YYYY-MM-DD (dia de São Paulo), inclusivo. */
  inicio: string;
  /** YYYY-MM-DD (dia de São Paulo), inclusivo. */
  fim: string;
  origem: "dias" | "explicita";
}

export type ResultadoJanela = { ok: true; janela: Janela } | { ok: false; erro: string };

const RE_ISO = /^\d{4}-\d{2}-\d{2}$/;

/** Data de calendário válida em `YYYY-MM-DD` (round-trip: 2026-02-30 vira 03-02 e é rejeitada). */
function dataValida(v: unknown): v is string {
  return typeof v === "string" && RE_ISO.test(v) && somarDias(v, 0) === v;
}

function diasCorridos(inicio: string, fim: string): number {
  let n = 1;
  // Para no teto+1: o número exato acima dele não importa, e uma data de 1900 não vira 45 mil voltas.
  for (let d = inicio; d < fim && n <= MAX_DIAS_JANELA_EXPLICITA; d = somarDias(d, 1)) n++;
  return n;
}

export function resolverJanela(body: Record<string, unknown>, agora: Date): ResultadoJanela {
  // PRESENÇA da chave, não valor: `{data_inicial:null}` é janela explícita malformada (erro), nunca
  // "ausente" — senão cai calado no default de 180 dias.
  const temIni = "data_inicial" in body;
  const temFim = "data_final" in body;
  const hoje = hojeSP(agora);

  if (temIni || temFim) {
    if (!temIni || !temFim) {
      return { ok: false, erro: "data_inicial e data_final vêm juntas (janela explícita)" };
    }
    if (!dataValida(body.data_inicial) || !dataValida(body.data_final)) {
      return { ok: false, erro: "data_inicial/data_final precisam ser datas válidas em YYYY-MM-DD" };
    }
    const inicio = body.data_inicial;
    const fim = body.data_final;
    if (inicio > fim) return { ok: false, erro: "data_inicial depois de data_final" };
    if (fim > hoje) return { ok: false, erro: "data_final no futuro" };
    const dias = diasCorridos(inicio, fim);
    if (dias > MAX_DIAS_JANELA_EXPLICITA) {
      return {
        ok: false,
        erro: `janela explícita de ${dias} dias passa do teto de ${MAX_DIAS_JANELA_EXPLICITA} (fatie o backfill)`,
      };
    }
    return { ok: true, janela: { inicio, fim, origem: "explicita" } };
  }

  if ("dias" in body && !(Number.isInteger(body.dias) && (body.dias as number) >= 0 && (body.dias as number) <= MAX_DIAS)) {
    return { ok: false, erro: `dias precisa ser inteiro entre 0 e ${MAX_DIAS}` };
  }
  const dias = "dias" in body ? (body.dias as number) : DIAS_PADRAO;
  return { ok: true, janela: { inicio: somarDias(hoje, -dias), fim: hoje, origem: "dias" } };
}

/** `YYYY-MM-DD` → `DD/MM/AAAA` (formato do filtro `dEmiInicial`/`dEmiFinal` do ListarNF). */
export const isoParaOmie = paraDataOmie;
