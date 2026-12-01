-- prova read-only da migration 20261201113627 (o --pos do db:aplicar): imprime POSCONDICAO_OK só com o efeito no banco.
-- O LOCK TABLE da migration não deixa rastro; o que prova o apply é o estado das duas funções.
SELECT CASE WHEN
  -- a de 11 args: existe, SECURITY DEFINER, search_path vazio, grava a nota relida (corpo da leva 9)
  EXISTS (SELECT 1 FROM pg_catalog.pg_proc p
           WHERE p.oid = to_regprocedure('public.pedido_edicao_omie_resolver_com_recibo(uuid, uuid, uuid, jsonb, jsonb, numeric, jsonb, jsonb, timestamptz, boolean, text)')
             AND p.prosecdef
             AND p.proconfig @> ARRAY['search_path=""']
             AND p.prosrc LIKE '%CASE WHEN p_notes_relida THEN p_notes ELSE v_notes END%'
             AND p.prosrc LIKE '%p_notes_relida é obrigatório%')
  -- só service_role executa (fora o dono)
  AND NOT EXISTS (SELECT 1 FROM pg_catalog.pg_proc p CROSS JOIN LATERAL aclexplode(p.proacl) a
                   WHERE p.oid = to_regprocedure('public.pedido_edicao_omie_resolver_com_recibo(uuid, uuid, uuid, jsonb, jsonb, numeric, jsonb, jsonb, timestamptz, boolean, text)')
                     AND a.grantee <> p.proowner
                     AND (a.grantee = 0 OR a.grantee::regrole::text <> 'service_role'))
  AND has_function_privilege('service_role', 'public.pedido_edicao_omie_resolver_com_recibo(uuid, uuid, uuid, jsonb, jsonb, numeric, jsonb, jsonb, timestamptz, boolean, text)', 'EXECUTE')
  -- a de 9 args só recusa (0A000)
  AND EXISTS (SELECT 1 FROM pg_catalog.pg_proc p
               WHERE p.oid = to_regprocedure('public.pedido_edicao_omie_resolver_com_recibo(uuid, uuid, uuid, jsonb, jsonb, numeric, jsonb, jsonb, timestamptz)')
                 AND p.prosrc LIKE '%0A000%'
                 AND p.prosrc NOT LIKE '%aplicar_edicao_pedido_omie%')
THEN 'POSCONDICAO_OK' ELSE 'POSCONDICAO_NAO' END;
