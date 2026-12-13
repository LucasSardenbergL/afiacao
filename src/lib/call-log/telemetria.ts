// src/lib/call-log/telemetria.ts
//
// Funil de DIAGNÓSTICO da ligação (Fase 0 do plano 2026-12-11-telefonia-central-melhorias).
// O sinal DECISIVO de uso não é este: toda tentativa que passa das validações grava `call_log`
// no servidor (não censurável). Isto aqui mede onde a ligação morre ANTES do registro
// (ramal fora, microfone negado) e o desfecho por causa — via track(), assumidamente censurável.
//
// LGPD: allowlist fechada de chaves. Telefone, nome e texto de fala NUNCA entram, mesmo que o
// caller passe por engano.
import { track } from '@/lib/analytics';

export type EtapaLigacao =
  | 'tentativa'
  | 'registro_ausente'
  | 'mic_negado'
  | 'invite'
  | 'atendida'
  | 'encerrada'
  | 'falhou'
  | 'gravacao_desligada';

export interface PropsLigacao {
  direcao: 'outbound' | 'inbound';
  /** id técnico da sessão (sip_call_id), nunca o telefone. */
  sessao: string;
  causa?: string;
  duracaoSeg?: number | null;
  origem?: string;
}

const CHAVES: ReadonlyArray<keyof PropsLigacao> = ['direcao', 'sessao', 'causa', 'duracaoSeg', 'origem'];

export function trackLigacao(etapa: EtapaLigacao, props: PropsLigacao): void {
  const limpo: Record<string, string | number | null> = {};
  for (const k of CHAVES) {
    if (props[k] !== undefined) limpo[k] = props[k] as string | number | null;
  }
  track(`telefonia.ligacao_${etapa}`, limpo);
}
