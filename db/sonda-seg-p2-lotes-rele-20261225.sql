-- Sonda da edge dos P2 dos lotes 8 a 11 coberta pelo relé OPTIONS (fail-closed: não executa o fluxo real,
-- nem em bundle velho). As outras sete vão em sonda-seg-p2-lotes-20261225.sql. Prova: bun run pendencias:deploy.
DO $rele$
DECLARE
  n integer;
BEGIN
  SELECT count(*) INTO n FROM public.deploy_sonda_disparar(ARRAY['picking-fila-omie']);
  IF n IS DISTINCT FROM 1 THEN RAISE EXCEPTION 'POS FALHOU: relé devolveu % linha(s), esperava 1', n; END IF;
END
$rele$;
