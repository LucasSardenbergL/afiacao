// src/lib/call-log/agrupar-tentativas.ts
import { format, startOfDay } from 'date-fns';

/**
 * Agrupamento de tentativas do histórico da Central (Fase 3, D5): ligações para/de o MESMO número, no
 * MESMO dia local e da MESMA vendedora viram um item só ("3 tentativas"), expansível.
 *
 * Regras (cada uma com teste que falsifica):
 * - Chave = dia local + `farmer_id` + `phone_normalized`. Dias diferentes nunca juntam; na aba Time, duas
 *   vendedoras ligando para o mesmo número também não (o grupo esconderia quem ligou — D8).
 * - Linha sem `phone_normalized` (expurgada pela retenção de 90 dias, ou nunca normalizada) NUNCA agrupa:
 *   "sem número" não é "o mesmo número".
 * - Preserva a ordem recebida (`started_at desc`): o grupo ocupa a posição da tentativa mais RECENTE, e as
 *   linhas dentro dele seguem a mesma ordem.
 * - Opera sobre as linhas JÁ carregadas (paginação): quando a próxima página chega, o grupo cresce — não
 *   duplica, porque `achatarPaginas` já descartou id repetido. A contagem pode estar incompleta só no
 *   ÚLTIMO dia carregado com página pendente: quem chama marca `podeContinuar` (`marcarBorda`).
 */

export interface LinhaAgrupavel {
  id: string;
  started_at: string;
  farmer_id: string;
  phone_normalized: string | null;
}

export type ItemHistorico<T> =
  | { tipo: 'unica'; chave: string; linha: T }
  | { tipo: 'grupo'; chave: string; linhas: T[]; podeContinuar: boolean };

function diaLocal(iso: string): string {
  return format(startOfDay(new Date(iso)), 'yyyy-MM-dd');
}

export function chaveTentativa(l: LinhaAgrupavel): string | null {
  if (!l.phone_normalized) return null;
  return `${diaLocal(l.started_at)}|${l.farmer_id}|${l.phone_normalized}`;
}

export function agruparTentativas<T extends LinhaAgrupavel>(linhas: readonly T[]): ItemHistorico<T>[] {
  const porChave = new Map<string, T[]>();
  const ordem: Array<{ chave: string | null; linha: T }> = [];
  for (const linha of linhas) {
    const chave = chaveTentativa(linha);
    if (chave === null) {
      ordem.push({ chave: null, linha });
      continue;
    }
    const existente = porChave.get(chave);
    if (existente) existente.push(linha);
    else {
      porChave.set(chave, [linha]);
      ordem.push({ chave, linha });
    }
  }
  return ordem.map(({ chave, linha }): ItemHistorico<T> => {
    if (chave === null) return { tipo: 'unica', chave: linha.id, linha };
    const grupo = porChave.get(chave) as T[];
    if (grupo.length === 1) return { tipo: 'unica', chave: linha.id, linha };
    return { tipo: 'grupo', chave, linhas: grupo, podeContinuar: false };
  });
}

/**
 * Borda da paginação: com página pendente, a próxima pode trazer mais tentativas do MESMO dia que a
 * última linha carregada. Só os grupos desse dia ficam `podeContinuar` ("3+ tentativas"): rotular "3"
 * seria afirmar uma contagem que ainda não se tem.
 */
export function marcarBorda<T extends LinhaAgrupavel>(
  itens: ItemHistorico<T>[], ultimaCarregada: T | undefined, haMais: boolean,
): ItemHistorico<T>[] {
  if (!haMais || !ultimaCarregada) return itens;
  const diaBorda = diaLocal(ultimaCarregada.started_at);
  return itens.map((it) =>
    it.tipo === 'grupo' && diaLocal(it.linhas[0].started_at) === diaBorda ? { ...it, podeContinuar: true } : it);
}

/** Rótulo do contador. Só perdidas/não atendidas = "tentativas"; com alguma atendida = "ligações". */
export function rotuloDoGrupo(
  linhas: readonly { status: string }[], podeContinuar: boolean,
): string {
  const atendeuAlguma = linhas.some((l) => l.status === 'ended' || l.status === 'answered');
  const n = `${linhas.length}${podeContinuar ? '+' : ''}`;
  return `${n} ${atendeuAlguma ? 'ligações' : 'tentativas'}`;
}
