-- Sonda da edge do lote 11 coberta pelo relé OPTIONS (fail-closed: não executa o fluxo real, nem em
-- bundle velho). As outras duas vão em sonda-seg-lote11-20261224.sql. Prova: bun run pendencias:deploy.
DO $rele$
DECLARE
  n integer;
BEGIN
  SELECT count(*) INTO n FROM public.deploy_sonda_disparar(ARRAY['reposicao-depara-sayerlack-auto']);
  IF n IS DISTINCT FROM 1 THEN RAISE EXCEPTION 'POS FALHOU: relé devolveu % linha(s), esperava 1', n; END IF;
END
$rele$;
