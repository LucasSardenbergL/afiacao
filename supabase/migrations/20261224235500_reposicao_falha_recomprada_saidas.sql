-- Duas saidas que faltavam na trava da falha recomprada (achados da revisao dos PRs 4810, 4820 e 4825).
--
-- 1. Recomprado + disparo sem desfecho + Omie SEM o PO: a edge nao reenvia (compraria em dobro) e o banco nao cancela (disparo_claim_em
--    preenchido). `reposicao_encerrar_disparo_sem_po` fecha a pendencia quando o Omie NEGA o AFI-<id>, e so entao o Cancelar aparece.
--    O veto de cancelamento nao muda: a pendencia e encerrada antes, em instrucao propria, com a negativa em resposta_canal.
-- 2. `sayerlack_retry_orfaos` (cron de 15 min, LIMIT 1 pelo mais antigo) escolhia o recomprado, que a edge recusa sem escrever: ele
--    segurava a fila ate 3 dias. Agora fica de fora. Se voltar a ser reenviavel (o pedido novo foi cancelado), volta para a fila.
--
-- Ordem: esta migration, a edge v1.23 e o Publish. A edge v1.22 nao chama a RPC nova.
-- Prova: db/test-falha-recomprada-saidas.sh. Molde TRAVA -> PRE anti-deriva -> CREATE -> POS; predecessor = md5 vivo em 2026-12-24.

DO $trava$
BEGIN
  IF to_regprocedure('public.sayerlack_retry_orfaos()') IS NOT NULL THEN
    ALTER FUNCTION public.sayerlack_retry_orfaos() VOLATILE;
  END IF;
END
$trava$;

DO $pre$
DECLARE v_vivo text := (SELECT md5(prosrc) FROM pg_proc WHERE oid = to_regprocedure('public.sayerlack_retry_orfaos()'));
BEGIN
  IF v_vivo IS NULL OR v_vivo NOT IN ('c9b1878620a0fc4dcfa5d414130a0796', 'd0fa836a5ec68f77d378fb984465404d') THEN
    RAISE EXCEPTION 'PRE: sayerlack_retry_orfaos viva nao e a revisada (md5 %)', COALESCE(v_vivo, 'ausente');
  END IF;
  IF to_regprocedure('public.reposicao_falha_recomprada(bigint[])') IS NULL THEN
    RAISE EXCEPTION 'PRE: reposicao_falha_recomprada ausente';
  END IF;
END
$pre$;

CREATE OR REPLACE FUNCTION public.sayerlack_retry_orfaos()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_pedido record;
  v_cron_secret text;
  v_request_id bigint;
  v_url constant text := 'https://fzvklzpomgnyikkfkzai.supabase.co/functions/v1/disparar-pedidos-aprovados';
BEGIN
  IF NOT pg_try_advisory_xact_lock(hashtext('sayerlack_retry_orfaos')) THEN
    RETURN jsonb_build_object('skipped', 'lock_indisponivel');
  END IF;

  SELECT id, COALESCE(portal_tentativas, 0) AS tent, status_envio_portal, aprovado_em
    INTO v_pedido
  FROM public.pedido_compra_sugerido
  WHERE empresa = 'OBEN'
    AND fornecedor_nome ILIKE '%SAYERLACK%'
    AND status IN ('aprovado_aguardando_disparo', 'falha_envio')
    AND status_envio_portal IN ('pendente_envio_portal', 'erro_retentavel')
    AND COALESCE(portal_tentativas, 0) < 3
    AND (portal_proximo_retry_em IS NULL OR portal_proximo_retry_em <= now())
    AND aprovado_em >= now() - INTERVAL '3 days'
    -- [RECOMPRADO] a edge recusa este pedido sem escrever nada: ele voltaria a cada tick e, sendo o mais antigo, seguraria os outros
    AND NOT EXISTS (SELECT 1 FROM public.reposicao_falha_recomprada(ARRAY[pedido_compra_sugerido.id]) r WHERE r.bloqueado)
  ORDER BY aprovado_em ASC
  LIMIT 1;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('candidatos', 0);
  END IF;

  SELECT decrypted_secret INTO v_cron_secret
  FROM vault.decrypted_secrets WHERE name = 'CRON_SECRET' LIMIT 1;

  SELECT net.http_post(
    url := v_url,
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-cron-secret', v_cron_secret),
    body := jsonb_build_object('empresa', 'OBEN', 'pedido_id', v_pedido.id),
    timeout_milliseconds := 60000
  ) INTO v_request_id;

  INSERT INTO public.sayerlack_retry_motor_log
    (pedido_id, tentativa_no_disparo, status_envio_portal_no_disparo, aprovado_em, request_id)
  VALUES (v_pedido.id, v_pedido.tent, v_pedido.status_envio_portal, v_pedido.aprovado_em, v_request_id);

  RETURN jsonb_build_object('disparado', v_pedido.id, 'tentativa', v_pedido.tent, 'request_id', v_request_id);
END;
$function$;

CREATE OR REPLACE FUNCTION public.reposicao_encerrar_disparo_sem_po(p_pedido_id bigint, p_pendente_desde timestamptz, p_fault text)
 RETURNS boolean
 LANGUAGE plpgsql
 SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE v_n integer;
BEGIN
  IF NULLIF(btrim(p_fault), '') IS NULL OR p_pendente_desde IS NULL THEN
    RAISE EXCEPTION 'reposicao_encerrar_disparo_sem_po: falta a negativa do Omie ou o inicio da pendencia' USING ERRCODE = '22023';
  END IF;
  UPDATE public.pedido_compra_sugerido p
     SET disparo_claim_em = NULL,
         disparo_claim_por = NULL,
         resposta_canal = CASE WHEN jsonb_typeof(p.resposta_canal) = 'object' THEN p.resposta_canal ELSE '{}'::jsonb END
           || jsonb_build_object('disparo_encerrado_sem_po', jsonb_build_object(
                'pendente_desde', p.disparo_claim_em, 'por', p.disparo_claim_por, 'fault', left(p_fault, 2000), 'em', now()))
   WHERE p.id = p_pedido_id
     AND p.status = 'falha_envio'
     AND p.disparo_claim_em = p_pendente_desde
     -- Nenhuma execucao em voo pode criar o PO depois da consulta: quem comecou nos ultimos 15 min ja encontrou o pedido em
     -- falha_envio (atualizado_em, que toda falha carimba) E recomprado, e a edge para antes do claim. A edge vive no maximo 400 s.
     AND p.disparo_claim_em < now() - interval '15 minutes'
     AND p.atualizado_em < now() - interval '15 minutes'
     AND EXISTS (
       SELECT 1
       FROM public.reposicao_falha_recomprada(ARRAY[p.id]) r
       JOIN public.pedido_compra_sugerido n ON n.id = ANY(r.pedidos_novos)
       WHERE r.bloqueado AND n.criado_em < now() - interval '15 minutes');
  GET DIAGNOSTICS v_n = ROW_COUNT;
  RETURN v_n = 1;
END;
$function$;

REVOKE ALL ON FUNCTION public.reposicao_encerrar_disparo_sem_po(bigint, timestamptz, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.reposicao_encerrar_disparo_sem_po(bigint, timestamptz, text) TO service_role;

COMMENT ON FUNCTION public.reposicao_encerrar_disparo_sem_po(bigint, timestamptz, text) IS
  'Encerra a pendencia de disparo de um pedido em falha_envio recomprado, com a negativa do Omie por AFI-<id>. Uso da edge disparar-pedidos-aprovados.';

DO $post$
DECLARE v_enc oid := to_regprocedure('public.reposicao_encerrar_disparo_sem_po(bigint, timestamptz, text)');
BEGIN
  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = 'public.sayerlack_retry_orfaos()'::regprocedure) <> 'd0fa836a5ec68f77d378fb984465404d' THEN
    RAISE EXCEPTION 'POS: sayerlack_retry_orfaos nao e a versao que pula o recomprado';
  END IF;
  IF has_function_privilege('anon', 'public.sayerlack_retry_orfaos()', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public.sayerlack_retry_orfaos()', 'EXECUTE') THEN
    RAISE EXCEPTION 'POS: sayerlack_retry_orfaos aberta';
  END IF;
  IF v_enc IS NULL OR (SELECT md5(prosrc) FROM pg_proc WHERE oid = v_enc) <> '1ae38f591a8d24ae2423268cc215cea6' THEN
    RAISE EXCEPTION 'POS: reposicao_encerrar_disparo_sem_po ausente ou diferente';
  END IF;
  IF (SELECT prosecdef FROM pg_proc WHERE oid = v_enc) THEN
    RAISE EXCEPTION 'POS: reposicao_encerrar_disparo_sem_po nao pode ser SECURITY DEFINER';
  END IF;
  IF has_function_privilege('anon', v_enc, 'EXECUTE') OR has_function_privilege('authenticated', v_enc, 'EXECUTE')
     OR NOT has_function_privilege('service_role', v_enc, 'EXECUTE') THEN
    RAISE EXCEPTION 'POS: reposicao_encerrar_disparo_sem_po e so do service_role';
  END IF;
END
$post$;
