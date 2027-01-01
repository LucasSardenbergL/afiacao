-- ============================================================
-- sandbox_exec*: sem INSERT em nenhuma tabela ou view de public
-- Idempotente; a transação é do executor (`bun run db:aplicar`).
--
-- Por quê: `sandbox_exec` e `sandbox_exec_fzvklzpomgnyikkfkzai` entram por LOGIN e têm BYPASSRLS, então a RLS não os contém.
-- O INSERT veio do default ACL antigo (fechado em 22/12 para objeto novo). Além da linha forjada, o INSERT dispara os
-- gatilhos da tabela, e os SECURITY DEFINER gravam em outras como o dono, sem conferir EXECUTE de quem inseriu.
-- Medido por psql-ro em 2026-12-31: 637 relações (527 tabelas, 108 views, 2 materializadas), 1.253 concessões, todas do
-- `postgres`; 120 gatilhos DEFINER em 68 dessas tabelas. Provado no PG17 com login real em db/test-public-sem-insert-sandbox.sh.
--
-- O que muda: SÓ o INSERT destes dois papéis em public, de tabela e de coluna, descoberto por catálogo. O SELECT deles fica.
-- O ACL dos demais, e o privilégio efetivo de anon, authenticated, service_role, claude_ro, claude_rw e postgres, é comparado
-- antes × depois na própria transação. PUBLIC não é tocado: a PÓS recusa se alguma relação depender dele.
--
-- Escopo: só o INSERT em tabelas e views de public.
-- Sessão antiga: o INSERT é conferido no início de cada comando, então um comando já em curso (COPY, INSERT demorado) seguiria
-- gravando. Por isso a PÓS recusa sessão viva dos dois papéis. Entre a PÓS e o COMMIT sobra um instante: repita por fora,
-- depois do apply, a busca de sessão e a de INSERT efetivo.
-- Durabilidade: objeto novo do postgres já nasce sem INSERT; um GRANT de fora do repo reabre → re-medir.
-- Reverter: GRANT INSERT ON public.<relação> TO <papel>, com a lista do relacl guardada antes do apply.
-- ============================================================

SET LOCAL lock_timeout = '5s';

DO $revoga$
DECLARE
  c_papeis constant text[] := ARRAY['sandbox_exec', 'sandbox_exec_fzvklzpomgnyikkfkzai'];
  c_app    constant text[] := ARRAY['anon', 'authenticated', 'service_role', 'claude_ro', 'claude_rw', 'postgres'];
  -- Tudo que NÃO é o INSERT dos alvos (o SELECT deles incluído), mais o privilégio efetivo dos papéis do app.
  c_acl constant text := $q$
    SELECT coalesce(string_agg(x.linha, E'\n' ORDER BY x.linha), '') FROM (
      SELECT format('%s|%s|%s|%s|%s', c.oid, a.grantor, a.grantee, a.privilege_type, a.is_grantable) AS linha
        FROM pg_catalog.pg_class c, LATERAL aclexplode(coalesce(c.relacl, acldefault('r', c.relowner))) a
       WHERE c.oid = ANY ($1) AND NOT (a.grantee = ANY ($2) AND a.privilege_type = 'INSERT')
      UNION ALL
      SELECT format('%s.%s|%s|%s|%s|%s', t.attrelid, t.attnum, a.grantor, a.grantee, a.privilege_type, a.is_grantable)
        FROM pg_catalog.pg_attribute t, LATERAL aclexplode(t.attacl) a
       WHERE t.attrelid = ANY ($1) AND NOT (a.grantee = ANY ($2) AND a.privilege_type = 'INSERT')
      UNION ALL
      SELECT format('efetivo|%s|%s|%s|%s', c.oid, r.rolname, v.priv, has_table_privilege(r.oid, c.oid, v.priv))
        FROM pg_catalog.pg_class c, pg_catalog.pg_roles r,
             unnest(ARRAY['SELECT', 'INSERT', 'UPDATE', 'DELETE', 'TRUNCATE']) AS v(priv)
       WHERE c.oid = ANY ($1) AND r.rolname = ANY ($3)) x $q$;
  v_ids    oid[];
  v_todas  oid[];
  v_alvo   oid[];
  v_antes  text;
  v_depois text;
  v_oid    oid;
  v_papel  text;
  v_obj    text;
BEGIN
  FOREACH v_papel IN ARRAY c_papeis || c_app LOOP
    IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_roles WHERE rolname = v_papel) THEN
      RAISE EXCEPTION 'PRE FALHOU [papel]: % não existe — releia os papéis em produção', v_papel;
    END IF;
  END LOOP;
  SELECT array_agg(oid) INTO v_ids FROM pg_catalog.pg_roles WHERE rolname = ANY (c_papeis);

  -- Quem é membro dos alvos escreve por herança e perderia o acesso junto. Superusuário não depende disso; o postgres,
  -- membro dos dois em produção, entra na comparação de privilégio efetivo.
  SELECT string_agg(DISTINCT r.rolname, ', ') INTO v_obj
    FROM pg_catalog.pg_roles r, unnest(v_ids) AS a(id)
   WHERE r.oid <> ALL (v_ids) AND NOT r.rolsuper AND r.rolname <> 'postgres' AND pg_has_role(r.oid, a.id, 'MEMBER');
  IF v_obj IS NOT NULL THEN
    RAISE EXCEPTION 'PRE FALHOU [dependente]: % é membro de sandbox_exec* e perderia o acesso junto', v_obj;
  END IF;

  SELECT array_agg(c.oid) INTO v_todas
    FROM pg_catalog.pg_class c
   WHERE c.relnamespace = 'public'::regnamespace AND c.relkind IN ('r', 'p', 'v', 'm', 'f');
  -- Duas conhecidas têm de estar na descoberta: sem elas o critério não está enxergando o que foi medido.
  IF v_todas IS NULL OR NOT coalesce(v_todas @> ARRAY[to_regclass('public.sales_orders')::oid,
                                    to_regclass('public.user_roles')::oid], false) THEN
    RAISE EXCEPTION 'PRE FALHOU [descoberta]: sales_orders e user_roles não aparecem em public';
  END IF;

  EXECUTE c_acl INTO v_antes USING v_todas, v_ids, c_app;

  SELECT coalesce(array_agg(c.oid ORDER BY c.oid), '{}') INTO v_alvo
    FROM pg_catalog.pg_class c
   WHERE c.oid = ANY (v_todas)
     AND (EXISTS (SELECT 1 FROM aclexplode(c.relacl) a WHERE a.grantee = ANY (v_ids) AND a.privilege_type = 'INSERT')
       OR EXISTS (SELECT 1 FROM pg_catalog.pg_attribute t, LATERAL aclexplode(t.attacl) a
                   WHERE t.attrelid = c.oid AND a.grantee = ANY (v_ids) AND a.privilege_type = 'INSERT'));
  -- No nível da tabela, o REVOKE leva junto o INSERT concedido por coluna.
  FOREACH v_oid IN ARRAY v_alvo LOOP
    EXECUTE format('REVOKE INSERT ON TABLE %s FROM %I, %I', v_oid::regclass, c_papeis[1], c_papeis[2]);
  END LOOP;

  -- PÓS: privilégio EFETIVO (PUBLIC, herança, outro concedente, coluna), relendo o catálogo inteiro. Vale para toda escrita,
  -- não só o INSERT: hoje não há outra, e se surgir é estado que ninguém mediu.
  FOREACH v_papel IN ARRAY c_papeis LOOP
    SELECT string_agg(c.oid::regclass::text, ', ') INTO v_obj
      FROM pg_catalog.pg_class c
     WHERE c.relnamespace = 'public'::regnamespace AND c.relkind IN ('r', 'p', 'v', 'm', 'f')
       AND (has_any_column_privilege(v_papel, c.oid, 'INSERT, UPDATE')
         OR has_table_privilege(v_papel, c.oid, 'DELETE, TRUNCATE, TRIGGER, MAINTAIN'));
    IF v_obj IS NOT NULL THEN
      RAISE EXCEPTION 'POS FALHOU [escreve]: % ainda escreve em %', v_papel, left(v_obj, 500);
    END IF;
    IF has_schema_privilege(v_papel, 'public', 'CREATE') THEN
      RAISE EXCEPTION 'POS FALHOU [cria]: % cria objeto em public', v_papel;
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
    RAISE EXCEPTION 'POS FALHOU [demais]: mudou algo além do INSERT de sandbox_exec*';
  END IF;
  SELECT string_agg(format('sessão %s de %s', a.pid, a.usename), ', ') INTO v_obj
    FROM pg_catalog.pg_stat_activity a WHERE a.usename = ANY (c_papeis);
  IF v_obj IS NOT NULL THEN
    RAISE EXCEPTION 'POS FALHOU [vivo]: % — nada foi aplicado; espere a sessão cair e rode de novo', v_obj;
  END IF;
  RAISE NOTICE 'OK: % relações de public fechadas para INSERT de sandbox_exec*', cardinality(v_alvo);
END
$revoga$;
