-- PEDIDO DE UM TÍTULO (oben 12186734174): o único formato em que `reler_titulos` firma `ausente_confirmada`.
-- Contexto e régua: db/2026-12-04-reler-titulos-baixas-ausentes-lote1.sql. Só leitura; escrita = enqueue do pg_net.
DO $releitura$
DECLARE
  r bigint;
  segredo text := (SELECT decrypted_secret FROM vault.decrypted_secrets WHERE name = 'CRON_SECRET' LIMIT 1);
BEGIN
  IF segredo IS NULL THEN RAISE EXCEPTION 'RELEITURA_SEM_CRON_SECRET'; END IF;
  SELECT net.http_post(
    url := 'https://fzvklzpomgnyikkfkzai.supabase.co/functions/v1/omie-financeiro',
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-cron-secret', segredo),
    body := jsonb_build_object('action', 'reler_titulos', 'company', 'oben', 'itens', jsonb_build_array(jsonb_build_object('titulo', '12186734174', 'chave', '-12190711547', 'grupo', 'CONTA_CORRENTE_REC'), jsonb_build_object('titulo', '12186734174', 'chave', '-12192186963', 'grupo', 'CONTA_CORRENTE_REC'))),
    timeout_milliseconds := 180000) INTO r;
  IF r IS NULL THEN RAISE EXCEPTION 'RELEITURA_SEM_REQUEST_ID'; END IF;
  RAISE NOTICE 'RELEITURA_REQUEST_IDS={"oben": %}', r;
END
$releitura$;
