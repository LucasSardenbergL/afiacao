-- --pos que prova o efeito, mas declara OUTROS bytes (a prova da migration A não vale para a B)
-- atesta-sha256: 0000000000000000000000000000000000000000000000000000000000000000
SELECT CASE WHEN EXISTS (SELECT 1 FROM public.atestar_cfg WHERE k = 'modo' AND v = 'novo') THEN 'POSCONDICAO_OK' ELSE 'POSCONDICAO_NAO' END;
