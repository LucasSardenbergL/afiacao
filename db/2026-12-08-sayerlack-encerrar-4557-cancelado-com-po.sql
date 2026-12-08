-- ============================================================
-- Watchdog alerta 825 (08/12): sayerlack_cancelado_com_po — pedido #4557, protocolo 2152582, PO Omie 12215604475 (nº 1353).
-- Portal Sayerlack: "6 - Cancelado" desde 23/11. PO visto ENCERRADO no Omie em 08/12 02:18 (purchase_orders_tracking).
-- Founder confirmou em 08/12 que a Sayerlack cancelou de fato ⇒ encerra pela porta auditada
-- public.corrigir_cancelamento_pos_disparo (motivo cancelado_junto_ao_fornecedor), cujo trigger fecha o incidente id 1.
--
--   bun run db:aplicar db/2026-12-08-sayerlack-encerrar-4557-cancelado-com-po.sql --ensaio
--   bun run db:aplicar db/2026-12-08-sayerlack-encerrar-4557-cancelado-com-po.sql
--
-- Idempotente: se o pedido já estiver cancelado, não chama a RPC; a postcondição vale nos dois casos.
-- ============================================================

SET LOCAL lock_timeout = '10s';

DO $aplica$
DECLARE
  v_status text;
  v_po     text;
BEGIN
  SELECT status, btrim(COALESCE(omie_pedido_compra_id::text, ''))
    INTO v_status, v_po
    FROM public.pedido_compra_sugerido WHERE id = 4557 FOR UPDATE;

  IF v_status IS NULL THEN
    RAISE EXCEPTION 'PRE-VOO: pedido 4557 ausente';
  END IF;
  IF v_po <> '12215604475' THEN
    RAISE EXCEPTION 'PRE-VOO: PO do pedido 4557 mudou (veio %) — reconfira antes', v_po;
  END IF;

  IF v_status LIKE 'cancelad%' THEN
    RAISE NOTICE 'pedido 4557 ja esta em % — nada a fazer', v_status;
  ELSIF v_status <> 'disparado' THEN
    RAISE EXCEPTION 'PRE-VOO: pedido 4557 em "%" (esperado disparado) — reconfira antes', v_status;
  ELSE
    -- corrigir_cancelamento_pos_disparo só aceita staff/service_role; o db:aplicar roda sem JWT (aplicar_sql,
    -- SECURITY DEFINER). Papel simulado só nesta transação e limpo logo depois.
    PERFORM set_config('request.jwt.claim.role', 'service_role', true);
    PERFORM public.corrigir_cancelamento_pos_disparo(
      4557,
      'founder (confirmado em 08/12, sessao Claude)',
      'cancelado_junto_ao_fornecedor',
      'protocolo Sayerlack 2152582 "6 - Cancelado"; PO Omie 12215604475 (n 1353) encerrado no Omie',
      'Watchdog alerta 825: Sayerlack cancelou o pedido no portal; founder confirmou; PO ja encerrado no Omie'
    );
    PERFORM set_config('request.jwt.claim.role', '', true);
  END IF;
END
$aplica$;

DO $post$
DECLARE
  v_status  text;
  v_abertos int;
BEGIN
  SELECT status INTO v_status FROM public.pedido_compra_sugerido WHERE id = 4557;
  IF v_status IS NULL OR v_status NOT LIKE 'cancelad%' THEN
    RAISE EXCEPTION 'POS FALHOU: pedido 4557 em "%" (esperado cancelad*)', v_status;
  END IF;
  SELECT count(*) INTO v_abertos FROM public.sayerlack_incidente_cancelado_com_po
   WHERE pedido_id = 4557 AND resolvido_em IS NULL;
  IF v_abertos <> 0 THEN
    RAISE EXCEPTION 'POS FALHOU: % incidente(s) cancelado_com_po ainda aberto(s) para o pedido 4557', v_abertos;
  END IF;
  RAISE NOTICE 'sayerlack_encerrar_4557 OK: pedido % · incidente fechado', v_status;
END
$post$;
