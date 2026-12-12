-- ============================================================
-- cobranca_regua_sombra_cron — agenda o gerador do plano de cobrança em SOMBRA (nada é enviado).
-- ⚠️ ORDEM: aplicar só DEPOIS de 20261212160000_cobranca_regua_sombra.sql.
--
-- SQL puro (sem edge, sem net.http_post ⇒ sem timeout de pg_net): o cron chama a função direto.
-- cron.timezone é VAZIO ⇒ schedule em UTC. '30 11 * * *' = 08:30 BRT, depois do sync do CR das
-- ~08 UTC (medido 12/12: sync_contas_receber completa às 08 e 14 UTC). Re-rodar no mesmo dia não
-- duplica (chave conta+dia); cada rodada soma em cobranca_plano_rodada.
-- ============================================================

SELECT cron.schedule(
  'cobranca-plano-sombra',
  '30 11 * * *',
  $cron$SELECT public.cobranca_plano_gerar();$cron$
);

DO $post$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM cron.job
     WHERE jobname = 'cobranca-plano-sombra' AND active
       AND schedule = '30 11 * * *'
       AND command = 'SELECT public.cobranca_plano_gerar();'
       AND username = 'postgres'
  ) THEN
    RAISE EXCEPTION 'C1 FALHOU: cron cobranca-plano-sombra ausente, inativo ou fora do padrão';
  END IF;
  RAISE NOTICE 'cron cobranca-plano-sombra agendado (11:30 UTC = 08:30 BRT)';
END
$post$;
