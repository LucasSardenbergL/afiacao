-- Item 6 das pendências da DRE (docs/historico/dre-mapa-proprio-nao-resultado.md): backfill do CMC no
-- modo GRADE (dia 15) DEPOIS da edge cmc-snapshot-backfill v1.1 (sonda DEPLOY CONFIRMADO) e de
-- db/2026-11-28-fin-cmv-gerencial.sql (coluna cmc_snapshot.saldo).
--
-- O que repõe:
--  · oben ('vendas') 2026-10 — o cron `cmc-snapshot-backfill-mensal` de 2026-11-02 04:00 gravou a
--    colacor (4.179 linhas, 04:01) e NÃO a oben (0 linhas; net._http_response já expirou — sem causa
--    medida). Junto vai 2026-09 de novo, para a PROVA de que o nSaldo é histórico (saldo de 15/09 ≠
--    15/10 nos produtos que giraram, e ≠ inventory_position de hoje).
--  · colacor ('colacor_vendas') 2026-01 — nunca gravado (a série começa em 2026-02).
-- Uma requisição por CONTA (o lock do Omie é por método e app_key: contas diferentes não colidem;
-- a mesma conta em paralelo colidiria). Cada mês ≈ 50–60 s medidos (synced_at do cron).
-- Depois: conferir net._http_response dos request_ids do NOTICE (status 200, ok:true) e as linhas.
DO $backfill$
DECLARE
  r bigint;
  ids jsonb := '{}'::jsonb;
  segredo text := (SELECT decrypted_secret FROM vault.decrypted_secrets WHERE name = 'CRON_SECRET' LIMIT 1);
BEGIN
  IF segredo IS NULL THEN RAISE EXCEPTION 'BACKFILL_SEM_CRON_SECRET'; END IF;
  IF NOT EXISTS (SELECT 1 FROM information_schema.columns
                 WHERE table_schema = 'public' AND table_name = 'cmc_snapshot' AND column_name = 'saldo') THEN
    RAISE EXCEPTION 'BACKFILL_SEM_COLUNA_SALDO: aplique db/2026-11-28-fin-cmv-gerencial.sql antes';
  END IF;
  SELECT net.http_post(
    url := 'https://fzvklzpomgnyikkfkzai.supabase.co/functions/v1/cmc-snapshot-backfill',
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-cron-secret', segredo),
    body := jsonb_build_object('modo', 'grade', 'account', 'vendas', 'dataInicio', '2026-09-01', 'dataFim', '2026-10-01'),
    timeout_milliseconds := 600000) INTO r;
  IF r IS NULL THEN RAISE EXCEPTION 'BACKFILL_SEM_REQUEST_ID vendas'; END IF;
  ids := ids || jsonb_build_object('vendas|2026-09..2026-10', r);
  SELECT net.http_post(
    url := 'https://fzvklzpomgnyikkfkzai.supabase.co/functions/v1/cmc-snapshot-backfill',
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-cron-secret', segredo),
    body := jsonb_build_object('modo', 'grade', 'account', 'colacor_vendas', 'dataInicio', '2026-01-01', 'dataFim', '2026-01-01'),
    timeout_milliseconds := 600000) INTO r;
  IF r IS NULL THEN RAISE EXCEPTION 'BACKFILL_SEM_REQUEST_ID colacor_vendas'; END IF;
  ids := ids || jsonb_build_object('colacor_vendas|2026-01', r);
  RAISE NOTICE 'BACKFILL_REQUEST_IDS=%', ids;
END
$backfill$;
