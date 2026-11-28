-- DRE v1.20 (#4322 + #4325, item 6 das pendências de docs/historico/dre-mapa-proprio-nao-resultado.md):
-- recálculo DEPOIS da edge omie-financeiro v1.20 (sonda DEPLOY CONFIRMADO 2026-11-28, recibo #1587) e
-- do backfill do CMC (recibo #1589: oben 2026-09/10 e colacor 2026-01, com saldo).
-- Grava detalhamento.cmv_gerencial (contrato cmv-gerencial-v1) nos snapshots que JÁ existem.
-- Só 2026: o cmc_snapshot começa em 2026-01-15 (inventário psql-ro 2026-11-28); antes disso o
-- valor sairia NULL 'sem_snapshot_cmc' de qualquer jeito. colacor_sc não se aplica (não recalcula).
-- Ordem: passo 1 → 4, um de cada vez (na v1.13, 13 requisições simultâneas falharam fechado por carga).
-- Depois de cada um: net._http_response do request_id do NOTICE (status 200) e
-- detalhamento.cmv_gerencial.versao = 'cmv-gerencial-v1'; receita/cmv/lucro por compras inalterados.
-- PASSO 1: competencia 2026 da colacor.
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
    body := jsonb_build_object('action', 'calcular_dre', 'companies', jsonb_build_array('colacor'),
                               'ano', 2026, 'meses', jsonb_build_array(1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11), 'regime', 'competencia'),
    timeout_milliseconds := 300000) INTO r;
  IF r IS NULL THEN RAISE EXCEPTION 'RECALCULO_SEM_REQUEST_ID colacor 2026 competencia'; END IF;
  ids := ids || jsonb_build_object('colacor|2026|competencia', r);
  RAISE NOTICE 'RECALCULO_REQUEST_IDS=%', ids;
END
$recalculo$;
