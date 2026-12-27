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
-- Confere o CONTEÚDO de cada policy que fica: policies permissivas se somam por OR, então uma de serviço afrouxada furaria a regra
-- com o nome certo; e sem as de leitura o master grava mas não enxerga a linha.
DO $pre$
DECLARE v_erro text;
BEGIN
  WITH esperada(nome, md5, obrigatoria) AS (VALUES
    ('fin_fechamento_log.fin_fechamento_log_service', '7f870d81744f3bf1c20c552ceaf15de9', true),
    ('fin_fechamento_log.fin_fechamento_log_user',    '2f0f5d44c030313335c118f9e3a1baed', true),
    ('fin_fechamentos.fin_fechamentos_service',       '7f870d81744f3bf1c20c552ceaf15de9', true),
    ('fin_fechamentos.fin_fechamentos_user',          '4351b4b18541d6492646c08c402aad85', true),
    ('fin_fechamentos.fin_fech_write',                'ae9f1c4a22779bede9a64f24061d4759', false),
    ('fin_fechamentos.fin_fechamentos_insert_master',       NULL, false),
    ('fin_fechamentos.fin_fechamentos_update_master',       NULL, false),
    ('fin_fechamento_log.fin_fechamento_log_insert_master', NULL, false)),
  viva AS (SELECT tablename || '.' || policyname AS nome,
      md5(concat_ws('|', permissive, roles::text, cmd, coalesce(qual, ''), coalesce(with_check, ''))) AS md5
    FROM pg_policies WHERE schemaname = 'public' AND tablename IN ('fin_fechamentos', 'fin_fechamento_log'))
  SELECT string_agg(coalesce(e.nome, v.nome) || CASE WHEN e.nome IS NULL THEN ' desconhecida' WHEN v.nome IS NULL THEN ' ausente' ELSE ' mudou' END, ', ')
    INTO v_erro FROM esperada e FULL JOIN viva v USING (nome)
   WHERE e.nome IS NULL OR (v.nome IS NULL AND e.obrigatoria) OR (v.nome IS NOT NULL AND e.md5 IS NOT NULL AND v.md5 <> e.md5);
  IF v_erro IS NOT NULL THEN
    RAISE EXCEPTION 'PRE FALHOU: policy %. Alguem mudou o acesso ao fechamento; releia antes de aplicar.', v_erro;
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
  IF NOT (has_table_privilege('authenticated', 'public.fin_fechamentos', 'SELECT') AND has_table_privilege('authenticated', 'public.fin_fechamentos', 'INSERT')
      AND has_table_privilege('authenticated', 'public.fin_fechamentos', 'UPDATE') AND has_table_privilege('authenticated', 'public.fin_fechamento_log', 'INSERT')) THEN
    RAISE EXCEPTION 'POS FALHOU: falta GRANT para authenticated; o master nao conseguiria fechar';
  END IF;
END
$post$;
