// src/lib/call-log/datas-historico.ts
import { format, formatDistanceStrict, isSameDay, isSameYear, startOfDay, subDays } from 'date-fns';
import { ptBR } from 'date-fns/locale';

/**
 * Datas do histórico da Central (Fase 3, D10): separador por dia + hora relativa. Puro (recebe `agora`)
 * para o teste não depender do relógio. Fuso = o do navegador, como o resto da tela.
 */

/** Rótulo do separador: "Hoje", "Ontem", "segunda, 7 de dezembro" (+ ano fora do ano corrente). */
export function rotuloDoDia(data: Date, agora: Date): string {
  if (isSameDay(data, agora)) return 'Hoje';
  if (isSameDay(data, subDays(agora, 1))) return 'Ontem';
  const padrao = isSameYear(data, agora) ? "EEEE, d 'de' MMMM" : "d 'de' MMMM 'de' yyyy";
  return format(data, padrao, { locale: ptBR });
}

/**
 * Hora da linha. Hoje → relativa ("há 5 minutos", "agora há pouco" abaixo de 1 min); outros dias → "14:32"
 * (o dia já está no separador). Data no futuro (relógio do aparelho atrasado) → hora, nunca "em 3 min".
 */
export function rotuloDaHora(data: Date, agora: Date): string {
  const diffMs = agora.getTime() - data.getTime();
  if (isSameDay(data, agora) && diffMs >= 0) {
    if (diffMs < 60_000) return 'agora há pouco';
    return formatDistanceStrict(data, agora, { locale: ptBR, addSuffix: true, roundingMethod: 'floor' });
  }
  return format(data, 'HH:mm');
}

export interface GrupoDoDia<T> {
  /** Chave estável do dia (yyyy-MM-dd local). */
  chave: string;
  rotulo: string;
  linhas: T[];
}

/**
 * Agrupa por dia LOCAL preservando a ordem recebida (a lista já vem `started_at desc`). Dia que reaparece
 * fora de sequência (não deveria, com a ordem estável) vira grupo novo em vez de reordenar a lista.
 */
export function agruparPorDia<T extends { started_at: string }>(linhas: readonly T[], agora: Date): GrupoDoDia<T>[] {
  const grupos: GrupoDoDia<T>[] = [];
  for (const linha of linhas) {
    const data = new Date(linha.started_at);
    const chave = format(startOfDay(data), 'yyyy-MM-dd');
    const ultimo = grupos[grupos.length - 1];
    if (ultimo && ultimo.chave === chave) ultimo.linhas.push(linha);
    else grupos.push({ chave, rotulo: rotuloDoDia(data, agora), linhas: [linha] });
  }
  return grupos;
}
