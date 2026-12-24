-- Antecipa o tick das 22:37Z do deploy-sonda-cron para as 4 edges do lote 10 cobertas pelo relé OPTIONS
-- (fail-closed: não executa o fluxo real, nem em bundle velho). Prova: bun run pendencias:deploy.
DO $rele$
DECLARE
  n integer;
BEGIN
  SELECT count(*) INTO n FROM public.deploy_sonda_disparar(
    ARRAY['carteira-positivacao-snapshot', 'omie-sync-nfes-recebidas', 'process-recurring-orders', 'monthly-report']);
  IF n <> 4 THEN RAISE EXCEPTION 'POS FALHOU: relé devolveu % linha(s), esperava 4', n; END IF;
END
$rele$;
