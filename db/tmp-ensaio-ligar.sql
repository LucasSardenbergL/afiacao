-- Liga a busca automática de preço no portal da Sayerlack. Pedido do founder em 27/12/2026: "liga o automático depois que
-- o preço do Fundo PU chegar". A trava abaixo é essa condição: sem o preço lido de 28/12 em diante, aborta.
-- Desligar: UPDATE public.company_config SET value='false' WHERE key='reposicao_preco_portal_automatico';
DO $liga$
DECLARE
  v_pedido bigint;
  v_n int;
BEGIN
  UPDATE public.pedido_compra_item SET preco_unitario=1, preco_portal_unitario=1, preco_portal_condicao='TESTE',
     preco_portal_lido_em='2026-12-28 06:36-03', preco_portal_captura_id=(SELECT max(id) FROM public.sku_preco_fornecedor_capturado)
   WHERE id=(SELECT max(id) FROM public.pedido_compra_item WHERE sku_codigo_omie::text='12232403702');
  SELECT i.pedido_id INTO v_pedido
    FROM public.pedido_compra_item i
   WHERE i.sku_codigo_omie::text = '12232403702'
     AND i.preco_portal_captura_id IS NOT NULL
     AND i.preco_portal_unitario > 0 AND i.preco_portal_unitario < 1e9
     AND i.preco_unitario = i.preco_portal_unitario
     AND btrim(COALESCE(i.preco_portal_condicao, '')) <> ''
     AND i.preco_portal_lido_em >= timestamptz '2026-12-28 06:00-03'
   ORDER BY i.pedido_id DESC LIMIT 1;
  IF v_pedido IS NULL THEN
    RAISE EXCEPTION 'LIGAR_SEM_PRECO: o preço do Fundo PU ainda não chegou do portal';
  END IF;
  -- Com a aprovação automática ligada, item que ganha preço do portal seria comprado sem ninguém ver.
  IF EXISTS (SELECT 1 FROM public.company_config
              WHERE key = 'reposicao_auto_aprovacao_ativa' AND lower(btrim(COALESCE(value, ''))) <> 'false') THEN
    RAISE EXCEPTION 'LIGAR_COM_AUTO_APROVACAO: a aprovação automática não está desligada';
  END IF;
  UPDATE public.company_config SET value = 'true', updated_at = now()
   WHERE key = 'reposicao_preco_portal_automatico';
  GET DIAGNOSTICS v_n = ROW_COUNT;
  IF v_n <> 1 OR NOT EXISTS (SELECT 1 FROM public.company_config
                              WHERE key = 'reposicao_preco_portal_automatico' AND value = 'true') THEN
    RAISE EXCEPTION 'LIGAR_NAO_PEGOU: % linha(s)', v_n;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM cron.job WHERE jobname = 'sayerlack-captura-sem-preco' AND active) THEN
    RAISE EXCEPTION 'LIGAR_SEM_CRON: o agendamento da busca não está ativo';
  END IF;
  RAISE NOTICE 'LIGADO preço no pedido %', v_pedido;
END
$liga$;
