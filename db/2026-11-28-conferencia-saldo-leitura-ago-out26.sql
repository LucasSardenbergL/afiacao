-- Item 7 das pendências da DRE (docs/historico/dre-mapa-proprio-nao-resultado.md): 1ª leitura dos saldos do
-- Omie para a conferência de saldo — DEPOIS da edge omie-financeiro v1.21 (#4333, sonda DEPLOY CONFIRMADO).
-- Ação `conferir_saldo_omie`, meses fechados ago/set/out 2026 ⇒ leituras de 01/08, 01/09, 01/10 e 01/11 por
-- conta corrente (62 contas). Grava só em fin_saldo_omie_leitura (escritor único: a edge).
-- Uma requisição por empresa (app_key distinta no Omie, sem disputa de cota entre elas). Retomável: se o
-- resultado de alguma empresa vier com `pendentes` > 0, reaplicar este script relê só o que faltou HOJE.
-- Depois: net._http_response dos request_ids do NOTICE (status 200, falhas/pendentes) e
-- fin_conferencia_saldo_mes(empresa, 2026, 8..10).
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
