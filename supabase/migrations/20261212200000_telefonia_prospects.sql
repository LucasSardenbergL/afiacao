-- ============================================================
-- Telefonia Fase 3, PR 3.5 — "cadastrar prospect" a partir do histórico de /telefonia
-- ============================================================
-- Desenho (parecer Codex gpt-6.3-astra "APROVA COM AJUSTES", todos incorporados) em
-- docs/superpowers/plans/2026-12-12-telefonia-fase-3-historico-util.md §"Cadastrar prospect".
--
--   1. public.telefonia_prospects — cadastro PRÓPRIO, sem auth.users/profiles (cliente do grupo = 2
--      cadastros Omie legítimos; criar auth.users ad-hoc é proibido) e fora do Radar (PK CNPJ da RFB).
--      O JWT só LÊ (RLS); escrever é só pela RPC.
--   2. call_log.prospect_id com FK COMPOSTA (farmer_id, prospect_id) → (criado_por, id): a checagem de FK
--      ignora RLS, então uma FK simples deixaria uma vendedora apontar ligação própria para prospect alheio.
--   3. private.guarda_prospect_call_log — o JWT não escreve prospect_id nem troca o telefone de uma
--      ligação vinculada (42501). Molde: private.guarda_legal_hold (current_user authenticated/anon).
--   4. public.telefonia_cadastrar_prospect(p_call_id, p_nome, p_empresa) — SECURITY DEFINER, gate staff.
--      O telefone vem da LIGAÇÃO, nunca do front. Sem vínculo da linha escolhida → exceção (rollback:
--      nada de prospect órfão com PII).
--   5. Expurgo LGPD (private.expurgar_conteudo_conversas): a ligação expurgada perde também o prospect_id,
--      e o prospect criado há >90 dias sem ligação vinculada restante é ANONIMIZADO — o número não volta
--      por join depois que o expurgo o apaga do call_log.
--
-- Concorrência: o wt:preflight acusa outras worktrees com cópias de 20261211184357/20261212092015 — as
-- duas já estão na main e o md5 vivo do expurgo (psql-ro, 2026-12-12) é o da 20261212092015. A PRE abaixo
-- aborta se outra sessão tiver mexido no expurgo depois disso.
--
-- Prova: db/test-telefonia-prospects.sh (PG17, como `authenticated`, com falsificação).
-- Aplicação: `bun run db:aplicar supabase/migrations/20261212200000_telefonia_prospects.sql`
-- (sem BEGIN/COMMIT: o executor fornece a transação).
-- ============================================================

SET LOCAL lock_timeout = '5s';

-- ------------------------------------------------------------
-- 1) Tabela
-- ------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.telefonia_prospects (
  id                   uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  criado_por           uuid NOT NULL,
  nome                 text,
  empresa              text,
  telefone_normalizado text,
  created_at           timestamptz NOT NULL DEFAULT now(),
  anonimizado_em       timestamptz,
  CONSTRAINT telefonia_prospects_vendedora_telefone_uniq UNIQUE (criado_por, telefone_normalizado),
  CONSTRAINT telefonia_prospects_vendedora_id_uniq UNIQUE (criado_por, id),
  -- Vivo: nome e telefone canônico (10-11 dígitos, sem 55 — o formato de call_log.phone_normalized).
  -- Anonimizado: nada identifica a pessoa.
  CONSTRAINT telefonia_prospects_estado_chk CHECK (
    (anonimizado_em IS NULL
       AND nome IS NOT NULL AND char_length(nome) BETWEEN 2 AND 120 AND nome = btrim(nome)
       AND (empresa IS NULL OR (char_length(empresa) BETWEEN 1 AND 160 AND empresa = btrim(empresa)))
       AND telefone_normalizado ~ '^[0-9]{10,11}$')
    OR
    (anonimizado_em IS NOT NULL AND nome IS NULL AND empresa IS NULL AND telefone_normalizado IS NULL)
  )
);

COMMENT ON TABLE public.telefonia_prospects IS
  'Prospect cadastrado pela vendedora a partir de uma ligação sem dono (Telefonia Fase 3.5). Não é cliente: sem auth.users/profiles. Escrita só por public.telefonia_cadastrar_prospect; anonimizado pelo expurgo LGPD de 90 dias.';

ALTER TABLE public.telefonia_prospects ENABLE ROW LEVEL SECURITY;

-- Só leitura pelo JWT: a própria vendedora, e quem já lê o call_log do time (mesmo predicado de
-- "call_log team select" — não amplia quem vê o telefone).
DROP POLICY IF EXISTS "telefonia_prospects own select" ON public.telefonia_prospects;
CREATE POLICY "telefonia_prospects own select" ON public.telefonia_prospects
  FOR SELECT TO authenticated
  USING (criado_por = auth.uid());

DROP POLICY IF EXISTS "telefonia_prospects team select" ON public.telefonia_prospects;
CREATE POLICY "telefonia_prospects team select" ON public.telefonia_prospects
  FOR SELECT TO authenticated
  USING (
    (SELECT public.has_role(auth.uid(), 'master'::public.app_role))
    OR EXISTS (
      SELECT 1 FROM public.commercial_roles cr
       WHERE cr.user_id = auth.uid()
         AND cr.commercial_role = ANY (ARRAY['gerencial'::public.commercial_role,
                                             'estrategico'::public.commercial_role,
                                             'super_admin'::public.commercial_role])
    )
  );

-- ⚠️ revogar NOMEANDO as roles (FROM PUBLIC não tira anon nem authenticated).
REVOKE ALL ON TABLE public.telefonia_prospects FROM PUBLIC;
REVOKE ALL ON TABLE public.telefonia_prospects FROM anon;
REVOKE ALL ON TABLE public.telefonia_prospects FROM authenticated;
GRANT SELECT ON TABLE public.telefonia_prospects TO authenticated;

-- ------------------------------------------------------------
-- 2) Vínculo no call_log (20 linhas em prod em 2026-12-12: VALIDATE na mesma transação é instantâneo)
-- ------------------------------------------------------------
ALTER TABLE public.call_log ADD COLUMN IF NOT EXISTS prospect_id uuid;

DO $fk$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_constraint
                  WHERE conname = 'call_log_prospect_vendedora_fk'
                    AND conrelid = 'public.call_log'::regclass) THEN
    ALTER TABLE public.call_log
      ADD CONSTRAINT call_log_prospect_vendedora_fk
      FOREIGN KEY (farmer_id, prospect_id)
      REFERENCES public.telefonia_prospects (criado_por, id)
      ON DELETE SET NULL (prospect_id)
      NOT VALID;
  END IF;
END
$fk$;
ALTER TABLE public.call_log VALIDATE CONSTRAINT call_log_prospect_vendedora_fk;

CREATE INDEX IF NOT EXISTS idx_call_log_prospect
  ON public.call_log (prospect_id, started_at)
  WHERE prospect_id IS NOT NULL;

COMMENT ON COLUMN public.call_log.prospect_id IS
  'Prospect (telefonia_prospects) da PRÓPRIA vendedora a quem esta ligação foi vinculada. Só a RPC telefonia_cadastrar_prospect escreve; o expurgo de 90 dias anula.';

-- ------------------------------------------------------------
-- 3) Guarda: o JWT não escreve prospect_id nem troca o telefone de ligação vinculada
-- ------------------------------------------------------------
CREATE OR REPLACE FUNCTION private.guarda_prospect_call_log()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
BEGIN
  IF current_user NOT IN ('authenticated', 'anon') THEN
    RETURN NEW;
  END IF;
  IF TG_OP = 'INSERT' THEN
    IF NEW.prospect_id IS NOT NULL THEN
      RAISE EXCEPTION 'PROSPECT_SO_PELA_RPC: call_log não nasce vinculado a prospect pelo app'
        USING ERRCODE = '42501';
    END IF;
    RETURN NEW;
  END IF;
  IF NEW.prospect_id IS DISTINCT FROM OLD.prospect_id THEN
    RAISE EXCEPTION 'PROSPECT_SO_PELA_RPC: vínculo de prospect só via public.telefonia_cadastrar_prospect'
      USING ERRCODE = '42501';
  END IF;
  IF OLD.prospect_id IS NOT NULL AND NEW.phone_normalized IS DISTINCT FROM OLD.phone_normalized THEN
    RAISE EXCEPTION 'PROSPECT_TELEFONE_IMUTAVEL: ligação vinculada a prospect não troca de telefone pelo app'
      USING ERRCODE = '42501';
  END IF;
  RETURN NEW;
END;
$function$;

REVOKE ALL ON FUNCTION private.guarda_prospect_call_log() FROM PUBLIC;
REVOKE ALL ON FUNCTION private.guarda_prospect_call_log() FROM anon;
REVOKE ALL ON FUNCTION private.guarda_prospect_call_log() FROM authenticated;

DROP TRIGGER IF EXISTS trg_call_log_guarda_prospect ON public.call_log;
CREATE TRIGGER trg_call_log_guarda_prospect
  BEFORE INSERT OR UPDATE ON public.call_log
  FOR EACH ROW EXECUTE FUNCTION private.guarda_prospect_call_log();

-- ------------------------------------------------------------
-- 4) RPC de escrita
-- ------------------------------------------------------------
-- SQLSTATEs próprias (o front e a prova casam a MARCA, não "lançou algo"):
--   TP001 ligação inexistente ou de outra vendedora   TP002 ligação já tem cliente
--   TP003 ligação sem número (expurgada)              TP004 número inválido ou placeholder
--   TP005 o número é de cliente (resolver)            TP006 nome/empresa inválidos
--   TP007 a ligação escolhida não ficou vinculada (rollback)
CREATE OR REPLACE FUNCTION public.telefonia_cadastrar_prospect(p_call_id uuid, p_nome text, p_empresa text DEFAULT NULL)
 RETURNS TABLE(prospect_id uuid, novo boolean, linhas integer)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_uid     uuid := auth.uid();
  v_call    record;
  v_tel     text;
  v_nome    text := btrim(coalesce(p_nome, ''));
  v_empresa text := nullif(btrim(coalesce(p_empresa, '')), '');
  v_id      uuid;
  v_novo    boolean;
  v_linhas  integer;
BEGIN
  -- SECURITY DEFINER bypassa RLS ⇒ o gate vive AQUI, na fronteira. auth.uid() é o JWT REAL
  -- (a lente "Ver como" é só leitura no cliente).
  IF v_uid IS NULL OR NOT (COALESCE(public.has_role(v_uid, 'employee'::public.app_role), false)
                           OR COALESCE(public.has_role(v_uid, 'master'::public.app_role), false)) THEN
    RAISE EXCEPTION 'telefonia_cadastrar_prospect: so staff' USING ERRCODE = '42501';
  END IF;
  IF char_length(v_nome) NOT BETWEEN 2 AND 120 OR (v_empresa IS NOT NULL AND char_length(v_empresa) > 160) THEN
    RAISE EXCEPTION 'NOME_INVALIDO: nome com 2 a 120 caracteres, empresa até 160' USING ERRCODE = 'TP006';
  END IF;

  SELECT c.id, c.customer_user_id, c.phone_normalized, c.prospect_id
    INTO v_call
    FROM public.call_log c
   WHERE c.id = p_call_id AND c.farmer_id = v_uid
     FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'LIGACAO_INEXISTENTE: ligação não encontrada entre as suas' USING ERRCODE = 'TP001';
  END IF;
  IF v_call.customer_user_id IS NOT NULL THEN
    RAISE EXCEPTION 'LIGACAO_COM_CLIENTE: esta ligação já está associada a um cliente' USING ERRCODE = 'TP002';
  END IF;
  IF v_call.phone_normalized IS NULL THEN
    RAISE EXCEPTION 'SEM_NUMERO: ligação sem número registrado (anonimizada após 90 dias)' USING ERRCODE = 'TP003';
  END IF;

  -- Forma canônica (a de normalizeBrPhone): só dígitos, sem o 55 do país.
  v_tel := regexp_replace(v_call.phone_normalized, '\D', '', 'g');
  IF char_length(v_tel) IN (12, 13) AND left(v_tel, 2) = '55' THEN
    v_tel := substr(v_tel, 3);
  END IF;
  IF v_tel !~ '^[0-9]{10,11}$' OR right(v_tel, 8) ~ '^(\d)\1{7}$' THEN
    RAISE EXCEPTION 'NUMERO_INVALIDO: número inválido ou de preenchimento' USING ERRCODE = 'TP004';
  END IF;

  -- O ponto único de identificação: número com dono (ou com vários) não vira prospect — o caminho é
  -- "associar a cliente".
  IF EXISTS (SELECT 1 FROM public.resolver_cliente_por_telefone(v_tel)) THEN
    RAISE EXCEPTION 'NUMERO_DE_CLIENTE: este número já consta no cadastro de cliente — use associar' USING ERRCODE = 'TP005';
  END IF;

  -- Repetir o mesmo número reusa o prospect da vendedora e CORRIGE nome/empresa.
  INSERT INTO public.telefonia_prospects AS t (criado_por, nome, empresa, telefone_normalizado)
  VALUES (v_uid, v_nome, v_empresa, v_tel)
  ON CONFLICT (criado_por, telefone_normalizado)
  DO UPDATE SET nome = EXCLUDED.nome, empresa = EXCLUDED.empresa
  RETURNING t.id, (t.xmax = 0) INTO v_id, v_novo;

  UPDATE public.call_log c
     SET prospect_id = v_id
   WHERE c.farmer_id = v_uid
     AND c.customer_user_id IS NULL
     AND c.prospect_id IS NULL
     AND c.phone_normalized = v_call.phone_normalized;
  GET DIAGNOSTICS v_linhas = ROW_COUNT;

  -- A linha escolhida TEM de ter ficado vinculada (ou já estar, num repetir). Senão, exceção = rollback
  -- do prospect também — nunca PII persistida com mensagem de falha na tela.
  IF NOT EXISTS (SELECT 1 FROM public.call_log c WHERE c.id = p_call_id AND c.prospect_id = v_id) THEN
    RAISE EXCEPTION 'VINCULO_FALHOU: a ligação escolhida não ficou vinculada ao prospect' USING ERRCODE = 'TP007';
  END IF;

  RETURN QUERY SELECT v_id, v_novo, v_linhas;
END;
$function$;

REVOKE ALL ON FUNCTION public.telefonia_cadastrar_prospect(uuid, text, text) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.telefonia_cadastrar_prospect(uuid, text, text) FROM anon;
GRANT EXECUTE ON FUNCTION public.telefonia_cadastrar_prospect(uuid, text, text) TO authenticated;

-- ------------------------------------------------------------
-- 5) Expurgo LGPD: TRAVA → PRE → REPLACE → PÓS
-- ------------------------------------------------------------
DO $trava$
BEGIN
  ALTER FUNCTION private.expurgar_conteudo_conversas(integer) VOLATILE;
END
$trava$;

-- PRE: o corpo vivo é o de 20261212092015_legal_hold_so_master.sql (md5 lido via psql-ro em 2026-12-12)
-- ou este. Outro → aborta: alguém mexeu no expurgo; reconcilie antes.
DO $pre$
DECLARE
  v_vivo text := (SELECT md5(p.prosrc) FROM pg_catalog.pg_proc p
                   WHERE p.oid = to_regprocedure('private.expurgar_conteudo_conversas(integer)'));
BEGIN
  IF v_vivo IS NULL OR v_vivo NOT IN ('8db9442161758cce59c33ce6005515cb', '24b4f36d1de44e6554752b412b16dff8') THEN
    RAISE EXCEPTION 'PRE_PROSPECT_EXPURGO_FALHOU: corpo vivo md5=% não é o predecessor revisado nem este', v_vivo;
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

  DELETE FROM public.whatsapp_webhook_events
   WHERE received_at < v_corte AND processed_at IS NOT NULL;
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
-- PÓS: corpos fixados por md5 (o comportamento como `authenticated` é provado no PG17 — aqui dentro o
-- db:aplicar não deixa trocar de papel), ACL e estrutura.
-- ------------------------------------------------------------
DO $post$
DECLARE
  v_rpc oid := to_regprocedure('public.telefonia_cadastrar_prospect(uuid,text,text)')::oid;
BEGIN
  IF (SELECT md5(p.prosrc) FROM pg_catalog.pg_proc p
       WHERE p.oid = to_regprocedure('private.expurgar_conteudo_conversas(integer)'))
     IS DISTINCT FROM '24b4f36d1de44e6554752b412b16dff8' THEN
    RAISE EXCEPTION 'POS_PROSPECT_FALHOU: corpo do expurgo não é o desta migration';
  END IF;
  IF (SELECT md5(p.prosrc) FROM pg_catalog.pg_proc p WHERE p.oid = v_rpc)
     IS DISTINCT FROM 'c23011dc4d003c659a2b7e6baa695cf8' THEN
    RAISE EXCEPTION 'POS_PROSPECT_FALHOU: corpo da RPC não é o provado';
  END IF;
  IF (SELECT md5(p.prosrc) FROM pg_catalog.pg_proc p
       WHERE p.oid = to_regprocedure('private.guarda_prospect_call_log()'))
     IS DISTINCT FROM '193e741f45ccfedd8fe0cdcf522e7758' THEN
    RAISE EXCEPTION 'POS_PROSPECT_FALHOU: corpo da guarda não é o provado';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_trigger
                  WHERE tgname = 'trg_call_log_guarda_prospect'
                    AND tgrelid = 'public.call_log'::regclass AND tgenabled <> 'D') THEN
    RAISE EXCEPTION 'POS_PROSPECT_FALHOU: guarda do call_log ausente ou desligada';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_constraint
                  WHERE conname = 'call_log_prospect_vendedora_fk' AND convalidated) THEN
    RAISE EXCEPTION 'POS_PROSPECT_FALHOU: FK composta ausente ou não validada';
  END IF;
  IF NOT (SELECT relrowsecurity FROM pg_catalog.pg_class WHERE oid = 'public.telefonia_prospects'::regclass) THEN
    RAISE EXCEPTION 'POS_PROSPECT_FALHOU: telefonia_prospects sem RLS';
  END IF;
  IF has_table_privilege('authenticated', 'public.telefonia_prospects', 'INSERT')
     OR has_table_privilege('authenticated', 'public.telefonia_prospects', 'UPDATE')
     OR has_table_privilege('authenticated', 'public.telefonia_prospects', 'DELETE')
     OR has_table_privilege('anon', 'public.telefonia_prospects', 'SELECT') THEN
    RAISE EXCEPTION 'POS_PROSPECT_FALHOU: JWT com escrita em telefonia_prospects ou anon lendo';
  END IF;
  IF has_function_privilege('anon', v_rpc, 'EXECUTE') OR has_function_privilege('public', v_rpc, 'EXECUTE') THEN
    RAISE EXCEPTION 'POS_PROSPECT_FALHOU: anon/PUBLIC executa a RPC';
  END IF;
  IF NOT has_function_privilege('authenticated', v_rpc, 'EXECUTE') THEN
    RAISE EXCEPTION 'POS_PROSPECT_FALHOU: authenticated sem EXECUTE na RPC';
  END IF;
END
$post$;
