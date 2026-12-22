-- ============================================================
-- Recebimento Fase 1 · antes de ligar a escrita no Omie — sandbox_exec* deixa de forjar conferência e NF
-- Money-path (estoque/fiscal). Idempotente; a transação é do executor (`bun run db:aplicar`).
--
-- Por quê: as tabelas e funções do recebimento herdaram do default ACL de `public` o INSERT e o EXECUTE para
-- `sandbox_exec` e `sandbox_exec_fzvklzpomgnyikkfkzai` (LOGIN, BYPASSRLS). Medido por psql-ro em 2026-12-22 e
-- provado no PG17 com login real dos papéis (db/test-recebimento-sem-escrita-sandbox.sh):
--   · INSERT cria NF já `conferido` (a guarda da NF só olha authenticated/anon/service_role), item em NF alheia,
--     evento de contagem que materializa a quantidade em NF real, anulação, lote, regra de conversão e vínculo;
--   · EXECUTE nas SECURITY DEFINER conta e finaliza NF real em nome de um staff (o papel escolhe o `sub` do JWT da
--     própria sessão) e toma o lock da efetivação.
--
-- O que muda: SÓ o INSERT destes dois papéis nas 7 tabelas e o EXECUTE deles nas 5 funções abaixo. O SELECT fica;
-- service_role, authenticated, anon e claude_ro não mudam (comparados antes × depois na própria transação).
-- O que NÃO fecha, de propósito:
--   · funções de trigger (não são chamáveis) e leitoras `recebimento_pode_*`/`raio_x_inequivoco` (não gravam);
--   · tabelas que não decidem a efetivação: cte_associados, nfe_importacao_falhas, nfe_recebimento_manual_trilha,
--     recebimento_associacao_sombra, warehouses;
--   · o default ACL: objeto novo, ou função recriada por DROP+CREATE, nasce aberto de novo → re-medir.
-- Reverter: GRANT INSERT ON public.<tabela> TO <papel>; GRANT EXECUTE ON FUNCTION public.<função> TO <papel>;
-- ============================================================
SET LOCAL lock_timeout = '5s';

DO $revoga$
DECLARE
  c_papeis  constant text[] := ARRAY['sandbox_exec', 'sandbox_exec_fzvklzpomgnyikkfkzai'];
  c_tabelas constant text[] := ARRAY[
    'public.nfe_recebimentos', 'public.nfe_recebimento_itens', 'public.nfe_lotes_escaneados',
    'public.nfe_conferencia_eventos', 'public.nfe_conferencia_eventos_anulados',
    'public.produto_conversao_fornecedor', 'public.recebimento_staff_armazens'];
  c_funcoes constant text[] := ARRAY[
    'public.registrar_contagem(uuid,uuid,uuid,integer,integer,integer,text,date,date,text,timestamptz,integer,integer,integer)',
    'public.anular_evento_pendente(uuid,uuid,uuid)',
    'public.finalizar_conferencia(uuid,text)',
    'public.claim_nfe_efetivacao_lock(uuid,timestamptz,timestamptz)',
    'public.registrar_intencao_efetivacao_nfe(uuid,timestamptz,integer,text,jsonb,uuid,uuid,text)'];
  c_acl constant text := $q$
    SELECT coalesce(string_agg(x.linha, E'\n' ORDER BY x.linha), '') FROM (
      SELECT format('%s|%s|%s|%s', c.oid::regclass, a.grantee, a.privilege_type, a.is_grantable) AS linha
        FROM pg_catalog.pg_class c, LATERAL aclexplode(coalesce(c.relacl, acldefault('r', c.relowner))) a
       WHERE c.oid = ANY ($1::regclass[]) AND NOT (a.grantee = ANY ($3))
      UNION ALL
      SELECT format('%s|%s|%s|%s', p.oid::regprocedure, a.grantee, a.privilege_type, a.is_grantable)
        FROM pg_catalog.pg_proc p, LATERAL aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a
       WHERE p.oid = ANY ($2::regprocedure[]) AND NOT (a.grantee = ANY ($3))) x $q$;
  v_oids   oid[];
  v_antes  text;
  v_depois text;
  v_obj    text;
  v_papel  text;
BEGIN
  FOREACH v_papel IN ARRAY c_papeis LOOP
    IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_roles WHERE rolname = v_papel) THEN
      RAISE EXCEPTION 'PRE FALHOU [papel]: % não existe — releia os papéis em produção', v_papel;
    END IF;
  END LOOP;
  FOREACH v_obj IN ARRAY c_tabelas LOOP
    IF to_regclass(v_obj) IS NULL THEN
      RAISE EXCEPTION 'PRE FALHOU [tabela]: % não existe', v_obj;
    END IF;
  END LOOP;
  FOREACH v_obj IN ARRAY c_funcoes LOOP
    IF to_regprocedure(v_obj) IS NULL THEN
      RAISE EXCEPTION 'PRE FALHOU [funcao]: % não existe', v_obj;
    END IF;
  END LOOP;

  SELECT coalesce(array_agg(oid), '{}') INTO v_oids FROM pg_catalog.pg_roles WHERE rolname = ANY (c_papeis);
  EXECUTE c_acl INTO v_antes USING c_tabelas, c_funcoes, v_oids;

  FOREACH v_papel IN ARRAY c_papeis LOOP
    FOREACH v_obj IN ARRAY c_tabelas LOOP
      EXECUTE format('REVOKE INSERT ON TABLE %s FROM %I', v_obj::regclass, v_papel);
    END LOOP;
    FOREACH v_obj IN ARRAY c_funcoes LOOP
      EXECUTE format('REVOKE EXECUTE ON FUNCTION %s FROM %I', v_obj::regprocedure, v_papel);
    END LOOP;
  END LOOP;

  EXECUTE c_acl INTO v_depois USING c_tabelas, c_funcoes, v_oids;
  IF v_depois IS DISTINCT FROM v_antes THEN
    RAISE EXCEPTION 'POS FALHOU [app]: mudou a permissão de quem não é sandbox_exec*';
  END IF;
END
$revoga$;

-- Privilégio EFETIVO (inclui PUBLIC, herança e grant por coluna), por qualquer papel sandbox_exec*.
DO $pos$
DECLARE
  v_papel  text;
  v_obj    text;
  v_vistos integer := 0;
BEGIN
  FOR v_papel IN SELECT rolname FROM pg_catalog.pg_roles WHERE rolname ~ '^sandbox_exec' LOOP
    v_vistos := v_vistos + 1;
    FOREACH v_obj IN ARRAY ARRAY[
      'public.nfe_recebimentos', 'public.nfe_recebimento_itens', 'public.nfe_lotes_escaneados',
      'public.nfe_conferencia_eventos', 'public.nfe_conferencia_eventos_anulados',
      'public.produto_conversao_fornecedor', 'public.recebimento_staff_armazens'] LOOP
      IF has_any_column_privilege(v_papel, v_obj, 'INSERT') OR has_any_column_privilege(v_papel, v_obj, 'UPDATE')
         OR has_table_privilege(v_papel, v_obj, 'DELETE') OR has_table_privilege(v_papel, v_obj, 'TRUNCATE')
         OR has_table_privilege(v_papel, v_obj, 'TRIGGER') THEN
        RAISE EXCEPTION 'POS FALHOU [escreve]: % ainda escreve em %', v_papel, v_obj;
      END IF;
      IF has_table_privilege(v_papel, v_obj, 'SELECT') IS NOT TRUE THEN
        RAISE EXCEPTION 'POS FALHOU [leitura]: % perdeu a leitura de %', v_papel, v_obj;
      END IF;
    END LOOP;
    -- Já fechadas por outras entregas (ledger e decisão da efetivação): aqui só se confere que seguem fechadas.
    FOREACH v_obj IN ARRAY ARRAY[
      'public.nfe_efetivacao_tentativas', 'public.nfe_divergencia_aceita', 'public.nfe_concluir_decisao',
      'public.nfe_confirmacao', 'public.nfe_confirmacao_job'] LOOP
      IF has_any_column_privilege(v_papel, v_obj, 'INSERT') OR has_any_column_privilege(v_papel, v_obj, 'UPDATE')
         OR has_table_privilege(v_papel, v_obj, 'DELETE') OR has_table_privilege(v_papel, v_obj, 'TRUNCATE') THEN
        RAISE EXCEPTION 'POS FALHOU [decisao]: % escreve em %', v_papel, v_obj;
      END IF;
    END LOOP;
    -- Por DESCOBERTA, não pela lista: qualquer SECURITY DEFINER chamável cujo corpo grave nestas tabelas (sobrecarga
    -- ou função nova que a lista não conhece). Trigger não é chamável. Escapam daqui: SQL dinâmico, corpo BEGIN
    -- ATOMIC e função que só CHAMA uma escritora (zero casos em prod em 2026-12-22, pelo grafo de chamadas).
    SELECT string_agg(p.oid::regprocedure::text, ', ') INTO v_obj
      FROM pg_catalog.pg_proc p
     WHERE p.pronamespace = 'public'::regnamespace AND p.prosecdef AND p.prokind IN ('f', 'p')
       AND p.prorettype IS DISTINCT FROM 'trigger'::regtype
       AND has_function_privilege(v_papel, p.oid, 'EXECUTE')
       AND (p.proname IN ('registrar_contagem', 'anular_evento_pendente', 'finalizar_conferencia',
                          'claim_nfe_efetivacao_lock', 'registrar_intencao_efetivacao_nfe')
            OR p.prosrc ~* ('(insert\s+into|update|delete\s+from|merge\s+into)\s+(only\s+)?("?public"?\.)?"?'
                         || '(nfe_recebimentos|nfe_recebimento_itens|nfe_lotes_escaneados|nfe_conferencia_eventos'
                         || '|nfe_conferencia_eventos_anulados|nfe_efetivacao_tentativas|nfe_divergencia_aceita|nfe_concluir_decisao'
                         || '|nfe_confirmacao|nfe_confirmacao_job|produto_conversao_fornecedor'
                         || '|recebimento_staff_armazens)\M'));
    IF v_obj IS NOT NULL THEN
      RAISE EXCEPTION 'POS FALHOU [executa]: % ainda executa %', v_papel, v_obj;
    END IF;
  END LOOP;
  RAISE NOTICE 'recebimento: % papel(is) sandbox_exec* só leem; app preservado', v_vistos;
END
$pos$;
