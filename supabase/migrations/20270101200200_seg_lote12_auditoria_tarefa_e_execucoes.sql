-- Scanner de segurança do Lovable, lote 12 (F3 + F4) — auditoria de tarefa sem evento fantasma, e registro de
-- execução com datas do servidor.
-- F3. auditar_tarefa gravava o evento 'auditoria_aprovada'/'auditoria_reprovada' mesmo quando o UPDATE não pegava
--     linha nenhuma (tarefa inexistente, já auditada, ou segunda auditoria): a trilha dizia que houve auditoria.
--     Agora, sem linha atualizada, a função para com P0002 antes do INSERT do evento.
-- F4. acoes_execucoes, no trigger compartilhado private.carimba_autoria, para quem escreve LOGADO:
--       INSERT — iniciado_em = now(); finalizado_em = NULL se 'executando', senão a hora da gravação
--                (quatro RPCs gravam o desfecho numa escrita só, já terminal, com usuário logado:
--                sayerlack_aceitar_portal, radar_email_semanal_definir, radar_email_semanal_cron e o clique manual do
--                ciclo de oportunidade — por isso o INSERT terminal segue aceito, só com a hora do servidor);
--       UPDATE — linha que já saiu de 'executando' não muda mais (42501); ao sair de 'executando',
--                finalizado_em = now(); enquanto 'executando', finalizado_em fica NULL.
--     Escrita sem usuário (cron, service_role) continua como estava: a função retorna cedo. Os demais ramos do
--     trigger (as outras 10 tabelas) não mudam.
-- Medido em prod (psql-ro, 2027-01-01): tarefas com 0 linhas; acoes_execucoes com 14 'executando' e nenhuma terminal
-- sem finalizado_em; nenhuma função faz UPDATE na tabela. Prova: db/test-seg-lote12-execucoes-tarefas.sh.
-- Molde TRAVA → PRE → CREATE → PÓS. Sem BEGIN/COMMIT: a transação é do executor (bun run db:aplicar).

SET LOCAL lock_timeout = '5s';

DO $trava$
BEGIN
  IF to_regprocedure('private.carimba_autoria()') IS NOT NULL THEN
    ALTER FUNCTION private.carimba_autoria() SECURITY DEFINER;
  END IF;
  IF to_regprocedure('public.auditar_tarefa(uuid,boolean,text)') IS NOT NULL THEN
    ALTER FUNCTION public.auditar_tarefa(uuid,boolean,text) SECURITY DEFINER;
  END IF;
END
$trava$;

DO $pre$
DECLARE
  v_car text := (SELECT md5(prosrc) FROM pg_catalog.pg_proc WHERE oid = to_regprocedure('private.carimba_autoria()'));
  v_aud text := (SELECT md5(prosrc) FROM pg_catalog.pg_proc WHERE oid = to_regprocedure('public.auditar_tarefa(uuid,boolean,text)'));
BEGIN
  IF v_car IS NULL OR v_car NOT IN ('23525d41c3d994197bf032bde1d1db9e', 'af40d77237e90152841579b9fdf73e27') THEN
    RAISE EXCEPTION 'PRE FALHOU: carimba_autoria viva nao e a conhecida (md5 %)', COALESCE(v_car, 'ausente');
  END IF;
  IF v_aud IS NULL OR v_aud NOT IN ('0fe0cd296cb399c9781ddfc0932a3480', '373776ceb3f32964d1c8a48c8ae696c5') THEN
    RAISE EXCEPTION 'PRE FALHOU: auditar_tarefa viva nao e a conhecida (md5 %)', COALESCE(v_aud, 'ausente');
  END IF;
END
$pre$;

CREATE OR REPLACE FUNCTION public.auditar_tarefa(p_tarefa_id uuid, p_aprovar boolean, p_motivo text DEFAULT NULL::text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare v_uid uuid := auth.uid();
begin
  if not public.pode_ver_carteira_completa(v_uid) then raise exception 'Só gestor/master audita'; end if;
  if p_aprovar then
    update public.tarefas set auditoria_status='aprovada', auditada_por=v_uid, auditada_em=now(), updated_at=now()
      where id=p_tarefa_id and auditoria_status='pendente';
    if not found then
      raise exception 'auditar_tarefa: tarefa inexistente ou sem auditoria pendente' using errcode = 'P0002';
    end if;
    insert into public.tarefa_eventos (tarefa_id,tipo_evento,ator,payload)
    values (p_tarefa_id,'auditoria_aprovada',v_uid,'{}'::jsonb);
  else
    update public.tarefas set auditoria_status='reprovada', auditada_por=v_uid, auditada_em=now(),
      status='aberta', comprovacao_em=null, escalado_em=null, auditoria_motivo=p_motivo, updated_at=now()
      where id=p_tarefa_id and auditoria_status='pendente';
    if not found then
      raise exception 'auditar_tarefa: tarefa inexistente ou sem auditoria pendente' using errcode = 'P0002';
    end if;
    insert into public.tarefa_eventos (tarefa_id,tipo_evento,ator,payload)
    values (p_tarefa_id,'auditoria_reprovada',v_uid,jsonb_build_object('motivo',p_motivo));
  end if;
end $function$;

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
    -- Registro de execução de quem está logado: as datas são do servidor, o fechamento acontece uma vez só e a linha
    -- terminal não muda mais. O status continua vindo de quem escreve (o navegador relata o desfecho da ação).
    IF TG_OP = 'INSERT' THEN
      NEW.executado_por_nome := (SELECT p.name FROM public.profiles p WHERE p.user_id = NEW.executado_por LIMIT 1);
      NEW.iniciado_em := now();
      -- RPCs que registram o desfecho numa escrita só (sayerlack_aceitar_portal, radar_email_semanal_*, ciclo de
      -- oportunidade) nascem terminais: a hora do fim é a da gravação, nunca a informada.
      NEW.finalizado_em := CASE WHEN NEW.status = 'executando' THEN NULL ELSE clock_timestamp() END;
    ELSE
      IF OLD.status IS DISTINCT FROM 'executando' THEN
        RAISE EXCEPTION 'acoes_execucoes: execucao ja encerrada nao muda' USING ERRCODE = '42501';
      END IF;
      NEW.acao := OLD.acao;
      NEW.origem := OLD.origem;
      NEW.executado_por := OLD.executado_por;
      NEW.executado_por_nome := OLD.executado_por_nome;
      NEW.iniciado_em := OLD.iniciado_em;
      NEW.finalizado_em := CASE WHEN NEW.status = 'executando' THEN NULL ELSE now() END;
    END IF;
  END IF;
  RETURN NEW;
END
$function$;

DO $pos$
DECLARE
  f_car regprocedure := to_regprocedure('private.carimba_autoria()');
  f_aud regprocedure := to_regprocedure('public.auditar_tarefa(uuid,boolean,text)');
BEGIN
  IF (SELECT md5(prosrc) FROM pg_catalog.pg_proc WHERE oid = f_car) IS DISTINCT FROM 'af40d77237e90152841579b9fdf73e27' THEN
    RAISE EXCEPTION 'POS FALHOU: corpo de carimba_autoria diferente do provado';
  END IF;
  IF (SELECT md5(prosrc) FROM pg_catalog.pg_proc WHERE oid = f_aud) IS DISTINCT FROM '373776ceb3f32964d1c8a48c8ae696c5' THEN
    RAISE EXCEPTION 'POS FALHOU: corpo de auditar_tarefa diferente do provado';
  END IF;
  IF NOT (SELECT prosecdef FROM pg_catalog.pg_proc WHERE oid = f_car)
     OR (SELECT proconfig FROM pg_catalog.pg_proc WHERE oid = f_car) IS DISTINCT FROM ARRAY['search_path=""'] THEN
    RAISE EXCEPTION 'POS FALHOU: SECURITY DEFINER/search_path de carimba_autoria';
  END IF;
  IF has_function_privilege('anon', f_car, 'EXECUTE') OR has_function_privilege('authenticated', f_car, 'EXECUTE') THEN
    RAISE EXCEPTION 'POS FALHOU: anon/authenticated executam carimba_autoria diretamente';
  END IF;
  IF NOT (SELECT prosecdef FROM pg_catalog.pg_proc WHERE oid = f_aud)
     OR (SELECT proconfig FROM pg_catalog.pg_proc WHERE oid = f_aud) IS DISTINCT FROM ARRAY['search_path=public'] THEN
    RAISE EXCEPTION 'POS FALHOU: SECURITY DEFINER/search_path de auditar_tarefa';
  END IF;
  IF has_function_privilege('anon', f_aud, 'EXECUTE') OR has_function_privilege('public', f_aud, 'EXECUTE') THEN
    RAISE EXCEPTION 'POS FALHOU: auditar_tarefa executavel por anon ou PUBLIC';
  END IF;
  -- O ramo novo grava status, iniciado_em e finalizado_em: a tabela precisa ter as tres (a funcao e late-bound) e o gatilho ativo.
  IF (SELECT count(*) FROM pg_catalog.pg_attribute WHERE attrelid = to_regclass('public.acoes_execucoes') AND NOT attisdropped
        AND ((attname = 'status' AND atttypid = 'text'::regtype)
          OR (attname IN ('iniciado_em', 'finalizado_em') AND atttypid = 'timestamptz'::regtype))) <> 3 THEN
    RAISE EXCEPTION 'POS FALHOU: acoes_execucoes sem status/iniciado_em/finalizado_em no tipo esperado';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_trigger WHERE tgrelid = to_regclass('public.acoes_execucoes') AND tgfoid = f_car
                   AND NOT tgisinternal AND tgenabled IN ('O', 'A') AND (tgtype & 1) = 1 AND (tgtype & 2) = 2
                   AND (tgtype & 4) = 4 AND (tgtype & 16) = 16) THEN
    RAISE EXCEPTION 'POS FALHOU: acoes_execucoes sem o trigger carimba_autoria ativo antes do INSERT e do UPDATE';
  END IF;
END
$pos$;
