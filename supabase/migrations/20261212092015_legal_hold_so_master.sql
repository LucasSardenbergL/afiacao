-- ============================================================
-- LGPD — legal hold só pelo master (auditado) + phone_normalized no expurgo do call_log
-- Plano: docs/superpowers/plans/2026-12-11-telefonia-central-melhorias.md (Tarefa 2.7, sequência)
-- Decisão (founder, 2026-12-12, 2ª opinião Fable + Codex convergentes):
--
-- 1) phone_normalized sai do call_log após 90 dias, junto com display_name/phone_raw/source_payload.
--    O vínculo de longo prazo fica em customer_user_id/matched_contact_id; o telefone de cliente
--    cadastrado vive no cadastro. Re-resolução/agrupamento por número só valem dentro dos 90 dias.
--
-- 2) legal_hold/legal_hold_motivo deixam de ser graváveis pelo client nas 4 tabelas que os têm
--    (call_log, farmer_calls, farmer_copilot_sessions, whatsapp_conversations). Medido em prod
--    (psql-ro, 2026-12-12): `authenticated` tinha UPDATE nas 4, inclusive na coluna legal_hold, e as
--    policies de dono/gestor não olham coluna → a vendedora escapava da retenção marcando hold.
--    Também a coluna-RELÓGIO do expurgo era editável (call_log.started_at, farmer_calls.created_at,
--    farmer_copilot_sessions.started_at): empurrá-la para frente adiava o expurgo sem tocar no hold.
--    · Trigger BEFORE INSERT OR UPDATE (private.guarda_legal_hold), só para current_user
--      authenticated/anon: INSERT não nasce em hold nem com relógio > now()+1 dia; UPDATE não muda
--      hold, motivo nem relógio. service_role (edges), postgres (cron) e a RPC passam.
--      Trigger e não privilégio de coluna: o front faz upsert/updates de colunas variadas, e uma
--      allowlist de GRANT quebraria qualquer payload fora dela com 42501 (Codex propôs; Fable
--      contrapôs — fica como passo seguinte, com auditoria dos payloads).
--      Medido no repo: nenhum insert do front envia a coluna-relógio (vale o DEFAULT now()) e
--      nenhum update a altera; nenhuma tela grava legal_hold.
--    · RPC public.definir_legal_hold — SECURITY DEFINER, search_path '', só master
--      (has_role), motivo obrigatório para marcar E para liberar, FOR UPDATE na linha, e trilha em
--      public.legal_hold_auditoria (sem escrita pelo client; master lê).
--    · call_log.farmer_id: a policy "call_log own update" já impede trocar o dono (sem WITH CHECK o
--      PG reaplica o USING na linha nova) — não precisa de guarda própria.
--
-- Caminho: bun run db:aplicar (o executor fornece a transação — este arquivo NÃO leva BEGIN/COMMIT).
-- Molde: TRAVA → PRE → CREATE OR REPLACE → PÓS para a função de expurgo (predecessor = a de
-- 20261211184357, md5 535c0ac47ab3da4596b3865dda9cace3, conferido em prod via psql-ro).
-- Objetos NOVOS (guarda, RPC) só são criados se ausentes (to_regprocedure); tabela IF NOT EXISTS.
-- Prova: db/test-legal-hold-so-master.sh
-- ============================================================

-- ------------------------------------------------------------
-- 1) Trilha de auditoria do legal hold
-- ------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.legal_hold_auditoria (
  id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  tabela text NOT NULL CHECK (tabela IN ('call_log', 'farmer_calls', 'farmer_copilot_sessions', 'whatsapp_conversations')),
  registro_id uuid NOT NULL,
  hold_antes boolean NOT NULL,
  hold_depois boolean NOT NULL,
  motivo text NOT NULL CHECK (nullif(btrim(motivo), '') IS NOT NULL),
  autor uuid NOT NULL,
  criado_em timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS idx_legal_hold_auditoria_registro
  ON public.legal_hold_auditoria (tabela, registro_id, criado_em DESC);

ALTER TABLE public.legal_hold_auditoria ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.legal_hold_auditoria FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.legal_hold_auditoria TO authenticated;

DROP POLICY IF EXISTS "legal_hold_auditoria_select_master" ON public.legal_hold_auditoria;
CREATE POLICY "legal_hold_auditoria_select_master"
  ON public.legal_hold_auditoria
  FOR SELECT
  USING ((SELECT public.has_role((SELECT auth.uid()), 'master'::public.app_role)));

-- ------------------------------------------------------------
-- 2) Guarda: o client não mexe em hold nem na coluna-relógio do expurgo
-- ------------------------------------------------------------
DO $guarda$
BEGIN
  IF to_regprocedure('private.guarda_legal_hold()') IS NULL THEN
    CREATE FUNCTION private.guarda_legal_hold()
     RETURNS trigger
     LANGUAGE plpgsql
     SET search_path TO ''
    AS $function$
    DECLARE
      v_relogio text := TG_ARGV[0];  -- coluna-relógio do expurgo (NULL = tabela sem relógio próprio)
    BEGIN
      IF current_user NOT IN ('authenticated', 'anon') THEN
        RETURN NEW;
      END IF;

      IF TG_OP = 'INSERT' THEN
        IF NEW.legal_hold OR NEW.legal_hold_motivo IS NOT NULL THEN
          RAISE EXCEPTION 'LEGAL_HOLD_SO_MASTER: % não nasce em legal hold pelo app — use public.definir_legal_hold', TG_TABLE_NAME
            USING ERRCODE = '42501';
        END IF;
        IF v_relogio IS NOT NULL
           AND (to_jsonb(NEW) ->> v_relogio)::timestamptz > now() + interval '1 day' THEN
          RAISE EXCEPTION 'RELOGIO_NO_FUTURO: %.% não pode nascer no futuro', TG_TABLE_NAME, v_relogio
            USING ERRCODE = '42501';
        END IF;
        RETURN NEW;
      END IF;

      IF NEW.legal_hold IS DISTINCT FROM OLD.legal_hold
         OR NEW.legal_hold_motivo IS DISTINCT FROM OLD.legal_hold_motivo THEN
        RAISE EXCEPTION 'LEGAL_HOLD_SO_MASTER: legal hold de % só via public.definir_legal_hold (master)', TG_TABLE_NAME
          USING ERRCODE = '42501';
      END IF;
      IF v_relogio IS NOT NULL
         AND (to_jsonb(NEW) -> v_relogio) IS DISTINCT FROM (to_jsonb(OLD) -> v_relogio) THEN
        RAISE EXCEPTION 'RELOGIO_IMUTAVEL: %.% não pode ser alterado pelo app', TG_TABLE_NAME, v_relogio
          USING ERRCODE = '42501';
      END IF;
      RETURN NEW;
    END;
    $function$;
  END IF;
END
$guarda$;

REVOKE ALL ON FUNCTION private.guarda_legal_hold() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_call_log_guarda_legal_hold ON public.call_log;
CREATE TRIGGER trg_call_log_guarda_legal_hold
  BEFORE INSERT OR UPDATE ON public.call_log
  FOR EACH ROW EXECUTE FUNCTION private.guarda_legal_hold('started_at');

DROP TRIGGER IF EXISTS trg_farmer_calls_guarda_legal_hold ON public.farmer_calls;
CREATE TRIGGER trg_farmer_calls_guarda_legal_hold
  BEFORE INSERT OR UPDATE ON public.farmer_calls
  FOR EACH ROW EXECUTE FUNCTION private.guarda_legal_hold('created_at');

DROP TRIGGER IF EXISTS trg_farmer_copilot_sessions_guarda_legal_hold ON public.farmer_copilot_sessions;
CREATE TRIGGER trg_farmer_copilot_sessions_guarda_legal_hold
  BEFORE INSERT OR UPDATE ON public.farmer_copilot_sessions
  FOR EACH ROW EXECUTE FUNCTION private.guarda_legal_hold('started_at');

DROP TRIGGER IF EXISTS trg_whatsapp_conversations_guarda_legal_hold ON public.whatsapp_conversations;
CREATE TRIGGER trg_whatsapp_conversations_guarda_legal_hold
  BEFORE INSERT OR UPDATE ON public.whatsapp_conversations
  FOR EACH ROW EXECUTE FUNCTION private.guarda_legal_hold();

-- ------------------------------------------------------------
-- 3) RPC: marcar/liberar legal hold — só master, com motivo, auditado
-- ------------------------------------------------------------
DO $rpc$
BEGIN
  IF to_regprocedure('public.definir_legal_hold(text,uuid,boolean,text)') IS NULL THEN
    CREATE FUNCTION public.definir_legal_hold(p_tabela text, p_id uuid, p_ativo boolean, p_motivo text)
     RETURNS jsonb
     LANGUAGE plpgsql
     SECURITY DEFINER
     SET search_path TO ''
    AS $function$
    DECLARE
      v_autor  uuid := auth.uid();
      v_motivo text := nullif(btrim(p_motivo), '');
      v_antes  boolean;
    BEGIN
      IF v_autor IS NULL OR NOT public.has_role(v_autor, 'master'::public.app_role) THEN
        RAISE EXCEPTION 'LEGAL_HOLD_SO_MASTER: só master define legal hold' USING ERRCODE = '42501';
      END IF;
      IF p_tabela IS NULL
         OR p_tabela NOT IN ('call_log', 'farmer_calls', 'farmer_copilot_sessions', 'whatsapp_conversations') THEN
        RAISE EXCEPTION 'LEGAL_HOLD_TABELA_INVALIDA: %', p_tabela USING ERRCODE = '22023';
      END IF;
      IF p_ativo IS NULL OR v_motivo IS NULL THEN
        RAISE EXCEPTION 'LEGAL_HOLD_MOTIVO_OBRIGATORIO: informe ativo e motivo (para marcar e para liberar)'
          USING ERRCODE = '22023';
      END IF;

      EXECUTE format('SELECT legal_hold FROM public.%I WHERE id = $1 FOR UPDATE', p_tabela)
        INTO v_antes USING p_id;
      IF v_antes IS NULL THEN
        RAISE EXCEPTION 'LEGAL_HOLD_REGISTRO_AUSENTE: %/%', p_tabela, p_id USING ERRCODE = 'P0002';
      END IF;

      EXECUTE format(
        'UPDATE public.%I SET legal_hold = $2, legal_hold_motivo = CASE WHEN $2 THEN $3 ELSE NULL END WHERE id = $1',
        p_tabela) USING p_id, p_ativo, v_motivo;

      INSERT INTO public.legal_hold_auditoria (tabela, registro_id, hold_antes, hold_depois, motivo, autor)
      VALUES (p_tabela, p_id, v_antes, p_ativo, v_motivo, v_autor);

      RETURN jsonb_build_object('tabela', p_tabela, 'id', p_id, 'hold_antes', v_antes, 'hold_depois', p_ativo);
    END;
    $function$;
  END IF;
END
$rpc$;

REVOKE ALL ON FUNCTION public.definir_legal_hold(text, uuid, boolean, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.definir_legal_hold(text, uuid, boolean, text) TO authenticated;

-- ------------------------------------------------------------
-- 4) Expurgo: phone_normalized entra no call_log. TRAVA → PRE → REPLACE → PÓS.
-- ------------------------------------------------------------
DO $trava$
BEGIN
  IF to_regprocedure('private.expurgar_conteudo_conversas(integer)') IS NOT NULL THEN
    ALTER FUNCTION private.expurgar_conteudo_conversas(integer) VOLATILE;
  END IF;
END
$trava$;

DO $pre$
DECLARE
  v_vivo text;
BEGIN
  SELECT md5(p.prosrc) INTO v_vivo
    FROM pg_catalog.pg_proc p
   WHERE p.oid = to_regprocedure('private.expurgar_conteudo_conversas(integer)');
  IF v_vivo IS NULL OR v_vivo NOT IN ('535c0ac47ab3da4596b3865dda9cace3', '8db9442161758cce59c33ce6005515cb') THEN
    RAISE EXCEPTION 'PRE_LEGAL_HOLD_FALHOU: corpo vivo md5=% não é o predecessor revisado nem este', v_vivo;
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
     SET display_name = NULL, phone_raw = NULL, phone_normalized = NULL, source_payload = NULL
   WHERE started_at < v_corte AND NOT legal_hold
     AND (display_name IS NOT NULL OR phone_raw IS NOT NULL OR phone_normalized IS NOT NULL OR source_payload IS NOT NULL);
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
-- 5) PÓS: corpo, guardas nas 4 tabelas, ACLs, trilha
-- ------------------------------------------------------------
DO $pos$
DECLARE
  v_trg int;
BEGIN
  IF (SELECT md5(p.prosrc) FROM pg_catalog.pg_proc p
       WHERE p.oid = to_regprocedure('private.expurgar_conteudo_conversas(integer)'))
     IS DISTINCT FROM '8db9442161758cce59c33ce6005515cb' THEN
    RAISE EXCEPTION 'POS_LEGAL_HOLD_FALHOU: corpo do expurgo não é o desta migration';
  END IF;

  SELECT count(*) INTO v_trg
    FROM pg_catalog.pg_trigger t
   WHERE t.tgfoid = to_regprocedure('private.guarda_legal_hold()')
     AND t.tgenabled = 'O' AND NOT t.tgisinternal
     AND (t.tgtype & 2) <> 0          -- BEFORE
     AND (t.tgtype & 4) <> 0          -- INSERT
     AND (t.tgtype & 16) <> 0         -- UPDATE
     AND t.tgrelid IN ('public.call_log'::regclass, 'public.farmer_calls'::regclass,
                       'public.farmer_copilot_sessions'::regclass, 'public.whatsapp_conversations'::regclass);
  IF v_trg <> 4 THEN
    RAISE EXCEPTION 'POS_LEGAL_HOLD_FALHOU: guardas ativas=% (esperado 4)', v_trg;
  END IF;

  IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_proc p
                  WHERE p.oid = to_regprocedure('public.definir_legal_hold(text,uuid,boolean,text)')
                    AND p.prosecdef AND p.proconfig @> ARRAY['search_path=""'])
     OR has_function_privilege('anon', 'public.definir_legal_hold(text,uuid,boolean,text)', 'EXECUTE')
     OR NOT has_function_privilege('authenticated', 'public.definir_legal_hold(text,uuid,boolean,text)', 'EXECUTE')
     OR has_function_privilege('anon', 'private.expurgar_conteudo_conversas(integer)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'private.expurgar_conteudo_conversas(integer)', 'EXECUTE') THEN
    RAISE EXCEPTION 'POS_LEGAL_HOLD_FALHOU: RPC (secdef/search_path/ACL) ou ACL do expurgo';
  END IF;

  IF NOT (SELECT c.relrowsecurity FROM pg_catalog.pg_class c WHERE c.oid = 'public.legal_hold_auditoria'::regclass)
     OR has_table_privilege('authenticated', 'public.legal_hold_auditoria', 'INSERT')
     OR has_table_privilege('authenticated', 'public.legal_hold_auditoria', 'UPDATE')
     OR has_table_privilege('authenticated', 'public.legal_hold_auditoria', 'DELETE')
     OR has_table_privilege('anon', 'public.legal_hold_auditoria', 'SELECT') THEN
    RAISE EXCEPTION 'POS_LEGAL_HOLD_FALHOU: trilha sem RLS ou gravável pelo client';
  END IF;
END
$pos$;

-- ------------------------------------------------------------
-- 6) Postcondição EXECUTANDO, revertida (sub-bloco termina SEMPRE em RAISE 'LHM00', capturado):
--    a) expurgo anula phone_normalized da linha velha e preserva a nova;
--    b) como `authenticated` dona da linha: marcar hold e mudar started_at são recusados (42501),
--       e um update legítimo (status) passa — a guarda dispara e não quebra o app.
-- ------------------------------------------------------------
DO $exec$
DECLARE
  v_dona  uuid := gen_random_uuid();
  v_velha uuid := gen_random_uuid();
  v_nova  uuid := gen_random_uuid();
  v_falha text;
  v_n     int;
BEGIN
  BEGIN
    INSERT INTO public.call_log (id, farmer_id, direction, provider, display_name, phone_raw,
                                 phone_normalized, started_at)
    VALUES
      (v_velha, v_dona, 'inbound', 'manual', 'Fulano Velho', '(11) 9999-0001', '1199990001', now() - interval '200 days'),
      (v_nova,  v_dona, 'inbound', 'manual', 'Fulano Novo',  '(11) 9999-0002', '1199990002', now() - interval '10 days');

    PERFORM private.expurgar_conteudo_conversas(90);
    IF EXISTS (SELECT 1 FROM public.call_log WHERE id = v_velha AND phone_normalized IS NOT NULL) THEN
      RAISE EXCEPTION 'EXEC_LEGAL_HOLD_FALHOU: VELHA_COM_PHONE_NORMALIZED';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM public.call_log WHERE id = v_nova AND phone_normalized = '1199990002') THEN
      RAISE EXCEPTION 'EXEC_LEGAL_HOLD_FALHOU: NOVA_TOCADA';
    END IF;

    PERFORM set_config('request.jwt.claim.sub', v_dona::text, true);
    PERFORM set_config('request.jwt.claims', json_build_object('sub', v_dona, 'role', 'authenticated')::text, true);
    SET LOCAL ROLE authenticated;

    v_falha := 'HOLD_PELO_APP_ACEITO';
    BEGIN
      UPDATE public.call_log SET legal_hold = true, legal_hold_motivo = 'fuga' WHERE id = v_nova;
    EXCEPTION WHEN insufficient_privilege THEN
      v_falha := NULL;
    END;
    IF v_falha IS NOT NULL THEN
      RAISE EXCEPTION 'EXEC_LEGAL_HOLD_FALHOU: %', v_falha;
    END IF;

    v_falha := 'RELOGIO_PELO_APP_ACEITO';
    BEGIN
      UPDATE public.call_log SET started_at = now() WHERE id = v_nova;
    EXCEPTION WHEN insufficient_privilege THEN
      v_falha := NULL;
    END;
    IF v_falha IS NOT NULL THEN
      RAISE EXCEPTION 'EXEC_LEGAL_HOLD_FALHOU: %', v_falha;
    END IF;

    UPDATE public.call_log SET status = 'ended' WHERE id = v_nova;
    GET DIAGNOSTICS v_n = ROW_COUNT;
    IF v_n <> 1 THEN
      RAISE EXCEPTION 'EXEC_LEGAL_HOLD_FALHOU: UPDATE_LEGITIMO_BLOQUEADO (linhas=%)', v_n;
    END IF;

    RAISE EXCEPTION 'reverter' USING ERRCODE = 'LHM00';
  EXCEPTION WHEN SQLSTATE 'LHM00' THEN
    NULL;
  END;

  IF current_user <> session_user THEN
    RAISE EXCEPTION 'EXEC_LEGAL_HOLD_FALHOU: ROLE_NAO_RESTAURADO (%)', current_user;
  END IF;
  IF EXISTS (SELECT 1 FROM public.call_log WHERE id IN (v_velha, v_nova)) THEN
    RAISE EXCEPTION 'EXEC_LEGAL_HOLD_FALHOU: PROVA_NAO_REVERTIDA';
  END IF;
END
$exec$;
