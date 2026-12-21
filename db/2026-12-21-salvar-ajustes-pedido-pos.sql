-- prova read-only da 20261220230000_salvar_ajustes_pedido_sugerido.sql (o --pos do db:aplicar --atestar):
-- imprime POSCONDICAO_OK só com o efeito inteiro no banco — o mesmo predicado do DO $post$ da migration:
-- salvar_ajustes_pedido_sugerido com o corpo exercitado por db/test-salvar-ajustes-pedido.sh (md5 do
-- prosrc), SECURITY INVOKER, search_path preso, EXECUTE fechado a PUBLIC/anon e aberto a authenticated
-- e service_role, e o COMMENT gravado.
-- atesta-sha256: 772988dac23aff43da784f13bc82794c601ec7ebecd17869f64083e0f9b0ed9f
SELECT CASE WHEN
      (SELECT md5(p.prosrc) FROM pg_catalog.pg_proc p
        WHERE p.oid = to_regprocedure('public.salvar_ajustes_pedido_sugerido(bigint,jsonb)'))
        IS NOT DISTINCT FROM 'd251c45598004a982515268839157222'
  AND (SELECT NOT p.prosecdef FROM pg_catalog.pg_proc p
        WHERE p.oid = to_regprocedure('public.salvar_ajustes_pedido_sugerido(bigint,jsonb)'))
  AND (SELECT p.proconfig @> ARRAY['search_path=public, pg_temp'] FROM pg_catalog.pg_proc p
        WHERE p.oid = to_regprocedure('public.salvar_ajustes_pedido_sugerido(bigint,jsonb)'))
  AND NOT has_function_privilege('anon', 'public.salvar_ajustes_pedido_sugerido(bigint,jsonb)', 'EXECUTE')
  AND has_function_privilege('authenticated', 'public.salvar_ajustes_pedido_sugerido(bigint,jsonb)', 'EXECUTE')
  AND has_function_privilege('service_role', 'public.salvar_ajustes_pedido_sugerido(bigint,jsonb)', 'EXECUTE')
  AND NOT EXISTS (SELECT 1 FROM pg_catalog.pg_proc p, aclexplode(p.proacl) a
        WHERE p.oid = to_regprocedure('public.salvar_ajustes_pedido_sugerido(bigint,jsonb)')
          AND a.grantee = 0 AND a.privilege_type = 'EXECUTE')
  AND obj_description(to_regprocedure('public.salvar_ajustes_pedido_sugerido(bigint,jsonb)'), 'pg_proc') IS NOT NULL
THEN 'POSCONDICAO_OK' ELSE 'POSCONDICAO_FALHOU' END;
