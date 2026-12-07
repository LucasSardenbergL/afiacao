-- ============================================================
-- Recibo por conta — PR-B4b do 2.2: LIGA a flag do servidor. private.recibo_por_conta_habilitado() passa de
-- SELECT false para SELECT true (marca B4B_LIGADA no corpo). Aplicar SÓ com o OK explícito do founder (portão a).
-- Depende da 20261207200000 (B4a): preparar_envio B4A_OCUPANTE, abrir_ou_retomar_rascunho B4A_LEGADO e
-- recibo_exigido B4A_EXIGIDO precisam estar na prod ANTES — sem eles a virada reabre P1-4/P1-5.
--
-- O que muda além do Novo Pedido (mapa no diário recibo-por-conta-pr-b4b.md): a exclusão de OS passa a exigir a
-- ausência PROVADA no Omie (exclusao_os_modo().habilitado = true na omie-sync: delete_order não chama mais
-- ExcluirOS) e o DELETE direto no espelho omie_ordens_servico sem lápide falha com 55000.
--
-- Rollback: db/2026-12-07-recibo-b4b-rollback-flag.sql (volta a SELECT false, marca B4B_DESLIGADA), pelo db:aplicar.
-- Fica FORA de supabase/migrations de propósito: lá, um replay (DR) ligaria e desligaria na mesma passada.
--
-- ACL: CREATE OR REPLACE preserva o ACL; mesmo assim ele é repetido nomeando as roles, e a postcondição prova o
-- estado da prod lido em 2026-12-07 ({postgres=X/postgres}: só o owner executa; as RPCs SECURITY DEFINER chamam a
-- flag como postgres). Nada de GRANT novo.
-- ============================================================

SET LOCAL lock_timeout = '10s';

-- ── Pré-voo. md5(prosrc) da prod lido por psql-ro em 2026-12-07 (' SELECT false '). Re-aplicação passa pela marca
--    B4B_LIGADA; religar depois do rollback passa pela B4B_DESLIGADA.
DO $pre$
DECLARE
  v_flag text;
  v record;
  v_src text;
BEGIN
  SELECT prosrc INTO v_flag FROM pg_proc WHERE oid = to_regprocedure('private.recibo_por_conta_habilitado()');
  IF v_flag IS NULL THEN
    RAISE EXCEPTION 'B4B PRE-VOO: private.recibo_por_conta_habilitado() ausente';
  END IF;
  IF md5(v_flag) <> '3ae94a39ba9f187cd82a90200bb15269' AND position('B4B_LIGADA' in v_flag) = 0
     AND position('B4B_DESLIGADA' in v_flag) = 0 THEN
    RAISE EXCEPTION 'B4B PRE-VOO: corpo da flag diverge do lido na prod (md5 %) — reconcilie antes', md5(v_flag);
  END IF;
  FOR v IN SELECT * FROM (VALUES
      ('public.preparar_envio(uuid,text,text[],jsonb,uuid,jsonb)', 'B4A_OCUPANTE'),
      ('public.abrir_ou_retomar_rascunho(uuid,boolean,uuid,text)', 'B4A_LEGADO'),
      ('public.recibo_exigido(uuid,uuid)', 'B4A_EXIGIDO')) t(f, marca)
  LOOP
    SELECT prosrc INTO v_src FROM pg_proc WHERE oid = to_regprocedure(v.f);
    IF v_src IS NULL OR position(v.marca in v_src) = 0 THEN
      RAISE EXCEPTION 'B4B PRE-VOO: % sem a marca % — o B4a tem de estar aplicado antes da virada', v.f, v.marca;
    END IF;
  END LOOP;
END
$pre$;

CREATE OR REPLACE FUNCTION private.recibo_por_conta_habilitado()
RETURNS boolean
LANGUAGE sql
STABLE
SET search_path = public, pg_temp
AS $$ /* B4B_LIGADA */ SELECT true $$;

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

-- ── Postcondição: ligada, com a marca, mesma forma, e ninguém além do owner executa. Âncora EXECUTADA
--    (late-bound): exclusao_os_modo() é quem expõe a flag às edges e tem de responder habilitado=true.
DO $post$
DECLARE
  f regprocedure := 'private.recibo_por_conta_habilitado()'::regprocedure;
  p record;
  r text;
  v_modo text;
BEGIN
  SELECT prosrc, prosecdef, provolatile, proconfig, pg_get_userbyid(proowner) AS dono INTO p FROM pg_proc WHERE oid = f;
  IF coalesce(position('B4B_LIGADA' in p.prosrc), 0) = 0 THEN
    RAISE EXCEPTION 'B4B POS FALHOU MARCA: corpo sem B4B_LIGADA';
  END IF;
  IF private.recibo_por_conta_habilitado() IS NOT TRUE THEN
    RAISE EXCEPTION 'B4B POS FALHOU FLAG: a flag nao respondeu true';
  END IF;
  IF p.prosecdef IS NOT FALSE OR p.provolatile IS DISTINCT FROM 's'
     OR p.proconfig IS DISTINCT FROM ARRAY['search_path=public, pg_temp'] OR p.dono IS DISTINCT FROM 'postgres' THEN
    RAISE EXCEPTION 'B4B POS FALHOU FORMA: secdef % volatil % config % dono %', p.prosecdef, p.provolatile, p.proconfig, p.dono;
  END IF;
  FOREACH r IN ARRAY ARRAY['anon', 'authenticated', 'service_role'] LOOP
    IF has_function_privilege(r, f, 'EXECUTE') THEN
      RAISE EXCEPTION 'B4B POS FALHOU ACL: % executa a flag', r;
    END IF;
  END LOOP;
  IF EXISTS (SELECT 1 FROM pg_proc p2, aclexplode(p2.proacl) a WHERE p2.oid = f AND a.grantee <> p2.proowner) THEN
    RAISE EXCEPTION 'B4B POS FALHOU ACL: alguem alem do owner (PUBLIC, sandbox_exec...) executa a flag';
  END IF;
  -- exclusao_os_modo() só responde a service_role (auth.role() lê request.jwt.claim.role): o papel é simulado só
  -- nesta transação e limpo logo depois — o db:aplicar roda sem JWT (aplicar_sql, SECURITY DEFINER).
  PERFORM set_config('request.jwt.claim.role', 'service_role', true);
  v_modo := public.exclusao_os_modo() ->> 'habilitado';
  PERFORM set_config('request.jwt.claim.role', '', true);
  IF v_modo IS DISTINCT FROM 'true' THEN
    RAISE EXCEPTION 'B4B POS FALHOU ANCORA: exclusao_os_modo() nao enxerga a flag ligada';
  END IF;
  RAISE NOTICE 'recibo_b4b_liga_flag OK: B4B_LIGADA · true · ACL so do owner · exclusao_os_modo habilitado';
END
$post$;
