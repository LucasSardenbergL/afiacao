-- DRE v1.18 (#4314, item 1 / Onda B das pendências de docs/historico/dre-mapa-proprio-nao-resultado.md):
-- recálculo DEPOIS da edge v1.18 (sonda DEPLOY CONFIRMADO 2026-11-28) e do mapa do extrato
-- (db/2026-11-28-fin-dre-mapa-extrato-onda-b.sql, aplicado 2026-11-28, recibo #1571).
-- Dispara `omie-financeiro` action `calcular_dre` (a mesma chamada do cron `fin-dre-recalculo-diario`)
-- EXATAMENTE sobre os snapshots das 3 empresas que existem hoje (inventário psql-ro 2026-11-28, 139 snapshots).
-- Nenhum mês novo. colacor_sc ENTRA agora: o mapa dela mudou (4 pares). Ordem: passo 1 → 6, um de cada
-- vez (na v1.13, 13 requisições simultâneas falharam fechado por carga).
-- Depois de cada um: conferir net._http_response dos request_ids do NOTICE (status 200) e
-- detalhamento.extrato.versao = 'extrato-v1' nos snapshots recalculados.
-- PASSO 3: competência da colacor_sc (2024–2026).
DO $recalculo$
DECLARE
  r bigint;
  ids jsonb := '{}'::jsonb;
  segredo text := (SELECT decrypted_secret FROM vault.decrypted_secrets WHERE name = 'CRON_SECRET' LIMIT 1);
BEGIN
  IF segredo IS NULL THEN RAISE EXCEPTION 'RECALCULO_SEM_CRON_SECRET'; END IF;
  SELECT net.http_post(
    url := 'https://fzvklzpomgnyikkfkzai.supabase.co/functions/v1/omie-financeiro',
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-cron-secret', segredo),
    body := jsonb_build_object('action', 'calcular_dre', 'companies', jsonb_build_array('colacor_sc'),
                               'ano', 2024, 'meses', jsonb_build_array(1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12), 'regime', 'competencia'),
    timeout_milliseconds := 300000) INTO r;
  IF r IS NULL THEN RAISE EXCEPTION 'RECALCULO_SEM_REQUEST_ID colacor_sc 2024 competencia'; END IF;
  ids := ids || jsonb_build_object('colacor_sc|2024|competencia', r);
  SELECT net.http_post(
    url := 'https://fzvklzpomgnyikkfkzai.supabase.co/functions/v1/omie-financeiro',
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-cron-secret', segredo),
    body := jsonb_build_object('action', 'calcular_dre', 'companies', jsonb_build_array('colacor_sc'),
                               'ano', 2025, 'meses', jsonb_build_array(1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12), 'regime', 'competencia'),
    timeout_milliseconds := 300000) INTO r;
  IF r IS NULL THEN RAISE EXCEPTION 'RECALCULO_SEM_REQUEST_ID colacor_sc 2025 competencia'; END IF;
  ids := ids || jsonb_build_object('colacor_sc|2025|competencia', r);
  SELECT net.http_post(
    url := 'https://fzvklzpomgnyikkfkzai.supabase.co/functions/v1/omie-financeiro',
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-cron-secret', segredo),
    body := jsonb_build_object('action', 'calcular_dre', 'companies', jsonb_build_array('colacor_sc'),
                               'ano', 2026, 'meses', jsonb_build_array(1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11), 'regime', 'competencia'),
    timeout_milliseconds := 300000) INTO r;
  IF r IS NULL THEN RAISE EXCEPTION 'RECALCULO_SEM_REQUEST_ID colacor_sc 2026 competencia'; END IF;
  ids := ids || jsonb_build_object('colacor_sc|2026|competencia', r);
  RAISE NOTICE 'RECALCULO_REQUEST_IDS=%', ids;
END
$recalculo$;
