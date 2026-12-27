-- ============================================================
-- LGPD: o expurgo diário não anonimiza mais o prospect que está sendo vinculado a uma ligação nova
--
-- Defeito 1 (reproduzido em PG17): private.expurgar_conteudo_conversas decidia "prospect sem ligação" por NOT EXISTS em
-- call_log no MESMO comando que o anonimizava. Com public.telefonia_cadastrar_prospect ainda não confirmada, o UPDATE
-- esperava pelo prospect, reavaliava a linha com o snapshot antigo, não via o vínculo novo e apagava nome e telefone. A
-- ligação nova ficava apontando para um cadastro vazio, mesmo em legal_hold.
-- Defeito 2 (idem): o expurgo e a RPC podiam se travar um ao outro (40P01), e a vítima perdia a transação inteira.
--
-- Correção: ligações e prospects são travados com FOR UPDATE SKIP LOCKED, e o vínculo é conferido de novo num comando
-- posterior. O ocupado fica para a noite seguinte. Mesma assinatura, retorno e ACL.
--
-- ORDEM: depende de 20261227105113_expurgo_trava_retencao_legal.sql já aplicada (a PRE aborta sem ela).
-- Caminho de apply: `bun run db:aplicar` (a transação é do executor; este arquivo não traz BEGIN/COMMIT).
-- Prova executada: db/test-expurgo-corrida-prospect.sh.
-- ============================================================

-- TRAVA → PRE → REPLACE → PÓS (database.md §4, "A PRE anti-deriva TRAVA antes de ler")
DO $trava$
BEGIN
  ALTER FUNCTION private.expurgar_conteudo_conversas(integer) VOLATILE;
END
$trava$;

-- PRE: o corpo de 20261227105113, ou o desta migration. Outro → aborta.
DO $pre$
DECLARE v_md5 text;
BEGIN
  SELECT md5(p.prosrc) INTO v_md5 FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure('private.expurgar_conteudo_conversas(integer)');
  IF v_md5 IS NULL OR v_md5 NOT IN ('17f2ef5532c12ff8ba4fcbcf777ac635', '7d217aa4e97b2126663dd9af14378847') THEN
    RAISE EXCEPTION 'PRE_EXPURGO_PROSPECT_FALHOU: corpo alheio ou ausente (md5 %); conciliar antes', v_md5;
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
  v_agente_trechos bigint;
  v_agente_contatos bigint;
  v_entradas uuid[];
  v_conversas uuid[];
  v_sessoes_livres uuid[];
  v_conversas_livres uuid[];
  v_ligacoes uuid[];
  v_prospects_livres uuid[];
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

  -- O bruto sai pela data de recebimento: nenhum escritor marca o processamento do WhatsApp.
  DELETE FROM public.whatsapp_webhook_events
   WHERE received_at < v_corte;
  GET DIAGNOSTICS v_webhook = ROW_COUNT;

  -- O vínculo com o prospect sai junto com o número: senão o join devolveria nome e telefone.
  -- Trava as ligações sem esperar: quem mexe em várias do mesmo telefone (cadastrar prospect, associar cliente) pode já
  -- ter uma e querer outra que está aqui, e os dois se travariam. A ocupada fica para a próxima noite.
  v_ligacoes := ARRAY(
    SELECT c.id FROM public.call_log c
     WHERE c.started_at < v_corte AND NOT c.legal_hold
       AND (c.display_name IS NOT NULL OR c.phone_raw IS NOT NULL OR c.phone_normalized IS NOT NULL
            OR c.source_payload IS NOT NULL OR c.prospect_id IS NOT NULL)
     ORDER BY c.id FOR UPDATE SKIP LOCKED);
  UPDATE public.call_log c
     SET display_name = NULL, phone_raw = NULL, phone_normalized = NULL, source_payload = NULL, prospect_id = NULL
   WHERE c.id = ANY (v_ligacoes);
  GET DIAGNOSTICS v_call_log = ROW_COUNT;

  -- Prospect criado há mais de p_dias e sem NENHUMA ligação vinculada restante (as antigas acabaram de
  -- perder o vínculo; as em legal hold o mantêm) → anonimizado.
  -- Primeiro trava, depois confere os vínculos DE NOVO, noutro comando: o NOT EXISTS usa o snapshot do comando, e não
  -- enxerga o vínculo confirmado enquanto a trava era obtida. FOR UPDATE, e não mais fraca: é a que conflita com a da FK.
  v_prospects_livres := ARRAY(
    SELECT p.id FROM public.telefonia_prospects p
     WHERE p.anonimizado_em IS NULL AND p.created_at < v_corte
       AND NOT EXISTS (SELECT 1 FROM public.call_log c WHERE c.prospect_id = p.id)
     ORDER BY p.id FOR UPDATE SKIP LOCKED);
  UPDATE public.telefonia_prospects p
     SET nome = NULL, empresa = NULL, telefone_normalizado = NULL, anonimizado_em = now()
   WHERE p.id = ANY (v_prospects_livres)
     AND NOT EXISTS (SELECT 1 FROM public.call_log c WHERE c.prospect_id = p.id);
  GET DIAGNOSTICS v_prospects = ROW_COUNT;

  -- Conteúdo cujo legal_hold mora na linha-MÃE (sessão, conversa): trava a mãe, depois apaga SÓ os filhos das que
  -- travou, sem esperar pela mãe. A ocupada (retenção sendo ativada, mensagem chegando) fica para a próxima noite.
  -- Ler o hold sem travar apagava o texto com a retenção prestes a ser confirmada. Em farmer_calls e
  -- farmer_copilot_sessions o hold está na própria linha: o UPDATE espera e reavalia o WHERE sozinho. Por isso elas vêm
  -- antes de tudo: o que pode esperar roda primeiro, e a conversa fica travada só do trecho abaixo até o fim.
  v_sessoes_livres := ARRAY(
    SELECT s.id FROM public.farmer_copilot_sessions s
     WHERE NOT s.legal_hold
       AND EXISTS (SELECT 1 FROM public.farmer_copilot_events e
                    WHERE e.session_id = s.id AND e.created_at < v_corte AND e.transcript_snippet IS NOT NULL)
     ORDER BY s.id FOR SHARE SKIP LOCKED);
  UPDATE public.farmer_copilot_events e
     SET transcript_snippet = NULL
   WHERE e.session_id = ANY (v_sessoes_livres)
     AND e.created_at < v_corte AND e.transcript_snippet IS NOT NULL;
  GET DIAGNOSTICS v_eventos = ROW_COUNT;

  v_conversas_livres := ARRAY(
    SELECT c.id FROM public.whatsapp_conversations c
     WHERE NOT c.legal_hold
       AND EXISTS (SELECT 1 FROM public.whatsapp_messages m
                    WHERE m.conversation_id = c.id AND m.created_at < v_corte
                      AND (m.body IS NOT NULL OR m.transcript IS NOT NULL OR m.media_url IS NOT NULL OR m.media_id IS NOT NULL))
     ORDER BY c.id FOR SHARE SKIP LOCKED);
  UPDATE public.whatsapp_messages m
     SET body = NULL, transcript = NULL, media_url = NULL, media_id = NULL
   WHERE m.conversation_id = ANY (v_conversas_livres)
     AND m.created_at < v_corte
     AND (m.body IS NOT NULL OR m.transcript IS NOT NULL OR m.media_url IS NOT NULL OR m.media_id IS NOT NULL);
  GET DIAGNOSTICS v_msgs = ROW_COUNT;

  -- Agente de pedido: o conteúdo do cliente sai; o dado estruturado (produto, quantidade, estado) fica. A entrada
  -- pode juntar as duas conversas da linha (com e sem o 9): basta UMA em legal_hold para preservar.
  -- Primeiro trava, depois apaga SÓ o que travou, sem nunca esperar: conversa ocupada (retenção sendo ativada,
  -- mensagem chegando) deixa a entrada inteira para a próxima noite. Sem a trava, o conteúdo sairia com a retenção
  -- recém-confirmada; esperando, esta rotina e o registro de mensagens poderiam se travar um ao outro.
  v_entradas := ARRAY(
    SELECT e.id FROM public.agente_pedido_entrada e
     WHERE e.criada_em < v_corte
       AND (e.contato_nome IS NOT NULL OR EXISTS (SELECT 1 FROM public.agente_pedido_linha l
                                                   WHERE l.entrada_id = e.id AND l.trecho_original IS NOT NULL))
     ORDER BY e.id FOR UPDATE SKIP LOCKED);
  v_conversas := ARRAY(
    SELECT c.id FROM public.whatsapp_conversations c
     WHERE NOT c.legal_hold AND c.id IN (
       SELECT e.conversation_id FROM public.agente_pedido_entrada e WHERE e.id = ANY (v_entradas)
       UNION
       SELECT m.conversation_id FROM public.agente_pedido_mensagem_destino d
         JOIN public.whatsapp_messages m ON m.id = d.message_id
        WHERE d.entrada_id = ANY (v_entradas))
     ORDER BY c.id FOR SHARE SKIP LOCKED);
  v_entradas := ARRAY(
    SELECT e.id FROM public.agente_pedido_entrada e
     WHERE e.id = ANY (v_entradas) AND e.conversation_id = ANY (v_conversas)
       AND NOT EXISTS (SELECT 1 FROM public.agente_pedido_mensagem_destino d
                         JOIN public.whatsapp_messages m ON m.id = d.message_id
                        WHERE d.entrada_id = e.id AND m.conversation_id <> ALL (v_conversas)));

  UPDATE public.agente_pedido_linha l
     SET trecho_original = NULL
   WHERE l.entrada_id = ANY (v_entradas) AND l.trecho_original IS NOT NULL;
  GET DIAGNOSTICS v_agente_trechos = ROW_COUNT;

  UPDATE public.agente_pedido_entrada e
     SET contato_nome = NULL
   WHERE e.id = ANY (v_entradas) AND e.contato_nome IS NOT NULL;
  GET DIAGNOSTICS v_agente_contatos = ROW_COUNT;

  RETURN jsonb_build_object(
    'corte', v_corte,
    'farmer_calls_transcript', v_calls,
    'copilot_sessions_summary', v_sessoes,
    'copilot_events_snippet', v_eventos,
    'whatsapp_messages_conteudo', v_msgs,
    'whatsapp_webhook_events_apagados', v_webhook,
    'call_log_identificacao', v_call_log,
    'telefonia_prospects_anonimizados', v_prospects,
    'agente_pedido_trechos', v_agente_trechos,
    'agente_pedido_contatos', v_agente_contatos
  );
END;
$function$;

REVOKE ALL ON FUNCTION private.expurgar_conteudo_conversas(integer) FROM PUBLIC, anon, authenticated, service_role;

-- PÓS: o corpo é o provado, roda como quem chama, e nenhum papel da API o executa.
DO $post$
DECLARE v_papel text;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_proc p
                  WHERE p.oid = to_regprocedure('private.expurgar_conteudo_conversas(integer)') AND md5(p.prosrc) = '7d217aa4e97b2126663dd9af14378847'
                    AND NOT p.prosecdef AND p.provolatile = 'v' AND p.proconfig = ARRAY['search_path=public']) THEN
    RAISE EXCEPTION 'POS_EXPURGO_PROSPECT_FALHOU: corpo, SECURITY, volatilidade ou search_path';
  END IF;
  FOREACH v_papel IN ARRAY ARRAY['public', 'anon', 'authenticated', 'service_role'] LOOP
    IF has_function_privilege(v_papel, 'private.expurgar_conteudo_conversas(integer)', 'EXECUTE') THEN
      RAISE EXCEPTION 'POS_EXPURGO_PROSPECT_FALHOU: % executa o expurgo', v_papel;
    END IF;
  END LOOP;
  RAISE NOTICE 'POS_EXPURGO_PROSPECT_OK';
END
$post$;
