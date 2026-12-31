-- 2ª tentativa: a 1ª parou antes do login (a página do portal não abriu em 30 s).
-- Busca avulsa de preço no portal para UM pedido sugerido (modo sem_preco, disparo manual), pedida pelo founder.
-- Só enfileira a chamada; quem lê e grava é a edge sayerlack-captura-precos v2.0. Ela nunca finaliza nem grava pedido.
-- Re-rodar é seguro: a edge recusa rodada concorrente e não mexe em item que já tem preço.
DO $busca$
DECLARE
  v_pedido bigint := 5821;
  v_req bigint;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.reposicao_sem_preco_portal_skus(false, ARRAY[v_pedido])) THEN
    RAISE EXCEPTION 'BUSCA_SEM_ALVO: o pedido não tem item da Sayerlack sem preço a buscar';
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
  RAISE NOTICE 'BUSCA_REQUEST_ID=%', v_req;
END
$busca$;
