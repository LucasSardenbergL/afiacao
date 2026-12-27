-- atesta-sha256: ddaff773318903f52be2cf8baf5516526330b5bc7ac4aacdc65fbc837f401c72
-- prova read-only da migration 20261227200000 (o --pos do db:aplicar): imprime POSCONDICAO_OK só com o efeito no banco.
SELECT CASE WHEN
  (SELECT string_agg(a.attrelid::regclass::text || '.' || a.attname || ':' || format_type(a.atttypid, a.atttypmod), ',' ORDER BY a.attname)
     FROM pg_catalog.pg_attribute a
    WHERE NOT a.attisdropped
      AND (a.attrelid, a.attname) IN (
        (to_regclass('public.fornecedor_condicao_pagamento_padrao'), 'definido_por'),
        (to_regclass('public.pedido_compra_sugerido'), 'fornecedor_avisado_em'),
        (to_regclass('public.pedido_compra_sugerido'), 'fornecedor_avisado_por')))
    IN ('fornecedor_condicao_pagamento_padrao.definido_por:text,pedido_compra_sugerido.fornecedor_avisado_em:timestamp with time zone,pedido_compra_sugerido.fornecedor_avisado_por:text',
        'public.fornecedor_condicao_pagamento_padrao.definido_por:text,public.pedido_compra_sugerido.fornecedor_avisado_em:timestamp with time zone,public.pedido_compra_sugerido.fornecedor_avisado_por:text')
  AND EXISTS (SELECT 1 FROM pg_catalog.pg_proc p
               WHERE p.oid = to_regprocedure('public.reposicao__condicao_padrao_do_fornecedor()')
                 AND md5(p.prosrc) = '73568db43987abfeff995e1693286734'
                 AND p.prosecdef
                 AND array_to_string(p.proconfig, ';') = 'search_path=public, pg_temp'
                 AND NOT has_function_privilege('anon', p.oid, 'EXECUTE')
                 AND NOT has_function_privilege('authenticated', p.oid, 'EXECUTE'))
  -- tgtype 7 = ROW + BEFORE + INSERT, e nada mais
  AND EXISTS (SELECT 1 FROM pg_catalog.pg_trigger t
               WHERE t.tgrelid = to_regclass('public.pedido_compra_sugerido')
                 AND t.tgname = 'trg_condicao_padrao_do_fornecedor'
                 AND t.tgfoid = to_regprocedure('public.reposicao__condicao_padrao_do_fornecedor()')
                 AND t.tgenabled = 'O' AND t.tgtype = 7
                 AND position('default_a_vista' IN pg_get_triggerdef(t.oid)) > 0
                 AND position('new.split_parent_id IS NULL' IN pg_get_triggerdef(t.oid)) > 0)
THEN 'POSCONDICAO_OK' ELSE 'POSCONDICAO_FALHOU' END AS resultado;
