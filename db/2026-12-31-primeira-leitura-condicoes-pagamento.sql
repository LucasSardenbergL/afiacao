-- Primeira leitura das condições de pagamento da Oben pela omie-sync-metadados v1.9 (#4934).
-- Mesma chamada do cron `omie-sync-metadados-daily`. Só dispara se essa leitura nunca aconteceu.
SELECT net.http_post(url:='https://fzvklzpomgnyikkfkzai.supabase.co/functions/v1/omie-sync-metadados',
  headers:=jsonb_build_object('Content-Type','application/json','x-cron-secret',(SELECT decrypted_secret FROM vault.decrypted_secrets WHERE name='CRON_SECRET')),
  body:='{"accounts":["vendas"]}'::jsonb,timeout_milliseconds:=240000)
WHERE NOT EXISTS (SELECT 1 FROM public.sync_state WHERE entity_type='condicoes_pagamento' AND account='oben');
