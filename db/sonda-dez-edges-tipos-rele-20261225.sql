-- Relé da sonda pós-deploy das 10 edges dos PRs 4847/4848 (2026-12-25): as 3 da allowlist do cron.
-- Leitura: `bun run pendencias:deploy` depois do colhedor (≤ 15 min).
SELECT * FROM public.deploy_sonda_disparar(ARRAY['omie-analytics-sync', 'omie-vendas-sync', 'process-recurring-orders']);
