-- Saúde de Dados: o aviso de produto ativo sem família passa a dizer QUAL é o produto.
--
-- A tela mostrava só a contagem ("1 produto(s) ativo(s) sem família (oben 0 · colacor 1)") e mandava o founder
-- procurar em omie_products. O e-mail do watchdog já traz a lista (_vendas_familia_ausente_lista_email); aqui a
-- MESMA lista entra na message que o app lê, então o predicado continua num lugar só.
--
-- Só get_data_health() muda (a RPC da tela). _data_health_compute() fica como está DE PROPÓSITO: a message dele é o
-- fingerprint do watchdog, e a lista ali reabriria o alerta a cada produto e sairia repetida no e-mail.
-- A lista vai na message (visível a todo staff), não em how_to_fix (só carteira completa): é nome e código de
-- catálogo. Mostra até 10; o que passar vira "… e mais N produto(s)".
--
-- Sem envelope: a transação é do `bun run db:aplicar`. Molde TRAVA -> PRE -> CREATE -> PÓS.
-- Prova PG17: db/test-data-health-familia-ausente.sh (asserts T*).

DO $trava$
BEGIN
  IF to_regprocedure('public.get_data_health()') IS NOT NULL THEN
    ALTER FUNCTION public.get_data_health() STABLE;
  END IF;
END
$trava$;

DO $pre$
DECLARE
  v_vivo text := (SELECT md5(p.prosrc) FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure('public.get_data_health()'));
BEGIN
  -- predecessor de PROD (20261005150000, psql-ro 2026-12-22) ou este arquivo.
  IF v_vivo IS NULL OR v_vivo NOT IN ('a5021353cbf46c48191e42040a7fe162', '22b0b93af5c087b313fff94ded4da88f') THEN
    RAISE EXCEPTION 'PRE FALHOU: get_data_health vivo (md5 %) nao e o predecessor revisado nem este', v_vivo;
  END IF;
  IF to_regprocedure('public._vendas_familia_ausente_lista_email(integer)') IS NULL THEN
    RAISE EXCEPTION 'PRE FALHOU: falta _vendas_familia_ausente_lista_email(integer)';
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
    c.age_seconds, c.expected_max_age_seconds, c.freshness_basis,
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

DO $post$
DECLARE r record;
BEGIN
  SELECT p.oid, md5(p.prosrc) AS vivo, p.provolatile, p.prosecdef, p.proconfig INTO r
    FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure('public.get_data_health()');
  IF r.vivo IS DISTINCT FROM '22b0b93af5c087b313fff94ded4da88f' THEN
    RAISE EXCEPTION 'POS FALHOU: get_data_health vivo (md5 %) nao e este', r.vivo;
  END IF;
  IF r.provolatile <> 's' OR NOT r.prosecdef OR r.proconfig IS DISTINCT FROM ARRAY['search_path=public, pg_temp'] THEN
    RAISE EXCEPTION 'POS FALHOU: get_data_health perdeu STABLE, SECURITY DEFINER ou o search_path';
  END IF;
  IF has_function_privilege('anon', r.oid, 'EXECUTE') OR has_function_privilege('public', r.oid, 'EXECUTE') THEN
    RAISE EXCEPTION 'POS FALHOU: get_data_health executavel por anon/PUBLIC';
  END IF;
  IF NOT has_function_privilege('authenticated', r.oid, 'EXECUTE') THEN
    RAISE EXCEPTION 'POS FALHOU: get_data_health perdeu o EXECUTE de authenticated';
  END IF;
END
$post$;
