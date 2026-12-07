-- Mede, na PROD, o custo do estimador do estoque WP (tint_estoque_wp_estimado_em_interno), que é
-- o custo dominante da tint_politica_wp_decisao_em (docs/historico/giro-corante-fase2.md, P1 "custo"
-- antes do 1º ligar: projeção 81–90 s contra o statement_timeout de 120 s do motor).
--
-- Rodar SÓ por ensaio (faz ROLLBACK, não grava nada):
--   bun run db:aplicar db/consultas/medir-custo-estimador-wp.sql --ensaio
-- e ler as linhas MEDICAO_ESTIMADOR no log que o db:aplicar imprime.
--
-- Não liga nada: não toca company_config nem tint_politica_wp_config. Chama só a função interna
-- (STABLE, SECURITY INVOKER), duas vezes (fria e quente).
DO $medir$
DECLARE
  t0 timestamptz;
  ms numeric;
  n  int;
  i  int;
  r  record;
BEGIN
  FOR i IN 1..2 LOOP
    t0 := clock_timestamp();
    SELECT count(*) INTO n FROM public.tint_estoque_wp_estimado_em_interno('OBEN', now());
    ms := round(extract(epoch FROM clock_timestamp() - t0) * 1000);
    RAISE NOTICE 'MEDICAO_ESTIMADOR rodada=% linhas=% ms=%', i, n, ms;
  END LOOP;
  -- O número só é representativo se o estimador percorreu as doses: sem contagem ele pode sair cedo.
  FOR r IN
    SELECT e.estado, array_to_string(e.motivos, ',') AS motivos, count(*) AS wps,
           count(e.contagem_id) AS com_contagem
      FROM public.tint_estoque_wp_estimado_em_interno('OBEN', now()) e
     GROUP BY 1, 2 ORDER BY 1, 2
  LOOP
    RAISE NOTICE 'MEDICAO_ESTADO estado=% motivos=% wps=% com_contagem=%', r.estado, r.motivos, r.wps, r.com_contagem;
  END LOOP;
END
$medir$;
