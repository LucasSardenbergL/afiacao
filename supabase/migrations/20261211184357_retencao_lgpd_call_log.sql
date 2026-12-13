-- ============================================================
-- call_log — retenção LGPD da identificação da chamada (90 dias, com legal hold)
-- Plano: docs/superpowers/plans/2026-12-11-telefonia-central-melhorias.md (Tarefa 2.7, B7/B8)
--
-- Estende o expurgo diário que já roda em prod (M-36, 20261012205652_retencao_lgpd_conversas.sql,
-- cron `lgpd-expurgo-conversas-diario` 04:40 UTC chamando private.expurgar_conteudo_conversas(90)).
-- Mesmo prazo, mesmo piso de 90 dias, mesmo mecanismo de legal hold — sem função nem cron paralelo.
--
-- O QUE SAI do call_log (started_at < corte, salvo legal hold):
--   display_name   → NULL (nome como veio do caller-id/agenda — citação literal de pessoa)
--   phone_raw      → NULL (o número como foi discado/recebido, com formatação)
--   source_payload → NULL (payload cru do provedor: pode citar número e nome literalmente)
--
-- O QUE FICA, e por quê:
--   · direção, status, horários, duração, provider, recorded — o REGISTRO de negócio da ligação.
--   · customer_user_id / matched_contact_id — vínculo a cadastro; o nome se resolve na leitura (Fase 3).
--   · phone_normalized — chave de agrupamento/vínculo do histórico. Fica FORA de propósito nesta
--     entrega (escopo da Tarefa 2.7 = phone_raw + display_name); anular é decisão de produto à parte.
--   · caller_id_used — é o número DA EMPRESA usado na saída, não dado do titular.
--   · call_log não tem transcrição/resumo/análise (o conteúdo de fala vive em farmer_calls.transcript,
--     já expurgado pelo M-36). Áudio fica no provedor SIP (Nvoip), fora do alcance do SQL.
--
-- LEGAL HOLD: `legal_hold` + `legal_hold_motivo` no call_log, com o MESMO CHECK do M-36 (hold sem
-- motivo é recusado).
--
-- Execução: a postcondição EXECUTA a função (PL/pgSQL é late-bound) dentro de um sub-bloco que é
-- revertido no fim — prova o runtime e o efeito sem mutar a prod no apply. O expurgo real das linhas
-- antigas acontece no próximo run do cron (04:40 UTC).
--
-- Caminho: bun run db:aplicar (o executor fornece a transação — este arquivo NÃO leva BEGIN/COMMIT).
-- Molde: TRAVA → PRE → CREATE OR REPLACE → PÓS (sql-house-style, "Recriar objeto VIVO").
-- Predecessor (pg_get_functiondef da prod via psql-ro em 2026-12-11): md5(prosrc)=5be240502d30b83ae10597ae2c616ef7,
-- idêntico ao corpo do repo em 20261012205652. REPLACE preserva o ACL (só postgres executa).
-- Idempotente: re-rodar re-afirma o mesmo estado.
-- Prova: db/test-retencao-lgpd-call-log.sh
-- ============================================================

-- ------------------------------------------------------------
-- 1) Legal hold no call_log
-- ------------------------------------------------------------
ALTER TABLE public.call_log ADD COLUMN IF NOT EXISTS legal_hold boolean NOT NULL DEFAULT false;
ALTER TABLE public.call_log ADD COLUMN IF NOT EXISTS legal_hold_motivo text;

DO $chk$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_catalog.pg_constraint
     WHERE conrelid = 'public.call_log'::regclass
       AND conname = 'call_log_legal_hold_motivo_chk'
  ) THEN
    ALTER TABLE public.call_log ADD CONSTRAINT call_log_legal_hold_motivo_chk
      CHECK (NOT legal_hold OR nullif(btrim(legal_hold_motivo), '') IS NOT NULL);
  END IF;
END
$chk$;

-- ------------------------------------------------------------
-- 2) TRAVA (antes de ler): ALTER sem efeito com a volatilidade VIVA ('v')
-- ------------------------------------------------------------
DO $trava$
BEGIN
  IF to_regprocedure('private.expurgar_conteudo_conversas(integer)') IS NOT NULL THEN
    ALTER FUNCTION private.expurgar_conteudo_conversas(integer) VOLATILE;
  END IF;
END
$trava$;

-- ------------------------------------------------------------
-- 3) PRE anti-deriva: corpo vivo ∈ {predecessor revisado, este}. Ausente ABORTA.
-- ------------------------------------------------------------
DO $pre$
DECLARE
  v_vivo text;
BEGIN
  SELECT md5(p.prosrc) INTO v_vivo
    FROM pg_catalog.pg_proc p
   WHERE p.oid = to_regprocedure('private.expurgar_conteudo_conversas(integer)');
  IF v_vivo IS NULL OR v_vivo NOT IN ('5be240502d30b83ae10597ae2c616ef7', '535c0ac47ab3da4596b3865dda9cace3') THEN
    RAISE EXCEPTION 'PRE_RETENCAO_CALL_LOG_FALHOU: corpo vivo md5=% não é o predecessor revisado nem este', v_vivo;
  END IF;
END
$pre$;

-- ------------------------------------------------------------
-- 4) Função de expurgo — acrescenta o call_log; o resto é byte-a-byte o predecessor
-- ------------------------------------------------------------
CREATE OR REPLACE FUNCTION private.expurgar_conteudo_conversas(p_dias int DEFAULT 90)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO 'public'
AS $function$
DECLARE
  v_corte timestamptz;
  v_calls bigint;
  v_sessoes bigint;
  v_eventos bigint;
  v_msgs bigint;
  v_webhook bigint;
  v_call_log bigint;
BEGIN
  IF p_dias IS NULL OR p_dias < 90 THEN
    RAISE EXCEPTION 'retencao_minima: p_dias=% < 90', p_dias USING ERRCODE = '22023';
  END IF;
  v_corte := now() - make_interval(days => p_dias);

  UPDATE public.farmer_calls
     SET transcript = NULL
   WHERE created_at < v_corte AND NOT legal_hold AND transcript IS NOT NULL;
  GET DIAGNOSTICS v_calls = ROW_COUNT;

  UPDATE public.farmer_copilot_sessions
     SET transcript_summary = NULL
   WHERE started_at < v_corte AND NOT legal_hold AND transcript_summary IS NOT NULL;
  GET DIAGNOSTICS v_sessoes = ROW_COUNT;

  UPDATE public.farmer_copilot_events e
     SET transcript_snippet = NULL
   WHERE e.created_at < v_corte AND e.transcript_snippet IS NOT NULL
     AND NOT EXISTS (SELECT 1 FROM public.farmer_copilot_sessions s WHERE s.id = e.session_id AND s.legal_hold);
  GET DIAGNOSTICS v_eventos = ROW_COUNT;

  UPDATE public.whatsapp_messages m
     SET body = NULL, transcript = NULL, media_url = NULL, media_id = NULL
   WHERE m.created_at < v_corte
     AND (m.body IS NOT NULL OR m.transcript IS NOT NULL OR m.media_url IS NOT NULL OR m.media_id IS NOT NULL)
     AND NOT EXISTS (SELECT 1 FROM public.whatsapp_conversations c WHERE c.id = m.conversation_id AND c.legal_hold);
  GET DIAGNOSTICS v_msgs = ROW_COUNT;

  DELETE FROM public.whatsapp_webhook_events
   WHERE received_at < v_corte AND processed_at IS NOT NULL;
  GET DIAGNOSTICS v_webhook = ROW_COUNT;

  UPDATE public.call_log
     SET display_name = NULL, phone_raw = NULL, source_payload = NULL
   WHERE started_at < v_corte AND NOT legal_hold
     AND (display_name IS NOT NULL OR phone_raw IS NOT NULL OR source_payload IS NOT NULL);
  GET DIAGNOSTICS v_call_log = ROW_COUNT;

  RETURN jsonb_build_object(
    'corte', v_corte,
    'farmer_calls_transcript', v_calls,
    'copilot_sessions_summary', v_sessoes,
    'copilot_events_snippet', v_eventos,
    'whatsapp_messages_conteudo', v_msgs,
    'whatsapp_webhook_events_apagados', v_webhook,
    'call_log_identificacao', v_call_log
  );
END;
$function$;

REVOKE ALL ON FUNCTION private.expurgar_conteudo_conversas(int) FROM PUBLIC, anon, authenticated;

-- ------------------------------------------------------------
-- 5) PÓS: corpo vivo é ESTE; colunas, CHECK, ACL e o cron que o chama
-- ------------------------------------------------------------
DO $pos$
DECLARE
  v_cols int;
  v_job  int;
BEGIN
  IF (SELECT md5(p.prosrc) FROM pg_catalog.pg_proc p
       WHERE p.oid = to_regprocedure('private.expurgar_conteudo_conversas(integer)'))
     IS DISTINCT FROM '535c0ac47ab3da4596b3865dda9cace3' THEN
    RAISE EXCEPTION 'POS_RETENCAO_CALL_LOG_FALHOU: corpo vivo não é o desta migration';
  END IF;
  SELECT count(*) INTO v_cols FROM information_schema.columns
   WHERE table_schema = 'public' AND table_name = 'call_log'
     AND column_name IN ('legal_hold', 'legal_hold_motivo');
  SELECT count(*) INTO v_job FROM cron.job
   WHERE jobname = 'lgpd-expurgo-conversas-diario' AND active
     AND command LIKE '%private.expurgar_conteudo_conversas(90)%';
  IF v_cols <> 2
     OR NOT EXISTS (SELECT 1 FROM pg_catalog.pg_constraint
                     WHERE conrelid = 'public.call_log'::regclass
                       AND conname = 'call_log_legal_hold_motivo_chk' AND convalidated)
     OR v_job <> 1
     OR has_function_privilege('anon', 'private.expurgar_conteudo_conversas(integer)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'private.expurgar_conteudo_conversas(integer)', 'EXECUTE') THEN
    RAISE EXCEPTION 'POS_RETENCAO_CALL_LOG_FALHOU cols=% job=%', v_cols, v_job;
  END IF;
END
$pos$;

-- ------------------------------------------------------------
-- 6) Postcondição EXECUTANDO, revertida: semeia 3 linhas, roda o expurgo, confere, desfaz tudo.
--    O sub-bloco termina SEMPRE com RAISE 'RCL00' (capturado) → o PG reverte o sub-bloco inteiro,
--    inclusive o expurgo das linhas reais. Qualquer outro erro sobe e aborta a migration.
-- ------------------------------------------------------------
DO $exec$
DECLARE
  v_velha uuid := gen_random_uuid();
  v_nova  uuid := gen_random_uuid();
  v_hold  uuid := gen_random_uuid();
  v_res   jsonb;
  v_falha text;
BEGIN
  BEGIN
    INSERT INTO public.call_log (id, farmer_id, direction, provider, display_name, phone_raw,
                                 phone_normalized, source_payload, started_at, legal_hold, legal_hold_motivo)
    VALUES
      (v_velha, gen_random_uuid(), 'inbound', 'manual', 'Fulano Velho', '(11) 9999-0001', '1199990001',
       '{"de":"(11) 9999-0001"}'::jsonb, now() - interval '200 days', false, NULL),
      (v_nova,  gen_random_uuid(), 'inbound', 'manual', 'Fulano Novo',  '(11) 9999-0002', '1199990002',
       '{"de":"(11) 9999-0002"}'::jsonb, now() - interval '10 days',  false, NULL),
      (v_hold,  gen_random_uuid(), 'inbound', 'manual', 'Fulano Hold',  '(11) 9999-0003', '1199990003',
       '{"de":"(11) 9999-0003"}'::jsonb, now() - interval '200 days', true, 'postcondicao da migration');

    v_res := private.expurgar_conteudo_conversas(90);

    v_falha := CASE
      WHEN NOT (v_res ? 'call_log_identificacao') THEN 'RETORNO_SEM_CHAVE ' || v_res::text
      WHEN EXISTS (SELECT 1 FROM public.call_log WHERE id = v_velha
                    AND (display_name IS NOT NULL OR phone_raw IS NOT NULL OR source_payload IS NOT NULL))
        THEN 'VELHA_NAO_ANULADA'
      WHEN NOT EXISTS (SELECT 1 FROM public.call_log WHERE id = v_velha AND phone_normalized = '1199990001')
        THEN 'VELHA_PERDEU_O_QUE_FICA'
      WHEN NOT EXISTS (SELECT 1 FROM public.call_log WHERE id = v_nova
                        AND display_name = 'Fulano Novo' AND phone_raw = '(11) 9999-0002' AND source_payload IS NOT NULL)
        THEN 'NOVA_TOCADA'
      WHEN NOT EXISTS (SELECT 1 FROM public.call_log WHERE id = v_hold
                        AND display_name = 'Fulano Hold' AND phone_raw = '(11) 9999-0003' AND source_payload IS NOT NULL)
        THEN 'HOLD_TOCADA'
      ELSE NULL
    END;
    IF v_falha IS NOT NULL THEN
      RAISE EXCEPTION 'EXEC_RETENCAO_CALL_LOG_FALHOU: %', v_falha;
    END IF;

    BEGIN
      UPDATE public.call_log SET legal_hold = true, legal_hold_motivo = '  ' WHERE id = v_nova;
      RAISE EXCEPTION 'EXEC_RETENCAO_CALL_LOG_FALHOU: HOLD_SEM_MOTIVO_ACEITO';
    EXCEPTION WHEN check_violation THEN
      NULL;
    END;

    RAISE EXCEPTION 'reverter' USING ERRCODE = 'RCL00';
  EXCEPTION WHEN SQLSTATE 'RCL00' THEN
    NULL;
  END;

  IF EXISTS (SELECT 1 FROM public.call_log WHERE id IN (v_velha, v_nova, v_hold)) THEN
    RAISE EXCEPTION 'EXEC_RETENCAO_CALL_LOG_FALHOU: PROVA_NAO_REVERTIDA';
  END IF;
END
$exec$;
