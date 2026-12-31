-- ============================================================
-- LOCAL ATÉ SER APLICADA: descreve um acesso aberto e o repositório é público. Commit só LOCAL (o executor exige); push depois do apply.
-- Tabelas que decidem acesso: sandbox_exec* deixa de INSERIR nelas, e de executar registrar_ban_desligamento (autorização)
-- Idempotente; a transação é do executor (`bun run db:aplicar`).
--
-- Por quê: `sandbox_exec` e `sandbox_exec_fzvklzpomgnyikkfkzai` (LOGIN, BYPASSRLS) herdaram do default ACL antigo o INSERT
-- em `public`; a RLS não os alcança. Medido por psql-ro em 2026-12-31; provado no PG17 com login real dos papéis
-- (db/test-acesso-sem-insert-sandbox.sh):
--   · fin_permissoes: `fin_user_can_access()` libera o financeiro a quem tem linha aqui, sem olhar o papel;
--   · commercial_roles: uma linha `super_admin` faz `private.is_super_admin()` responder sim, e ela gerencia papéis comerciais;
--   · profiles: is_employee=true em quem ainda não tem perfil nem papel faz o gatilho conceder `employee`. Já fechada em
--     produção em 2026-12-31, por outra migration do mesmo dia; aqui o REVOKE não muda nada e a PÓS confere;
--   · funcionario_desligamentos e registrar_ban_desligamento: não dão acesso; falsificam a auditoria do
--     desligamento, e uma linha forjada impede o usuário de editar o próprio perfil.
--
-- O que muda: SÓ o INSERT destes dois papéis nas 4 tabelas e o EXECUTE deles na função. O SELECT deles fica; o ACL dos
-- demais é comparado antes × depois na própria transação.
-- anon e authenticated têm INSERT no ACL de três delas e quem os contém é a RLS: a PÓS confere a flag nas 4 e, só em
-- fin_permissoes, também as políticas de escrita.
-- Escopo: só estes objetos; não contém o papel como um todo.
-- A PÓS procura atalho (função do dono, view gravável, regra, partição); não acha SQL dinâmico com o nome da tabela
-- montado, comentário no meio do comando, nem função que só chama outra que grava. Pode acusar à toa uma view que só LÊ
-- a tabela num filtro, ou uma função que só a cita em comentário: aborta, não abre.
-- Durabilidade: PUBLIC ou um GRANT de fora do repo reabrem → re-medir.
-- Reverter: GRANT INSERT ON public.<tabela> TO <papel>; (menos profiles, que não foi esta que fechou)
--   GRANT EXECUTE ON FUNCTION public.registrar_ban_desligamento(uuid,boolean,text) TO sandbox_exec_fzvklzpomgnyikkfkzai;
-- ============================================================
SET LOCAL lock_timeout = '5s';

DO $revoga$
DECLARE
  c_papeis  constant text[] := ARRAY['sandbox_exec', 'sandbox_exec_fzvklzpomgnyikkfkzai'];
  c_tabelas constant text[] := ARRAY['public.fin_permissoes', 'public.commercial_roles', 'public.profiles',
                                     'public.funcionario_desligamentos'];
  c_funcao  constant text := 'public.registrar_ban_desligamento(uuid,boolean,text)';
  c_acl     constant text := $q$
    SELECT coalesce(string_agg(x.linha, E'\n' ORDER BY x.linha), '') FROM (
      SELECT format('%s|%s|%s|%s|%s', c.oid::regclass, a.grantor, a.grantee, a.privilege_type, a.is_grantable) AS linha
        FROM pg_catalog.pg_class c, LATERAL aclexplode(coalesce(c.relacl, acldefault('r', c.relowner))) a
       WHERE c.oid = ANY ($1::regclass[]) AND NOT (a.grantee = ANY ($3))
      UNION ALL
      SELECT format('%s.%s|%s|%s|%s|%s', t.attrelid::regclass, t.attname, a.grantor, a.grantee, a.privilege_type, a.is_grantable)
        FROM pg_catalog.pg_attribute t, LATERAL aclexplode(t.attacl) a
       WHERE t.attrelid = ANY ($1::regclass[]) AND NOT (a.grantee = ANY ($3))
      UNION ALL
      SELECT format('%s|%s|%s|%s|%s', p.oid::regprocedure, a.grantor, a.grantee, a.privilege_type, a.is_grantable)
        FROM pg_catalog.pg_proc p, LATERAL aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a
       WHERE p.oid = $2::regprocedure AND NOT (a.grantee = ANY ($3))) x $q$;
  v_papel  text;
  v_tab    text;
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
  FOREACH v_tab IN ARRAY c_tabelas LOOP
    IF to_regclass(v_tab) IS NULL THEN
      RAISE EXCEPTION 'PRE FALHOU [tabela]: % não existe', v_tab;
    END IF;
  END LOOP;
  IF to_regprocedure(c_funcao) IS NULL THEN
    RAISE EXCEPTION 'PRE FALHOU [funcao]: % não existe', c_funcao;
  END IF;

  SELECT array_agg(oid) INTO v_oids FROM pg_catalog.pg_roles WHERE rolname = ANY (c_papeis);
  EXECUTE c_acl INTO v_antes USING c_tabelas, c_funcao, v_oids;

  FOREACH v_papel IN ARRAY c_papeis LOOP
    FOREACH v_tab IN ARRAY c_tabelas LOOP
      EXECUTE format('REVOKE INSERT ON TABLE %s FROM %I', v_tab::regclass, v_papel);
    END LOOP;
    EXECUTE format('REVOKE EXECUTE ON FUNCTION %s FROM %I', c_funcao::regprocedure, v_papel);
  END LOOP;

  EXECUTE c_acl INTO v_depois USING c_tabelas, c_funcao, v_oids;
  IF v_depois IS DISTINCT FROM v_antes THEN
    RAISE EXCEPTION 'POS FALHOU [acl]: mudou a permissão de quem não é sandbox_exec*';
  END IF;
END
$revoga$;

DO $pos$
DECLARE
  c_tabelas constant regclass[] := ARRAY['public.fin_permissoes', 'public.commercial_roles', 'public.profiles',
                                         'public.funcionario_desligamentos']::regclass[];
  c_audit   constant regclass := 'public.funcionario_desligamentos'::regclass;
  c_funcao  constant regprocedure := 'public.registrar_ban_desligamento(uuid,boolean,text)'::regprocedure;
  v_papel   text;
  v_tab     regclass;
  v_sobra   text;
  v_vistos  integer := 0;
BEGIN
  FOR v_papel IN SELECT rolname FROM pg_catalog.pg_roles WHERE rolname ~ '^sandbox_exec' LOOP
    v_vistos := v_vistos + 1;
    -- has_*_privilege não vê o que se alcança por SET ROLE sem herança: exige que o papel não seja membro de nada.
    SELECT string_agg(m.roleid::regrole::text, ', ') INTO v_sobra
      FROM pg_catalog.pg_auth_members m WHERE m.member = v_papel::regrole;
    IF v_sobra IS NOT NULL THEN
      RAISE EXCEPTION 'POS FALHOU [membro]: % é membro de %', v_papel, v_sobra;
    END IF;
    FOREACH v_tab IN ARRAY c_tabelas LOOP
      -- Privilégio EFETIVO: inclui PUBLIC, outro concedente e grant por coluna.
      IF has_any_column_privilege(v_papel, v_tab, 'INSERT') OR has_any_column_privilege(v_papel, v_tab, 'UPDATE')
         OR has_table_privilege(v_papel, v_tab, 'DELETE') OR has_table_privilege(v_papel, v_tab, 'TRUNCATE')
         OR has_table_privilege(v_papel, v_tab, 'TRIGGER') THEN
        RAISE EXCEPTION 'POS FALHOU [escreve]: % ainda escreve em %', v_papel, v_tab;
      END IF;
      IF has_table_privilege(v_papel, v_tab, 'SELECT') IS NOT TRUE THEN
        RAISE EXCEPTION 'POS FALHOU [leitura]: % perdeu a leitura de %', v_papel, v_tab;
      END IF;
    END LOOP;
    IF has_function_privilege(v_papel, c_funcao, 'EXECUTE') IS NOT FALSE THEN
      RAISE EXCEPTION 'POS FALHOU [executa]: % ainda executa registrar_ban_desligamento', v_papel;
    END IF;
    -- Atalho: função do dono que grave nas tabelas, em qualquer schema, caixa ou espaçamento. A de trigger entra mesmo
    -- sem EXECUTE: ela dispara por quem grava na OUTRA tabela, sem conferir EXECUTE.
    SELECT string_agg(p.oid::regprocedure::text, ', ') INTO v_sobra
      FROM pg_catalog.pg_proc p
     WHERE p.prosecdef AND p.prokind IN ('f', 'p')
       AND (p.prorettype = 'trigger'::regtype OR has_function_privilege(v_papel, p.oid, 'EXECUTE'))
       AND (CASE WHEN p.prosqlbody IS NULL THEN p.prosrc ELSE pg_get_functiondef(p.oid) END) ~*
           ('\m(insert\s+into|update|delete\s+from|merge\s+into|truncate(\s+table)?)\s+(only\s+)?("?public"?\s*\.\s*)?"?'
            || '(fin_permissoes|commercial_roles|profiles|funcionario_desligamentos)\M');
    IF v_sobra IS NOT NULL THEN
      RAISE EXCEPTION 'POS FALHOU [atalho]: % ainda grava por %', v_papel, v_sobra;
    END IF;
  END LOOP;
  -- O laço não roda vazio: a PRE, nesta mesma transação, exige os dois papéis.

  FOREACH v_tab IN ARRAY c_tabelas LOOP
    -- View gravável ou regra de outra tabela grava com o privilégio do DONO. Acusa mesmo sem grant ao papel: outra view
    -- por cima dela também gravaria. A exceção vale pela ESTRUTURA, não só pelo nome:
    -- a única relação do FROM é sales_orders, onde ela grava, e profiles só aparece no filtro.
    SELECT string_agg(DISTINCT w.ev_class::regclass::text, ', ') INTO v_sobra
      FROM pg_catalog.pg_depend d
      JOIN pg_catalog.pg_rewrite w ON d.classid = 'pg_catalog.pg_rewrite'::regclass AND w.oid = d.objid
     WHERE d.refclassid = 'pg_catalog.pg_class'::regclass AND d.refobjid = v_tab AND w.ev_class <> v_tab
       AND pg_relation_is_updatable(w.ev_class, true) <> 0
       AND NOT (v_tab = 'public.profiles'::regclass AND w.rulename = '_RETURN'
                AND w.ev_class IS NOT DISTINCT FROM to_regclass('public.v_pedido_snapshot_proprio')::oid
                AND pg_get_viewdef(w.ev_class) ~ '^\s*SELECT\s[^()]*\sFROM\s+(public\.)?sales_orders\s+so\s+WHERE\s');
    IF v_sobra IS NOT NULL THEN
      RAISE EXCEPTION 'POS FALHOU [view]: % é gravável por %', v_tab, v_sobra;
    END IF;

    -- INSERT na tabela-mãe confere o privilégio da mãe, não o desta.
    IF EXISTS (SELECT 1 FROM pg_catalog.pg_inherits WHERE inhrelid = v_tab) THEN
      RAISE EXCEPTION 'POS FALHOU [particao]: % é partição ou filha de outra tabela', v_tab;
    END IF;

    -- Lista exata de quem recebe INSERT (tabela ou coluna): papel de outro nome, ou PUBLIC, não passa despercebido.
    -- Na auditoria do desligamento ninguém insere direto: só a função do dono.
    SELECT string_agg(DISTINCT coalesce(r.rolname, 'PUBLIC'), ', ') INTO v_sobra
      FROM (SELECT a.grantee, a.privilege_type FROM pg_catalog.pg_class c,
                   LATERAL aclexplode(coalesce(c.relacl, acldefault('r', c.relowner))) a WHERE c.oid = v_tab
            UNION ALL
            SELECT a.grantee, a.privilege_type FROM pg_catalog.pg_attribute t, LATERAL aclexplode(t.attacl) a
             WHERE t.attrelid = v_tab) g
      LEFT JOIN pg_catalog.pg_roles r ON r.oid = g.grantee
     WHERE g.privilege_type = 'INSERT'
       AND g.grantee <> (SELECT relowner FROM pg_catalog.pg_class WHERE oid = v_tab)
       AND (v_tab = c_audit OR coalesce(r.rolname, 'PUBLIC') NOT IN ('anon', 'authenticated', 'service_role'));
    IF v_sobra IS NOT NULL THEN
      RAISE EXCEPTION 'POS FALHOU [alheio]: % também recebe INSERT de %', v_tab, v_sobra;
    END IF;

    -- authenticated lê profiles por COLUNA.
    IF (v_tab IS DISTINCT FROM c_audit AND has_table_privilege('service_role', v_tab, 'INSERT') IS NOT TRUE)
       OR has_any_column_privilege('authenticated', v_tab, 'SELECT') IS NOT TRUE THEN
      RAISE EXCEPTION 'POS FALHOU [app]: service_role sem INSERT ou authenticated sem SELECT em %', v_tab;
    END IF;
    IF (SELECT relrowsecurity FROM pg_catalog.pg_class WHERE oid = v_tab) IS NOT TRUE THEN
      RAISE EXCEPTION 'POS FALHOU [rls]: % está sem RLS', v_tab;
    END IF;
  END LOOP;

  -- Política de escrita em fin_permissoes: só a da service_role (medida em produção em 2026-12-31).
  SELECT string_agg(l.polname, ', ') INTO v_sobra
    FROM pg_catalog.pg_policy l
   WHERE l.polrelid = 'public.fin_permissoes'::regclass AND l.polpermissive AND l.polcmd IN ('a', 'w', '*')
     AND coalesce(pg_get_expr(l.polwithcheck, l.polrelid), pg_get_expr(l.polqual, l.polrelid), 'true')
         <> '(auth.role() = ''service_role''::text)';
  IF v_sobra IS NOT NULL THEN
    RAISE EXCEPTION 'POS FALHOU [politica]: fin_permissoes aceita escrita pela política %', v_sobra;
  END IF;

  -- Lista exata de quem executa a função: só a service_role (a edge registra o resultado do bloqueio do login).
  SELECT string_agg(coalesce(r.rolname, 'PUBLIC'), ', ') INTO v_sobra
    FROM pg_catalog.pg_proc p
    CROSS JOIN LATERAL aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a
    LEFT JOIN pg_catalog.pg_roles r ON r.oid = a.grantee
   WHERE p.oid = c_funcao AND a.grantee <> p.proowner AND coalesce(r.rolname, 'PUBLIC') <> 'service_role';
  IF v_sobra IS NOT NULL THEN
    RAISE EXCEPTION 'POS FALHOU [estranho]: registrar_ban_desligamento também é executável por %', v_sobra;
  END IF;
  IF has_function_privilege('service_role', c_funcao, 'EXECUTE') IS NOT TRUE THEN
    RAISE EXCEPTION 'POS FALHOU [edge]: service_role sem EXECUTE em registrar_ban_desligamento';
  END IF;
  RAISE NOTICE 'acesso: % papel(is) sandbox_exec* só leem as 4 tabelas; app preservado', v_vistos;
END
$pos$;
