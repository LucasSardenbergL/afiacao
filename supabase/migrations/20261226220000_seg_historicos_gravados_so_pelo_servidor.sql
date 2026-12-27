-- Históricos que só o servidor grava deixam de ser reescrevíveis por quem está logado (pendência 4 do PR #4858, recortada
-- às tabelas em que a escrita da equipe não tem uso nenhum).
--
-- Antes: escrita liberada para logado em cinco históricos (FOR ALL; em omie_webhook_events, uma policy por comando). Pela API, sem passar por tela:
--   • sync_reprocess_log — qualquer employee alterava ou apagava. É onde fica a prova durável de cada disparo de compra
--     (disparar-pedidos-aprovados grava metadata.resultados[], com override_minimo) e o que _data_health_compute lê;
--   • sku_leadtime_history — quem tem cap_compras_escrever. gerar_pedidos_sugeridos_ciclo lê esta tabela;
--   • health_score_history e priority_score_log — qualquer employee. Histórico do cálculo de score;
--   • omie_webhook_events — qualquer employee. Eventos recebidos do Omie.
-- Agora: nas quatro primeiras a policy FOR ALL vira FOR SELECT com o MESMO predicado; em omie_webhook_events as de INSERT,
--   UPDATE e DELETE saem e a de SELECT, que já existia, fica. Quem lia continua lendo. INSERT logado é recusado (42501);
--   UPDATE e DELETE logados não alcançam linha nenhuma.
--
-- Quem grava (código e pg_proc de prod, 2026-12-26): sync-reprocess, omie-sync-status-produtos, gerar-pedidos-diario,
--   disparar-pedidos-aprovados, omie-sync-sku-items, calculate-scores e omie-webhook, todas com service_role (BYPASSRLS); e as funções
--   recomputar_leadtime_derivado e expurgar_scores_antigos, que authenticated não executa. Nenhuma tela grava nas cinco.
-- Fora: históricos que só master altera, os que uma tela atualiza (acoes_execucoes, call_log, eventos_outlier) e os sem linha.
-- Prova: db/test-seg-historicos-so-servidor.sh. Sem BEGIN/COMMIT: a transação é do executor (bun run db:aplicar).

SET LOCAL lock_timeout = '5s';

LOCK TABLE public.sync_reprocess_log, public.sku_leadtime_history, public.health_score_history, public.priority_score_log,
  public.omie_webhook_events IN ACCESS EXCLUSIVE MODE;

DO $pre$
DECLARE
  v_extra text;
BEGIN
  -- Só as policies conhecidas (as de hoje, ou as desta migration numa reaplicação). Outra = alguém mexeu no meio.
  SELECT string_agg(tablename || '.' || policyname, ', ') INTO v_extra
  FROM pg_policies
  WHERE schemaname = 'public'
    AND tablename IN ('sync_reprocess_log', 'sku_leadtime_history', 'health_score_history', 'priority_score_log', 'omie_webhook_events')
    AND policyname NOT IN ('Staff can manage reprocess logs', 'staff_sku_leadtime_history_all',
                           'staff_sku_leadtime_history_select', 'service_all_sku_leadtime_history',
                           'Staff can manage health history', 'Staff can manage priority log',
                           'service_all_omie_webhook_events', 'staff_omie_webhook_events_select',
                           'staff_omie_webhook_events_insert', 'staff_omie_webhook_events_update', 'staff_omie_webhook_events_delete',
                           'sync_reprocess_log_select_staff', 'sku_leadtime_history_select_compras',
                           'health_score_history_select_staff', 'priority_score_log_select_staff');
  IF v_extra IS NOT NULL THEN
    RAISE EXCEPTION 'PRE: policy desconhecida nos historicos: %', v_extra;
  END IF;
END
$pre$;

DROP POLICY IF EXISTS "Staff can manage reprocess logs" ON public.sync_reprocess_log;
DROP POLICY IF EXISTS sync_reprocess_log_select_staff ON public.sync_reprocess_log;
CREATE POLICY sync_reprocess_log_select_staff ON public.sync_reprocess_log FOR SELECT TO authenticated
  USING ((SELECT public.has_role(auth.uid(), 'master'::public.app_role)) OR (SELECT public.has_role(auth.uid(), 'employee'::public.app_role)));

DROP POLICY IF EXISTS staff_sku_leadtime_history_all ON public.sku_leadtime_history;
DROP POLICY IF EXISTS sku_leadtime_history_select_compras ON public.sku_leadtime_history;
CREATE POLICY sku_leadtime_history_select_compras ON public.sku_leadtime_history FOR SELECT TO authenticated
  USING ((SELECT private.cap_compras_escrever((SELECT auth.uid()))));

DROP POLICY IF EXISTS "Staff can manage health history" ON public.health_score_history;
DROP POLICY IF EXISTS health_score_history_select_staff ON public.health_score_history;
CREATE POLICY health_score_history_select_staff ON public.health_score_history FOR SELECT TO authenticated
  USING ((SELECT public.has_role(auth.uid(), 'master'::public.app_role)) OR (SELECT public.has_role(auth.uid(), 'employee'::public.app_role)));

DROP POLICY IF EXISTS "Staff can manage priority log" ON public.priority_score_log;
DROP POLICY IF EXISTS priority_score_log_select_staff ON public.priority_score_log;
CREATE POLICY priority_score_log_select_staff ON public.priority_score_log FOR SELECT TO authenticated
  USING ((SELECT public.has_role(auth.uid(), 'master'::public.app_role)) OR (SELECT public.has_role(auth.uid(), 'employee'::public.app_role)));

DROP POLICY IF EXISTS staff_omie_webhook_events_insert ON public.omie_webhook_events;
DROP POLICY IF EXISTS staff_omie_webhook_events_update ON public.omie_webhook_events;
DROP POLICY IF EXISTS staff_omie_webhook_events_delete ON public.omie_webhook_events;

DO $pos$
DECLARE
  t text;
  v_escreve text;
BEGIN
  FOREACH t IN ARRAY ARRAY['sync_reprocess_log', 'sku_leadtime_history', 'health_score_history', 'priority_score_log', 'omie_webhook_events'] LOOP
    IF NOT (SELECT relrowsecurity FROM pg_class WHERE oid = ('public.' || t)::regclass) THEN
      RAISE EXCEPTION 'POS: % sem RLS ligada', t;
    END IF;
    SELECT string_agg(policyname, ', ') INTO v_escreve FROM pg_policies
    WHERE schemaname = 'public' AND tablename = t AND permissive = 'PERMISSIVE' AND cmd <> 'SELECT' AND roles <> '{service_role}';
    IF v_escreve IS NOT NULL THEN
      RAISE EXCEPTION 'POS: % ainda gravavel por logado via %', t, v_escreve;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_policies WHERE schemaname = 'public' AND tablename = t AND cmd = 'SELECT'
                     AND policyname IN ('sync_reprocess_log_select_staff', 'sku_leadtime_history_select_compras',
                                        'health_score_history_select_staff', 'priority_score_log_select_staff',
                                        'staff_omie_webhook_events_select')
                     AND roles = '{authenticated}') THEN
      RAISE EXCEPTION 'POS: % sem a policy de leitura', t;
    END IF;
  END LOOP;
  IF NOT (SELECT rolbypassrls FROM pg_roles WHERE rolname = 'service_role') THEN
    RAISE EXCEPTION 'POS: service_role sem BYPASSRLS, as edges deixariam de gravar';
  END IF;
END
$pos$;
