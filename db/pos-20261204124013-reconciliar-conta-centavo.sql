-- prova read-only da migration 20261204124013 (o --pos do db:aplicar): imprime POSCONDICAO_OK só com o efeito no banco.
-- O ALTER da TRAVA não deixa rastro; o que prova o apply é o corpo novo com o contrato inteiro.
SELECT CASE WHEN
  -- o corpo desta migration, com os 3 predicados exatos e sem a tolerância de 0,01
  EXISTS (SELECT 1 FROM pg_catalog.pg_proc p
           WHERE p.oid = to_regprocedure('public.reconciliar_pedidos_omie(jsonb, text[], timestamptz)')
             AND md5(p.prosrc) = '2772befe4ff5899a8c6cc393a0701bc1'
             AND position('> 0.01' IN p.prosrc) = 0
             AND NOT p.prosecdef AND NOT p.proisstrict AND p.provolatile = 'v'
             AND p.proconfig = ARRAY['search_path=""']::text[])
  -- EXECUTE só para service_role entre as roles da API
  AND has_function_privilege('service_role', 'public.reconciliar_pedidos_omie(jsonb, text[], timestamptz)', 'EXECUTE')
  AND NOT has_function_privilege('anon', 'public.reconciliar_pedidos_omie(jsonb, text[], timestamptz)', 'EXECUTE')
  AND NOT has_function_privilege('authenticated', 'public.reconciliar_pedidos_omie(jsonb, text[], timestamptz)', 'EXECUTE')
THEN 'POSCONDICAO_OK' ELSE 'POSCONDICAO_FALHOU' END AS resultado;
