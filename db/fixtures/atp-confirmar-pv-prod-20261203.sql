-- Corpo de PROD de public.atp_confirmar_pv, capturado por psql-ro (pg_get_functiondef) em 2026-12-03 para
-- db/test-pedido-recibo-conta.sh: confirmar_recibo a chama na MESMA transação. Pré-requisito do teste, não sob teste.
CREATE OR REPLACE FUNCTION public.atp_confirmar_pv(p_sales_order_id uuid, p_account text, p_omie_pedido_id bigint, p_omie_numero_pedido text, p_omie_payload jsonb, p_omie_response jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_ck uuid;
  v_lock record;
  v_n_so integer;
  v_n_res integer;
  v_reconciliado boolean := COALESCE(p_omie_response->>'reconciled', '') = 'true';
  v_det jsonb;
  v_pv jsonb;            -- {sku: quantidade} do PV no Omie, agregado por SKU
  v_legivel boolean;     -- NULL = não se aplica (envio normal ou conta sem reserva)
  v_cks uuid[];
  v_cks_sob_lock uuid[];
  v_expira timestamptz;
  v_aj record;
  v_ajustes jsonb := '[]'::jsonb;
  v_falha text;
BEGIN
  -- Defesa em profundidade: o EXECUTE já é só de service_role (REVOKE da 3.1).
  IF auth.role() IS DISTINCT FROM 'service_role' THEN
    RAISE EXCEPTION 'atp_confirmar_pv é exclusiva do edge (service_role)'
      USING ERRCODE = '42501';
  END IF;
  IF p_sales_order_id IS NULL THEN
    RAISE EXCEPTION 'p_sales_order_id é obrigatório' USING ERRCODE = '22023';
  END IF;
  IF p_account IS NULL OR btrim(p_account) = '' THEN
    RAISE EXCEPTION 'p_account é obrigatório' USING ERRCODE = '22023';
  END IF;
  IF p_omie_pedido_id IS NULL OR p_omie_pedido_id <= 0 THEN
    RAISE EXCEPTION 'p_omie_pedido_id inválido: %', p_omie_pedido_id USING ERRCODE = '22023';
  END IF;

  -- Itens do PV reconciliado, lidos da resposta do ConsultarPedido. Só o pool
  -- oben reserva. Qualquer item fora do formato (código não inteiro positivo,
  -- quantidade não numérica ou ≤ 0, soma fora do domínio da reserva) torna a
  -- leitura INTEIRA ilegível: ajustar metade seria fabricar reserva.
  IF v_reconciliado AND p_account = 'oben' THEN
    v_det := COALESCE(p_omie_response #> '{consulta,pedido_venda_produto,det}',
                      p_omie_response #> '{consulta,det}');
    -- CASE (não AND): jsonb_array_length/jsonb_array_elements LANÇAM sobre
    -- não-array, e um erro aqui desfaria o write-back de um PV que existe.
    v_legivel := CASE
      WHEN COALESCE(jsonb_typeof(v_det), '') <> 'array' THEN false
      WHEN jsonb_array_length(v_det) = 0 THEN false
      ELSE NOT EXISTS (
        SELECT 1 FROM jsonb_array_elements(v_det) e
         WHERE NOT (
           CASE WHEN COALESCE(e #>> '{produto,codigo_produto}', '') !~ '^[0-9]{1,18}$' THEN false
                WHEN jsonb_typeof(e #> '{produto,quantidade}') IS DISTINCT FROM 'number' THEN false
                ELSE (e #>> '{produto,quantidade}')::numeric > 0 END))
    END;
    IF v_legivel THEN
      -- Item que o Omie não baixa do estoque (nao_movimentar_estoque = 'S') não
      -- é reservado. PV só com esses itens ⇒ {} (o pedido não compromete estoque).
      SELECT COALESCE(jsonb_object_agg(s.sku::text, s.qtd), '{}'::jsonb),
             COALESCE(bool_and(s.sku > 0 AND s.qtd > 0 AND s.qtd <= 1000000), true)
        INTO v_pv, v_legivel
        FROM (SELECT (e #>> '{produto,codigo_produto}')::bigint AS sku,
                     sum((e #>> '{produto,quantidade}')::numeric) AS qtd
                FROM jsonb_array_elements(v_det) e
               WHERE COALESCE(e #>> '{inf_adic,nao_movimentar_estoque}', 'N') <> 'S'
               GROUP BY 1) s;
    END IF;
    IF NOT v_legivel THEN
      v_pv := NULL;
    END IF;
  END IF;

  -- O ajuste só existe sobre reserva viva do pedido, num checkout só (o índice
  -- único da reserva é por checkout; dois checkouts no mesmo pedido = estado
  -- que nenhum writer produz, e então não se ajusta nada).
  SELECT array_agg(DISTINCT r.checkout_id ORDER BY r.checkout_id)
    INTO v_cks
    FROM public.estoque_reservas r
   WHERE r.sales_order_id = p_sales_order_id AND r.status = 'ativa';

  -- Serialização com reservar_estoque, na MESMA ordem global dele: checkout(s)
  -- primeiro, depois SKUs em ordem crescente, mesmo namespace. O conjunto de
  -- SKUs inclui os do PV: o ajuste pode CRIAR reserva de SKU que o pedido não
  -- tinha.
  FOREACH v_ck IN ARRAY COALESCE(v_cks, '{}'::uuid[])
  LOOP
    PERFORM pg_advisory_xact_lock(hashtextextended('atp:checkout:' || v_ck::text, 0));
  END LOOP;
  FOR v_lock IN
    SELECT DISTINCT x.pool, x.sku
      FROM (SELECT r.pool, r.omie_codigo_produto AS sku
              FROM public.estoque_reservas r
             WHERE r.sales_order_id = p_sales_order_id AND r.status = 'ativa'
            UNION
            SELECT 'oben', k::bigint
              FROM jsonb_object_keys(COALESCE(v_pv, '{}'::jsonb)) k) x
     ORDER BY x.sku, x.pool
  LOOP
    PERFORM pg_advisory_xact_lock(hashtextextended('atp:sku:' || v_lock.pool || ':' || v_lock.sku::text, 0));
  END LOOP;

  -- Releitura SOB o lock (Codex 3.3): a leitura acima foi feita antes de esperar
  -- o lock do checkout; uma substituição concorrente pode ter trocado o conjunto.
  SELECT array_agg(DISTINCT r.checkout_id ORDER BY r.checkout_id), max(r.expira_em)
    INTO v_cks_sob_lock, v_expira
    FROM public.estoque_reservas r
   WHERE r.sales_order_id = p_sales_order_id AND r.status = 'ativa';
  IF v_pv IS NOT NULL
     AND (v_cks_sob_lock IS DISTINCT FROM v_cks OR COALESCE(array_length(v_cks_sob_lock, 1), 0) <> 1) THEN
    v_pv := NULL;
  END IF;

  UPDATE public.sales_orders
     SET omie_pedido_id = p_omie_pedido_id,
         omie_numero_pedido = p_omie_numero_pedido,
         omie_payload = p_omie_payload,
         omie_response = p_omie_response,
         status = 'enviado'
   WHERE id = p_sales_order_id
     AND account = p_account;
  GET DIAGNOSTICS v_n_so = ROW_COUNT;
  IF v_n_so <> 1 THEN
    RAISE EXCEPTION 'write-back do PV % não casou exatamente 1 linha (id=%, account=%)',
      p_omie_pedido_id, p_sales_order_id, p_account
      USING ERRCODE = 'P0002';
  END IF;

  -- #1: a reserva passa a ser a do PV. ANTES do carimbo: a reserva criada
  -- aqui nasce sem par (o trigger write-once exige) e é carimbada abaixo.
  -- Subtransação: o ajuste pode falhar; o write-back acima NÃO.
  IF v_pv IS NOT NULL THEN
    BEGIN
      FOR v_aj IN
        SELECT COALESCE(r.sku, p.sku) AS sku, r.id, r.quantidade AS antes, p.qtd AS depois
          FROM (SELECT er.id, er.omie_codigo_produto AS sku, er.quantidade
                  FROM public.estoque_reservas er
                 WHERE er.sales_order_id = p_sales_order_id AND er.status = 'ativa'
                   AND er.pool = 'oben') r
          FULL JOIN (SELECT k::bigint AS sku, (v_pv ->> k)::numeric AS qtd
                       FROM jsonb_object_keys(v_pv) k) p ON p.sku = r.sku
         WHERE r.quantidade IS DISTINCT FROM p.qtd
         ORDER BY 1
      LOOP
        IF v_aj.id IS NULL THEN
          INSERT INTO public.estoque_reservas
            (pool, omie_codigo_produto, quantidade, checkout_id, sales_order_id,
             status, expira_em, motivo)
          VALUES
            ('oben', v_aj.sku, v_aj.depois, v_cks_sob_lock[1], p_sales_order_id,
             'ativa', v_expira, 'pv_divergente: item do PV no Omie sem reserva');
        ELSIF v_aj.depois IS NULL THEN
          UPDATE public.estoque_reservas
             SET status = 'liberada',
                 motivo = 'pv_divergente: SKU fora do PV no Omie',
                 atualizado_em = now()
           WHERE id = v_aj.id;
        ELSE
          UPDATE public.estoque_reservas
             SET quantidade = v_aj.depois,
                 atualizado_em = now()
           WHERE id = v_aj.id;
        END IF;
        v_ajustes := v_ajustes || jsonb_build_object(
          'sku', v_aj.sku, 'antes', COALESCE(v_aj.antes, 0), 'depois', COALESCE(v_aj.depois, 0));
      END LOOP;
    EXCEPTION WHEN OTHERS THEN
      -- desfaz SÓ o ajuste; a reserva fica a do carrinho e a falha é exposta
      v_ajustes := '[]'::jsonb;
      v_falha := SQLSTATE || ': ' || SQLERRM;
    END;
  END IF;

  -- Carimba SÓ as ativas: reserva já encerrada (expirada/liberada/consumida)
  -- continua encerrada — o cálculo exige 'ativa' e a fase 3 já travou que
  -- expirada não ressuscita (assert A5). O trigger write-once barra PID trocado.
  UPDATE public.estoque_reservas r
     SET omie_pedido_id = p_omie_pedido_id,
         omie_account = p_account,
         atualizado_em = now()
   WHERE r.sales_order_id = p_sales_order_id
     AND r.status = 'ativa';
  GET DIAGNOSTICS v_n_res = ROW_COUNT;

  IF jsonb_array_length(v_ajustes) > 0 OR v_falha IS NOT NULL THEN
    INSERT INTO public.atp_decisoes
      (sales_order_id, checkout_id, pool, account, decisao, contexto, enforcement, atp_snapshot)
    VALUES
      (p_sales_order_id, v_cks_sob_lock[1], 'oben', p_account,
       CASE WHEN v_falha IS NULL THEN 'reservado' ELSE 'verificacao_indisponivel' END,
       'reconciliacao', true,
       jsonb_build_object('reserva_ajustada', v_falha IS NULL,
                          'omie_pedido_id', p_omie_pedido_id,
                          'ajustes', v_ajustes,
                          'ajuste_falhou', v_falha));
  END IF;

  RETURN jsonb_build_object('ok', true,
                            'sales_order_id', p_sales_order_id,
                            'omie_pedido_id', p_omie_pedido_id,
                            'reservas_firmadas', v_n_res,
                            'pv_itens_legiveis', v_legivel,
                            'reserva_ajustada', jsonb_array_length(v_ajustes) > 0,
                            'ajuste_falhou', v_falha,
                            'ajustes', v_ajustes);
END;
$function$

;

-- private.cap_pedido_escrever (prod, 2026-12-03)
CREATE OR REPLACE FUNCTION private.cap_pedido_escrever(_uid uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  SELECT COALESCE(
    _uid IS NOT NULL AND (
      public.has_role(_uid, 'master'::public.app_role)
      OR public.has_role(_uid, 'employee'::public.app_role)
    ), false);
$function$

;
