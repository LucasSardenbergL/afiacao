-- Sonda pós-deploy da edge omie-vendas-sync v1.76-recibo-b4a-exigido (PR #4546, B4a do recibo por conta;
-- deploy pela sessão via MCP do Lovable em 2026-12-07 15:35Z, pacote 4c9142028511 @ origin/main e9600c99d),
-- pelo RELÉ seguro (OPTIONS — num bundle velho não executa o fluxo real). Antecipa o cron `37 */2`.
-- O colhedor (`deploy-sonda-resultados-colher`, */12) grava o resultado no ledger `deploy_atestacoes`.
-- Aplicação: `bun run db:aplicar <este arquivo>` (sem BEGIN/COMMIT — a transação é do executor).
-- Leitura: `bun run pendencias:deploy` (a edge deve sair da lista de pendentes).
do $sonda$
declare
  v_n int;
begin
  select count(*) into v_n
    from public.deploy_sonda_disparar(array['omie-vendas-sync']);
  if v_n is distinct from 1 then
    raise exception 'pós-condição: o relé devolveu % disparos para omie-vendas-sync v1.76 (esperado 1)', v_n;
  end if;
  raise notice 'SONDA-RELE-OMIE-VENDAS-SYNC-V176-DISPARADA-OK';
end $sonda$;
