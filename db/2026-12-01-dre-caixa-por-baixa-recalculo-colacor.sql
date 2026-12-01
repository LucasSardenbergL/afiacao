-- DRE caixa por baixa (omie-financeiro v1.25, docs/historico/dre-caixa-por-baixa.md): recálculo da
-- DRE CAIXA 2026 de colacor EXATAMENTE sobre os snapshots que existem (inventário psql-ro 2026-12-01:
-- só 2026 tem caixa; 25 linhas nas 3 empresas). Roda DUAS vezes:
--   1. ANTES do deploy (motor v1.24 servido) — base limpa: os meses antigos foram gravados por v1.18–v1.20;
--   2. DEPOIS do deploy atestado (v1.25) — o efeito é a diferença entre as duas rodadas.
-- A 2ª rodada é OBRIGATÓRIA: os meses congelados (o cron só refaz o corrente e o anterior) não têm a
-- parte paga dos parciais, e a v1.25 a desconta na liquidação — sem recalcular, ela some.
-- Uma empresa por vez (na v1.13, 13 requisições simultâneas falharam fechado por carga).
-- Devolve o request_id (0 linhas = sem CRON_SECRET no vault). Depois: net._http_response desse id (status 200) e detalhamento->'contrato'->>'motor'.
SELECT 'colacor' AS empresa, net.http_post(
    url := 'https://fzvklzpomgnyikkfkzai.supabase.co/functions/v1/omie-financeiro',
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-cron-secret', s.decrypted_secret),
    body := jsonb_build_object('action', 'calcular_dre', 'companies', jsonb_build_array('colacor'),
                               'ano', 2026, 'meses', jsonb_build_array(1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12), 'regime', 'caixa'),
    timeout_milliseconds := 300000) AS request_id
FROM (SELECT decrypted_secret FROM vault.decrypted_secrets WHERE name = 'CRON_SECRET' LIMIT 1) s
WHERE s.decrypted_secret IS NOT NULL;
