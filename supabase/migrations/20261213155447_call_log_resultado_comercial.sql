-- ============================================================
-- call_log.resultado_comercial — Fase 5 da telefonia (E6): resultado comercial ao encerrar.
-- Plano: docs/superpowers/plans/2026-12-13-telefonia-fase-5-discador.md (PR 5.3)
--
-- Por que coluna nova e não farmer_calls: o farmer_calls só nasce em ligação gravada, conectada e
-- com conteúdo, e o call_result de lá tem outro vocabulário (contato_sucesso, caixa_postal…).
-- O vocabulário aqui é o MESMO do plano tático (DESFECHOS em BotoesDesfecho.tsx): nada de domínio
-- novo.
--
-- Escrita: a própria vendedora, na linha dela, pela policy "call_log own update" que já existe
-- (farmer_id = auth.uid()). Os guardas private.guarda_legal_hold e private.guarda_prospect_call_log
-- não olham estas colunas (pg_get_functiondef de PROD, 2026-12-13).
-- Não é PII: o expurgo de 90 dias não as toca.
--
-- Prova: db/test-call-log-resultado-comercial.sh (PG17, falsificação F1-F4).
-- Sem BEGIN/COMMIT: a transação é do `bun run db:aplicar`. Idempotente.
-- ============================================================

ALTER TABLE public.call_log
  ADD COLUMN IF NOT EXISTS resultado_comercial text,
  ADD COLUMN IF NOT EXISTS resultado_registrado_em timestamptz;

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conrelid = 'public.call_log'::regclass AND conname = 'call_log_resultado_comercial_valido'
  ) THEN
    ALTER TABLE public.call_log ADD CONSTRAINT call_log_resultado_comercial_valido
      CHECK (resultado_comercial IS NULL OR resultado_comercial IN (
        'venda_realizada', 'interesse_futuro', 'sem_interesse', 'nao_atendeu', 'reagendado'
      ));
  END IF;
  -- Resultado e instante andam juntos: um sem o outro é registro pela metade.
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conrelid = 'public.call_log'::regclass AND conname = 'call_log_resultado_com_instante'
  ) THEN
    ALTER TABLE public.call_log ADD CONSTRAINT call_log_resultado_com_instante
      CHECK ((resultado_comercial IS NULL) = (resultado_registrado_em IS NULL));
  END IF;
END
$$;

COMMENT ON COLUMN public.call_log.resultado_comercial IS
  'Resultado comercial marcado pela vendedora ao encerrar (Fase 5, E6). Vocabulário = DESFECHOS do plano tático.';
COMMENT ON COLUMN public.call_log.resultado_registrado_em IS
  'Quando a vendedora marcou o resultado comercial. Nulo junto com resultado_comercial.';

DO $post$
BEGIN
  IF (SELECT count(*) FROM information_schema.columns
      WHERE table_schema = 'public' AND table_name = 'call_log'
        AND column_name IN ('resultado_comercial', 'resultado_registrado_em')) <> 2 THEN
    RAISE EXCEPTION 'POS_RESULTADO_COMERCIAL_FALHOU: colunas ausentes — o app grava em coluna inexistente (42703)';
  END IF;
  IF (SELECT count(*) FROM pg_constraint
      WHERE conrelid = 'public.call_log'::regclass AND convalidated
        AND conname IN ('call_log_resultado_comercial_valido', 'call_log_resultado_com_instante')) <> 2 THEN
    RAISE EXCEPTION 'POS_RESULTADO_COMERCIAL_FALHOU: CHECKs ausentes ou NOT VALID — valor fora do vocabulário entraria';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM pg_policy
    WHERE polrelid = 'public.call_log'::regclass AND polname = 'call_log own update' AND polcmd = 'w'
  ) THEN
    RAISE EXCEPTION 'POS_RESULTADO_COMERCIAL_FALHOU: policy "call_log own update" ausente — a vendedora não grava o resultado';
  END IF;
  RAISE NOTICE 'resultado_comercial: 2 colunas, 2 CHECKs validados, policy own update presente';
END
$post$;
