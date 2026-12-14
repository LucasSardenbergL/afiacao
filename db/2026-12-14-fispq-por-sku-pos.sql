-- prova read-only da 20261213201731_fispq_por_sku.sql (o --pos do db:aplicar --atestar):
-- imprime POSCONDICAO_OK só com o efeito inteiro no banco — 3 tabelas com RLS e os CHECKs, índice
-- parcial único válido, índice do ledger, as 3 policies de SELECT, authenticated sem escrita direta,
-- anon sem leitura, e as 5 RPCs com o corpo do repo (md5 do prosrc), SECURITY DEFINER e a ACL
-- fechada a PUBLIC/anon e aberta a authenticated.
-- atesta-sha256: 2abfbc3ee5fd7ce39668a1f249554f0dbe82d43c995621b413bd9a47913695d4
SELECT CASE WHEN
      (SELECT count(*) FROM pg_catalog.pg_class c
        WHERE c.oid IN (to_regclass('public.fispq_documentos'), to_regclass('public.produto_fispq'),
                        to_regclass('public.fispq_consultas'))
          AND c.relrowsecurity) = 3
  AND (SELECT count(*) FROM pg_catalog.pg_constraint k
        WHERE k.conrelid = to_regclass('public.fispq_documentos') AND k.contype = 'c') >= 2
  AND (SELECT count(*) FROM pg_catalog.pg_constraint k
        WHERE k.conrelid = to_regclass('public.produto_fispq') AND k.contype = 'c') >= 1
  AND (SELECT count(*) FROM pg_catalog.pg_constraint k
        WHERE k.conrelid = to_regclass('public.fispq_consultas') AND k.contype = 'c') >= 2
  AND EXISTS (SELECT 1 FROM pg_catalog.pg_index i
               WHERE i.indexrelid = to_regclass('public.produto_fispq_uma_vigente')
                 AND i.indisunique AND i.indisvalid
                 AND pg_get_expr(i.indpred, i.indrelid) = '(substituido_em IS NULL)')
  AND to_regclass('public.idx_fispq_consultas_em') IS NOT NULL
  AND to_regclass('public.idx_produto_fispq_documento') IS NOT NULL
  AND (SELECT count(*) FROM pg_catalog.pg_policy p
        WHERE (p.polrelid, p.polname) IN ((to_regclass('public.fispq_documentos'), 'fispq_documentos_select_staff'),
                                          (to_regclass('public.produto_fispq'), 'produto_fispq_select_staff'),
                                          (to_regclass('public.fispq_consultas'), 'fispq_consultas_select_master'))
          AND p.polcmd = 'r') = 3
  AND NOT EXISTS (SELECT 1 FROM unnest(ARRAY['public.fispq_documentos', 'public.produto_fispq', 'public.fispq_consultas']) t
                   WHERE has_table_privilege('authenticated', t, 'INSERT')
                      OR has_table_privilege('authenticated', t, 'UPDATE')
                      OR has_table_privilege('authenticated', t, 'DELETE')
                      OR has_table_privilege('authenticated', t, 'TRUNCATE')
                      OR has_table_privilege('anon', t, 'SELECT'))
  AND (SELECT count(*) FROM (VALUES
          ('public.fispq_registrar(text,text,text,date,jsonb)', '47c888705c4206de3ef01b8e0e420623'),
          ('public.fispq_desvincular(uuid)',                    '275932023627bd30445159abec26f546'),
          ('public.fispq_consultar(text,bigint,text)',          '10e48e7556c1072cf9138e924611d6c2'),
          ('public.fispq_cobertura()',                          '46357354f13e9de5f46d7600e9e7cab0'),
          ('public.fispq_listar_vigentes()',                    '53020d7d149d547a4dae2eb739f6ee56')) AS f(assinatura, md5_repo)
        JOIN pg_catalog.pg_proc p ON p.oid = to_regprocedure(f.assinatura)
        WHERE md5(p.prosrc) = f.md5_repo
          AND p.prosecdef
          AND NOT has_function_privilege('anon', p.oid, 'EXECUTE')
          AND has_function_privilege('authenticated', p.oid, 'EXECUTE')
          AND NOT EXISTS (SELECT 1 FROM aclexplode(p.proacl) a WHERE a.grantee = 0)) = 5
THEN 'POSCONDICAO_OK' ELSE 'POSCONDICAO_FALHOU' END AS veredito;
