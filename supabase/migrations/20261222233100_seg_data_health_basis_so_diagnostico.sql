-- ============================================================================
-- Scanner Lovable, lote 8 (2026-12-22): freshness_basis só no diagnóstico completo
-- ============================================================================
-- freshness_basis traz nome de tabela e de cron. Sai NULL para quem não passa em pode_ver_carteira_completa.
-- O resto do corpo é o de produção (20261222231500, PR #4771), que tem de estar aplicada antes: a PRE cobra.
-- Separada da 20261222233000 porque db/lib/data-health-vivo.sh aplica toda migration que recria esta função.
--
-- SEM envelope BEGIN/COMMIT: a transação é do `bun run db:aplicar`. Nada é dropado.
-- ============================================================================
SET LOCAL lock_timeout = '5s';

-- ─── TRAVA: segura o objeto antes de ler o corpo vivo ───
DO $trava$
BEGIN
  IF to_regprocedure('public.get_data_health()') IS NOT NULL THEN
    ALTER FUNCTION public.get_data_health() STABLE;
  END IF;
END
$trava$;

-- ─── PRE: o corpo vivo é o predecessor revisado (produção, 2026-12-22) ou já é este ───
DO $pre$
DECLARE
  v_vivo text := (SELECT md5(p.prosrc) FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure('public.get_data_health()'));
BEGIN
  IF v_vivo IS NULL OR v_vivo NOT IN ('22b0b93af5c087b313fff94ded4da88f', '3ff3203a52883e26d1e9af956efbd742') THEN
    RAISE EXCEPTION 'PRE FALHOU: get_data_health() vivo (md5 %) não é o predecessor revisado nem este', v_vivo;
  END IF;
END
$pre$;

CREATE OR REPLACE FUNCTION public.get_data_health()
 RETURNS TABLE(source text, domain text, status text, age_seconds bigint, expected_max_age_seconds bigint, freshness_basis text, message text, last_error text, probable_cause text, how_to_fix text, severity text)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE v_full boolean;
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'Acesso negado: não autenticado' USING ERRCODE = '42501';
  END IF;
  -- Saude de dados e do STAFF: todo consumidor do app ja e de staff (useDataHealth; o badge ainda filtra
  -- master/gestor). Sem este gate, qualquer sessao logada, cliente inclusive, lia via /rpc a message dos
  -- 31 checks, e a de vendas_empurradas_sem_gemeo traz conta e valor (achado Codex C1, 2026-10-05).
  IF NOT (public.has_role(auth.uid(), 'employee'::public.app_role)
          OR public.has_role(auth.uid(), 'master'::public.app_role)) THEN
    RAISE EXCEPTION 'Acesso negado: requer perfil staff' USING ERRCODE = '42501';
  END IF;
  v_full := COALESCE(public.pode_ver_carteira_completa(auth.uid()), false);
  RETURN QUERY
  SELECT c.source, c.domain, c.status,
    c.age_seconds, c.expected_max_age_seconds,
    CASE WHEN v_full THEN c.freshness_basis ELSE NULL END,
    -- Produto sem familia: a message ganha a lista do e-mail do watchdog, numa linha e sem o cabecalho nem o
    -- "veja no painel" (o painel e este). Lista NULL (nada a classificar) deixa a message intacta.
    CASE WHEN c.source = 'vendas_familia_ausente' AND c.status <> 'ok' THEN
      c.message || COALESCE(': ' || replace(regexp_replace(regexp_replace(
        public._vendas_familia_ausente_lista_email(10),
        '^[^\n]*\n', ''), '(\n… e mais [0-9]+ produto\(s\)).*$', '\1'), E'\n', ' '), '')
    ELSE c.message END,
    CASE WHEN v_full THEN c.last_error ELSE NULL END,
    CASE WHEN v_full THEN c.probable_cause ELSE NULL END,
    CASE WHEN v_full THEN c.how_to_fix ELSE NULL END,
    c.severity
  FROM public._data_health_compute() c;
END;
$function$;

-- ─── PÓS: aborta se não pegou ou se o ACL abriu ───
DO $post$
DECLARE
  v_vivo text := (SELECT md5(p.prosrc) FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure('public.get_data_health()'));
BEGIN
  IF v_vivo IS DISTINCT FROM '3ff3203a52883e26d1e9af956efbd742' THEN
    RAISE EXCEPTION 'POS FALHOU: get_data_health() ficou com md5 %', v_vivo;
  END IF;
  IF has_function_privilege('anon', 'public.get_data_health()', 'EXECUTE') THEN
    RAISE EXCEPTION 'POS FALHOU: anon executa get_data_health()';
  END IF;
END
$post$;
