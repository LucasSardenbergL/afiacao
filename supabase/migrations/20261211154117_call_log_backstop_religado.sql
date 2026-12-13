-- ============================================================
-- call_log — religa o backstop de linhas presas em 'ringing'
-- Plano: docs/superpowers/plans/2026-12-11-telefonia-central-melhorias.md (Tarefa 1.3, item A3)
--
-- O job `call-log-missed-backstop` foi PAUSADO pelo M-16 (20261012203227_crons_modulos_congelados)
-- quando a telefonia estava congelada: 1.440 runs/dia de UPDATE sem alvo. A telefonia saiu do
-- congelamento em 2026-11-25 (piloto). O front (#4599) já não grava call_log antes de ramal e
-- microfone, mas aba fechada / queda no meio do toque ainda deixam a linha 'ringing' para sempre —
-- e o histórico passa a mentir ("tocando" de ontem). Este job é a rede para esse resto.
--
-- Agenda: a cada 5 min (não mais a cada minuto). O corte de 90s do comando não muda; a linha presa
-- fica no máximo ~6,5 min em 'ringing' em vez de ~2,5 — aceitável para histórico, e 288 runs/dia.
-- O COMANDO não é tocado: só agenda e ativação (alter_job com command NULL preserva o comando).
--
-- Caminho: bun run db:aplicar (o executor fornece a transação — este arquivo NÃO leva BEGIN/COMMIT).
-- Idempotente: re-rodar re-afirma o mesmo estado.
-- Prova: db/test-call-log-backstop-religado.sh
-- ============================================================

DO $m$
DECLARE
  v_jobid bigint;
BEGIN
  SELECT jobid INTO v_jobid FROM cron.job WHERE jobname = 'call-log-missed-backstop';
  IF v_jobid IS NULL THEN
    RAISE EXCEPTION 'BACKSTOP_AUSENTE: job call-log-missed-backstop não existe — esta migration só religa, não recria (ver 20260523120000_call_log.sql)';
  END IF;
  PERFORM cron.alter_job(v_jobid, schedule := '*/5 * * * *', active := true);
END
$m$;

DO $post$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM cron.job
     WHERE jobname = 'call-log-missed-backstop'
       AND active
       AND schedule = '*/5 * * * *'
       AND command LIKE '%UPDATE public.call_log%'
       AND command LIKE '%status = ''ringing''%'
       AND command LIKE '%interval ''90 seconds''%'
  ) THEN
    RAISE EXCEPTION 'POST_BACKSTOP_FALHOU: job não ficou ativo em */5 com o comando de fechar ringing>90s — linhas presas seguem mentindo no histórico';
  END IF;
  RAISE NOTICE 'backstop religado: */5, ativo, comando preservado';
END
$post$;
