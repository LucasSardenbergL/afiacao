-- Importa do portal Sayerlack o pedido 2157659 — o MESMO pedido do botão "Importar do portal" (body { protocolo }),
-- pelo caminho do cron (x-cron-secret do vault). Recusado às 17:30 de 2026-12-08 pela folga fixa da prova por linha;
-- corrigido no #4561 (edge v1.18-folga-truncamento-litro, DEPLOY CONFIRMADO às 21:4x).
-- A edge é idempotente por protocolo e tudo-ou-nada. O resultado HTTP fica em net._http_response (request_id no NOTICE).
DO $$
DECLARE
  v_id bigint;
BEGIN
  SELECT net.http_post(
    url := 'https://fzvklzpomgnyikkfkzai.supabase.co/functions/v1/sayerlack-importar-pedido-portal',
    headers := jsonb_build_object(
      'Content-Type', 'application/json',
      'x-cron-secret', (SELECT decrypted_secret FROM vault.decrypted_secrets WHERE name = 'CRON_SECRET' LIMIT 1)),
    body := jsonb_build_object('protocolo', '2157659'),
    timeout_milliseconds := 150000)
  INTO v_id;
  IF v_id IS NULL THEN
    RAISE EXCEPTION 'net.http_post não devolveu request_id';
  END IF;
  RAISE NOTICE 'IMPORTAR_2157659_REQUEST_ID=%', v_id;
END $$;
-- RESULTADO (2026-12-08 21:57Z, tentativa #1844, request 20906): HTTP 403 "Importação de pedido do portal é só para staff."
-- A edge não aceita x-cron-secret: nada foi lido nem importado. Reimportar pelo botão (staff) ou pela varredura.
