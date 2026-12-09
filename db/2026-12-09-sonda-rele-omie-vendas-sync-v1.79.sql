-- Sonda pós-deploy da omie-vendas-sync v1.79 pelo RELÉ (OPTIONS, sem efeito): deploy pela sessão pensive-bassi
-- em 09/12 00:00 UTC (pacote 91c7acdb6acc, origin/main 899f2d540, PR #4566 de outra sessão). A resposta entra no
-- ledger deploy_atestacoes em ≤ 15 min; leia com `bun run pendencias:deploy`.
SELECT * FROM public.deploy_sonda_disparar(ARRAY['omie-vendas-sync']);
