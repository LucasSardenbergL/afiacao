-- Releitura dos saldos do Omie (ago/set/out 2026) para a conferência de saldo, DEPOIS do escoamento das
-- ausências (db/2026-12-02-fin-movimentos-ausentes-escoar.sql). A leitura de 2026-11-29 00:42Z é um retrato:
-- desde então entraram no Omie baixas com data RETROATIVA (oben Itaú BAXR R$ 377,00 em 28/09; colacor Itaú
-- BAXR R$ 79,00 em 23/10), que o espelho já tem e o retrato não. Mesmo molde de
-- db/2026-11-28-conferencia-saldo-leitura-ago-out26.sql: a edge relê o que não foi lido HOJE e faz upsert.
DO $leitura$
DECLARE
  r bigint;
  ids jsonb := '{}'::jsonb;
  emp text;
  segredo text := (SELECT decrypted_secret FROM vault.decrypted_secrets WHERE name = 'CRON_SECRET' LIMIT 1);
BEGIN
  IF segredo IS NULL THEN RAISE EXCEPTION 'LEITURA_SEM_CRON_SECRET'; END IF;
  FOREACH emp IN ARRAY ARRAY['oben', 'colacor', 'colacor_sc'] LOOP
    SELECT net.http_post(
      url := 'https://fzvklzpomgnyikkfkzai.supabase.co/functions/v1/omie-financeiro',
      headers := jsonb_build_object('Content-Type', 'application/json', 'x-cron-secret', segredo),
      body := jsonb_build_object('action', 'conferir_saldo_omie', 'companies', jsonb_build_array(emp),
                                 'ano', 2026, 'meses', jsonb_build_array(8, 9, 10)),
      timeout_milliseconds := 180000) INTO r;
    IF r IS NULL THEN RAISE EXCEPTION 'LEITURA_SEM_REQUEST_ID %', emp; END IF;
    ids := ids || jsonb_build_object(emp, r);
  END LOOP;
  RAISE NOTICE 'LEITURA_REQUEST_IDS=%', ids;
END
$leitura$;
