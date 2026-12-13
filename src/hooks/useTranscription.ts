import { useCallback, useEffect, useRef, useState } from 'react';
import { TranscriptionEngine } from '@/lib/transcription/transcription-engine';
import type { TranscriptTurn, TranscriptionStatus } from '@/lib/transcription/types';
import { invokeFunction } from '@/lib/invoke-function';

interface UseTranscriptionOptions {
  vendorStream: MediaStream | null;
  clientStream: MediaStream | null;
  /** Quando false, hook fica idle (não inicia engine, não consome créditos Deepgram) */
  enabled: boolean;
  /**
   * Id da sessão de chamada (atendimento). A FRONTEIRA da transcrição: trocar de sessão para o
   * motor e zera turnos/erro na hora, mesmo sem passar por enabled=false — antes, a chamada B que
   * conectava antes do áudio remoto herdava os turnos de A (LGPD, plano 2026-12-11 Tarefa 2.4).
   */
  sessao?: string | null;
}

export interface UseTranscriptionReturn {
  status: TranscriptionStatus;
  turns: TranscriptTurn[];
  error: string | null;
  /**
   * C7 — os turnos da sessão `sessao` DEPOIS da descarga do motor (o último trecho de áudio e os finais
   * que o Deepgram devolve depois do fim). Motor da sessão ainda vivo → encerra agora. Sessão sem motor
   * → []. Nunca devolve turnos de outra sessão (LGPD). Identidade estável.
   */
  finalizar: (sessao: string | null) => Promise<TranscriptTurn[]>;
}

/** Motor + a sessão dele + o acumulado PRÓPRIO (sobrevive à troca de sessão na tela). */
interface MotorDaSessao {
  motor: TranscriptionEngine;
  sessao: string | null;
  acumulado: TranscriptTurn[];
}

/** Interim do mesmo turno substitui (preservando o início); turno novo entra no fim. */
function aplicarTurno(lista: TranscriptTurn[], turn: TranscriptTurn): TranscriptTurn[] {
  const idx = lista.findIndex((t) => t.id === turn.id);
  if (idx < 0) return [...lista, turn];
  const next = [...lista];
  next[idx] = { ...turn, startedAt: lista[idx].startedAt };
  return next;
}

/** Quantos encerramentos recentes ficam guardados para o `finalizar` (o fim de uma ligação só lê o seu). */
const ENCERRAMENTOS_GUARDADOS = 3;

/**
 * Hook React que gerencia transcrição ao vivo via TranscriptionEngine.
 *
 * Quando `enabled=true` E ambos os streams existem: fetcha token Deepgram,
 * inicia o engine e popula `turns` em tempo real.
 *
 * Quando `enabled=false` OU algum stream ausente: o motor ENCERRA (descarga graciosa, C7).
 *
 * Status (C7): `connecting` até um canal abrir; `parcial` com um só; `active` ("ao vivo") só com os
 * dois. Antes virava `active` no `start`, sem nenhum socket aberto.
 *
 * Fim (C7): o motor que encerra segue acumulando os finais que chegam na descarga, no acumulado DELE
 * (`finalizar` lê esse); a tela só mostra turnos do motor corrente — a sessão seguinte nunca herda.
 */
export function useTranscription(opts: UseTranscriptionOptions): UseTranscriptionReturn {
  const { vendorStream, clientStream, enabled, sessao = null } = opts;
  const temStreams = !!vendorStream && !!clientStream;
  const [status, setStatus] = useState<TranscriptionStatus>('idle');
  const [turns, setTurns] = useState<TranscriptTurn[]>([]);
  const [error, setError] = useState<string | null>(null);
  const engineRef = useRef<MotorDaSessao | null>(null);
  const encerramentosRef = useRef(new Map<string | null, Promise<TranscriptTurn[]>>());

  // Mantém refs atualizadas dos streams para o startup async usar a versão mais recente
  const vendorStreamRef = useRef<MediaStream | null>(vendorStream);
  const clientStreamRef = useRef<MediaStream | null>(clientStream);
  vendorStreamRef.current = vendorStream;
  clientStreamRef.current = clientStream;

  /** Tira o motor de cena e guarda a promessa dos turnos dele, já descarregados. */
  const encerrarMotor = useCallback((atual: MotorDaSessao) => {
    if (engineRef.current === atual) engineRef.current = null;
    const fim = atual.motor
      .encerrar()
      .catch(() => { /* descarga falhou: fica o que já chegou */ })
      .then(() => [...atual.acumulado]);
    const mapa = encerramentosRef.current;
    mapa.delete(atual.sessao);
    mapa.set(atual.sessao, fim);
    while (mapa.size > ENCERRAMENTOS_GUARDADOS) mapa.delete(mapa.keys().next().value as string | null);
  }, []);

  // Fronteira de sessão: roda ANTES do efeito de início (ordem de declaração), então a sessão
  // nova sempre parte do zero e o motor antigo sai de cena antes do novo nascer.
  useEffect(() => {
    if (engineRef.current) encerrarMotor(engineRef.current);
    setTurns([]);
    setError(null);
    setStatus('idle');
  }, [sessao, encerrarMotor]);

  useEffect(() => {
    // Caso desabilitado / sem streams: encerra o motor (descarga) e zera status
    if (!enabled || !vendorStream || !clientStream) {
      if (engineRef.current) encerrarMotor(engineRef.current);
      setStatus('idle');
      return;
    }

    // Se engine já existe (mesma sessão), nada a fazer
    if (engineRef.current) {
      return;
    }

    let cancelled = false;
    // Nova sessão: zera os turns/erro da chamada ANTERIOR. Sem isto, a transcrição de
    // uma ligação vaza para a próxima (o Provider WebRTC é global e não desmonta entre
    // chamadas) — persistiria conversa do cliente A em `farmer_calls` do cliente B e
    // contaminaria os sinais/CRM (LGPD). Seguro: só executa quando engineRef é null,
    // nunca no meio de uma chamada ativa.
    setTurns([]);
    setStatus('connecting');
    setError(null);
    const sessaoDoMotor = sessao;

    (async () => {
      try {
        const { key } = await invokeFunction<{ key: string; expiresAt: string }>(
          'deepgram-token',
          {}
        );
        if (cancelled) return;

        const engine = new TranscriptionEngine({ apiKey: key });
        const atual: MotorDaSessao = { motor: engine, sessao: sessaoDoMotor, acumulado: [] };
        engineRef.current = atual;

        engine.on('turn', (turn) => {
          // O acumulado é do MOTOR: o final que chega na descarga ainda entra na sessão dele.
          atual.acumulado = aplicarTurno(atual.acumulado, turn);
          // Turno atrasado de um motor que já não é o da sessão corrente → fora da tela.
          if (engineRef.current !== atual) return;
          setTurns((prev) => aplicarTurno(prev, turn));
        });

        engine.on('canais', ({ vendedor, cliente }) => {
          if (engineRef.current !== atual) return;
          setStatus(vendedor && cliente ? 'active' : vendedor || cliente ? 'parcial' : 'connecting');
        });

        engine.on('error', (err) => {
          if (engineRef.current !== atual) return;
          setError(err.message);
          setStatus('error');
        });

        const vs = vendorStreamRef.current;
        const cs = clientStreamRef.current;
        if (!vs || !cs) {
          // Streams sumiram durante o fetch do token — aborta
          engine.stop();
          engineRef.current = null;
          setStatus('idle');
          return;
        }
        engine.start({ vendorStream: vs, clientStream: cs });
      } catch (err) {
        if (cancelled) return;
        const msg = err instanceof Error ? err.message : 'Erro na transcrição';
        setError(msg);
        setStatus('error');
      }
    })();

    return () => {
      cancelled = true;
    };
    // Re-avalia quando o áudio chega atrasado (temStreams) e a cada sessão; streams por ref.
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [enabled, temStreams, sessao]);

  // Cleanup definitivo no unmount
  useEffect(() => {
    return () => {
      if (engineRef.current) encerrarMotor(engineRef.current);
    };
  }, [encerrarMotor]);

  const finalizar = useCallback((sessaoAlvo: string | null): Promise<TranscriptTurn[]> => {
    const atual = engineRef.current;
    if (atual && atual.sessao === sessaoAlvo) {
      encerrarMotor(atual);
      setStatus('idle');
    }
    return encerramentosRef.current.get(sessaoAlvo) ?? Promise.resolve([]);
  }, [encerrarMotor]);

  return { status, turns, error, finalizar };
}
