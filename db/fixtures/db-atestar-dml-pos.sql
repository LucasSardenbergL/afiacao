-- prova read-only da db-atestar-dml.sql (o --pos): imprime POSCONDICAO_OK só com o efeito no banco
-- atesta-sha256: 08dbed8e83996eadc342be6c114528e02a858f87779379e8795ad4142235eaf2
SELECT CASE WHEN EXISTS (SELECT 1 FROM public.atestar_cfg WHERE k = 'modo' AND v = 'novo') THEN 'POSCONDICAO_OK' ELSE 'POSCONDICAO_NAO' END;
