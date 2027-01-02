-- Scanner de segurança do Lovable, lote 12 (F2) — extrato bancário: âncora e conferido passam a ser SÓ MASTER,
-- e a classificação da conciliação sai do alcance do navegador.
-- 1. banco_conta_registrar_ancora e banco_extrato_marcar_conferido só exigiam fin_user_can_access, que devolve true
--    para QUALQUER funcionário. Decisão do founder (2027-01-01): as duas são só master. O gate novo entra logo depois
--    do "sem usuário", antes de qualquer consulta ou trava; fin_user_can_access continua onde estava. Mesma
--    assinatura (CREATE OR REPLACE preserva o ACL), SECURITY DEFINER e search_path iguais.
-- 2. banco_conciliacao_classificar(text,uuid,date,date) grava a fila de conciliação e estava executável por
--    authenticated sem chamador nenhum (nem tela, nem edge, nem cron). O corpo não muda; sai o EXECUTE de PUBLIC,
--    anon e authenticated, fica service_role.
-- Medido em prod (psql-ro, 2027-01-01): corpos vivos = os de 20261121123119; 1 master, 1 employee.
-- Prova: db/test-seg-lote12-financeiro.sh. Molde TRAVA → PRE → CREATE → PÓS. Sem BEGIN/COMMIT: a transação é do
-- executor (bun run db:aplicar).

SET LOCAL lock_timeout = '5s';

DO $trava$
BEGIN
  IF to_regprocedure('public.banco_conta_registrar_ancora(uuid,date,bigint)') IS NOT NULL THEN
    ALTER FUNCTION public.banco_conta_registrar_ancora(uuid,date,bigint) SECURITY DEFINER;
  END IF;
  IF to_regprocedure('public.banco_extrato_marcar_conferido(uuid)') IS NOT NULL THEN
    ALTER FUNCTION public.banco_extrato_marcar_conferido(uuid) SECURITY DEFINER;
  END IF;
END
$trava$;

DO $pre$
DECLARE
  v_anc text := (SELECT md5(prosrc) FROM pg_catalog.pg_proc WHERE oid = to_regprocedure('public.banco_conta_registrar_ancora(uuid,date,bigint)'));
  v_conf text := (SELECT md5(prosrc) FROM pg_catalog.pg_proc WHERE oid = to_regprocedure('public.banco_extrato_marcar_conferido(uuid)'));
BEGIN
  IF v_anc IS NULL OR v_anc NOT IN ('afd45d805b331d22988ae9f3b1a1b919', '64137c9d44ef04816f051fce99fa964d') THEN
    RAISE EXCEPTION 'PRE FALHOU: banco_conta_registrar_ancora viva nao e a conhecida (md5 %)', COALESCE(v_anc, 'ausente');
  END IF;
  IF v_conf IS NULL OR v_conf NOT IN ('b619162b9e8070e49bdb409baed48952', '6d746ab3bb0d8e52a6a5f3c7dbf5d682') THEN
    RAISE EXCEPTION 'PRE FALHOU: banco_extrato_marcar_conferido viva nao e a conhecida (md5 %)', COALESCE(v_conf, 'ausente');
  END IF;
  IF to_regprocedure('public.banco_conciliacao_classificar(text,uuid,date,date)') IS NULL THEN
    RAISE EXCEPTION 'PRE FALHOU: banco_conciliacao_classificar ausente';
  END IF;
END
$pre$;

CREATE OR REPLACE FUNCTION public.banco_conta_registrar_ancora(p_banco_conta_id uuid, p_data date, p_saldo_centavos bigint)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_uid      uuid := auth.uid();
  v_company  text;
  v_hoje     date := (now() AT TIME ZONE 'America/Sao_Paulo')::date;
  v_id       uuid;
  v_saldo    bigint;
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'banco_conta_registrar_ancora: sem usuario autenticado' USING ERRCODE = '42501';
  END IF;
  -- So master registra ancora (decisao do founder, 2027-01-01). Antes de qualquer consulta ou trava.
  IF NOT public.has_role(v_uid, 'master'::public.app_role) THEN
    RAISE EXCEPTION 'banco_conta_registrar_ancora: so master registra ancora' USING ERRCODE = '42501';
  END IF;
  IF p_banco_conta_id IS NULL OR p_data IS NULL OR p_saldo_centavos IS NULL THEN
    RAISE EXCEPTION 'banco_conta_registrar_ancora: conta, data e saldo sao obrigatorios' USING ERRCODE = '22004';
  END IF;

  SELECT c.company INTO v_company FROM public.banco_conta c WHERE c.id = p_banco_conta_id AND c.ativo;
  IF v_company IS NULL THEN
    RAISE EXCEPTION 'banco_conta_registrar_ancora: conta bancaria inexistente ou inativa' USING ERRCODE = 'P0002';
  END IF;
  IF NOT public.fin_user_can_access(v_company) THEN
    RAISE EXCEPTION 'banco_conta_registrar_ancora: sem acesso a empresa da conta' USING ERRCODE = '42501';
  END IF;
  IF p_data >= v_hoje THEN
    RAISE EXCEPTION 'banco_conta_registrar_ancora: o dia % ainda esta aberto (hoje em SP: %)', p_data, v_hoje USING ERRCODE = '22023';
  END IF;
  -- mesma trava do banco_extrato_registrar: a ancora nao entra no meio de uma avaliacao de continuidade
  PERFORM pg_advisory_xact_lock(hashtext(p_banco_conta_id::text));

  -- a ancora tem de bater com o S(d) que um arquivo ACEITO ja da para o dia (Ruling 7): divergiu = 23514
  -- com a marca ANCORA_DIVERGE_DO_ARQUIVO, nada gravado. Sem isso, uma ancora digitada errada depois do
  -- arquivo encunharia a conta (todo upload futuro do trecho viraria descontinuidade_saldo). Depende de
  -- READ COMMITTED: a leitura abaixo, apos a trava, ve o que o registrar ja comitou. Substituicao/remocao
  -- de ancora nao existe na F1 (Ruling 4): correcao = operacao master via SQL documentada.
  SELECT s.saldo_centavos INTO v_saldo
    FROM public.banco_extrato_saldos_conhecidos(p_banco_conta_id, p_data, p_data) s
   WHERE s.fonte = 'arquivo' AND s.saldo_centavos <> p_saldo_centavos
   LIMIT 1;
  IF v_saldo IS NOT NULL THEN
    RAISE EXCEPTION 'banco_conta_registrar_ancora: ANCORA_DIVERGE_DO_ARQUIVO em % (ancora=% arquivo_aceito=%)',
      p_data, p_saldo_centavos, v_saldo USING ERRCODE = '23514';
  END IF;
  v_saldo := NULL;

  INSERT INTO public.banco_conta_ancora (company, banco_conta_id, data, saldo_final_dia_centavos, origem, registrado_por)
  VALUES (v_company, p_banco_conta_id, p_data, p_saldo_centavos, 'manual', v_uid)
  ON CONFLICT (banco_conta_id, data, origem) DO NOTHING
  RETURNING id INTO v_id;

  IF v_id IS NULL THEN
    SELECT a.id, a.saldo_final_dia_centavos INTO v_id, v_saldo
      FROM public.banco_conta_ancora a
     WHERE a.banco_conta_id = p_banco_conta_id AND a.data = p_data AND a.origem = 'manual';
    IF v_saldo IS DISTINCT FROM p_saldo_centavos THEN
      RAISE EXCEPTION 'banco_conta_registrar_ancora: ja existe ancora manual de % com outro saldo', p_data USING ERRCODE = '23505';
    END IF;
  END IF;
  RETURN v_id;
END
$function$;

CREATE OR REPLACE FUNCTION public.banco_extrato_marcar_conferido(p_arquivo_id uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_uid      uuid := auth.uid();
  v_company  text;
  v_status   text;
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'banco_extrato_marcar_conferido: sem usuario autenticado' USING ERRCODE = '42501';
  END IF;
  -- So master marca conferido (decisao do founder, 2027-01-01). Antes de qualquer consulta ou trava.
  IF NOT public.has_role(v_uid, 'master'::public.app_role) THEN
    RAISE EXCEPTION 'banco_extrato_marcar_conferido: so master marca conferido' USING ERRCODE = '42501';
  END IF;
  SELECT a.company, a.status INTO v_company, v_status
    FROM public.banco_extrato_arquivo a WHERE a.id = p_arquivo_id FOR UPDATE;
  IF v_company IS NULL THEN
    RAISE EXCEPTION 'banco_extrato_marcar_conferido: arquivo inexistente' USING ERRCODE = 'P0002';
  END IF;
  IF NOT public.fin_user_can_access(v_company) THEN
    RAISE EXCEPTION 'banco_extrato_marcar_conferido: sem acesso a empresa do arquivo' USING ERRCODE = '42501';
  END IF;
  IF v_status <> 'aceito' THEN
    RAISE EXCEPTION 'banco_extrato_marcar_conferido: so arquivo aceito e conferido (status %)', v_status USING ERRCODE = '22023';
  END IF;
  UPDATE public.banco_extrato_arquivo
     SET conferido_por = v_uid, conferido_em = now()
   WHERE id = p_arquivo_id AND conferido_por IS NULL;
END
$function$;

REVOKE EXECUTE ON FUNCTION public.banco_conciliacao_classificar(text,uuid,date,date) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.banco_conciliacao_classificar(text,uuid,date,date) TO service_role;

DO $pos$
DECLARE
  f_anc regprocedure := to_regprocedure('public.banco_conta_registrar_ancora(uuid,date,bigint)');
  f_conf regprocedure := to_regprocedure('public.banco_extrato_marcar_conferido(uuid)');
  f_cla regprocedure := to_regprocedure('public.banco_conciliacao_classificar(text,uuid,date,date)');
  f regprocedure;
BEGIN
  IF (SELECT md5(prosrc) FROM pg_catalog.pg_proc WHERE oid = f_anc) IS DISTINCT FROM '64137c9d44ef04816f051fce99fa964d' THEN
    RAISE EXCEPTION 'POS FALHOU: corpo de banco_conta_registrar_ancora diferente do provado';
  END IF;
  IF (SELECT md5(prosrc) FROM pg_catalog.pg_proc WHERE oid = f_conf) IS DISTINCT FROM '6d746ab3bb0d8e52a6a5f3c7dbf5d682' THEN
    RAISE EXCEPTION 'POS FALHOU: corpo de banco_extrato_marcar_conferido diferente do provado';
  END IF;
  FOREACH f IN ARRAY ARRAY[f_anc, f_conf] LOOP
    IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_proc p WHERE p.oid = f AND p.prosecdef
                     AND p.proconfig = ARRAY['search_path=public, pg_temp']) THEN
      RAISE EXCEPTION 'POS FALHOU: SECURITY DEFINER/search_path de %', f;
    END IF;
    IF has_function_privilege('anon', f, 'EXECUTE') OR has_function_privilege('public', f, 'EXECUTE')
       OR NOT has_function_privilege('authenticated', f, 'EXECUTE') THEN
      RAISE EXCEPTION 'POS FALHOU: ACL de % (esperado: authenticated sim; anon e PUBLIC nao)', f;
    END IF;
  END LOOP;
  IF has_function_privilege('anon', f_cla, 'EXECUTE') OR has_function_privilege('public', f_cla, 'EXECUTE')
     OR has_function_privilege('authenticated', f_cla, 'EXECUTE') OR NOT has_function_privilege('service_role', f_cla, 'EXECUTE') THEN
    RAISE EXCEPTION 'POS FALHOU: banco_conciliacao_classificar ainda executavel fora do service_role';
  END IF;
END
$pos$;
