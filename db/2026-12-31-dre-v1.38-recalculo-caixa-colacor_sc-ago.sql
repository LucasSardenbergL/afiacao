-- DRE v1.38 (#4925) — recalcula o CAIXA de ago/2026 da colacor_sc: o cálculo de 02/12 é anterior a
-- quatro baixas (R$ 10.084,01) que só entraram no banco depois, e o cron não refaz caixa antigo.
-- Trava: só dispara se a competência de ago a dez já saiu na v1.38 e se agosto não estiver fechado.
-- JÁ APLICADO em 31/12/2026 (tentativa #2283), com `<>` na trava; `IS DISTINCT FROM` entrou depois, só no
-- registro. Não reaplicar.
DO $recalculo$
DECLARE
  r bigint;
  prontos int;
  segredo text := (SELECT decrypted_secret FROM vault.decrypted_secrets WHERE name = 'CRON_SECRET' LIMIT 1);
BEGIN
  IF segredo IS NULL THEN RAISE EXCEPTION 'RECALCULO_SEM_CRON_SECRET'; END IF;
  SELECT count(*) INTO prontos FROM public.fin_dre_snapshots
   WHERE company = 'colacor_sc' AND ano = 2026 AND mes BETWEEN 8 AND 12 AND regime = 'competencia'
     AND detalhamento ? 'conferencia_imposto';
  IF prontos IS DISTINCT FROM 5 THEN RAISE EXCEPTION 'RECALCULO_COMPETENCIA_ANTIGA: % de 5 meses na v1.38', prontos; END IF;
  IF EXISTS (SELECT 1 FROM public.fin_fechamentos
              WHERE company = 'colacor_sc' AND ano = 2026 AND mes = 8 AND status <> 'aberto') THEN
    RAISE EXCEPTION 'RECALCULO_MES_FECHADO';
  END IF;
  SELECT net.http_post(
    url := 'https://fzvklzpomgnyikkfkzai.supabase.co/functions/v1/omie-financeiro',
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-cron-secret', segredo),
    body := jsonb_build_object('action', 'calcular_dre', 'companies', jsonb_build_array('colacor_sc'),
                               'ano', 2026, 'meses', jsonb_build_array(8), 'regime', 'caixa'),
    timeout_milliseconds := 300000) INTO r;
  IF r IS NULL THEN RAISE EXCEPTION 'RECALCULO_SEM_REQUEST_ID'; END IF;
  RAISE NOTICE 'RECALCULO_REQUEST_ID=%', r;
END
$recalculo$;
