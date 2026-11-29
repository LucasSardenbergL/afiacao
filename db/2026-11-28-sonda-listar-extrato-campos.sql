-- Item 7 das pendências da DRE (docs/historico/dre-mapa-proprio-nao-resultado.md): SONDA dos nomes dos
-- campos de saldo do ListarExtrato ANTES de codar a conferência N1. Chama a ação EXISTENTE
-- `debug_raw` (entidade `extrato_cc`, cExibirApenasSaldo=S, período = hoje) da omie-financeiro v1.20
-- para a conta Itaú da oben (nCodCC 8693825504). Só leitura no Omie; grava 1 linha em fin_sync_log
-- (action debug_raw), como qualquer ação não-lease. Depois: ler net._http_response do request_id.
DO $sonda$
DECLARE
  r bigint;
  segredo text := (SELECT decrypted_secret FROM vault.decrypted_secrets WHERE name = 'CRON_SECRET' LIMIT 1);
BEGIN
  IF segredo IS NULL THEN RAISE EXCEPTION 'SONDA_SEM_CRON_SECRET'; END IF;
  SELECT net.http_post(
    url := 'https://fzvklzpomgnyikkfkzai.supabase.co/functions/v1/omie-financeiro',
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-cron-secret', segredo),
    body := jsonb_build_object('action', 'debug_raw', 'entidade', 'extrato_cc', 'companies', jsonb_build_array('oben'),
                               'ncodcc', 8693825504),
    timeout_milliseconds := 120000) INTO r;
  IF r IS NULL THEN RAISE EXCEPTION 'SONDA_SEM_REQUEST_ID'; END IF;
  RAISE NOTICE 'SONDA_EXTRATO_REQUEST_ID=%', r;
END
$sonda$;
