-- ============================================================
-- Scanner Lovable Security, lote 10 (2026-12-24)
-- 1. Histórico comercial: LER também exige ser da equipe (o lote 9 fechou só a escrita).
-- 2. route_contact_log: cada vendedor vê a própria carteira (decisão do founder, 24/12).
-- 3. carteira_coverage: só se libera a carteira para quem é da equipe (decisão do founder, 24/12).
-- 4. standard_processes: rascunho próprio exige ser da equipe.
-- 5. recurring_schedules: o endereço tem de ser do dono do agendamento.
-- 6. Autoria carimbada pelo banco: grupos de cliente, pedidos programados, execuções.
-- 7. desligar_funcionario: tira também a permissão avulsa do financeiro.
-- Registro: docs/historico/scanner-lovable-rescan-lote10.md
-- ============================================================
SET LOCAL lock_timeout = '5s';

-- 1. Policy RESTRITIVA de leitura: soma-se às existentes, sem mexer no recorte de carteira.
DROP POLICY IF EXISTS so_equipe_le ON public.call_log;
CREATE POLICY so_equipe_le ON public.call_log AS RESTRICTIVE FOR SELECT TO public
  USING ((SELECT public.has_role(auth.uid(), 'employee'::public.app_role)) OR (SELECT public.has_role(auth.uid(), 'master'::public.app_role)));
DROP POLICY IF EXISTS so_equipe_le ON public.farmer_calls;
CREATE POLICY so_equipe_le ON public.farmer_calls AS RESTRICTIVE FOR SELECT TO public
  USING ((SELECT public.has_role(auth.uid(), 'employee'::public.app_role)) OR (SELECT public.has_role(auth.uid(), 'master'::public.app_role)));
DROP POLICY IF EXISTS so_equipe_le ON public.farmer_mixgap_feedback;
CREATE POLICY so_equipe_le ON public.farmer_mixgap_feedback AS RESTRICTIVE FOR SELECT TO public
  USING ((SELECT public.has_role(auth.uid(), 'employee'::public.app_role)) OR (SELECT public.has_role(auth.uid(), 'master'::public.app_role)));
DROP POLICY IF EXISTS so_equipe_le ON public.farmer_copilot_sessions;
CREATE POLICY so_equipe_le ON public.farmer_copilot_sessions AS RESTRICTIVE FOR SELECT TO public
  USING ((SELECT public.has_role(auth.uid(), 'employee'::public.app_role)) OR (SELECT public.has_role(auth.uid(), 'master'::public.app_role)));
DROP POLICY IF EXISTS so_equipe_le ON public.farmer_recommendations;
CREATE POLICY so_equipe_le ON public.farmer_recommendations AS RESTRICTIVE FOR SELECT TO public
  USING ((SELECT public.has_role(auth.uid(), 'employee'::public.app_role)) OR (SELECT public.has_role(auth.uid(), 'master'::public.app_role)));
DROP POLICY IF EXISTS so_equipe_le ON public.farmer_bundle_recommendations;
CREATE POLICY so_equipe_le ON public.farmer_bundle_recommendations AS RESTRICTIVE FOR SELECT TO public
  USING ((SELECT public.has_role(auth.uid(), 'employee'::public.app_role)) OR (SELECT public.has_role(auth.uid(), 'master'::public.app_role)));
DROP POLICY IF EXISTS so_equipe_le ON public.farmer_client_scores;
CREATE POLICY so_equipe_le ON public.farmer_client_scores AS RESTRICTIVE FOR SELECT TO public
  USING ((SELECT public.has_role(auth.uid(), 'employee'::public.app_role)) OR (SELECT public.has_role(auth.uid(), 'master'::public.app_role)));
DROP POLICY IF EXISTS so_equipe_le ON public.customer_visit_scores;
CREATE POLICY so_equipe_le ON public.customer_visit_scores AS RESTRICTIVE FOR SELECT TO public
  USING ((SELECT public.has_role(auth.uid(), 'employee'::public.app_role)) OR (SELECT public.has_role(auth.uid(), 'master'::public.app_role)));
DROP POLICY IF EXISTS so_equipe_le ON public.route_visits;
CREATE POLICY so_equipe_le ON public.route_visits AS RESTRICTIVE FOR SELECT TO public
  USING ((SELECT public.has_role(auth.uid(), 'employee'::public.app_role)) OR (SELECT public.has_role(auth.uid(), 'master'::public.app_role)));
DROP POLICY IF EXISTS so_equipe_le ON public.carteira_coverage;
CREATE POLICY so_equipe_le ON public.carteira_coverage AS RESTRICTIVE FOR SELECT TO public
  USING ((SELECT public.has_role(auth.uid(), 'employee'::public.app_role)) OR (SELECT public.has_role(auth.uid(), 'master'::public.app_role)));

-- 2. Mesmo recorte de farmer_calls. Era "qualquer funcionário vê tudo".
DROP POLICY IF EXISTS route_log_staff_read ON public.route_contact_log;
DROP POLICY IF EXISTS route_log_select_carteira ON public.route_contact_log;
CREATE POLICY route_log_select_carteira ON public.route_contact_log FOR SELECT TO authenticated
  USING (
    ((SELECT public.has_role(auth.uid(), 'employee'::public.app_role)) OR (SELECT public.has_role(auth.uid(), 'master'::public.app_role)))
    AND (
      (SELECT private.cap_carteira_ler((SELECT auth.uid())))
      OR farmer_id = (SELECT auth.uid())
      OR (SELECT private.carteira_ve_tudo())
      OR customer_user_id IN (SELECT private.carteira_clientes_visiveis())
    )
  );
-- A fila do dia diz o cliente e o valor da ligação: mesmo recorte.
DROP POLICY IF EXISTS rqs_staff_read ON public.route_queue_snapshot;
DROP POLICY IF EXISTS rqs_select_carteira ON public.route_queue_snapshot;
CREATE POLICY rqs_select_carteira ON public.route_queue_snapshot FOR SELECT TO authenticated
  USING (
    ((SELECT public.has_role(auth.uid(), 'employee'::public.app_role)) OR (SELECT public.has_role(auth.uid(), 'master'::public.app_role)))
    AND (
      (SELECT private.cap_carteira_ler((SELECT auth.uid())))
      OR farmer_id = (SELECT auth.uid())
      OR (SELECT private.carteira_ve_tudo())
      OR customer_user_id IN (SELECT private.carteira_clientes_visiveis())
    )
  );

-- 3. Quem recebe a carteira é da equipe, e quem libera assina. Encerrar cobertura antiga segue possível
-- mesmo que a pessoa coberta já tenha saído.
DROP POLICY IF EXISTS cobertura_so_para_equipe_insere ON public.carteira_coverage;
CREATE POLICY cobertura_so_para_equipe_insere ON public.carteira_coverage AS RESTRICTIVE FOR INSERT TO public
  WITH CHECK (
    created_by = (SELECT auth.uid())
    AND (public.has_role(covering_user_id, 'employee'::public.app_role) OR public.has_role(covering_user_id, 'master'::public.app_role))
  );
DROP POLICY IF EXISTS cobertura_so_para_equipe_altera ON public.carteira_coverage;
CREATE POLICY cobertura_so_para_equipe_altera ON public.carteira_coverage AS RESTRICTIVE FOR UPDATE TO public
  USING (true)
  WITH CHECK (
    NOT active
    OR public.has_role(covering_user_id, 'employee'::public.app_role) OR public.has_role(covering_user_id, 'master'::public.app_role)
  );

-- 4. O publicado segue legível como hoje; rascunho e edição são da equipe.
DROP POLICY IF EXISTS so_equipe_le_rascunho ON public.standard_processes;
CREATE POLICY so_equipe_le_rascunho ON public.standard_processes AS RESTRICTIVE FOR SELECT TO public
  USING (status = 'published' OR ((SELECT public.has_role(auth.uid(), 'employee'::public.app_role)) OR (SELECT public.has_role(auth.uid(), 'master'::public.app_role))));
DROP POLICY IF EXISTS so_equipe_altera ON public.standard_processes;
CREATE POLICY so_equipe_altera ON public.standard_processes AS RESTRICTIVE FOR UPDATE TO public
  USING ((SELECT public.has_role(auth.uid(), 'employee'::public.app_role)) OR (SELECT public.has_role(auth.uid(), 'master'::public.app_role)))
  WITH CHECK ((SELECT public.has_role(auth.uid(), 'employee'::public.app_role)) OR (SELECT public.has_role(auth.uid(), 'master'::public.app_role)));

-- 5. O id do endereço vinha solto: a rotina de pedidos lê com service_role e copiava o de outra pessoa.
DROP POLICY IF EXISTS endereco_do_dono_insere ON public.recurring_schedules;
CREATE POLICY endereco_do_dono_insere ON public.recurring_schedules AS RESTRICTIVE FOR INSERT TO public
  WITH CHECK (address_id IS NULL OR EXISTS (
    SELECT 1 FROM public.addresses a WHERE a.id = recurring_schedules.address_id AND a.user_id = recurring_schedules.user_id));
DROP POLICY IF EXISTS endereco_do_dono_altera ON public.recurring_schedules;
CREATE POLICY endereco_do_dono_altera ON public.recurring_schedules AS RESTRICTIVE FOR UPDATE TO public
  USING (true)
  WITH CHECK (address_id IS NULL OR EXISTS (
    SELECT 1 FROM public.addresses a WHERE a.id = recurring_schedules.address_id AND a.user_id = recurring_schedules.user_id));

-- 6. Quem grava é quem assina. Só age sobre gente logada: cron e edge (auth.uid() nulo) seguem livres.
CREATE OR REPLACE FUNCTION private.carimba_autoria() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path TO ''
AS $fn$
DECLARE
  v_uid uuid := auth.uid();
BEGIN
  IF v_uid IS NULL THEN RETURN NEW; END IF;
  IF TG_TABLE_NAME IN ('cliente_grupos', 'pedidos_programados', 'carteira_coverage') THEN
    NEW.created_by := CASE TG_OP WHEN 'INSERT' THEN v_uid ELSE OLD.created_by END;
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
$fn$;
REVOKE ALL ON FUNCTION private.carimba_autoria() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS carimba_autoria ON public.cliente_grupos;
CREATE TRIGGER carimba_autoria BEFORE INSERT OR UPDATE ON public.cliente_grupos
  FOR EACH ROW EXECUTE FUNCTION private.carimba_autoria();
DROP TRIGGER IF EXISTS carimba_autoria ON public.cliente_grupo_membros;
CREATE TRIGGER carimba_autoria BEFORE INSERT OR UPDATE ON public.cliente_grupo_membros
  FOR EACH ROW EXECUTE FUNCTION private.carimba_autoria();
DROP TRIGGER IF EXISTS carimba_autoria ON public.pedidos_programados;
CREATE TRIGGER carimba_autoria BEFORE INSERT OR UPDATE ON public.pedidos_programados
  FOR EACH ROW EXECUTE FUNCTION private.carimba_autoria();
DROP TRIGGER IF EXISTS carimba_autoria ON public.acoes_execucoes;
CREATE TRIGGER carimba_autoria BEFORE INSERT OR UPDATE ON public.acoes_execucoes
  FOR EACH ROW EXECUTE FUNCTION private.carimba_autoria();
-- Só no UPDATE: no INSERT quem trava a assinatura é a policy do item 3.
DROP TRIGGER IF EXISTS carimba_autoria ON public.carteira_coverage;
CREATE TRIGGER carimba_autoria BEFORE UPDATE ON public.carteira_coverage
  FOR EACH ROW EXECUTE FUNCTION private.carimba_autoria();

-- 7. TRAVA → PRE → CREATE: só acrescenta o DELETE em fin_permissoes ao corpo vivo de 24/12.
DO $trava$
BEGIN
  IF to_regprocedure('public.desligar_funcionario(uuid,uuid,text)') IS NOT NULL THEN
    ALTER FUNCTION public.desligar_funcionario(uuid, uuid, text) VOLATILE;
  END IF;
END
$trava$;
DO $pre$
DECLARE
  v_md5 text := (SELECT md5(prosrc) FROM pg_catalog.pg_proc WHERE oid = to_regprocedure('public.desligar_funcionario(uuid,uuid,text)'));
BEGIN
  IF v_md5 IS NULL OR v_md5 NOT IN ('fa0608fbcfa27ed0d24b0b977384391a', '050deb7ac2d8b56c7968451e3f971fd4') THEN
    RAISE EXCEPTION 'PRE FALHOU: desligar_funcionario mudou desde a leitura (md5 %) — reler antes de recriar', v_md5;
  END IF;
END
$pre$;
CREATE OR REPLACE FUNCTION public.desligar_funcionario(p_user_id uuid, p_novo_dono uuid, p_motivo text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_ator        uuid := (SELECT auth.uid());
  v_papeis      text[];
  v_cr          text;
  v_flag        boolean;
  v_hunter      text;
  n_map         integer := 0;
  n_carteira    integer := 0;
  n_cobertura   integer := 0;
  n_cobranca    integer := 0;
  n_tarefas     integer := 0;
  n_sip         integer := 0;
  n_hunter      integer := 0;
  n_flag        integer := 0;
  v_aprovado    boolean;
  v_anterior    uuid;
  v_rb_status   text;
  v_rb_em       timestamptz;
  v_tem_dono    boolean;
  v_id          uuid;
  v_resumo      jsonb;
BEGIN
  IF p_user_id IS NULL THEN
    RAISE EXCEPTION 'desligamento: funcionário obrigatório' USING ERRCODE = '22004';
  END IF;

  -- Serializa TODOS os desligamentos ANTES do gate (Codex P1): dois masters não se desligam um ao outro
  -- em paralelo — o 2º espera, e o gate abaixo lê o estado já comitado (READ COMMITTED: snapshot novo
  -- por comando).
  PERFORM pg_advisory_xact_lock(hashtextextended('desligar_funcionario', 0));

  -- Gate na fronteira: só master, autenticado.
  IF v_ator IS NULL OR NOT COALESCE(public.has_role(v_ator, 'master'::public.app_role), false) THEN
    RAISE EXCEPTION 'desligamento: apenas master' USING ERRCODE = '42501';
  END IF;
  IF p_user_id = v_ator THEN
    RAISE EXCEPTION 'desligamento: não é possível desligar a si mesmo' USING ERRCODE = '42501';
  END IF;

  -- Trava o rebuild de carteira e decide pela MESMA leitura (Codex P1: checar antes de travar deixava um
  -- claim entrar no meio). Sem a linha, um claim concorrente a criaria sem esperar ⇒ recusa (fail-closed).
  -- 15 min = a janela do próprio claim; uma edge não vive tanto, então não há worker vivo além dela.
  SELECT status, last_sync_at INTO v_rb_status, v_rb_em
    FROM public.sync_state
   WHERE entity_type = 'carteira_rebuild' AND account = 'global'
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'desligamento: estado do rebuild de carteira ausente' USING ERRCODE = '55000';
  END IF;
  IF v_rb_status = 'syncing' AND v_rb_em >= now() - interval '15 minutes' THEN
    RAISE EXCEPTION 'desligamento: rebuild de carteira em andamento, tente em alguns minutos'
      USING ERRCODE = '55P03';
  END IF;

  SELECT COALESCE(array_agg(role::text ORDER BY role::text), '{}')
    INTO v_papeis
    FROM public.user_roles
   WHERE user_id = p_user_id AND role IN ('employee'::public.app_role, 'master'::public.app_role);
  SELECT commercial_role::text INTO v_cr FROM public.commercial_roles WHERE user_id = p_user_id;
  SELECT COALESCE(bool_or(is_employee), false), COALESCE(bool_or(is_approved), false)
    INTO v_flag, v_aprovado
    FROM public.profiles WHERE user_id = p_user_id;
  SELECT NULLIF(btrim(value::text, '" '), '') INTO v_hunter
    FROM public.company_config WHERE key = 'carteira_hunter_user_id';
  SELECT id INTO v_anterior FROM public.funcionario_desligamentos
   WHERE user_id = p_user_id ORDER BY criado_em DESC LIMIT 1;

  -- Elegível = é equipe HOJE (papel, flag ou commercial_role) ou já foi desligado (retry/resíduo).
  -- Trabalho a transferir, sozinho, NÃO torna alguém desligável (Codex P1).
  IF cardinality(v_papeis) = 0 AND v_cr IS NULL AND NOT v_flag AND v_anterior IS NULL THEN
    RAISE EXCEPTION 'desligamento: usuário não é da equipe' USING ERRCODE = '22023';
  END IF;

  v_tem_dono :=
       EXISTS (SELECT 1 FROM public.omie_vendedor_map WHERE user_id = p_user_id)
    OR EXISTS (SELECT 1 FROM public.carteira_assignments WHERE owner_user_id = p_user_id)
    OR COALESCE(v_hunter = p_user_id::text, false)
    OR EXISTS (SELECT 1 FROM public.cobranca_caso WHERE dona_user_id = p_user_id AND fechado_em IS NULL)
    OR EXISTS (SELECT 1 FROM public.tarefas WHERE assigned_to = p_user_id AND status = 'aberta');

  -- Idempotência: nada a revogar nem a transferir ⇒ devolve o último registro, sem escrever. Aprovação
  -- residual conta como resíduo (Codex P2: reaprovar um desligado não pode passar como "já desligado").
  IF cardinality(v_papeis) = 0 AND v_cr IS NULL AND NOT v_flag AND NOT v_aprovado AND NOT v_tem_dono
     AND NOT EXISTS (SELECT 1 FROM public.carteira_coverage
                      WHERE active AND (covering_user_id = p_user_id OR covered_user_id = p_user_id))
     AND NOT EXISTS (SELECT 1 FROM public.fin_permissoes WHERE user_id = p_user_id)
     AND NOT EXISTS (SELECT 1 FROM public.vendor_sip_credentials WHERE user_id = p_user_id) THEN
    RETURN jsonb_build_object('status', 'ja_desligado', 'desligamento_id', v_anterior);
  END IF;

  IF p_motivo IS NULL OR length(btrim(p_motivo)) < 3 THEN
    RAISE EXCEPTION 'desligamento: motivo obrigatório' USING ERRCODE = '22023';
  END IF;

  -- "Nunca o último master" não precisa de guard: o ator é master e ≠ alvo, então sempre sobra um.

  -- Novo dono: obrigatório quando há o que transferir; tem de ser equipe ATIVA e outra pessoa
  -- (o próprio master pode receber).
  IF v_tem_dono AND p_novo_dono IS NULL THEN
    RAISE EXCEPTION 'desligamento: escolha quem recebe a carteira' USING ERRCODE = '22023';
  END IF;
  IF p_novo_dono IS NOT NULL THEN
    IF p_novo_dono = p_user_id OR NOT EXISTS (
         SELECT 1 FROM public.user_roles
          WHERE user_id = p_novo_dono
            AND role IN ('employee'::public.app_role, 'master'::public.app_role)) THEN
      RAISE EXCEPTION 'desligamento: novo dono precisa ser outro membro ativo da equipe' USING ERRCODE = '22023';
    END IF;
  END IF;

  -- 1-3. Acesso.
  DELETE FROM public.user_roles
   WHERE user_id = p_user_id AND role IN ('employee'::public.app_role, 'master'::public.app_role);
  UPDATE public.profiles SET is_employee = false, is_approved = false
   WHERE user_id = p_user_id AND (is_employee OR is_approved);
  GET DIAGNOSTICS n_flag = ROW_COUNT;
  DELETE FROM public.commercial_roles WHERE user_id = p_user_id;
  -- Permissão avulsa do financeiro: fin_user_can_access aceita a linha sem olhar o papel (lote 10).
  DELETE FROM public.fin_permissoes WHERE user_id = p_user_id;

  -- 4-6. Carteira (mapa primeiro: é dele que o rebuild deriva o dono).
  IF p_novo_dono IS NOT NULL THEN
    UPDATE public.omie_vendedor_map SET user_id = p_novo_dono WHERE user_id = p_user_id;
    GET DIAGNOSTICS n_map = ROW_COUNT;
    UPDATE public.carteira_assignments SET owner_user_id = p_novo_dono, updated_at = now()
     WHERE owner_user_id = p_user_id;
    GET DIAGNOSTICS n_carteira = ROW_COUNT;
    -- Condicionado ao valor ATUAL (Codex P2): não sobrescreve um hunter trocado em paralelo.
    UPDATE public.company_config SET value = p_novo_dono::text
     WHERE key = 'carteira_hunter_user_id' AND btrim(value::text, '" ') = p_user_id::text;
    GET DIAGNOSTICS n_hunter = ROW_COUNT;
    UPDATE public.cobranca_caso SET dona_user_id = p_novo_dono, atualizado_em = now(), atualizado_por = v_ator
     WHERE dona_user_id = p_user_id AND fechado_em IS NULL;
    GET DIAGNOSTICS n_cobranca = ROW_COUNT;
    UPDATE public.tarefas SET assigned_to = p_novo_dono, updated_at = now()
     WHERE assigned_to = p_user_id AND status = 'aberta';
    GET DIAGNOSTICS n_tarefas = ROW_COUNT;
  END IF;

  -- 7. Cobertura: encerra (a linha fica como histórico).
  UPDATE public.carteira_coverage SET active = false, valid_until = LEAST(COALESCE(valid_until, now()), now())
   WHERE active AND (covering_user_id = p_user_id OR covered_user_id = p_user_id);
  GET DIAGNOSTICS n_cobertura = ROW_COUNT;

  -- 9. Credencial SIP.
  DELETE FROM public.vendor_sip_credentials WHERE user_id = p_user_id;
  GET DIAGNOSTICS n_sip = ROW_COUNT;

  v_resumo := jsonb_build_object(
    'flag_equipe', n_flag, 'vendedor_map', n_map, 'carteira', n_carteira, 'hunter', n_hunter,
    'cobertura', n_cobertura, 'cobranca', n_cobranca, 'tarefas', n_tarefas, 'sip', n_sip);

  INSERT INTO public.funcionario_desligamentos
    (user_id, desligado_por, novo_dono_user_id, motivo, papeis_removidos, commercial_role, resumo)
  VALUES (p_user_id, v_ator, p_novo_dono, btrim(p_motivo), v_papeis, v_cr, v_resumo)
  RETURNING id INTO v_id;

  RETURN jsonb_build_object('status', 'desligado', 'desligamento_id', v_id, 'resumo', v_resumo,
                            'papeis_removidos', to_jsonb(v_papeis));
END
$function$;

DO $post$
DECLARE
  v_faltam text;
BEGIN
  SELECT string_agg(x.t, ', ') INTO v_faltam
    FROM unnest(ARRAY['call_log', 'farmer_calls', 'farmer_mixgap_feedback', 'farmer_copilot_sessions', 'farmer_recommendations', 'farmer_bundle_recommendations', 'farmer_client_scores', 'customer_visit_scores', 'route_visits', 'carteira_coverage']) AS x(t)
   WHERE NOT EXISTS (SELECT 1 FROM pg_catalog.pg_policies p WHERE p.schemaname = 'public' AND p.tablename = x.t
                       AND p.policyname = 'so_equipe_le' AND p.permissive = 'RESTRICTIVE' AND p.cmd = 'SELECT');
  IF v_faltam IS NOT NULL THEN RAISE EXCEPTION 'P1 FALHOU: leitura sem trava de equipe em %', v_faltam; END IF;
  SELECT string_agg(p.tablename || '.' || p.policyname, ', ') INTO v_faltam FROM pg_catalog.pg_policies p
   WHERE p.schemaname = 'public' AND p.tablename IN ('route_contact_log', 'route_queue_snapshot') AND p.permissive = 'PERMISSIVE'
     AND p.cmd IN ('SELECT', 'ALL') AND p.policyname NOT IN ('route_log_select_carteira', 'rqs_select_carteira');
  IF v_faltam IS NOT NULL THEN RAISE EXCEPTION 'P2 FALHOU: outra policy de leitura na rota, o recorte não vale: %', v_faltam; END IF;
  IF (SELECT count(*) FROM pg_catalog.pg_policies WHERE schemaname = 'public' AND cmd = 'SELECT'
        AND policyname IN ('route_log_select_carteira', 'rqs_select_carteira')) <> 2 THEN
    RAISE EXCEPTION 'P2 FALHOU: falta o recorte de carteira na rota';
  END IF;
  IF (SELECT count(*) FROM pg_catalog.pg_policies WHERE schemaname = 'public' AND permissive = 'RESTRICTIVE'
        AND (tablename, policyname) IN (('carteira_coverage','cobertura_so_para_equipe_insere'), ('carteira_coverage','cobertura_so_para_equipe_altera'),
          ('standard_processes','so_equipe_le_rascunho'), ('standard_processes','so_equipe_altera'),
          ('recurring_schedules','endereco_do_dono_insere'), ('recurring_schedules','endereco_do_dono_altera'))) <> 6 THEN
    RAISE EXCEPTION 'P3 FALHOU: falta policy restritiva de cobertura, processo ou agendamento';
  END IF;
  IF (SELECT count(*) FROM pg_catalog.pg_trigger WHERE tgname = 'carimba_autoria' AND tgenabled = 'O'
        AND tgfoid = 'private.carimba_autoria()'::regprocedure) <> 5 THEN
    RAISE EXCEPTION 'P4 FALHOU: autoria sem carimbo em alguma das 5 tabelas';
  END IF;
  IF (SELECT md5(prosrc) FROM pg_catalog.pg_proc WHERE oid = 'public.desligar_funcionario(uuid,uuid,text)'::regprocedure)
       <> '050deb7ac2d8b56c7968451e3f971fd4' THEN
    RAISE EXCEPTION 'P5 FALHOU: desligar_funcionario não ficou com o corpo deste arquivo';
  END IF;
END
$post$;
