-- Histórico que a equipe reescrevia: logs passam a só-inserção, e a data e o autor de quem escreve logado são do servidor
-- (P2-C da revisão retroativa das correções de 25/12).
--
-- 1. ai_decision_audit_log, farmer_audit_log e order_price_history tinham policy ALL para a equipe: qualquer funcionário
--    alterava ou apagava linha de log e de histórico de preço. A policy ALL sai; ficam leitura e inserção.
--    Nenhuma tela altera ou apaga nessas três (medido: só .insert e .select).
-- 2. margin_audit_log tinha INSERT aberto à equipe. Quem grava é a edge algorithm-a-audit, com service_role, e a tela
--    reconhece a auditoria vigente pelo calculated_at mais recente: um INSERT logado criava uma "execução" falsa.
--    A policy de INSERT sai; service_role não depende dela. A leitura não muda.
-- 3. private.carimba_autoria passa a cobrir mais seis tabelas. Em toda escrita de quem está LOGADO:
--      created_at = now() na criação e intocável depois — ai_decision_audit_log, farmer_audit_log, order_price_history,
--                   cockpit_audit_log, pedidos_programados_envios, pedidos_programados_itens;
--      updated_at = now()  — pedidos_programados_envios, pedidos_programados_itens (o furo que a 20261225230000 fechou
--                   em pedidos_programados: os gatilhos upd_pp_envios / upd_pp_itens só rodam no UPDATE);
--      autor = quem está logado — performed_by (ai_decision_audit_log, farmer_audit_log) e user_id (cockpit_audit_log).
--    Escrita sem usuário (service_role, cron) continua como estava. As 5 tabelas que a função já cobria não mudam.
-- pedidos_programados_envios e _itens são tabelas de operação: a policy ALL da equipe fica (a tela insere, altera e cancela).
--
-- Limites, fora desta migration: order_price_history.user_id é o cliente, não o autor, e segue vindo de quem escreve;
-- apagar um ai_decisions ou um user_tools ainda leva junto as linhas filhas (ON DELETE CASCADE); as demais tabelas com
-- data gravável na criação (a varredura heurística citou 125, número que superestima) ficam como pendência.
--
-- Medido em prod (psql-ro, 2026-12-26): linhas — ai 0, farmer 0, order_price_history 0, cockpit 24, margin 20.040,
-- envios 1, itens 5. Prova: db/test-seg-historico-so-insercao.sh. Molde TRAVA → PRE anti-deriva → CREATE → PÓS;
-- predecessor = md5 do corpo vivo na PROD. Sem BEGIN/COMMIT: a transação é do executor (bun run db:aplicar).

SET LOCAL lock_timeout = '5s';

DO $trava$
BEGIN
  IF to_regprocedure('private.carimba_autoria()') IS NOT NULL THEN
    ALTER FUNCTION private.carimba_autoria() SECURITY DEFINER;
  END IF;
END
$trava$;

DO $pre$
DECLARE
  v_car text := (SELECT md5(prosrc) FROM pg_proc WHERE oid = to_regprocedure('private.carimba_autoria()'));
BEGIN
  IF v_car IS NULL OR v_car NOT IN ('caf9ff019bdd0466111e2c6900237e61', '23525d41c3d994197bf032bde1d1db9e') THEN
    RAISE EXCEPTION 'PRE: carimba_autoria viva nao e a revisada (md5 %)', COALESCE(v_car, 'ausente');
  END IF;
END
$pre$;

CREATE OR REPLACE FUNCTION private.carimba_autoria()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_uid uuid := auth.uid();
BEGIN
  IF v_uid IS NULL THEN RETURN NEW; END IF;
  -- Data de criação é do servidor: quem escreve logado não escolhe no INSERT nem troca no UPDATE.
  IF TG_TABLE_NAME IN ('cliente_grupos', 'cliente_grupo_membros', 'pedidos_programados', 'carteira_coverage',
                       'pedidos_programados_envios', 'pedidos_programados_itens',
                       'ai_decision_audit_log', 'farmer_audit_log', 'order_price_history', 'cockpit_audit_log') THEN
    NEW.created_at := CASE TG_OP WHEN 'INSERT' THEN now() ELSE OLD.created_at END;
  END IF;
  -- Data de atualização também é do servidor. Só as tabelas que TÊM a coluna entram aqui: a função é late-bound.
  IF TG_TABLE_NAME IN ('cliente_grupos', 'pedidos_programados', 'pedidos_programados_envios', 'pedidos_programados_itens') THEN
    NEW.updated_at := now();
  END IF;
  IF TG_TABLE_NAME IN ('cliente_grupos', 'pedidos_programados', 'carteira_coverage') THEN
    NEW.created_by := CASE TG_OP WHEN 'INSERT' THEN v_uid ELSE OLD.created_by END;
  ELSIF TG_TABLE_NAME IN ('ai_decision_audit_log', 'farmer_audit_log') THEN
    -- Log: quem registrou é quem está logado, e não muda depois.
    NEW.performed_by := CASE TG_OP WHEN 'INSERT' THEN v_uid ELSE OLD.performed_by END;
  ELSIF TG_TABLE_NAME = 'cockpit_audit_log' THEN
    NEW.user_id := CASE TG_OP WHEN 'INSERT' THEN v_uid ELSE OLD.user_id END;
  ELSIF TG_TABLE_NAME = 'cliente_grupo_membros' THEN
    -- Mudou o vínculo, quem mudou confirma; o resto (observação, vigência) não troca quem confirmou.
    IF TG_OP = 'INSERT' OR (NEW.grupo_id, NEW.documento, NEW.relation_type)
         IS DISTINCT FROM (OLD.grupo_id, OLD.documento, OLD.relation_type) THEN
      NEW.confirmed_by := v_uid;
      NEW.confirmed_at := now();
    ELSE
      NEW.confirmed_by := OLD.confirmed_by;
      NEW.confirmed_at := OLD.confirmed_at;
    END IF;
  ELSIF TG_TABLE_NAME = 'acoes_execucoes' THEN
    IF TG_OP = 'INSERT' THEN
      NEW.executado_por_nome := (SELECT p.name FROM public.profiles p WHERE p.user_id = NEW.executado_por LIMIT 1);
    ELSE
      NEW.acao := OLD.acao;
      NEW.origem := OLD.origem;
      NEW.executado_por := OLD.executado_por;
      NEW.executado_por_nome := OLD.executado_por_nome;
      NEW.iniciado_em := OLD.iniciado_em;
    END IF;
  END IF;
  RETURN NEW;
END
$function$;

-- O gatilho nas seis tabelas novas (as cinco antigas já o têm).
CREATE OR REPLACE TRIGGER carimba_autoria BEFORE INSERT OR UPDATE ON public.pedidos_programados_envios
  FOR EACH ROW EXECUTE FUNCTION private.carimba_autoria();
CREATE OR REPLACE TRIGGER carimba_autoria BEFORE INSERT OR UPDATE ON public.pedidos_programados_itens
  FOR EACH ROW EXECUTE FUNCTION private.carimba_autoria();
CREATE OR REPLACE TRIGGER carimba_autoria BEFORE INSERT OR UPDATE ON public.ai_decision_audit_log
  FOR EACH ROW EXECUTE FUNCTION private.carimba_autoria();
CREATE OR REPLACE TRIGGER carimba_autoria BEFORE INSERT OR UPDATE ON public.farmer_audit_log
  FOR EACH ROW EXECUTE FUNCTION private.carimba_autoria();
CREATE OR REPLACE TRIGGER carimba_autoria BEFORE INSERT OR UPDATE ON public.order_price_history
  FOR EACH ROW EXECUTE FUNCTION private.carimba_autoria();
CREATE OR REPLACE TRIGGER carimba_autoria BEFORE INSERT OR UPDATE ON public.cockpit_audit_log
  FOR EACH ROW EXECUTE FUNCTION private.carimba_autoria();

-- Logs: a policy ALL da equipe vira leitura + inserção. Uma policy por comando; sem policy de UPDATE nem de DELETE.
DROP POLICY IF EXISTS "Staff can manage ai decision audit" ON public.ai_decision_audit_log;
DROP POLICY IF EXISTS equipe_le ON public.ai_decision_audit_log;
CREATE POLICY equipe_le ON public.ai_decision_audit_log FOR SELECT TO authenticated
  USING ((SELECT public.has_role((SELECT auth.uid()), 'master'::public.app_role))
      OR (SELECT public.has_role((SELECT auth.uid()), 'employee'::public.app_role)));
DROP POLICY IF EXISTS equipe_registra ON public.ai_decision_audit_log;
CREATE POLICY equipe_registra ON public.ai_decision_audit_log FOR INSERT TO authenticated
  WITH CHECK ((SELECT public.has_role((SELECT auth.uid()), 'master'::public.app_role))
           OR (SELECT public.has_role((SELECT auth.uid()), 'employee'::public.app_role)));

DROP POLICY IF EXISTS "Staff can manage audit log" ON public.farmer_audit_log;
DROP POLICY IF EXISTS equipe_le ON public.farmer_audit_log;
CREATE POLICY equipe_le ON public.farmer_audit_log FOR SELECT TO authenticated
  USING ((SELECT public.has_role((SELECT auth.uid()), 'master'::public.app_role))
      OR (SELECT public.has_role((SELECT auth.uid()), 'employee'::public.app_role)));
DROP POLICY IF EXISTS equipe_registra ON public.farmer_audit_log;
CREATE POLICY equipe_registra ON public.farmer_audit_log FOR INSERT TO authenticated
  WITH CHECK ((SELECT public.has_role((SELECT auth.uid()), 'master'::public.app_role))
           OR (SELECT public.has_role((SELECT auth.uid()), 'employee'::public.app_role)));

-- order_price_history já tem as duas policies de leitura (equipe e o próprio cliente); só a escrita muda.
DROP POLICY IF EXISTS "Staff can manage price history" ON public.order_price_history;
DROP POLICY IF EXISTS equipe_registra ON public.order_price_history;
CREATE POLICY equipe_registra ON public.order_price_history FOR INSERT TO authenticated
  WITH CHECK ((SELECT public.has_role((SELECT auth.uid()), 'master'::public.app_role))
           OR (SELECT public.has_role((SELECT auth.uid()), 'employee'::public.app_role)));

-- margin_audit_log: só o servidor grava.
DROP POLICY IF EXISTS "System can insert margin audit" ON public.margin_audit_log;

DO $post$
DECLARE
  f_car regprocedure := to_regprocedure('private.carimba_autoria()');
  v_src text;
  r record;
BEGIN
  IF f_car IS NULL THEN RAISE EXCEPTION 'POS: funcao ausente'; END IF;
  v_src := (SELECT prosrc FROM pg_proc WHERE oid = f_car);
  IF md5(v_src) <> '23525d41c3d994197bf032bde1d1db9e' THEN
    RAISE EXCEPTION 'POS: carimba_autoria com corpo diferente do provado (md5 %)', md5(v_src);
  END IF;
  IF NOT (SELECT prosecdef FROM pg_proc WHERE oid = f_car) THEN RAISE EXCEPTION 'POS: carimba_autoria deixou de ser SECURITY DEFINER'; END IF;
  IF (SELECT proconfig FROM pg_proc WHERE oid = f_car) IS DISTINCT FROM ARRAY['search_path=""'] THEN
    RAISE EXCEPTION 'POS: carimba_autoria com search_path diferente de vazio';
  END IF;
  IF has_function_privilege('anon', f_car, 'EXECUTE') OR has_function_privilege('authenticated', f_car, 'EXECUTE') THEN
    RAISE EXCEPTION 'POS: anon/authenticated executam carimba_autoria diretamente';
  END IF;
  -- Cada tabela nova precisa TER as colunas que a função grava nela (a função é late-bound: sem a coluna, toda escrita
  -- logada na tabela quebraria) e o gatilho ativo, por linha, antes do INSERT e do UPDATE.
  FOR r IN SELECT * FROM (VALUES
      ('pedidos_programados_envios', 'created_at', 'timestamptz'), ('pedidos_programados_envios', 'updated_at', 'timestamptz'),
      ('pedidos_programados_itens',  'created_at', 'timestamptz'), ('pedidos_programados_itens',  'updated_at', 'timestamptz'),
      ('ai_decision_audit_log', 'created_at', 'timestamptz'), ('ai_decision_audit_log', 'performed_by', 'uuid'),
      ('farmer_audit_log',      'created_at', 'timestamptz'), ('farmer_audit_log',      'performed_by', 'uuid'),
      ('order_price_history',   'created_at', 'timestamptz'),
      ('cockpit_audit_log',     'created_at', 'timestamptz'), ('cockpit_audit_log',     'user_id', 'uuid')) v(t, c, tipo) LOOP
    IF NOT EXISTS (SELECT 1 FROM pg_attribute WHERE attrelid = to_regclass('public.' || r.t) AND attname = r.c
                     AND NOT attisdropped AND atttypid = r.tipo::regtype) THEN
      RAISE EXCEPTION 'POS: public.% sem a coluna % do tipo % - carimba_autoria quebraria a escrita nela', r.t, r.c, r.tipo;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_trigger WHERE tgrelid = to_regclass('public.' || r.t) AND tgfoid = f_car
                     AND NOT tgisinternal AND tgenabled IN ('O', 'A') AND (tgtype & 1) = 1 AND (tgtype & 2) = 2
                     AND (tgtype & 4) = 4 AND (tgtype & 16) = 16) THEN
      RAISE EXCEPTION 'POS: public.% sem o trigger carimba_autoria ativo antes do INSERT e do UPDATE', r.t;
    END IF;
  END LOOP;
  -- Só-inserção: RLS ligada e nenhuma policy de ALL, UPDATE ou DELETE nos cinco logs; inserção só onde a equipe registra.
  FOR r IN SELECT * FROM (VALUES ('ai_decision_audit_log', true), ('farmer_audit_log', true), ('order_price_history', true),
                                 ('cockpit_audit_log', true), ('margin_audit_log', false)) v(t, equipe_insere) LOOP
    IF NOT (SELECT relrowsecurity FROM pg_class WHERE oid = to_regclass('public.' || r.t)) THEN
      RAISE EXCEPTION 'POS: public.% sem RLS ligada', r.t;
    END IF;
    IF EXISTS (SELECT 1 FROM pg_policy WHERE polrelid = to_regclass('public.' || r.t) AND polpermissive AND polcmd IN ('*', 'w', 'd')) THEN
      RAISE EXCEPTION 'POS: public.% ainda tem policy que deixa alterar ou apagar historico', r.t;
    END IF;
    IF r.equipe_insere IS DISTINCT FROM EXISTS (SELECT 1 FROM pg_policy WHERE polrelid = to_regclass('public.' || r.t) AND polcmd = 'a') THEN
      RAISE EXCEPTION 'POS: public.% com policy de INSERT diferente do esperado (esperado: %)', r.t, r.equipe_insere;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_policy WHERE polrelid = to_regclass('public.' || r.t) AND polcmd = 'r') THEN
      RAISE EXCEPTION 'POS: public.% ficou sem policy de leitura', r.t;
    END IF;
  END LOOP;
END
$post$;
