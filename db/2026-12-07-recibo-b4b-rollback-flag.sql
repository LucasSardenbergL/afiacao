-- ============================================================
-- ROLLBACK do B4b (recibo por conta): DESLIGA a flag do servidor. Irmã de
-- supabase/migrations/20261207230000_recibo_b4b_liga_flag.sql. Aplicar SÓ se a virada precisar voltar:
--
--   bun run db:aplicar db/2026-12-07-recibo-b4b-rollback-flag.sql --ensaio
--   bun run db:aplicar db/2026-12-07-recibo-b4b-rollback-flag.sql
--
-- Vem com o front de volta a RECIBO_POR_CONTA_NO_FRONT = false + Publish (o bundle já aberto segue até o clique).
-- O que o rollback NÃO desfaz (fail-closed, por desenho):
--   - recibo_exigido não lê a flag: documento nascido de rascunho continua recusado sem recibo_id nas edges;
--   - recibos vivos ficam como estão (estados terminais não saem); a OS com recibo fica inexcluível até religar
--     (delete_order recusa, registrar_exclusao_os_legado lança _COM_RECIBO). A NOTICE final conta quantos são.
-- ============================================================

SET LOCAL lock_timeout = '10s';

DO $pre$
DECLARE
  v_flag text;
BEGIN
  SELECT prosrc INTO v_flag FROM pg_proc WHERE oid = to_regprocedure('private.recibo_por_conta_habilitado()');
  IF v_flag IS NULL THEN
    RAISE EXCEPTION 'B4B ROLLBACK PRE-VOO: private.recibo_por_conta_habilitado() ausente';
  END IF;
  IF position('B4B_LIGADA' in v_flag) = 0 AND position('B4B_DESLIGADA' in v_flag) = 0 THEN
    RAISE EXCEPTION 'B4B ROLLBACK PRE-VOO: corpo da flag nao e o do B4b (md5 %) — reconcilie antes', md5(v_flag);
  END IF;
END
$pre$;

CREATE OR REPLACE FUNCTION private.recibo_por_conta_habilitado()
RETURNS boolean
LANGUAGE sql
STABLE
SET search_path = public, pg_temp
AS $$ /* B4B_DESLIGADA */ SELECT false $$;

DO $acl$
DECLARE
  f regprocedure := 'private.recibo_por_conta_habilitado()'::regprocedure;
  g regrole;
BEGIN
  EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC, anon, authenticated, service_role', f);
  FOR g IN SELECT DISTINCT a.grantee::regrole FROM pg_proc p, aclexplode(p.proacl) a
            WHERE p.oid = f AND a.grantee <> 0 AND a.grantee <> p.proowner LOOP
    EXECUTE format('REVOKE ALL ON FUNCTION %s FROM %s', f, g);
  END LOOP;
END
$acl$;

DO $post$
DECLARE
  f regprocedure := 'private.recibo_por_conta_habilitado()'::regprocedure;
  p record;
  r text;
  v_modo text;
  v_vivos bigint;
BEGIN
  SELECT prosrc, prosecdef, provolatile, proconfig, pg_get_userbyid(proowner) AS dono INTO p FROM pg_proc WHERE oid = f;
  IF coalesce(position('B4B_DESLIGADA' in p.prosrc), 0) = 0 THEN
    RAISE EXCEPTION 'B4B ROLLBACK POS FALHOU MARCA: corpo sem B4B_DESLIGADA';
  END IF;
  IF private.recibo_por_conta_habilitado() IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'B4B ROLLBACK POS FALHOU FLAG: a flag nao respondeu false';
  END IF;
  IF p.prosecdef IS NOT FALSE OR p.provolatile IS DISTINCT FROM 's'
     OR p.proconfig IS DISTINCT FROM ARRAY['search_path=public, pg_temp'] OR p.dono IS DISTINCT FROM 'postgres' THEN
    RAISE EXCEPTION 'B4B ROLLBACK POS FALHOU FORMA: secdef % volatil % config % dono %', p.prosecdef, p.provolatile, p.proconfig, p.dono;
  END IF;
  FOREACH r IN ARRAY ARRAY['anon', 'authenticated', 'service_role'] LOOP
    IF has_function_privilege(r, f, 'EXECUTE') THEN
      RAISE EXCEPTION 'B4B ROLLBACK POS FALHOU ACL: % executa a flag', r;
    END IF;
  END LOOP;
  IF EXISTS (SELECT 1 FROM pg_proc p2, aclexplode(p2.proacl) a WHERE p2.oid = f AND a.grantee <> p2.proowner) THEN
    RAISE EXCEPTION 'B4B ROLLBACK POS FALHOU ACL: alguem alem do owner (PUBLIC, sandbox_exec...) executa a flag';
  END IF;
  -- exclusao_os_modo() só responde a service_role (auth.role() lê request.jwt.claim.role): o papel é simulado só
  -- nesta transação e limpo logo depois — o db:aplicar roda sem JWT (aplicar_sql, SECURITY DEFINER).
  PERFORM set_config('request.jwt.claim.role', 'service_role', true);
  v_modo := public.exclusao_os_modo() ->> 'habilitado';
  PERFORM set_config('request.jwt.claim.role', '', true);
  IF v_modo IS DISTINCT FROM 'false' THEN
    RAISE EXCEPTION 'B4B ROLLBACK POS FALHOU ANCORA: exclusao_os_modo() ainda enxerga a flag ligada';
  END IF;
  SELECT count(*) INTO v_vivos FROM public.pedido_recibo_conta;
  RAISE NOTICE 'recibo_b4b_rollback OK: B4B_DESLIGADA · false · ACL so do owner · % recibo(s) ficam como estao', v_vivos;
END
$post$;
