-- prova read-only da 20261213210000_picking_v1_aposentar_banco.sql (o --pos do db:aplicar --atestar):
-- imprime POSCONDICAO_OK só com o efeito inteiro no banco — corpo novo de contato_cliente_operacional
-- (md5 do prosrc), ACL fechada a PUBLIC/anon e aberta a authenticated, v1 (tabelas e funções) fora,
-- nenhuma função lendo o v1, e o picking v2 intacto.
-- atesta-sha256: 84b0badddfbc2fd4b96da2d4758602e33dfb2f66e1f3f104acf84bcc32a9e327
SELECT CASE WHEN
      (SELECT md5(p.prosrc) FROM pg_catalog.pg_proc p
        WHERE p.oid = to_regprocedure('public.contato_cliente_operacional(text,uuid[],text)'))
        = '64aa7164f95c292b14bef5e471b45c67'
  AND NOT has_function_privilege('anon', 'public.contato_cliente_operacional(text,uuid[],text)', 'EXECUTE')
  AND has_function_privilege('authenticated', 'public.contato_cliente_operacional(text,uuid[],text)', 'EXECUTE')
  AND NOT EXISTS (SELECT 1 FROM pg_catalog.pg_proc p, aclexplode(p.proacl) a
                   WHERE p.oid = to_regprocedure('public.contato_cliente_operacional(text,uuid[],text)')
                     AND a.grantee = 0)
  AND to_regclass('public.picking_tasks') IS NULL
  AND to_regclass('public.picking_task_items') IS NULL
  AND to_regclass('public.picking_events') IS NULL
  AND NOT EXISTS (SELECT 1 FROM pg_catalog.pg_proc p JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
                   WHERE n.nspname NOT IN ('pg_catalog', 'information_schema')
                     AND (p.proname IN ('confirmar_item_picking', 'recalcular_picking_task',
                                        'ensure_picking_task_for_sales_order', 'listar_pedidos_a_separar')
                          OR p.prosrc ~* '(picking_tasks|picking_task_items|picking_events)'))
  AND to_regclass('public.picking_tarefas') IS NOT NULL
  AND to_regclass('public.picking_linhas') IS NOT NULL
  AND to_regclass('public.picking_leituras') IS NOT NULL
  AND to_regclass('public.picking_eventos') IS NOT NULL
THEN 'POSCONDICAO_OK' ELSE 'POSCONDICAO_NAO' END;
