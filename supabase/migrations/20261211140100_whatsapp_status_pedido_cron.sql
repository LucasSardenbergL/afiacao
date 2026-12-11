-- ============================================================
-- whatsapp_status_pedido_cron — agenda a edge whatsapp-status-pedido (PR-5, Canal WhatsApp).
-- ⚠️ ORDEM: aplicar só DEPOIS de (1) a migration 20261211140000_whatsapp_status_pedido.sql e
-- (2) o deploy da edge whatsapp-status-pedido — senão o cron bate num 404 a cada 10 min.
--
-- Dormente por desenho: com whatsapp_status_pedido_config.ativo = false (default), template
-- colacor_status_pedido inativo ou secrets D360_* ausentes, a edge responde {dormente:true} e não
-- envia nada. O cron pode nascer antes da ativação.
--
-- Horário: cron.timezone é VAZIO ⇒ schedule em UTC. '*/10 10-22 * * *' = a cada 10 min das
-- 07:00 às 19:50 BRT (UTC−3): nada sai de madrugada; o que faturar à noite sai de manhã (dentro
-- da janela de 24h do ledger).
-- timeout_milliseconds explícito (default do pg_net = 5s mata calado); a edge processa lote
-- pequeno (≤ 10) com fetch de 12s cada.
-- ============================================================

SELECT cron.schedule(
  'whatsapp-status-pedido',
  '*/10 10-22 * * *',
  $cron$SELECT net.http_post(
    url := 'https://fzvklzpomgnyikkfkzai.supabase.co/functions/v1/whatsapp-status-pedido',
    headers := jsonb_build_object(
      'Content-Type', 'application/json',
      'x-cron-secret', (SELECT decrypted_secret FROM vault.decrypted_secrets WHERE name='CRON_SECRET' LIMIT 1)
    ),
    body := '{}'::jsonb,
    timeout_milliseconds := 150000
  );$cron$
);

DO $post$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM cron.job
     WHERE jobname = 'whatsapp-status-pedido' AND active
       AND schedule = '*/10 10-22 * * *'
       AND command LIKE '%functions/v1/whatsapp-status-pedido%'
       AND command LIKE '%timeout_milliseconds := 150000%'
       AND command LIKE '%CRON_SECRET%'
  ) THEN
    RAISE EXCEPTION 'C1 FALHOU: cron whatsapp-status-pedido ausente, inativo ou fora do padrão';
  END IF;
  RAISE NOTICE 'cron whatsapp-status-pedido agendado (*/10 10-22 UTC = 07:00-19:50 BRT)';
END
$post$;
