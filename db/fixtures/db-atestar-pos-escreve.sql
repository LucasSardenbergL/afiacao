-- --pos que ESCREVE (as camadas READ ONLY do --atestar têm de impedir, mesmo com o wrapper quebrado)
-- atesta-sha256: 08dbed8e83996eadc342be6c114528e02a858f87779379e8795ad4142235eaf2
INSERT INTO public.atestar_cfg (k, v) VALUES ('lixo', 'x');
SELECT 'POSCONDICAO_OK';
