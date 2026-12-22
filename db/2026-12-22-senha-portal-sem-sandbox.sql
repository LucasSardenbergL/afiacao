-- ============================================================
-- Senha do portal Sayerlack: sandbox_exec* sem acesso às funções do cofre nem ao pedido de rotação
-- Idempotente; a transação é do executor (`bun run db:aplicar`).
--
-- Por quê: as migrations 20261120130000/160000 deixaram o EXECUTE só para quem usa cada função, mas o
-- default ACL de `public` também concede EXECUTE em função nova a `sandbox_exec_fzvklzpomgnyikkfkzai` e
-- SELECT+INSERT em tabela nova aos dois sandbox_exec*. Fechar só os helpers `_sayerlack_vault_*` não basta: as
-- funções `sayerlack_senha_portal_*` são SECURITY DEFINER e os chamam como dono. E uma linha 'solicitada' em
-- `sayerlack_senha_rotacao` é, para a edge, um pedido real de troca de senha.
-- Medido em prod por psql-ro em 2026-12-22; provado em db/test-senha-portal-sem-sandbox.sh.
--
-- O que muda: EXECUTE nas funções da família e INSERT nas duas tabelas, SÓ para sandbox_exec*. A leitura das
-- tabelas (sem senha) fica. service_role (edges) e authenticated (botão do master) não mudam.
-- O que NÃO fecha: default ACL e as demais funções e tabelas de `public`. A PÓS acha atalho que cite a família ou
-- o nome do segredo; não acha função que leia o vault por nome montado.
-- Durabilidade: função NOVA da família e DROP+CREATE nascem abertas ao papel com ref (default ACL); um GRANT de
-- fora do repo também reabre → re-medir.
-- Reverter: GRANT EXECUTE ON FUNCTION <assinatura> TO sandbox_exec_fzvklzpomgnyikkfkzai;
--           GRANT INSERT ON public.sayerlack_senha_rotacao, public.sayerlack_senha_portal_leituras TO <papel>;
-- ============================================================
SET LOCAL lock_timeout = '5s';

DO $pre$
DECLARE v_falta text;
BEGIN
  SELECT string_agg(f, ', ') INTO v_falta
    FROM unnest(ARRAY[
      'public._sayerlack_vault_ler(text)',
      'public._sayerlack_vault_gravar(text,text,text)',
      'public.sayerlack_senha_portal_credencial()',
      'public.sayerlack_senha_portal_solicitar(text)',
      'public.sayerlack_senha_portal_assumir()',
      'public.sayerlack_senha_portal_etapa(uuid,text,jsonb)',
      'public.sayerlack_senha_portal_gravar_candidata(uuid,text)',
      'public.sayerlack_senha_portal_promover(uuid)',
      'public.sayerlack_senha_portal_falhar(uuid,text,boolean)',
      'public.sayerlack_senha_portal_marcar_ambigua(uuid,text,jsonb)',
      'public.sayerlack_senha_portal_adotar(text,text)',
      'public.sayerlack_senha_portal_email_pendente()',
      'public.sayerlack_senha_portal_email_enviado(uuid)',
      'public.sayerlack_senha_portal_copiar()']) AS f
   WHERE to_regprocedure(f) IS NULL;
  IF v_falta IS NOT NULL THEN
    RAISE EXCEPTION 'PRE FALHOU [funcao]: não existe %', v_falta;
  END IF;
  IF to_regclass('public.sayerlack_senha_rotacao') IS NULL
     OR to_regclass('public.sayerlack_senha_portal_leituras') IS NULL THEN
    RAISE EXCEPTION 'PRE FALHOU [tabela]: falta tabela da rotação';
  END IF;
END
$pre$;

DO $revoga$
DECLARE
  v_papel text;
  v_func regprocedure;
BEGIN
  FOREACH v_papel IN ARRAY ARRAY['sandbox_exec', 'sandbox_exec_fzvklzpomgnyikkfkzai'] LOOP
    IF EXISTS (SELECT 1 FROM pg_catalog.pg_roles WHERE rolname = v_papel) THEN
      FOR v_func IN
        SELECT p.oid::regprocedure FROM pg_catalog.pg_proc p
         WHERE p.pronamespace = 'public'::regnamespace
           AND p.proname ~ '^(_sayerlack_vault|sayerlack_senha_portal)_'
      LOOP
        EXECUTE format('REVOKE EXECUTE ON FUNCTION %s FROM %I', v_func, v_papel);
      END LOOP;
      EXECUTE format('REVOKE INSERT ON public.sayerlack_senha_rotacao FROM %I', v_papel);
      EXECUTE format('REVOKE INSERT ON public.sayerlack_senha_portal_leituras FROM %I', v_papel);
    END IF;
  END LOOP;
END
$revoga$;

-- Privilégio EFETIVO (inclui PUBLIC e herança), por qualquer papel sandbox_exec*.
DO $pos$
DECLARE
  v_papel text;
  v_tab text;
  v_func text;
  v_vistos integer := 0;
BEGIN
  FOR v_papel IN SELECT rolname FROM pg_catalog.pg_roles WHERE rolname ~ '^sandbox_exec' LOOP
    v_vistos := v_vistos + 1;
    -- Pelo nome OU pelo corpo: função de outro nome que chame a família ou leia este segredo também abre.
    SELECT string_agg(p.oid::regprocedure::text, ', ') INTO v_func
      FROM pg_catalog.pg_proc p
     WHERE (p.proname ~ '^(_sayerlack_vault|sayerlack_senha_portal)_' OR p.prosrc ~ '_sayerlack_vault_|sayerlack_senha_portal_|sayerlack_portal_pass')
       AND has_function_privilege(v_papel, p.oid, 'EXECUTE');
    IF v_func IS NOT NULL THEN
      RAISE EXCEPTION 'POS FALHOU [executa]: % ainda executa %', v_papel, v_func;
    END IF;
    IF has_schema_privilege(v_papel, 'vault', 'USAGE') THEN
      RAISE EXCEPTION 'POS FALHOU [direto]: % tem USAGE no schema vault', v_papel;
    END IF;
    FOREACH v_tab IN ARRAY ARRAY['public.sayerlack_senha_rotacao', 'public.sayerlack_senha_portal_leituras'] LOOP
      IF has_any_column_privilege(v_papel, v_tab, 'INSERT')
         OR has_any_column_privilege(v_papel, v_tab, 'UPDATE')
         OR has_table_privilege(v_papel, v_tab, 'DELETE')
         OR has_table_privilege(v_papel, v_tab, 'TRUNCATE') THEN
        RAISE EXCEPTION 'POS FALHOU [escreve]: % ainda escreve em %', v_papel, v_tab;
      END IF;
    END LOOP;
  END LOOP;
  -- Laço vazio não é aprovação: sem papel nenhum, nada foi verificado.
  IF v_vistos = 0 THEN
    RAISE EXCEPTION 'POS FALHOU [vazio]: nenhum papel sandbox_exec* encontrado — nada foi verificado';
  END IF;
  -- As edges usam as sayerlack_senha_portal_*, menos copiar, que é o botão do master.
  SELECT string_agg(p.oid::regprocedure::text, ', ') INTO v_func
    FROM pg_catalog.pg_proc p
   WHERE p.pronamespace = 'public'::regnamespace
     AND p.proname ~ '^sayerlack_senha_portal_'
     AND NOT has_function_privilege(
       CASE WHEN p.proname = 'sayerlack_senha_portal_copiar' THEN 'authenticated' ELSE 'service_role' END, p.oid, 'EXECUTE');
  IF v_func IS NOT NULL THEN
    RAISE EXCEPTION 'POS FALHOU [app]: o app perdeu o EXECUTE de %', v_func;
  END IF;
  RAISE NOTICE 'senha do portal: % papel(is) sandbox_exec* sem EXECUTE na família, sem escrita na rotação, sem USAGE no vault; app preservado', v_vistos;
END
$pos$;
