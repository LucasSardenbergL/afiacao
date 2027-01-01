-- ============================================================
-- sandbox_exec*: sem EXECUTE nas funções SECURITY DEFINER de public
-- Idempotente; a transação é do executor (`bun run db:aplicar`).
--
-- Por quê: a função SECURITY DEFINER roda como o dono, e quase todas só conferem auth.uid() ou has_role(auth.uid()), que
-- leem a configuração da própria sessão. `sandbox_exec_fzvklzpomgnyikkfkzai` entra por LOGIN direto, escolhe o uid de um
-- master e grava por elas. Medido por psql-ro em 2026-12-31: 458 funções, 275 com escrita no corpo, todas do `postgres` e
-- todas por GRANT direto (herança do default ACL antigo, fechado em 22/12). `sandbox_exec` não executa nenhuma.
-- Provado no PG17 com login real em db/test-definer-public-sem-sandbox.sh.
--
-- O que muda: SÓ o EXECUTE destes dois papéis, em toda DEFINER de public que os cite no ACL. A descoberta é por catálogo.
-- PUBLIC não é tocado: nenhuma depende dele hoje, e a PÓS recusa se alguma depender. O ACL dos demais, e o privilégio
-- efetivo de anon, authenticated, service_role, claude_ro e claude_rw, é comparado antes × depois na própria transação.
--
-- O que o papel PERDE além das funções: a leitura de 14 views que chamam uma delas (has_role, selfservice_conta_atual,
-- wa_owner_efetivo, tint_contagem_conciliacao*_em). O Postgres confere o EXECUTE de quem lê a view, não o do dono.
-- `sandbox_exec` já vive assim. O SELECT em tabelas não muda.
--
-- Escopo: só as DEFINER de public. O INSERT dos dois papéis sai em db/2026-12-31-public-sem-insert-sandbox.sql.
-- Sessão antiga: trigger temporário criado ANTES do REVOKE continuaria valendo até a sessão cair. Por isso a migration
-- recusa sessão dos dois papéis e trigger temporário em função DEFINER, no começo e no fim. Entre a PÓS e o COMMIT sobra
-- um instante: repita as duas buscas por fora, depois do apply, e também a de EXECUTE efetivo (função criada nesse vão).
-- Durabilidade: CREATE OR REPLACE preserva; função NOVA nasce com EXECUTE de PUBLIC → REVOKE na migration dela.
-- Reverter: GRANT EXECUTE ON ROUTINE <f> TO sandbox_exec_fzvklzpomgnyikkfkzai, com a lista do proacl guardada antes do apply.
-- ============================================================

SET LOCAL lock_timeout = '5s';

DO $revoga$
DECLARE
  c_papeis constant text[] := ARRAY['sandbox_exec', 'sandbox_exec_fzvklzpomgnyikkfkzai'];
  c_app    constant text[] := ARRAY['anon', 'authenticated', 'service_role', 'claude_ro', 'claude_rw'];
  -- Sessão dos papéis, ou trigger temporário em função DEFINER (o catálogo mostra os das outras sessões).
  c_vivo constant text := $q$
    SELECT string_agg(x.o, ', ') FROM (
      SELECT format('sessão %s de %s', a.pid, a.usename) AS o FROM pg_catalog.pg_stat_activity a WHERE a.usename = ANY ($1)
      UNION ALL
      SELECT format('trigger temporário %s em %s', t.tgname, c.relname)
        FROM pg_catalog.pg_trigger t JOIN pg_catalog.pg_class c ON c.oid = t.tgrelid
        JOIN pg_catalog.pg_proc p ON p.oid = t.tgfoid
       WHERE c.relpersistence = 't' AND p.prosecdef) x $q$;
  -- ACL de quem NÃO é alvo (PUBLIC incluído), mais o privilégio efetivo dos papéis do app.
  c_acl constant text := $q$
    SELECT coalesce(string_agg(x.linha, E'\n' ORDER BY x.linha), '') FROM (
      SELECT format('%s|%s|%s|%s|%s', p.oid, a.grantor, a.grantee, a.privilege_type, a.is_grantable) AS linha
        FROM pg_catalog.pg_proc p, LATERAL aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a
       WHERE p.oid = ANY ($1) AND NOT (a.grantee = ANY ($2))
      UNION ALL
      SELECT format('efetivo|%s|%s|%s', p.oid, r.rolname, has_function_privilege(r.oid, p.oid, 'EXECUTE'))
        FROM pg_catalog.pg_proc p, pg_catalog.pg_roles r
       WHERE p.oid = ANY ($1) AND r.rolname = ANY ($3)) x $q$;
  v_ids    oid[];
  v_todas  oid[];
  v_alvo   oid[];
  v_antes  text;
  v_depois text;
  v_oid    oid;
  v_papel  text;
  v_obj    text;
  v_fora   int;
BEGIN
  FOREACH v_papel IN ARRAY c_papeis || c_app LOOP
    IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_roles WHERE rolname = v_papel) THEN
      RAISE EXCEPTION 'PRE FALHOU [papel]: % não existe — releia os papéis em produção', v_papel;
    END IF;
  END LOOP;
  SELECT array_agg(oid) INTO v_ids FROM pg_catalog.pg_roles WHERE rolname = ANY (c_papeis);

  SELECT array_agg(p.oid) INTO v_todas
    FROM pg_catalog.pg_proc p WHERE p.prosecdef AND p.pronamespace = 'public'::regnamespace;
  -- Duas conhecidas têm de estar na descoberta: sem elas o critério não está enxergando o que foi medido.
  IF v_todas IS NULL OR NOT coalesce(v_todas @> ARRAY[to_regprocedure('public.has_role(uuid,public.app_role)')::oid,
                                    to_regprocedure('public.rejeitar_sugestao(uuid,text,bigint)')::oid], false) THEN
    RAISE EXCEPTION 'PRE FALHOU [descoberta]: has_role e rejeitar_sugestao não aparecem como SECURITY DEFINER em public';
  END IF;

  EXECUTE c_vivo INTO v_obj USING c_papeis;
  IF v_obj IS NOT NULL THEN
    RAISE EXCEPTION 'PRE FALHOU [sessao]: % — espere a sessão cair e rode de novo', v_obj;
  END IF;

  EXECUTE c_acl INTO v_antes USING v_todas, v_ids, c_app;

  SELECT coalesce(array_agg(p.oid ORDER BY p.oid), '{}') INTO v_alvo
    FROM pg_catalog.pg_proc p
   WHERE p.oid = ANY (v_todas)
     AND EXISTS (SELECT 1 FROM aclexplode(p.proacl) a WHERE a.grantee = ANY (v_ids));
  FOREACH v_oid IN ARRAY v_alvo LOOP
    EXECUTE format('REVOKE EXECUTE ON ROUTINE %s FROM %I, %I', v_oid::regprocedure, c_papeis[1], c_papeis[2]);
  END LOOP;

  -- PÓS: privilégio EFETIVO, de qualquer dono, em public (mesmo sem USAGE: uma view já resolvida ainda chama) e em todo
  -- schema que o papel alcança; relê o catálogo inteiro.
  FOREACH v_papel IN ARRAY c_papeis LOOP
    SELECT string_agg(p.oid::regprocedure::text, ', ') INTO v_obj
      FROM pg_catalog.pg_proc p
     WHERE p.prosecdef
       AND (p.pronamespace = 'public'::regnamespace OR has_schema_privilege(v_papel, p.pronamespace, 'USAGE'))
       AND has_function_privilege(v_papel, p.oid, 'EXECUTE');
    IF v_obj IS NOT NULL THEN
      RAISE EXCEPTION 'POS FALHOU [executa]: % ainda executa %', v_papel, left(v_obj, 500);
    END IF;
    -- Papel assumível por SET ROLE não aparece no privilégio efetivo quando a membership é sem INHERIT.
    SELECT string_agg(r.rolname, ', ') INTO v_obj
      FROM pg_catalog.pg_roles r WHERE r.rolname <> v_papel AND pg_has_role(v_papel, r.oid, 'SET');
    IF v_obj IS NOT NULL THEN
      RAISE EXCEPTION 'POS FALHOU [membro]: % pode assumir %', v_papel, v_obj;
    END IF;
  END LOOP;
  EXECUTE c_acl INTO v_depois USING v_todas, v_ids, c_app;
  IF v_depois IS DISTINCT FROM v_antes THEN
    RAISE EXCEPTION 'POS FALHOU [demais]: o acesso de outro papel mudou';
  END IF;
  PERFORM pg_stat_clear_snapshot();
  EXECUTE c_vivo INTO v_obj USING c_papeis;
  IF v_obj IS NOT NULL THEN
    RAISE EXCEPTION 'POS FALHOU [vivo]: % — nada foi aplicado; espere a sessão cair e rode de novo', v_obj;
  END IF;
  SELECT count(DISTINCT p.oid) INTO v_fora
    FROM pg_catalog.pg_proc p, LATERAL aclexplode(p.proacl) a
   WHERE p.prosecdef AND p.pronamespace <> 'public'::regnamespace AND a.grantee = ANY (v_ids);
  RAISE NOTICE 'OK: % funções DEFINER de public fechadas para sandbox_exec*; % fora de public seguem no ACL, sem USAGE',
    cardinality(v_alvo), v_fora;
END
$revoga$;
