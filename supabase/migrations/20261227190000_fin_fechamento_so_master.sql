-- Quem fecha o mês: SÓ MASTER (decisão do founder, 2026-12-27).
-- "Fechar" é o ciclo inteiro: iniciar, revisar, fechar, aprovar e reabrir. Reabrir entra porque destrava o resultado.
-- Antes: ninguém iniciava (sem policy de INSERT) e o UPDATE dependia das marcas de fin_permissoes, hoje vazia. As marcas
-- pode_fechar_mes / pode_aprovar_fechamento / pode_reabrir_fechamento deixam de dar acesso; a tabela não é tocada.
-- O histórico (fin_fechamento_log) ganha INSERT para o master, em nome próprio: sem isso a ação passa e o registro some calado.
-- Apagar fechamento continua sem policy: ninguém apaga pelo app.
-- Aplicar por `bun run db:aplicar` (a transação é do executor). Idempotente.
SET LOCAL lock_timeout = '5s';

-- TRAVA
LOCK TABLE public.fin_fechamentos, public.fin_fechamento_log IN ACCESS EXCLUSIVE MODE;

-- PRE: só parte de um estado conhecido (o de produção em 2026-12-27, ou o desta própria migration).
DO $pre$
DECLARE v_estranhas text; v_md5 text;
BEGIN
  SELECT string_agg(tablename || '.' || policyname, ', ' ORDER BY tablename, policyname) INTO v_estranhas
    FROM pg_policies WHERE schemaname = 'public' AND tablename IN ('fin_fechamentos', 'fin_fechamento_log')
     AND policyname NOT IN ('fin_fech_write', 'fin_fechamentos_service', 'fin_fechamentos_user', 'fin_fechamentos_insert_master',
       'fin_fechamentos_update_master', 'fin_fechamento_log_service', 'fin_fechamento_log_user', 'fin_fechamento_log_insert_master');
  IF v_estranhas IS NOT NULL THEN
    RAISE EXCEPTION 'PRE FALHOU: policy desconhecida (%). Alguem mudou o acesso ao fechamento; releia antes de aplicar.', v_estranhas;
  END IF;
  SELECT md5(coalesce(qual, '') || '|' || coalesce(with_check, '')) INTO v_md5
    FROM pg_policies WHERE schemaname = 'public' AND tablename = 'fin_fechamentos' AND policyname = 'fin_fech_write';
  IF v_md5 IS NOT NULL AND v_md5 <> '7bb5fb997e0c67a90d1431c418632bdc' THEN
    RAISE EXCEPTION 'PRE FALHOU: fin_fech_write mudou desde a leitura de producao (md5 %).', v_md5;
  END IF;
END
$pre$;

DROP POLICY IF EXISTS fin_fech_write ON public.fin_fechamentos;

DROP POLICY IF EXISTS fin_fechamentos_insert_master ON public.fin_fechamentos;
CREATE POLICY fin_fechamentos_insert_master ON public.fin_fechamentos
  FOR INSERT TO authenticated
  WITH CHECK (public.has_role(auth.uid(), 'master'::public.app_role));

DROP POLICY IF EXISTS fin_fechamentos_update_master ON public.fin_fechamentos;
CREATE POLICY fin_fechamentos_update_master ON public.fin_fechamentos
  FOR UPDATE TO authenticated
  USING (public.has_role(auth.uid(), 'master'::public.app_role))
  WITH CHECK (public.has_role(auth.uid(), 'master'::public.app_role));

DROP POLICY IF EXISTS fin_fechamento_log_insert_master ON public.fin_fechamento_log;
CREATE POLICY fin_fechamento_log_insert_master ON public.fin_fechamento_log
  FOR INSERT TO authenticated
  WITH CHECK (public.has_role(auth.uid(), 'master'::public.app_role) AND usuario_id = auth.uid());

-- PÓS: o conjunto de quem escreve é exatamente este, e a RLS está ligada.
DO $post$
DECLARE v_escreve text;
BEGIN
  SELECT string_agg(tablename || '.' || policyname || ':' || cmd, ' ' ORDER BY (tablename || '.' || policyname) COLLATE "C") INTO v_escreve
    FROM pg_policies WHERE schemaname = 'public' AND tablename IN ('fin_fechamentos', 'fin_fechamento_log') AND cmd <> 'SELECT';
  IF v_escreve IS DISTINCT FROM 'fin_fechamento_log.fin_fechamento_log_insert_master:INSERT fin_fechamento_log.fin_fechamento_log_service:ALL '
    || 'fin_fechamentos.fin_fechamentos_insert_master:INSERT fin_fechamentos.fin_fechamentos_service:ALL '
    || 'fin_fechamentos.fin_fechamentos_update_master:UPDATE' THEN
    RAISE EXCEPTION 'POS FALHOU: quem escreve no fechamento nao e o esperado: %', v_escreve;
  END IF;
  IF EXISTS (SELECT 1 FROM pg_class WHERE oid IN ('public.fin_fechamentos'::regclass, 'public.fin_fechamento_log'::regclass) AND NOT relrowsecurity) THEN
    RAISE EXCEPTION 'POS FALHOU: RLS desligada em tabela de fechamento';
  END IF;
  IF NOT has_function_privilege('authenticated', 'public.has_role(uuid, public.app_role)', 'EXECUTE') THEN
    RAISE EXCEPTION 'POS FALHOU: authenticated nao executa has_role; o master nao conseguiria fechar';
  END IF;
END
$post$;
