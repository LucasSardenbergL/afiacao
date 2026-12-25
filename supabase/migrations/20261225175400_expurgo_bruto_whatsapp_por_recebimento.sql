-- ============================================================
-- Expurgo LGPD: o bruto do webhook do WhatsApp passa a cortar pela DATA DE RECEBIMENTO
-- Fatia F0.1 do plano docs/superpowers/plans/2026-12-25-agente-pedido-whatsapp-f0-f1.md (spec §7).
--
-- Antes: o DELETE de public.whatsapp_webhook_events exigia a marca de processamento preenchida, e nenhum
-- escritor a preenche para o WhatsApp (a edge whatsapp-inbound só insere o payload). Resultado medido em
-- produção em 2026-12-25: 1 linha de 2026-05-30 que o expurgo diário nunca apagou. Com o agente de pedido
-- ligado, o texto integral do cliente e o telefone ficariam no bruto sem prazo.
--
-- Agora: toda linha do bruto recebida há mais de p_dias é apagada. É a ÚNICA mudança de comportamento:
-- assinatura, ACL, recusa de p_dias < 90 e os demais sete efeitos ficam byte a byte como estavam.
--
-- O que o corte NÃO afeta (conferido em produção por psql-ro, 2026-12-25 20:51 UTC):
--   · nenhuma chave estrangeira aponta para o bruto (whatsapp_inbound_paradas.evento_id é uuid solto);
--   · whatsapp_inbound_reconciliar conta o bruto numa janela fixa da troca de edge, e a reconciliação já
--     foi marcada (inbound_reconciliado_em = 2026-12-21);
--   · o gatilho trg_whatsapp_webhook_events_paradas é só de INSERT.
-- Limite conhecido: o bruto não tem ligação com a conversa, então legal_hold não o alcança (nunca
-- alcançou); o conteúdo da conversa em retenção legal segue preservado em whatsapp_messages.
--
-- Caminho de apply: `bun run db:aplicar` (a transação é do executor; este arquivo não traz BEGIN/COMMIT).
-- Prova executada: db/test-expurgo-bruto-whatsapp.sh.
-- ============================================================

-- TRAVA → PRE → REPLACE → PÓS (database.md §2, "A PRE anti-deriva TRAVA antes de ler")
DO $trava$
BEGIN
  ALTER FUNCTION private.expurgar_conteudo_conversas(integer) VOLATILE;
END
$trava$;

-- PRE: o corpo vivo é o de 20261212200000_telefonia_prospects.sql (md5 lido via psql-ro em 2026-12-25)
-- ou este. Outro → aborta: alguém mexeu no expurgo; reconcilie antes.
DO $pre$
DECLARE
  v_vivo text := (SELECT md5(p.prosrc) FROM pg_catalog.pg_proc p
                   WHERE p.oid = to_regprocedure('private.expurgar_conteudo_conversas(integer)'));
BEGIN
  IF v_vivo IS NULL OR v_vivo NOT IN ('24b4f36d1de44e6554752b412b16dff8', 'c6e77903a41a7436863a6bb2627bf0e5') THEN
    RAISE EXCEPTION 'PRE_EXPURGO_BRUTO_FALHOU: corpo vivo md5=% não é o predecessor revisado nem este', v_vivo;
  END IF;
END
$pre$;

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
  v_prospects bigint;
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

  -- O bruto sai pela data de recebimento: nenhum escritor marca o processamento do WhatsApp.
  DELETE FROM public.whatsapp_webhook_events
   WHERE received_at < v_corte;
  GET DIAGNOSTICS v_webhook = ROW_COUNT;

  -- O vínculo com o prospect sai junto com o número: senão o join devolveria nome e telefone.
  UPDATE public.call_log
     SET display_name = NULL, phone_raw = NULL, phone_normalized = NULL, source_payload = NULL, prospect_id = NULL
   WHERE started_at < v_corte AND NOT legal_hold
     AND (display_name IS NOT NULL OR phone_raw IS NOT NULL OR phone_normalized IS NOT NULL
          OR source_payload IS NOT NULL OR prospect_id IS NOT NULL);
  GET DIAGNOSTICS v_call_log = ROW_COUNT;

  -- Prospect criado há mais de p_dias e sem NENHUMA ligação vinculada restante (as antigas acabaram de
  -- perder o vínculo; as em legal hold o mantêm) → anonimizado.
  UPDATE public.telefonia_prospects p
     SET nome = NULL, empresa = NULL, telefone_normalizado = NULL, anonimizado_em = now()
   WHERE p.anonimizado_em IS NULL AND p.created_at < v_corte
     AND NOT EXISTS (SELECT 1 FROM public.call_log c WHERE c.prospect_id = p.id);
  GET DIAGNOSTICS v_prospects = ROW_COUNT;

  RETURN jsonb_build_object(
    'corte', v_corte,
    'farmer_calls_transcript', v_calls,
    'copilot_sessions_summary', v_sessoes,
    'copilot_events_snippet', v_eventos,
    'whatsapp_messages_conteudo', v_msgs,
    'whatsapp_webhook_events_apagados', v_webhook,
    'call_log_identificacao', v_call_log,
    'telefonia_prospects_anonimizados', v_prospects
  );
END;
$function$;

-- ------------------------------------------------------------
-- PÓS: corpo fixado por md5 (calculado pelo banco a partir destes bytes), sem a condição antiga,
-- e a função continua fechada (REPLACE preserva o ACL; aqui se confere, não se presume).
-- ------------------------------------------------------------
DO $post$
DECLARE
  v_fn oid := to_regprocedure('private.expurgar_conteudo_conversas(integer)')::oid;
BEGIN
  IF v_fn IS NULL THEN
    RAISE EXCEPTION 'POS_EXPURGO_BRUTO_FALHOU: a função não existe';
  END IF;
  IF (SELECT md5(p.prosrc) FROM pg_catalog.pg_proc p WHERE p.oid = v_fn)
     IS DISTINCT FROM 'c6e77903a41a7436863a6bb2627bf0e5' THEN
    RAISE EXCEPTION 'POS_EXPURGO_BRUTO_FALHOU: corpo do expurgo não é o desta migration';
  END IF;
  IF (SELECT p.prosrc ~ 'processed_at' FROM pg_catalog.pg_proc p WHERE p.oid = v_fn) THEN
    RAISE EXCEPTION 'POS_EXPURGO_BRUTO_FALHOU: o corpo ainda condiciona o bruto à marca de processamento';
  END IF;
  IF (SELECT p.prosecdef OR p.proconfig IS DISTINCT FROM ARRAY['search_path=public']
        FROM pg_catalog.pg_proc p WHERE p.oid = v_fn) THEN
    RAISE EXCEPTION 'POS_EXPURGO_BRUTO_FALHOU: SECURITY DEFINER ou search_path diferentes do predecessor';
  END IF;
  IF has_function_privilege('public', v_fn, 'EXECUTE')
     OR has_function_privilege('anon', v_fn, 'EXECUTE')
     OR has_function_privilege('authenticated', v_fn, 'EXECUTE') THEN
    RAISE EXCEPTION 'POS_EXPURGO_BRUTO_FALHOU: PUBLIC, anon ou authenticated executam o expurgo';
  END IF;
  RAISE NOTICE 'POS_EXPURGO_BRUTO_OK';
END
$post$;
