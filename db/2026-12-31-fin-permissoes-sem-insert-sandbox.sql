-- ============================================================
-- LOCAL ATÉ SER APLICADA: descreve um acesso aberto e o repositório é público. Commit só LOCAL (o executor exige); push depois do apply.
-- fin_permissoes: sandbox_exec* deixa de INSERIR permissão do financeiro (autorização)
-- Idempotente; a transação é do executor (`bun run db:aplicar`).
--
-- Por quê: `fin_user_can_access()` libera o financeiro a quem tem linha em `fin_permissoes`, sem olhar o papel. A tabela
-- herdou do default ACL antigo o INSERT para `sandbox_exec` e `sandbox_exec_fzvklzpomgnyikkfkzai` (LOGIN, BYPASSRLS): a
-- RLS não os alcança e não há trigger, então eles dão o financeiro a qualquer usuário. Medido por psql-ro em 2026-12-31;
-- provado no PG17 com login real dos papéis (db/test-fin-permissoes-sem-insert-sandbox.sh).
--
-- O que muda: SÓ o INSERT destes dois papéis nesta tabela. O SELECT deles fica; o ACL dos demais é comparado antes ×
-- depois na própria transação. anon e authenticated têm INSERT no ACL e quem os contém é a RLS (a PÓS confere a flag e as
-- políticas de escrita).
-- Escopo: só esta tabela; não contém o papel como um todo.
-- A PÓS procura atalho (função do dono, view gravável, regra, partição); não acha SQL dinâmico com o nome da tabela
-- montado, comentário no meio do comando, nem função que só chama outra que grava. Pode acusar à toa uma view que só LÊ
-- a tabela num filtro, ou uma função que só a cita em comentário: aborta, não abre.
-- Durabilidade: PUBLIC ou um GRANT de fora do repo reabrem → re-medir.
-- Reverter: GRANT INSERT ON public.fin_permissoes TO <papel>;
-- ============================================================
SET LOCAL lock_timeout = '5s';

DO $revoga$
DECLARE
  c_papeis constant text[] := ARRAY['sandbox_exec', 'sandbox_exec_fzvklzpomgnyikkfkzai'];
  c_acl    constant text := $q$
    SELECT coalesce(string_agg(x.linha, E'\n' ORDER BY x.linha), '') FROM (
      SELECT format('tabela|%s|%s|%s|%s', a.grantor, a.grantee, a.privilege_type, a.is_grantable) AS linha
        FROM pg_catalog.pg_class c, LATERAL aclexplode(coalesce(c.relacl, acldefault('r', c.relowner))) a
       WHERE c.oid = $1 AND NOT (a.grantee = ANY ($2))
      UNION ALL
      SELECT format('%s|%s|%s|%s|%s', t.attname, a.grantor, a.grantee, a.privilege_type, a.is_grantable)
        FROM pg_catalog.pg_attribute t, LATERAL aclexplode(t.attacl) a
       WHERE t.attrelid = $1 AND NOT (a.grantee = ANY ($2))) x $q$;
  v_papel  text;
  v_tab    regclass;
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
  v_tab := to_regclass('public.fin_permissoes');
  IF v_tab IS NULL THEN
    RAISE EXCEPTION 'PRE FALHOU [tabela]: public.fin_permissoes não existe';
  END IF;

  SELECT array_agg(oid) INTO v_oids FROM pg_catalog.pg_roles WHERE rolname = ANY (c_papeis);
  EXECUTE c_acl INTO v_antes USING v_tab, v_oids;

  FOREACH v_papel IN ARRAY c_papeis LOOP
    EXECUTE format('REVOKE INSERT ON TABLE public.fin_permissoes FROM %I', v_papel);
  END LOOP;

  EXECUTE c_acl INTO v_depois USING v_tab, v_oids;
  IF v_depois IS DISTINCT FROM v_antes THEN
    RAISE EXCEPTION 'POS FALHOU [acl]: mudou a permissão de quem não é sandbox_exec*';
  END IF;
END
$revoga$;

DO $pos$
DECLARE
  c_tab    constant regclass := 'public.fin_permissoes'::regclass;
  v_papel  text;
  v_sobra  text;
  v_vistos integer := 0;
BEGIN
  FOR v_papel IN SELECT rolname FROM pg_catalog.pg_roles WHERE rolname ~ '^sandbox_exec' LOOP
    v_vistos := v_vistos + 1;
    -- has_*_privilege não vê o que se alcança por SET ROLE sem herança: exige que o papel não seja membro de nada.
    SELECT string_agg(m.roleid::regrole::text, ', ') INTO v_sobra
      FROM pg_catalog.pg_auth_members m WHERE m.member = v_papel::regrole;
    IF v_sobra IS NOT NULL THEN
      RAISE EXCEPTION 'POS FALHOU [membro]: % é membro de %', v_papel, v_sobra;
    END IF;
    -- Privilégio EFETIVO: inclui PUBLIC, outro concedente e grant por coluna.
    IF has_any_column_privilege(v_papel, c_tab, 'INSERT') OR has_any_column_privilege(v_papel, c_tab, 'UPDATE')
       OR has_table_privilege(v_papel, c_tab, 'DELETE') OR has_table_privilege(v_papel, c_tab, 'TRUNCATE')
       OR has_table_privilege(v_papel, c_tab, 'TRIGGER') THEN
      RAISE EXCEPTION 'POS FALHOU [escreve]: % ainda escreve em fin_permissoes', v_papel;
    END IF;
    IF has_table_privilege(v_papel, c_tab, 'SELECT') IS NOT TRUE THEN
      RAISE EXCEPTION 'POS FALHOU [leitura]: % perdeu a leitura de fin_permissoes', v_papel;
    END IF;
    -- Atalho: função do dono que grave na tabela, em qualquer schema, caixa ou espaçamento. A de trigger entra mesmo sem
    -- EXECUTE: ela dispara por quem grava na OUTRA tabela, sem conferir EXECUTE.
    SELECT string_agg(p.oid::regprocedure::text, ', ') INTO v_sobra
      FROM pg_catalog.pg_proc p
     WHERE p.prosecdef AND p.prokind IN ('f', 'p')
       AND (p.prorettype = 'trigger'::regtype OR has_function_privilege(v_papel, p.oid, 'EXECUTE'))
       AND (CASE WHEN p.prosqlbody IS NULL THEN p.prosrc ELSE pg_get_functiondef(p.oid) END) ~*
           '\m(insert\s+into|update|delete\s+from|merge\s+into|truncate(\s+table)?)\s+(only\s+)?("?public"?\s*\.\s*)?"?fin_permissoes\M';
    IF v_sobra IS NOT NULL THEN
      RAISE EXCEPTION 'POS FALHOU [atalho]: % ainda grava em fin_permissoes por %', v_papel, v_sobra;
    END IF;
  END LOOP;
  -- O laço não roda vazio: a PRE, nesta mesma transação, exige os dois papéis.

  -- View gravável ou regra de outra tabela grava com o privilégio do DONO. Acusa mesmo sem grant ao papel: outra view por
  -- cima dela também gravaria.
  SELECT string_agg(DISTINCT w.ev_class::regclass::text, ', ') INTO v_sobra
    FROM pg_catalog.pg_depend d
    JOIN pg_catalog.pg_rewrite w ON d.classid = 'pg_catalog.pg_rewrite'::regclass AND w.oid = d.objid
   WHERE d.refclassid = 'pg_catalog.pg_class'::regclass AND d.refobjid = c_tab AND w.ev_class <> c_tab
     AND pg_relation_is_updatable(w.ev_class, true) <> 0;
  IF v_sobra IS NOT NULL THEN
    RAISE EXCEPTION 'POS FALHOU [view]: fin_permissoes é gravável por %', v_sobra;
  END IF;

  -- INSERT na tabela-mãe confere o privilégio da mãe, não o desta.
  IF EXISTS (SELECT 1 FROM pg_catalog.pg_inherits WHERE inhrelid = c_tab) THEN
    RAISE EXCEPTION 'POS FALHOU [particao]: fin_permissoes é partição ou filha de outra tabela';
  END IF;

  -- Lista exata de quem recebe INSERT (tabela ou coluna): papel de outro nome, ou PUBLIC, não passa despercebido.
  SELECT string_agg(DISTINCT coalesce(r.rolname, 'PUBLIC'), ', ') INTO v_sobra
    FROM (SELECT a.grantee, a.privilege_type FROM pg_catalog.pg_class c,
                 LATERAL aclexplode(coalesce(c.relacl, acldefault('r', c.relowner))) a WHERE c.oid = c_tab
          UNION ALL
          SELECT a.grantee, a.privilege_type FROM pg_catalog.pg_attribute t, LATERAL aclexplode(t.attacl) a
           WHERE t.attrelid = c_tab) g
    LEFT JOIN pg_catalog.pg_roles r ON r.oid = g.grantee
   WHERE g.privilege_type = 'INSERT'
     AND g.grantee <> (SELECT relowner FROM pg_catalog.pg_class WHERE oid = c_tab)
     AND coalesce(r.rolname, 'PUBLIC') NOT IN ('anon', 'authenticated', 'service_role');
  IF v_sobra IS NOT NULL THEN
    RAISE EXCEPTION 'POS FALHOU [alheio]: fin_permissoes também recebe INSERT de %', v_sobra;
  END IF;

  IF has_table_privilege('service_role', c_tab, 'INSERT') IS NOT TRUE
     OR has_table_privilege('authenticated', c_tab, 'SELECT') IS NOT TRUE THEN
    RAISE EXCEPTION 'POS FALHOU [app]: service_role sem INSERT ou authenticated sem SELECT em fin_permissoes';
  END IF;
  IF (SELECT relrowsecurity FROM pg_catalog.pg_class WHERE oid = c_tab) IS NOT TRUE THEN
    RAISE EXCEPTION 'POS FALHOU [rls]: fin_permissoes está sem RLS';
  END IF;
  -- Política de escrita: só a da service_role (medida em produção em 2026-12-31).
  SELECT string_agg(l.polname, ', ') INTO v_sobra
    FROM pg_catalog.pg_policy l
   WHERE l.polrelid = c_tab AND l.polpermissive AND l.polcmd IN ('a', 'w', '*')
     AND coalesce(pg_get_expr(l.polwithcheck, l.polrelid), pg_get_expr(l.polqual, l.polrelid), 'true')
         <> '(auth.role() = ''service_role''::text)';
  IF v_sobra IS NOT NULL THEN
    RAISE EXCEPTION 'POS FALHOU [politica]: fin_permissoes aceita escrita pela política %', v_sobra;
  END IF;
  RAISE NOTICE 'fin_permissoes: % papel(is) sandbox_exec* só leem; app preservado', v_vistos;
END
$pos$;
