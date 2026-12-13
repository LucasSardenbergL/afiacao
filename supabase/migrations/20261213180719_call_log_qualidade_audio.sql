-- ============================================================
-- call_log.qualidade_audio — Fase 6 da telefonia (G2): qualidade do áudio nos dois sentidos.
-- Plano: docs/superpowers/plans/2026-12-13-telefonia-fase-6-qualidade.md (PR 6.2)
--
-- O que guarda: o resumo do RTCPeerConnection.getStats() no fim da ligação — bytes, pacotes,
-- perda e jitter de envio e de recebimento, e o RTT. Formato versionado pela chave "v".
--
-- Por que coluna e não o ledger (analytics_ledger_registrar): qualidade é propriedade DA LIGAÇÃO
-- (1 valor por sip_call_id); o ledger é de jornada, com dedup por dia e allowlist de evento — duas
-- ligações no mesmo dia colidiriam. Na coluna, o dado cruza direto com status, duração e resultado.
-- jsonb e não 10 colunas: um escritor só (o contexto WebRTC, no fim da ligação), escrita única, e
-- sem dinheiro — a regra "sinal money-path nunca em jsonb multi-writer" não se aplica.
--
-- Escrita: a própria vendedora, na linha dela, pela policy "call_log own update" que já existe.
-- Os guardas private.guarda_legal_hold e private.guarda_prospect_call_log não olham estas colunas
-- (pg_get_functiondef de PROD, 2026-12-13). Não é PII: o expurgo de 90 dias não as toca.
--
-- Prova: db/test-call-log-qualidade-audio.sh (PG17, falsificação F1-F5).
-- Sem BEGIN/COMMIT: a transação é do `bun run db:aplicar`. Idempotente.
-- ============================================================

ALTER TABLE public.call_log
  ADD COLUMN IF NOT EXISTS qualidade_audio jsonb,
  ADD COLUMN IF NOT EXISTS qualidade_registrada_em timestamptz;

DO $$
BEGIN
  -- Forma: objeto com a versão do formato. Array, número ou texto não são resumo de stats.
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conrelid = 'public.call_log'::regclass AND conname = 'call_log_qualidade_audio_forma'
  ) THEN
    ALTER TABLE public.call_log ADD CONSTRAINT call_log_qualidade_audio_forma
      CHECK (qualidade_audio IS NULL
             OR (jsonb_typeof(qualidade_audio) = 'object' AND qualidade_audio ? 'v'));
  END IF;
  -- Teto de tamanho: o resumo tem ~300 bytes. O client escreve direto (RLS), então o teto impede
  -- que a coluna vire depósito de relatório inteiro do getStats.
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conrelid = 'public.call_log'::regclass AND conname = 'call_log_qualidade_audio_tamanho'
  ) THEN
    ALTER TABLE public.call_log ADD CONSTRAINT call_log_qualidade_audio_tamanho
      CHECK (qualidade_audio IS NULL OR pg_column_size(qualidade_audio) <= 2048);
  END IF;
  -- Resumo e instante andam juntos.
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conrelid = 'public.call_log'::regclass AND conname = 'call_log_qualidade_com_instante'
  ) THEN
    ALTER TABLE public.call_log ADD CONSTRAINT call_log_qualidade_com_instante
      CHECK ((qualidade_audio IS NULL) = (qualidade_registrada_em IS NULL));
  END IF;
END
$$;

COMMENT ON COLUMN public.call_log.qualidade_audio IS
  'Resumo do getStats() no fim da ligação (Fase 6, G2): envio/recebimento (bytes, pacotes, perda, jitter) e rtt. Chave v = versão.';
COMMENT ON COLUMN public.call_log.qualidade_registrada_em IS
  'Quando o resumo de qualidade foi gravado. Nulo junto com qualidade_audio.';

DO $post$
BEGIN
  IF (SELECT count(*) FROM information_schema.columns
      WHERE table_schema = 'public' AND table_name = 'call_log'
        AND column_name IN ('qualidade_audio', 'qualidade_registrada_em')) <> 2 THEN
    RAISE EXCEPTION 'POS_QUALIDADE_AUDIO_FALHOU: colunas ausentes — o app grava em coluna inexistente (42703)';
  END IF;
  IF (SELECT count(*) FROM pg_constraint
      WHERE conrelid = 'public.call_log'::regclass AND convalidated
        AND conname IN ('call_log_qualidade_audio_forma', 'call_log_qualidade_audio_tamanho',
                        'call_log_qualidade_com_instante')) <> 3 THEN
    RAISE EXCEPTION 'POS_QUALIDADE_AUDIO_FALHOU: CHECKs ausentes ou NOT VALID — resumo fora da forma entraria';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM pg_policy
    WHERE polrelid = 'public.call_log'::regclass AND polname = 'call_log own update' AND polcmd = 'w'
  ) THEN
    RAISE EXCEPTION 'POS_QUALIDADE_AUDIO_FALHOU: policy "call_log own update" ausente — a vendedora não grava a qualidade';
  END IF;
  RAISE NOTICE 'qualidade_audio: 2 colunas, 3 CHECKs validados, policy own update presente';
END
$post$;
