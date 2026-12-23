-- ============================================================
-- Default ACL de `public`: objeto NOVO do postgres deixa de nascer com INSERT e EXECUTE para sandbox_exec*
-- Autorização. Idempotente; a transação é do executor (`bun run db:aplicar`).
--
-- Por quê: medido por psql-ro em 2026-12-22, o default ACL do postgres em `public` dá SELECT+INSERT em toda tabela e
-- view nova a `sandbox_exec` e `sandbox_exec_fzvklzpomgnyikkfkzai` (LOGIN, BYPASSRLS), e EXECUTE em toda função nova
-- ao segundo. Por isso cada fecho pontual reabria no objeto seguinte, ou num DROP+CREATE.
--
-- O que muda: SÓ o que nasce daqui em diante, SÓ criado pelo postgres, SÓ em `public`. O SELECT e as sequências ficam.
-- Nenhum objeto existente muda. As demais linhas de pg_default_acl são comparadas antes × depois na própria transação.
-- O que NÃO fecha, de propósito:
--   · EXECUTE via PUBLIC. O PostgreSQL dá EXECUTE a PUBLIC em toda função nova, e o default por schema só SOMA ao
--     global: não consegue tirar. Função nova só nasce fechada para estes papéis se a migration dela fizer
--     `REVOKE EXECUTE ... FROM PUBLIC` (o ritual de database.md §4). Antes desta, nem isso bastava;
--   · os defaults de auth, storage e extensions, com concessões parecidas;
--   · um GRANT posterior, de fora do repo.
-- Reverter (os dois comandos):
--   ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT INSERT ON TABLES
--     TO sandbox_exec, sandbox_exec_fzvklzpomgnyikkfkzai;
--   ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT EXECUTE ON FUNCTIONS
--     TO sandbox_exec_fzvklzpomgnyikkfkzai;
-- ============================================================
SET LOCAL lock_timeout = '5s';

DO $revoga$
DECLARE
  -- Todo o pg_default_acl, menos as concessões que esta migration tira.
  c_resto constant text := $q$
    SELECT coalesce(string_agg(x.linha, E'\n' ORDER BY x.linha), '') FROM (
      SELECT format('%s|%s|%s|%s|%s|%s|%s', d.defaclrole, d.defaclnamespace, d.defaclobjtype,
                    a.grantor, a.grantee, a.privilege_type, a.is_grantable) AS linha
        FROM pg_catalog.pg_default_acl d, LATERAL aclexplode(d.defaclacl) a
       WHERE NOT (d.defaclrole = 'postgres'::regrole AND d.defaclnamespace = 'public'::regnamespace
                  AND a.grantee IN ('sandbox_exec'::regrole, 'sandbox_exec_fzvklzpomgnyikkfkzai'::regrole)
                  AND (d.defaclobjtype, a.privilege_type) IN (('r', 'INSERT'), ('f', 'EXECUTE')))) x $q$;
  v_antes  text;
  v_depois text;
  v_falta  text;
BEGIN
  SELECT string_agg(p.papel, ', ') INTO v_falta
    FROM unnest(ARRAY['sandbox_exec', 'sandbox_exec_fzvklzpomgnyikkfkzai',
                      'anon', 'authenticated', 'service_role', 'claude_ro']) AS p(papel)
   WHERE NOT EXISTS (SELECT 1 FROM pg_catalog.pg_roles r WHERE r.rolname = p.papel);
  IF v_falta IS NOT NULL THEN
    RAISE EXCEPTION 'PRE FALHOU [papel]: não existe: % — releia os papéis em produção', v_falta;
  END IF;

  -- Sem as concessões do app no ponto de partida, "não mudou" seria verdade por vazio.
  SELECT string_agg(format('%s em %s para %s', e.priv, e.tipo, e.papel), ', ') INTO v_falta
    FROM (VALUES ('r', 'INSERT', 'anon'), ('r', 'INSERT', 'authenticated'), ('r', 'INSERT', 'service_role'),
                 ('r', 'SELECT', 'claude_ro'), ('r', 'SELECT', 'sandbox_exec'),
                 ('r', 'SELECT', 'sandbox_exec_fzvklzpomgnyikkfkzai'),
                 ('f', 'EXECUTE', 'anon'), ('f', 'EXECUTE', 'authenticated'), ('f', 'EXECUTE', 'service_role'))
         AS e(tipo, priv, papel)
   WHERE NOT EXISTS (
     SELECT 1 FROM pg_catalog.pg_default_acl d, LATERAL aclexplode(d.defaclacl) a
      WHERE d.defaclrole = 'postgres'::regrole AND d.defaclnamespace = 'public'::regnamespace
        AND d.defaclobjtype = e.tipo::"char" AND a.privilege_type = e.priv AND a.grantee = e.papel::regrole);
  IF v_falta IS NOT NULL THEN
    RAISE EXCEPTION 'PRE FALHOU [deriva]: o default ACL difere do medido, falta: %', v_falta;
  END IF;

  EXECUTE c_resto INTO v_antes;

  ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public
    REVOKE INSERT ON TABLES FROM sandbox_exec, sandbox_exec_fzvklzpomgnyikkfkzai;
  ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public
    REVOKE EXECUTE ON FUNCTIONS FROM sandbox_exec, sandbox_exec_fzvklzpomgnyikkfkzai;

  EXECUTE c_resto INTO v_depois;
  IF v_depois IS DISTINCT FROM v_antes THEN
    RAISE EXCEPTION 'POS FALHOU [resto]: mudou default ACL fora do INSERT/EXECUTE de sandbox_exec*';
  END IF;
END
$revoga$;

-- O que nasce para qualquer sandbox_exec*, somando o default global (namespace 0), os papéis de que ele é membro
-- (herdados ou por SET ROLE) e, em tabela, o PUBLIC. Em função o PUBLIC fica fora: é o limite declarado no cabeçalho.
DO $pos$
DECLARE
  v_sobra text;
BEGIN
  SELECT string_agg(DISTINCT format('%s: %s em %s', s.rolname, a.privilege_type, d.defaclobjtype), ', ') INTO v_sobra
    FROM pg_catalog.pg_roles s, pg_catalog.pg_default_acl d, LATERAL aclexplode(d.defaclacl) a
   WHERE s.rolname ~ '^sandbox_exec'
     AND d.defaclrole = 'postgres'::regrole AND d.defaclnamespace IN (0, 'public'::regnamespace)
     AND ((d.defaclobjtype = 'r' AND a.privilege_type <> 'SELECT'
           AND (a.grantee = 0 OR pg_has_role(s.oid, a.grantee, 'MEMBER')))
       OR (d.defaclobjtype = 'f' AND a.grantee <> 0 AND pg_has_role(s.oid, a.grantee, 'MEMBER')));
  IF v_sobra IS NOT NULL THEN
    RAISE EXCEPTION 'POS FALHOU [aberto]: objeto novo ainda nasce com %', v_sobra;
  END IF;
  RAISE NOTICE 'default ACL de public: sandbox_exec* só recebe SELECT em tabela nova; demais defaults iguais';
END
$pos$;
