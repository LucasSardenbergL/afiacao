-- ============================================================
-- Recebimento Fase 1 · correção antes do D — sandbox_exec* deixa de INSERIR no ledger da efetivação
-- Money-path (estoque/fiscal). Idempotente; a transação é do executor (`bun run db:aplicar`).
--
-- Por quê: `nfe_efetivacao_tentativas` herdou do default ACL de `public` o INSERT para `sandbox_exec` e
-- `sandbox_exec_fzvklzpomgnyikkfkzai` (LOGIN, BYPASSRLS). A guarda de INSERT só barra intenção, encerramento
-- e prova de não envio. Provado no PG17 com login real do papel (db/test-recebimento-ledger-sem-insert-sandbox.sh):
-- ele grava `reconciliado`, `omie_recebida_vista`, Concluir com sucesso, resultado de `alterar_recebimento` e
-- `consulta_resolvida` sobre uma pendência real, que some da leitura da edge (a trava contra a 2ª entrada).
--
-- O que muda: SÓ o INSERT destes dois papéis nesta tabela. O SELECT deles fica; `service_role` (a edge) e
-- `claude_ro` não mudam. Não muda o default ACL nem outras tabelas (fora de escopo).
-- Reverter: GRANT INSERT ON public.nfe_efetivacao_tentativas TO <papel>;
-- ============================================================
SET LOCAL lock_timeout = '5s';

DO $pre$
BEGIN
  IF to_regclass('public.nfe_efetivacao_tentativas') IS NULL THEN
    RAISE EXCEPTION 'PRE FALHOU: public.nfe_efetivacao_tentativas não existe';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_roles WHERE rolname = 'service_role') THEN
    RAISE EXCEPTION 'PRE FALHOU: papel service_role não existe';
  END IF;
END
$pre$;

DO $revoga$
DECLARE v_papel text;
BEGIN
  FOREACH v_papel IN ARRAY ARRAY['sandbox_exec', 'sandbox_exec_fzvklzpomgnyikkfkzai'] LOOP
    IF EXISTS (SELECT 1 FROM pg_catalog.pg_roles WHERE rolname = v_papel) THEN
      EXECUTE format('REVOKE INSERT ON public.nfe_efetivacao_tentativas FROM %I', v_papel);
    END IF;
  END LOOP;
END
$revoga$;

-- Privilégio EFETIVO (inclui PUBLIC, herança e grant por coluna), por qualquer papel sandbox_exec*.
DO $pos$
DECLARE v_papel text;
BEGIN
  FOR v_papel IN SELECT rolname FROM pg_catalog.pg_roles WHERE rolname ~ '^sandbox_exec' LOOP
    IF has_any_column_privilege(v_papel, 'public.nfe_efetivacao_tentativas', 'INSERT')
       OR has_any_column_privilege(v_papel, 'public.nfe_efetivacao_tentativas', 'UPDATE')
       OR has_table_privilege(v_papel, 'public.nfe_efetivacao_tentativas', 'DELETE')
       OR has_table_privilege(v_papel, 'public.nfe_efetivacao_tentativas', 'TRUNCATE') THEN
      RAISE EXCEPTION 'POS FALHOU: % ainda escreve no ledger da efetivação', v_papel;
    END IF;
    IF NOT has_table_privilege(v_papel, 'public.nfe_efetivacao_tentativas', 'SELECT') THEN
      RAISE EXCEPTION 'POS FALHOU: % perdeu a leitura do ledger', v_papel;
    END IF;
  END LOOP;
  IF NOT has_table_privilege('service_role', 'public.nfe_efetivacao_tentativas', 'INSERT')
     OR NOT has_table_privilege('service_role', 'public.nfe_efetivacao_tentativas', 'SELECT') THEN
    RAISE EXCEPTION 'POS FALHOU: service_role (a edge) perdeu acesso ao ledger';
  END IF;
  RAISE NOTICE 'ledger da efetivação: sandbox_exec* só lê; service_role segue gravando';
END
$pos$;
