-- DRE v1.38 (#4925) — recalcula o CAIXA de set e out/2026 da colacor_sc: o cron diário só refaz o
-- caixa do mês corrente e do anterior, e estes dois ainda têm os Pix sem título na receita.
-- Trava: só dispara se a competência de set a dez já saiu na v1.38 (o caixa a usa como base do imposto)
-- e se nenhum dos dois meses estiver fechado.
-- JÁ APLICADO em 31/12/2026 (tentativa #2281), com `<>` na trava; `IS DISTINCT FROM` entrou depois, só no
-- registro. Não reaplicar.
DO $recalculo$
DECLARE
  r bigint;
  prontos int;
  segredo text := (SELECT decrypted_secret FROM vault.decrypted_secrets WHERE name = 'CRON_SECRET' LIMIT 1);
BEGIN
  IF segredo IS NULL THEN RAISE EXCEPTION 'RECALCULO_SEM_CRON_SECRET'; END IF;
  SELECT count(*) INTO prontos FROM public.fin_dre_snapshots
   WHERE company = 'colacor_sc' AND ano = 2026 AND mes BETWEEN 9 AND 12 AND regime = 'competencia'
     AND detalhamento ? 'conferencia_imposto';
  IF prontos IS DISTINCT FROM 4 THEN RAISE EXCEPTION 'RECALCULO_COMPETENCIA_ANTIGA: % de 4 meses na v1.38', prontos; END IF;
  IF EXISTS (SELECT 1 FROM public.fin_fechamentos
              WHERE company = 'colacor_sc' AND ano = 2026 AND mes IN (9, 10) AND status <> 'aberto') THEN
    RAISE EXCEPTION 'RECALCULO_MES_FECHADO';
  END IF;
  SELECT net.http_post(
    url := 'https://fzvklzpomgnyikkfkzai.supabase.co/functions/v1/omie-financeiro',
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-cron-secret', segredo),
    body := jsonb_build_object('action', 'calcular_dre', 'companies', jsonb_build_array('colacor_sc'),
                               'ano', 2026, 'meses', jsonb_build_array(9, 10), 'regime', 'caixa'),
    timeout_milliseconds := 300000) INTO r;
  IF r IS NULL THEN RAISE EXCEPTION 'RECALCULO_SEM_REQUEST_ID'; END IF;
  RAISE NOTICE 'RECALCULO_REQUEST_ID=%', r;
END
$recalculo$;
