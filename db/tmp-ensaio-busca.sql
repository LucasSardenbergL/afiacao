-- Busca avulsa do preço no portal para o pedido DE HOJE que tiver o item (modo sem_preco, disparo manual), pedida pelo
-- founder para segunda 28/12 depois das 6h. O número do pedido muda a cada geração do motor, por isso é achado aqui.
-- Só enfileira a chamada; quem lê e grava é a edge sayerlack-captura-precos. Ela nunca finaliza nem grava pedido.
DO $busca$
DECLARE
  v_sku text := '12232403702';
  v_agora timestamp := now() AT TIME ZONE 'America/Sao_Paulo';
  v_pedido bigint;
  v_req bigint;
BEGIN
  IF v_agora < timestamp '2026-12-27 06:00' OR v_agora >= timestamp '2026-12-29 00:00' THEN
    RAISE EXCEPTION 'BUSCA_FORA_DO_DIA: autorizada só para 28/12/2026 depois das 6h (agora: %)', v_agora;
  END IF;
  SELECT max(t.pedido_id) INTO v_pedido
    FROM public.reposicao_sem_preco_portal_alvo(NULL) t
    JOIN public.pedido_compra_sugerido p ON p.id = t.pedido_id
   WHERE t.sku_codigo_omie = v_sku AND t.impedimento IS NULL AND p.data_ciclo = v_agora::date;
  IF v_pedido IS NULL THEN
    RAISE EXCEPTION 'BUSCA_SEM_ALVO: nenhum pedido de hoje tem este item sem preço';
  END IF;
  SELECT net.http_post(
    url := 'https://fzvklzpomgnyikkfkzai.supabase.co/functions/v1/sayerlack-captura-precos',
    headers := jsonb_build_object(
      'Content-Type', 'application/json',
      'x-cron-secret', (SELECT decrypted_secret FROM vault.decrypted_secrets WHERE name = 'CRON_SECRET' LIMIT 1)
    ),
    body := jsonb_build_object('modo', 'sem_preco', 'empresa', 'oben', 'disparo', 'manual', 'pedido_id', v_pedido),
    timeout_milliseconds := 395000
  ) INTO v_req;
  IF v_req IS NULL THEN RAISE EXCEPTION 'BUSCA_NAO_ENFILEIRADA'; END IF;
  RAISE NOTICE 'BUSCA_PEDIDO=% BUSCA_REQUEST_ID=%', v_pedido, v_req;
END
$busca$;
