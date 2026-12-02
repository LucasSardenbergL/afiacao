-- Recálculo da DRE (caixa e competência) de colacor_sc, meses 5, 6 de 2026, DEPOIS da remoção dos pares legado+id
-- (db/2026-12-02-fin-movimentos-pares-legado-id.sql, recibo #1695): os fin_dre_snapshots não se recalculam
-- sozinhos, e o cron só refaz o mês corrente e o anterior. Meses = os das linhas arquivadas desta empresa.
-- Uma empresa por vez. Devolve o request_id (0 linhas = sem CRON_SECRET no vault); depois: net._http_response (200).
SELECT 'colacor_sc' AS empresa, net.http_post(
    url := 'https://fzvklzpomgnyikkfkzai.supabase.co/functions/v1/omie-financeiro',
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-cron-secret', s.decrypted_secret),
    body := jsonb_build_object('action', 'calcular_dre', 'companies', jsonb_build_array('colacor_sc'),
                               'ano', 2026, 'meses', jsonb_build_array(5, 6)),
    timeout_milliseconds := 300000) AS request_id
FROM (SELECT decrypted_secret FROM vault.decrypted_secrets WHERE name = 'CRON_SECRET' LIMIT 1) s
WHERE s.decrypted_secret IS NOT NULL;
