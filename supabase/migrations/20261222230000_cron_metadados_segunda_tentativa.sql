-- ============================================================
-- omie-sync-metadados: SEGUNDA TENTATIVA condicional no mesmo dia (oben e colacor)
--
-- INCIDENTE 2026-12-22: o POST diário da colacor (jobid 339, 08:45 UTC) foi enfileirado
-- (`job_run_details`=succeeded), mas `sync_state` não avançou e nem o catch da edge deixou
-- rastro. Causa PROVÁVEL (não confirmada: a resposta HTTP já tinha expirado, ttl de 6h):
-- 503 do gateway antes do handler. Cadência de 24h com SLA de 30h = uma invocação perdida
-- acende `sync_state_saude`. Precedente com a mesma perda de rastro: 13/12 (#4659).
--
-- O QUE FAZ: ~2h depois do diário, posta SÓ se a conta não tem `complete` nas últimas 6h.
-- Dia normal: o WHERE elimina a linha e net.http_post NÃO é avaliado (0 chamadas ao Omie).
-- Marcador ausente, nulo ou velho: posta. `last_sync_at` só é gravado no sucesso da conta.
--
-- 10:44 / 10:46 UTC: fora das rajadas de :40, :45 e :50 (25 jobs no minuto, contra ~10).
-- Uma conta por job, como nos diários. url/headers/timeout idênticos aos jobs 32 e 339.
-- RASTRO DURÁVEL: `job_run_details.return_message` = 'SELECT 1' (postou) / 'SELECT 0' (não).
--
-- Os crons diários NÃO mudam. `cron.schedule` faz upsert por nome: re-rodar é seguro.
-- Desfazer: cron.unschedule() dos dois nomes.
-- ============================================================

SELECT cron.schedule(
  'omie-sync-metadados-oben-2a-tentativa',
  '44 10 * * *',
  $cron$
SELECT net.http_post(url:='https://fzvklzpomgnyikkfkzai.supabase.co/functions/v1/omie-sync-metadados',
  headers:=jsonb_build_object('Content-Type','application/json','x-cron-secret',(SELECT decrypted_secret FROM vault.decrypted_secrets WHERE name='CRON_SECRET')),
  body:='{"accounts":["vendas"]}'::jsonb,timeout_milliseconds:=240000)
WHERE NOT EXISTS (
  SELECT 1 FROM public.sync_state
   WHERE entity_type='products_metadados' AND account='oben'
     AND status='complete' AND last_sync_at >= now() - interval '6 hours');
$cron$
);

SELECT cron.schedule(
  'omie-sync-metadados-colacor-2a-tentativa',
  '46 10 * * *',
  $cron$
SELECT net.http_post(url:='https://fzvklzpomgnyikkfkzai.supabase.co/functions/v1/omie-sync-metadados',
  headers:=jsonb_build_object('Content-Type','application/json','x-cron-secret',(SELECT decrypted_secret FROM vault.decrypted_secrets WHERE name='CRON_SECRET')),
  body:='{"accounts":["colacor_vendas"]}'::jsonb,timeout_milliseconds:=240000)
WHERE NOT EXISTS (
  SELECT 1 FROM public.sync_state
   WHERE entity_type='products_metadados' AND account='colacor'
     AND status='complete' AND last_sync_at >= now() - interval '6 hours');
$cron$
);

DO $post$
DECLARE r record;
BEGIN
  FOR r IN SELECT * FROM (VALUES
    ('omie-sync-metadados-oben-2a-tentativa',    '44 10 * * *', '{"accounts":["vendas"]}',         'account=''oben'''),
    ('omie-sync-metadados-colacor-2a-tentativa', '46 10 * * *', '{"accounts":["colacor_vendas"]}', 'account=''colacor''')
  ) v(nome, horario, corpo, conta)
  LOOP
    IF (SELECT count(*) FROM cron.job j
         WHERE j.jobname = r.nome AND j.active AND j.schedule = r.horario
           AND strpos(j.command, r.corpo) > 0
           AND strpos(j.command, r.conta) > 0
           AND strpos(j.command, 'WHERE NOT EXISTS') > 0
           AND strpos(j.command, 'timeout_milliseconds:=240000') > 0) <> 1 THEN
      RAISE EXCEPTION 'POS_FALHOU: cron % ausente, inativo ou divergente', r.nome;
    END IF;
  END LOOP;
END
$post$;
