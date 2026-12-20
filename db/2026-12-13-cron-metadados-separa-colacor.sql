-- Separa o cron `omie-sync-metadados-daily` (jobid 32) em UM job por conta + 1 disparo imediato da Colacor
--
-- O QUE (uma transação, a do `db:aplicar` — por isso SEM BEGIN/COMMIT aqui):
--   1. jobid 32 (`omie-sync-metadados-daily`, '30 8 * * *') passa a sincronizar SÓ a Oben:
--      body `{"accounts":["vendas","colacor_vendas"]}` → `{"accounts":["vendas"]}`.
--   2. job NOVO `omie-sync-metadados-colacor-daily` ('45 8 * * *'): o MESMO comando gravado, com
--      body `{"accounts":["colacor_vendas"]}`. A edge já aceita `accounts` (nada de bundle novo).
--   3. 1 disparo imediato do comando da Colacor: repõe hoje o catálogo que o run das 08:30 deixou
--      pela metade, sem esperar amanhã 08:45.
--
-- POR QUE (incidente saúde-dados 2026-12-13, "Sync Omie PARADO: products_metadados/colacor"):
--   a edge percorre as contas em SÉRIE numa invocação síncrona. Em 13/12 a Oben fechou às 08:31:26
--   (85s) e a Colacor gravou 25 de 44 páginas (08:31:37→08:33:29) e morreu sem passar pelo catch —
--   nem `sync_state` 'complete', nem o `invalidarAusentes` do catch. Em 12/12 o par inteiro já tinha
--   levado 159s; o histórico (docs/historico/cron-teto-volume-vs-latencia.md) registra 157s em ago/26
--   e o teto já foi folgado uma vez (150s→240s). Uma conta por invocação: cada run tem metade da
--   duração, e uma falha da Colacor não depende mais de a Oben ter sido rápida. A coleira do fetch
--   (edge v1.5) é a outra metade e vai no mesmo PR.
--
-- O `_data_health_compute` NÃO muda: a expectativa de products_metadados/colacor é 30h, e 08:45
-- cabe nela.
-- PRÉ-VOO (psql-ro): jobid 32 com o body das duas contas 1x; nenhum job com o nome novo.
-- Validação pós (psql-ro, outra conexão): ver o fim deste arquivo.
do $cron$
declare
  v_cmd    text;
  v_oben   text;
  v_colac  text;
  v_antes  bigint;
  v_job    bigint;
  v_body2  constant text := '''{"accounts":["vendas","colacor_vendas"]}''::jsonb';
begin
  if exists (select 1 from cron.job where jobname = 'omie-sync-metadados-colacor-daily') then
    raise exception 'já existe o job omie-sync-metadados-colacor-daily — nada executado';
  end if;
  select command into v_cmd from cron.job where jobid = 32 and jobname = 'omie-sync-metadados-daily';
  if v_cmd is null
     or (length(v_cmd) - length(replace(v_cmd, v_body2, ''))) / length(v_body2) <> 1
     or position('timeout_milliseconds' in v_cmd) = 0 then
    raise exception 'o molde do cron omie-sync-metadados-daily mudou — nada executado';
  end if;

  v_oben  := replace(v_cmd, v_body2, '''{"accounts":["vendas"]}''::jsonb');
  v_colac := replace(v_cmd, v_body2, '''{"accounts":["colacor_vendas"]}''::jsonb');

  perform cron.alter_job(job_id := 32, command := v_oben);
  select cron.schedule('omie-sync-metadados-colacor-daily', '45 8 * * *', v_colac) into v_job;

  select coalesce(max(id), 0) into v_antes from net.http_request_queue;
  execute v_colac;
  if (select count(*) from net.http_request_queue q
       where q.id > v_antes
         and q.url like '%/functions/v1/omie-sync-metadados'
         and convert_from(q.body, 'UTF8')::jsonb = '{"accounts":["colacor_vendas"]}'::jsonb
     ) is distinct from 1 then
    raise exception 'pós-condição: o disparo imediato da Colacor não foi enfileirado (ou foi mais de um)';
  end if;

  if (select count(*) from cron.job
       where jobid = 32 and active and schedule = '30 8 * * *'
         and command like '%{"accounts":["vendas"]}%'
         and command not like '%colacor_vendas%'
         and command like '%timeout_milliseconds%') is distinct from 1 then
    raise exception 'pós-condição: o jobid 32 não ficou só com a Oben';
  end if;
  if (select count(*) from cron.job
       where jobid = v_job and jobname = 'omie-sync-metadados-colacor-daily' and active
         and schedule = '45 8 * * *'
         and command like '%{"accounts":["colacor_vendas"]}%'
         and command not like '%"vendas",%'
         and command like '%timeout_milliseconds%') is distinct from 1 then
    raise exception 'pós-condição: o job da Colacor não ficou como esperado';
  end if;
  raise notice 'CRON-METADADOS-SEPARADO-OK jobid_colacor=%', v_job;
end $cron$;

-- Validação pós-apply (psql-ro, outra conexão):
--   SELECT jobid, jobname, schedule, active, username, command FROM cron.job WHERE command ILIKE '%omie-sync-metadados%';
--   SELECT entity_type, account, status, last_sync_at, last_page, total_synced FROM sync_state
--    WHERE entity_type LIKE 'products_metadados%' AND account = 'colacor';   -- last_sync_at de HOJE, last_page = total
