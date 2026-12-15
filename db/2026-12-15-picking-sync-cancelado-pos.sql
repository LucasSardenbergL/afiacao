-- prova read-only da 20261214180000_picking_sync_cancelado_ja_separado.sql (o --pos do db:aplicar --atestar):
-- imprime POSCONDICAO_OK só com o efeito inteiro no banco — o mesmo predicado do DO $post$ da migration:
-- picking_sincronizar_fila com o corpo exercitado por db/test-picking-sync-cancelado-separado.sh (md5 do
-- prosrc), SECURITY DEFINER, e EXECUTE fechado a anon/authenticated e aberto a service_role.
-- atesta-sha256: 73f0433d5df5097bf2e97aae426557c09e5578bdacb57aa64667a870ebf4c5f8
SELECT CASE WHEN
      (SELECT md5(p.prosrc) FROM pg_catalog.pg_proc p
        WHERE p.oid = to_regprocedure('public.picking_sincronizar_fila(text,uuid,bigint[],integer,jsonb,bigint[],boolean)'))
        IS NOT DISTINCT FROM '573e6d1ef9a5a46cec1e4986e594281f'
  AND (SELECT p.prosecdef FROM pg_catalog.pg_proc p
        WHERE p.oid = to_regprocedure('public.picking_sincronizar_fila(text,uuid,bigint[],integer,jsonb,bigint[],boolean)'))
  AND NOT has_function_privilege('anon', 'public.picking_sincronizar_fila(text,uuid,bigint[],integer,jsonb,bigint[],boolean)', 'EXECUTE')
  AND NOT has_function_privilege('authenticated', 'public.picking_sincronizar_fila(text,uuid,bigint[],integer,jsonb,bigint[],boolean)', 'EXECUTE')
  AND has_function_privilege('service_role', 'public.picking_sincronizar_fila(text,uuid,bigint[],integer,jsonb,bigint[],boolean)', 'EXECUTE')
THEN 'POSCONDICAO_OK' ELSE 'POSCONDICAO_FALHOU' END;
