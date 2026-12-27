-- atesta-sha256: 8d4da8c433d7eb305dcd6ed8d06ac3fba7d05c4570440ff9f13423535035949a
-- prova read-only da migration 20261226230000 (o --pos do db:aplicar): imprime POSCONDICAO_OK só com o efeito no banco.
-- O ALTER da TRAVA não deixa rastro; o que prova o apply é o corpo novo com atributos, comentário e ACL.
SELECT CASE WHEN
  EXISTS (SELECT 1 FROM pg_catalog.pg_proc p
           WHERE p.oid = to_regprocedure('public.calendario_antecipar_avaliacao(text, date, date)')
             AND md5(p.prosrc) = '97837c84864f0138c1d6782cf7ecc8b9'
             AND NOT p.prosecdef AND p.provolatile = 's'
             AND array_to_string(p.proconfig, ';') = 'search_path=public, pg_temp'
             AND position('nota_a_caminho do motor 20261226010000' IN obj_description(p.oid, 'pg_proc')) > 0
             -- EXECUTE só para o dono, authenticated, service_role e o executor de sandbox do Lovable
             AND NOT EXISTS (SELECT 1 FROM aclexplode(p.proacl) a
                               LEFT JOIN pg_catalog.pg_roles r ON r.oid = a.grantee
                              WHERE a.privilege_type = 'EXECUTE'
                                AND (r.rolname IS NULL
                                     OR (r.rolname NOT IN ('postgres', 'authenticated', 'service_role')
                                         AND r.rolname NOT LIKE 'sandbox\_exec\_%'))))
  AND has_function_privilege('authenticated', 'public.calendario_antecipar_avaliacao(text, date, date)', 'EXECUTE')
  AND has_function_privilege('service_role', 'public.calendario_antecipar_avaliacao(text, date, date)', 'EXECUTE')
THEN 'POSCONDICAO_OK' ELSE 'POSCONDICAO_FALHOU' END AS resultado;
