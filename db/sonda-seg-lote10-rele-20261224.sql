-- Antecipa o tick das 22:37Z do deploy-sonda-cron para as 4 edges do lote 10 cobertas pelo relé OPTIONS
-- (fail-closed: não executa o fluxo real, nem em bundle velho). Prova: bun run pendencias:deploy.
-- Executado na tentativa #2115 com `n <> 4`; trocado depois por IS DISTINCT FROM (gate do CI). count(*) nunca é nulo: mesmo efeito.
DO $rele$
DECLARE
  n integer;
BEGIN
  SELECT count(*) INTO n FROM public.deploy_sonda_disparar(
    ARRAY['carteira-positivacao-snapshot', 'omie-sync-nfes-recebidas', 'process-recurring-orders', 'monthly-report']);
  IF n IS DISTINCT FROM 4 THEN RAISE EXCEPTION 'POS FALHOU: relé devolveu % linha(s), esperava 4', n; END IF;
END
$rele$;
