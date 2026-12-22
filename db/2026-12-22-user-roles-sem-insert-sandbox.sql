-- ============================================================
-- user_roles: sandbox_exec* deixa de INSERIR papel de usuário (autorização)
-- Idempotente; a transação é do executor (`bun run db:aplicar`).
--
-- Por quê: `user_roles` define quem é master. Ela herdou do default ACL de `public` o INSERT para
-- `sandbox_exec` e `sandbox_exec_fzvklzpomgnyikkfkzai` (LOGIN, BYPASSRLS): a RLS não os alcança e não há
-- trigger na tabela, então quem usar esses papéis cria um master. Medido em prod por psql-ro em 2026-12-22;
-- a escalada foi provada no PG17 com login real do papel (db/test-user-roles-sem-insert-sandbox.sh).
--
-- O que muda: SÓ o INSERT destes papéis nesta tabela. O SELECT deles fica; anon, authenticated (contidos pela
-- RLS), service_role e claude_ro não mudam. Não muda o default ACL nem outras tabelas.
-- O que NÃO fecha: para usuário ainda sem papel, INSERT em `profiles` com is_employee=true faz
-- `auto_assign_user_role()` conceder `employee` (nunca `master`). Esta migration tira a escalada persistente
-- por esta tabela; não contém o papel como um todo.
-- Durabilidade: um GRANT posterior, de fora do repo, reabre. A PÓS só prova o instante do apply → re-medir.
-- Reverter: GRANT INSERT ON public.user_roles TO <papel>;
-- ============================================================
SET LOCAL lock_timeout = '5s';

DO $pre$
BEGIN
  IF to_regclass('public.user_roles') IS NULL THEN
    RAISE EXCEPTION 'PRE FALHOU: public.user_roles não existe';
  END IF;
END
$pre$;

DO $revoga$
DECLARE v_papel text;
BEGIN
  FOREACH v_papel IN ARRAY ARRAY['sandbox_exec', 'sandbox_exec_fzvklzpomgnyikkfkzai'] LOOP
    IF EXISTS (SELECT 1 FROM pg_catalog.pg_roles WHERE rolname = v_papel) THEN
      EXECUTE format('REVOKE INSERT ON public.user_roles FROM %I', v_papel);
    END IF;
  END LOOP;
END
$revoga$;

-- Privilégio EFETIVO (inclui PUBLIC, herança e grant por coluna), por qualquer papel sandbox_exec*.
DO $pos$
DECLARE
  v_papel text;
  v_vistos integer := 0;
BEGIN
  FOR v_papel IN SELECT rolname FROM pg_catalog.pg_roles WHERE rolname ~ '^sandbox_exec' LOOP
    v_vistos := v_vistos + 1;
    IF has_any_column_privilege(v_papel, 'public.user_roles', 'INSERT')
       OR has_any_column_privilege(v_papel, 'public.user_roles', 'UPDATE')
       OR has_table_privilege(v_papel, 'public.user_roles', 'DELETE')
       OR has_table_privilege(v_papel, 'public.user_roles', 'TRUNCATE') THEN
      RAISE EXCEPTION 'POS FALHOU [escreve]: % ainda escreve em user_roles', v_papel;
    END IF;
    IF NOT has_table_privilege(v_papel, 'public.user_roles', 'SELECT') THEN
      RAISE EXCEPTION 'POS FALHOU [leitura]: % perdeu a leitura de user_roles', v_papel;
    END IF;
  END LOOP;
  -- Laço vazio não é aprovação: sem papel nenhum, nada foi verificado.
  IF v_vistos = 0 THEN
    RAISE EXCEPTION 'POS FALHOU [vazio]: nenhum papel sandbox_exec* encontrado — nada foi verificado';
  END IF;
  IF has_table_privilege('service_role', 'public.user_roles', 'INSERT') IS NOT TRUE
     OR has_table_privilege('authenticated', 'public.user_roles', 'INSERT') IS NOT TRUE THEN
    RAISE EXCEPTION 'POS FALHOU [app]: service_role ou authenticated perdeu o INSERT, que esta migration não deve tocar';
  END IF;
  -- authenticated e anon têm INSERT no ACL: quem os contém é a RLS.
  IF (SELECT relrowsecurity FROM pg_catalog.pg_class WHERE oid = 'public.user_roles'::regclass) IS NOT TRUE THEN
    RAISE EXCEPTION 'POS FALHOU [rls]: user_roles está sem RLS';
  END IF;
  RAISE NOTICE 'user_roles: % papel(is) sandbox_exec* só leem; app preservado', v_vistos;
END
$pos$;
