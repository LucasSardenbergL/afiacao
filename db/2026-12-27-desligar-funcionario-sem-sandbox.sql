-- ============================================================
-- LOCAL ATÉ SER APLICADA: descreve um acesso aberto e o repositório é público. Commit só LOCAL (o executor exige); push depois do apply.
-- desligar_funcionario: sandbox_exec* deixa de executar o desligamento (autorização)
-- Idempotente; a transação é do executor (`bun run db:aplicar`).
--
-- Por quê: a função é SECURITY DEFINER e só barra quem não é master por auth.uid(), que lê a configuração da própria
-- sessão. `sandbox_exec_fzvklzpomgnyikkfkzai` herdou o EXECUTE do default ACL antigo e entra por LOGIN direto: escolhe
-- o uid de um master, apaga o papel de outro master ou funcionário e transfere a carteira. Medido por psql-ro em
-- 2026-12-27; provado no PG17 com login real do papel (db/test-desligar-funcionario-sem-sandbox.sh).
--
-- O que muda: SÓ o EXECUTE destes dois papéis nesta função. authenticated (a edge chama com o login do master) e
-- service_role não mudam; o ACL dos demais é comparado antes × depois na própria transação.
-- O que NÃO fecha: as demais funções SECURITY DEFINER que o papel executa e o INSERT dele nas demais tabelas.
-- A PÓS procura outra função que grave em user_roles ou chame esta; não acha SQL dinâmico com nome montado, e deixa de
-- fora as de trigger (não são chamáveis; `auto_assign_user_role` concede employee, ver a irmã de user_roles de 22/12).
-- Durabilidade: DROP+CREATE não reabre por default ACL (fechado em 2026-12-23), mas PUBLIC ou um GRANT de fora do repo
-- reabrem → re-medir.
-- Reverter: GRANT EXECUTE ON FUNCTION public.desligar_funcionario(uuid,uuid,text) TO sandbox_exec_fzvklzpomgnyikkfkzai;
-- ============================================================
SET LOCAL lock_timeout = '5s';

DO $revoga$
DECLARE
  c_papeis constant text[] := ARRAY['sandbox_exec', 'sandbox_exec_fzvklzpomgnyikkfkzai'];
  c_acl    constant text := $q$
    SELECT coalesce(string_agg(format('%s|%s|%s|%s', a.grantor, a.grantee, a.privilege_type, a.is_grantable), E'\n'
                               ORDER BY a.grantor, a.grantee, a.privilege_type), '')
      FROM pg_catalog.pg_proc p, LATERAL aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a
     WHERE p.oid = $1 AND NOT (a.grantee = ANY ($2)) $q$;
  v_papel  text;
  v_func   oid;
  v_oids   oid[];
  v_antes  text;
  v_depois text;
BEGIN
  -- Papel ausente pode ser papel RENOMEADO, que conserva a permissão: exige os dois pelo nome.
  FOREACH v_papel IN ARRAY c_papeis LOOP
    IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_roles WHERE rolname = v_papel) THEN
      RAISE EXCEPTION 'PRE FALHOU [papel]: % não existe — releia os papéis em produção', v_papel;
    END IF;
  END LOOP;
  v_func := to_regprocedure('public.desligar_funcionario(uuid,uuid,text)');
  IF v_func IS NULL THEN
    RAISE EXCEPTION 'PRE FALHOU [funcao]: public.desligar_funcionario(uuid,uuid,text) não existe';
  END IF;

  SELECT array_agg(oid) INTO v_oids FROM pg_catalog.pg_roles WHERE rolname = ANY (c_papeis);
  EXECUTE c_acl INTO v_antes USING v_func, v_oids;

  FOREACH v_papel IN ARRAY c_papeis LOOP
    EXECUTE format('REVOKE EXECUTE ON FUNCTION public.desligar_funcionario(uuid,uuid,text) FROM %I', v_papel);
  END LOOP;

  EXECUTE c_acl INTO v_depois USING v_func, v_oids;
  IF v_depois IS DISTINCT FROM v_antes THEN
    RAISE EXCEPTION 'POS FALHOU [acl]: mudou a permissão de quem não é sandbox_exec*';
  END IF;
END
$revoga$;

DO $pos$
DECLARE
  c_func   constant regprocedure := 'public.desligar_funcionario(uuid,uuid,text)'::regprocedure;
  v_papel  text;
  v_sobra  text;
  v_vistos integer := 0;
BEGIN
  FOR v_papel IN SELECT rolname FROM pg_catalog.pg_roles WHERE rolname ~ '^sandbox_exec' LOOP
    v_vistos := v_vistos + 1;
    -- has_function_privilege não vê o que se alcança por SET ROLE sem herança: exige que o papel não seja membro de nada.
    SELECT string_agg(m.roleid::regrole::text, ', ') INTO v_sobra
      FROM pg_catalog.pg_auth_members m WHERE m.member = v_papel::regrole;
    IF v_sobra IS NOT NULL THEN
      RAISE EXCEPTION 'POS FALHOU [membro]: % é membro de %', v_papel, v_sobra;
    END IF;
    -- Privilégio EFETIVO: inclui PUBLIC e outro concedente (a lista exata abaixo é a 2ª camada, de propósito).
    IF has_function_privilege(v_papel, c_func, 'EXECUTE') IS NOT FALSE THEN
      RAISE EXCEPTION 'POS FALHOU [executa]: % ainda executa desligar_funcionario', v_papel;
    END IF;
    -- Atalho: outra função do dono que grave em user_roles ou chame esta, em qualquer schema, caixa ou espaçamento.
    SELECT string_agg(p.oid::regprocedure::text, ', ') INTO v_sobra
      FROM pg_catalog.pg_proc p
     WHERE p.oid <> c_func AND p.prosecdef AND p.prokind IN ('f', 'p') AND p.prorettype IS DISTINCT FROM 'trigger'::regtype
       AND has_function_privilege(v_papel, p.oid, 'EXECUTE')
       AND (CASE WHEN p.prosqlbody IS NULL THEN p.prosrc ELSE pg_get_functiondef(p.oid) END) ~*
           ('\mdesligar_funcionario"?\s*\('
            || '|\m(insert\s+into|update|delete\s+from|merge\s+into|truncate(\s+table)?)\s+(only\s+)?("?public"?\s*\.\s*)?"?user_roles\M');
    IF v_sobra IS NOT NULL THEN
      RAISE EXCEPTION 'POS FALHOU [atalho]: % ainda altera papel de usuário por %', v_papel, v_sobra;
    END IF;
  END LOOP;
  -- O laço não roda vazio: a PRE, nesta mesma transação, exige os dois papéis.

  -- Lista exata de quem recebe EXECUTE: um papel de outro nome, ou PUBLIC, não passa despercebido.
  SELECT string_agg(coalesce(r.rolname, 'PUBLIC'), ', ') INTO v_sobra
    FROM pg_catalog.pg_proc p
    CROSS JOIN LATERAL aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a
    LEFT JOIN pg_catalog.pg_roles r ON r.oid = a.grantee
   WHERE p.oid = c_func AND a.grantee <> p.proowner
     AND coalesce(r.rolname, 'PUBLIC') NOT IN ('authenticated', 'service_role');
  IF v_sobra IS NOT NULL THEN
    RAISE EXCEPTION 'POS FALHOU [alheio]: desligar_funcionario também é executável por %', v_sobra;
  END IF;

  IF has_function_privilege('authenticated', c_func, 'EXECUTE') IS NOT TRUE
     OR has_function_privilege('service_role', c_func, 'EXECUTE') IS NOT TRUE THEN
    RAISE EXCEPTION 'POS FALHOU [app]: authenticated ou service_role sem EXECUTE em desligar_funcionario';
  END IF;
  RAISE NOTICE 'desligar_funcionario: % papel(is) sandbox_exec* sem EXECUTE; app preservado', v_vistos;
END
$pos$;
