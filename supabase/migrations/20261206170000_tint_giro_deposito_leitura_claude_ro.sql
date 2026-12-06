-- ============================================================================================================
-- Giro de corante, Fase 2, PR 6 (A1, #4516, recibo db:aplicar #1786): leitura de diagnóstico das views do giro.
--
-- A 20261205200000 fez as versões de 1 argumento de tint_corante_consumo_diario_em / tint_corante_giro_em delegarem
-- para as novas de 2 argumentos (p_empresa), e fechou as novas com REVOKE FROM PUBLIC, anon. As views
-- v_corante_consumo_diario e v_corante_giro (security_invoker=on) dão SELECT a claude_ro, mas a delegação passou a
-- exigir EXECUTE na função de 2 argumentos, e o claude_ro não tinha. Medido na prod logo depois do apply: as duas views
-- respondem "permission denied for function tint_corante_giro_em" sob psql-ro. O app (authenticated) e o
-- service_role seguem com EXECUTE, e o anon continua sem ele.
--
-- Conserto: EXECUTE para claude_ro nas três funções de 2 argumentos, condicionado ao papel existir (DR/harness não o
-- têm), como nas demais funções de leitura (ex.: 20261125230000). Não recria função; só ACL.
-- Aplicação: `bun run db:aplicar` (a transação é do executor).
-- ============================================================================================================

DO $pre$
BEGIN
  IF to_regprocedure('public.tint_corante_consumo_diario_em(text, timestamptz)') IS NULL
     OR to_regprocedure('public.tint_corante_giro_em(text, timestamptz)') IS NULL
     OR to_regprocedure('public.tint_corante_cobertura_deposito_em(text, timestamptz)') IS NULL THEN
    RAISE EXCEPTION 'PRE FALHOU: funções por depósito ausentes — aplique 20261205200000 antes';
  END IF;
END
$pre$;

DO $ro$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'claude_ro') THEN
    GRANT EXECUTE ON FUNCTION public.tint_corante_consumo_diario_em(text, timestamptz) TO claude_ro;
    GRANT EXECUTE ON FUNCTION public.tint_corante_giro_em(text, timestamptz) TO claude_ro;
    GRANT EXECUTE ON FUNCTION public.tint_corante_cobertura_deposito_em(text, timestamptz) TO claude_ro;
  END IF;
END
$ro$;

DO $pos$
DECLARE
  v_p text;
BEGIN
  FOREACH v_p IN ARRAY ARRAY['tint_corante_consumo_diario_em(text, timestamptz)',
                             'tint_corante_giro_em(text, timestamptz)',
                             'tint_corante_cobertura_deposito_em(text, timestamptz)'] LOOP
    IF has_function_privilege('anon', 'public.' || v_p, 'EXECUTE')
       OR NOT has_function_privilege('authenticated', 'public.' || v_p, 'EXECUTE')
       OR NOT has_function_privilege('service_role', 'public.' || v_p, 'EXECUTE') THEN
      RAISE EXCEPTION 'POS FALHOU: ACL de % mudou além do claude_ro', v_p;
    END IF;
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'claude_ro')
       AND NOT has_function_privilege('claude_ro', 'public.' || v_p, 'EXECUTE') THEN
      RAISE EXCEPTION 'POS FALHOU: claude_ro sem EXECUTE em %', v_p;
    END IF;
  END LOOP;
END
$pos$;
