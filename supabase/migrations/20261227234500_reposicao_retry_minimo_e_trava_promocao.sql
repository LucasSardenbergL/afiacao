-- Três correções da revisão do Codex de 27/12/2026, sobre cópia das funções em produção (27/12/2026).
--
-- 1. Retentativa do portal: pedido barrado pelo mínimo de faturamento sai da fila automática. Era o mais antigo, voltava barrado
--    a cada 15 min e segurava os seguintes por até três dias.
-- 2. Promoções do ciclo: travam os cabeçalhos antes dos itens, na mesma ordem da aplicação do preço do portal.
-- 3. Aprovação pela tela: entrada nova que compara os itens que a pessoa viu com os do pedido, sob trava, e registra a recusa. A
--    comparação já existia na versão de 3 argumentos, mas a tela usava a de 2 (sem comparar), que é quem registra.
--
-- Sem BEGIN/COMMIT: a transação é do executor.

DO $pre$
BEGIN
  PERFORM pg_advisory_xact_lock(hashtext('ddl:sayerlack_retry_orfaos'));
  -- Corpo vivo = o copiado aqui (ou esta migration já aplicada). Outra versão no banco: parar, e não apagar a mudança de alguém.
  IF NOT EXISTS (SELECT 1 FROM pg_proc WHERE oid = to_regprocedure('public.sayerlack_retry_orfaos()')
                   AND (md5(prosrc) = '2a1ef316bab7def72daf0a12888f2505' OR prosrc LIKE '%[MINIMO]%'))
     OR NOT EXISTS (SELECT 1 FROM pg_proc WHERE oid = to_regprocedure('public.aplicar_promocoes_no_ciclo(text,date)')
                   AND (md5(prosrc) = 'ba3a0deefcfde922d346747e10eab40d' OR prosrc LIKE '%[TRAVA]%')) THEN
    RAISE EXCEPTION 'PRE FALHOU: a função em produção mudou desde a cópia';
  END IF;
END
$pre$;

CREATE TEMP TABLE _acl_antes ON COMMIT DROP AS
  SELECT oid, proacl FROM pg_proc WHERE oid IN (to_regprocedure('public.sayerlack_retry_orfaos()'), to_regprocedure('public.aplicar_promocoes_no_ciclo(text,date)'));

CREATE OR REPLACE FUNCTION public.sayerlack_retry_orfaos()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_pedido record;
  v_cron_secret text;
  v_request_id bigint;
  v_url constant text := 'https://fzvklzpomgnyikkfkzai.supabase.co/functions/v1/disparar-pedidos-aprovados';
BEGIN
  IF NOT pg_try_advisory_xact_lock(hashtext('sayerlack_retry_orfaos')) THEN
    RETURN jsonb_build_object('skipped', 'lock_indisponivel');
  END IF;

  SELECT id, COALESCE(portal_tentativas, 0) AS tent, status_envio_portal, aprovado_em
    INTO v_pedido
  FROM public.pedido_compra_sugerido
  WHERE empresa = 'OBEN'
    AND fornecedor_nome ILIKE '%SAYERLACK%'
    AND status IN ('aprovado_aguardando_disparo', 'falha_envio')
    AND status_envio_portal IN ('pendente_envio_portal', 'erro_retentavel')
    AND COALESCE(portal_tentativas, 0) < 3
    AND (portal_proximo_retry_em IS NULL OR portal_proximo_retry_em <= now())
    AND aprovado_em >= now() - INTERVAL '3 days'
    -- [RECOMPRADO] a edge recusa este pedido sem escrever nada: ele voltaria a cada tick e, sendo o mais antigo, seguraria os outros
    AND NOT EXISTS (SELECT 1 FROM public.reposicao_falha_recomprada(ARRAY[pedido_compra_sugerido.id]) r WHERE r.bloqueado)
    -- [PORTAL FECHADO] no fim de semana não há sugestão nova para acusar a recompra: antes do 1º cálculo depois da reabertura o
    -- pedido em falha sairia às 06:00 com a quantidade de antes, sem o motor (06:15) rever a necessidade. Sem cálculo novo, espera.
    AND NOT (status = 'falha_envio'
             AND public.reposicao_portal_fechado_para(empresa, fornecedor_nome,
                   (SELECT max(mr.criado_em) FROM public.reposicao_motor_run mr WHERE mr.empresa = 'OBEN')))
    -- [MINIMO] barrado pelo mínimo de faturamento espera decisão de gente: o cron não manda a autorização, o mesmo pedido
    -- voltaria barrado a cada tick e, sendo o mais antigo, seguraria os outros por até três dias
    AND COALESCE(resposta_canal->>'gate', '') <> 'minimo_faturamento'
  ORDER BY aprovado_em ASC
  LIMIT 1;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('candidatos', 0);
  END IF;

  SELECT decrypted_secret INTO v_cron_secret
  FROM vault.decrypted_secrets WHERE name = 'CRON_SECRET' LIMIT 1;

  SELECT net.http_post(
    url := v_url,
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-cron-secret', v_cron_secret),
    body := jsonb_build_object('empresa', 'OBEN', 'pedido_id', v_pedido.id),
    timeout_milliseconds := 60000
  ) INTO v_request_id;

  INSERT INTO public.sayerlack_retry_motor_log
    (pedido_id, tentativa_no_disparo, status_envio_portal_no_disparo, aprovado_em, request_id)
  VALUES (v_pedido.id, v_pedido.tent, v_pedido.status_envio_portal, v_pedido.aprovado_em, v_request_id);

  RETURN jsonb_build_object('disparado', v_pedido.id, 'tentativa', v_pedido.tent, 'request_id', v_request_id);
END;
$function$;

CREATE OR REPLACE FUNCTION public.aplicar_promocoes_no_ciclo(p_empresa text DEFAULT 'OBEN'::text, p_data_ciclo date DEFAULT ((now() AT TIME ZONE 'America/Sao_Paulo'::text))::date)
 RETURNS TABLE(itens_flat_aplicados integer, itens_forward_buying_aplicados integer, pedidos_afetados integer, economia_total_estimada numeric, pedidos_bloqueados_por_delta integer)
 LANGUAGE plpgsql
 SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_flat int := 0;
  v_fb int := 0;
  v_pedidos int := 0;
  v_economia numeric := 0;
  v_bloqueados int := 0;
BEGIN
  -- [TRAVA] cabeçalhos primeiro, em ordem de id: a mesma ordem da aplicação do preço do portal. Sem isto, a soma do total lia os
  -- itens de antes de um preço que estava entrando e gravava um valor_total menor que a soma dos itens. O bloqueado entra na
  -- lista porque a reavaliação do fim o atualiza: travado só lá, fora de ordem, daria impasse com a aposentadoria do preço.
  PERFORM 1 FROM pedido_compra_sugerido
    WHERE empresa = p_empresa AND data_ciclo = p_data_ciclo AND status IN ('pendente_aprovacao', 'bloqueado_guardrail') AND tipo_ciclo = 'normal'
    ORDER BY id FOR UPDATE;

  -- ========== MODO FLAT: desconto no preço, quantidade inalterada ==========
  WITH aplicados_flat AS (
    UPDATE pedido_compra_item pci
    SET preco_sem_desconto = pci.preco_unitario,
        preco_unitario = pci.preco_unitario * (1 - av.desconto_perc / 100),
        valor_linha = pci.qtde_final * (pci.preco_unitario * (1 - av.desconto_perc / 100)),
        modo_promocao = 'flat',
        promocao_item_id = av.item_id,
        desconto_perc_aplicado = av.desconto_perc,
        economia_estimada_valor = pci.qtde_final * pci.preco_unitario * av.desconto_perc / 100
    FROM v_promocao_avaliacao_hoje av, pedido_compra_sugerido pcs, promocao_campanha pc
    WHERE pcs.id = pci.pedido_id
      AND pc.id = av.campanha_id                                       -- [H2]
      AND pcs.data_ciclo BETWEEN pc.data_inicio AND pc.data_fim        -- [H2] vigência na data do pedido
      AND av.modo_aplicacao = 'flat'
      AND av.empresa = p_empresa
      AND pcs.empresa = p_empresa
      AND pcs.data_ciclo = p_data_ciclo
      AND pcs.status = 'pendente_aprovacao'
      AND pcs.tipo_ciclo = 'normal'                                    -- [H5]
      AND pcs.fornecedor_nome = av.fornecedor_nome                     -- [H1]
      AND pci.sku_codigo_omie = av.sku_codigo_omie::text               -- [H3]
      AND pci.ajustado_humano IS NOT TRUE                              -- [H4]
      AND pci.qtde_final > 0 AND pci.qtde_final < 'Infinity'::numeric   -- [H7b]
      AND pci.modo_promocao IS NULL                                    -- idempotência
      AND pci.preco_portal_captura_id IS NULL AND pci.preco_portal_motivo IS NULL  -- [PORTAL] preço do portal já é o cobrado
    RETURNING pci.id, pci.pedido_id, pci.economia_estimada_valor
  )
  SELECT COUNT(*) INTO v_flat FROM aplicados_flat;

  -- ========== MODO FORWARD BUYING: infla quantidade (nunca rebaixa) ==========
  WITH aplicados_fb AS (
    UPDATE pedido_compra_item pci
    SET qtde_sem_promocao = pci.qtde_final,                            -- [H6] baseline real
        qtde_final = GREATEST(av.qtde_com_desconto, pci.qtde_final),   -- [H6] nunca rebaixa o mínimo/ajuste
        valor_linha = GREATEST(av.qtde_com_desconto, pci.qtde_final) * pci.preco_unitario * (1 - av.desconto_perc / 100),
        preco_sem_desconto = pci.preco_unitario,
        preco_unitario = pci.preco_unitario * (1 - av.desconto_perc / 100),
        modo_promocao = 'forward_buying',
        promocao_item_id = av.item_id,
        desconto_perc_aplicado = av.desconto_perc,
        economia_estimada_valor = GREATEST(av.qtde_com_desconto, pci.qtde_final) * pci.preco_unitario * av.desconto_perc / 100  -- [H6]
    FROM v_promocao_avaliacao_hoje av, pedido_compra_sugerido pcs, promocao_campanha pc
    WHERE pcs.id = pci.pedido_id
      AND pc.id = av.campanha_id                                       -- [H2]
      AND pcs.data_ciclo BETWEEN pc.data_inicio AND pc.data_fim        -- [H2]
      AND av.modo_aplicacao = 'forward_buying'
      AND av.empresa = p_empresa
      AND pcs.empresa = p_empresa
      AND pcs.data_ciclo = p_data_ciclo
      AND pcs.status = 'pendente_aprovacao'
      AND pcs.tipo_ciclo = 'normal'                                    -- [H5]
      AND pcs.fornecedor_nome = av.fornecedor_nome                     -- [H1]
      AND pci.sku_codigo_omie = av.sku_codigo_omie::text               -- [H3]
      AND pci.ajustado_humano IS NOT TRUE                              -- [H4]
      AND pci.modo_promocao IS NULL
      AND pci.preco_portal_captura_id IS NULL AND pci.preco_portal_motivo IS NULL  -- [PORTAL] preço do portal já é o cobrado
      AND av.qtde_com_desconto > 0 AND av.qtde_com_desconto < 'Infinity'::numeric  -- [H7]
      AND pci.qtde_final > 0 AND pci.qtde_final < 'Infinity'::numeric   -- [H7b]
      AND pci.qtde_final >= COALESCE(av.qtde_base, 0)                  -- [H7]
    RETURNING pci.id, pci.pedido_id, pci.economia_estimada_valor
  )
  SELECT COUNT(*) INTO v_fb FROM aplicados_fb;

  -- Conta pedidos afetados e soma economia (estado do ciclo)
  SELECT COUNT(DISTINCT pedido_id), COALESCE(SUM(economia_estimada_valor), 0)
  INTO v_pedidos, v_economia
  FROM pedido_compra_item
  WHERE pedido_id IN (
      SELECT id FROM pedido_compra_sugerido
      WHERE empresa = p_empresa AND data_ciclo = p_data_ciclo AND tipo_ciclo = 'normal'  -- [H5]
    )
    AND modo_promocao IS NOT NULL;

  -- Recalcula valor_total dos pedidos afetados
  UPDATE pedido_compra_sugerido pcs
  SET valor_total = (
      SELECT COALESCE(SUM(valor_linha), 0)
      FROM pedido_compra_item
      WHERE pedido_id = pcs.id
    )
  WHERE pcs.empresa = p_empresa
    AND pcs.data_ciclo = p_data_ciclo
    AND pcs.status = 'pendente_aprovacao'
    AND pcs.tipo_ciclo = 'normal'                                      -- [H5]
    AND EXISTS (
      SELECT 1 FROM pedido_compra_item pci
      WHERE pci.pedido_id = pcs.id AND pci.modo_promocao IS NOT NULL
    );

  -- Reavalia guardrail de delta — só para pedidos inflados por forward_buying
  WITH reavaliacao AS (
    UPDATE pedido_compra_sugerido pcs
    SET delta_vs_anterior_perc = CASE
          WHEN pcs.pedido_anterior_valor > 0
          THEN ROUND(((pcs.valor_total - pcs.pedido_anterior_valor) / pcs.pedido_anterior_valor * 100)::numeric, 1)
          ELSE NULL END,
        status = CASE
          WHEN pcs.pedido_anterior_valor > 0
            AND pcs.valor_total / NULLIF(pcs.pedido_anterior_valor, 0) > 1 + (
              (SELECT fh.delta_max_perc FROM fornecedor_habilitado_reposicao fh
               WHERE fh.empresa = pcs.empresa AND fh.fornecedor_nome = pcs.fornecedor_nome) / 100.0
            )
          THEN 'bloqueado_guardrail'
          ELSE pcs.status END,
        mensagem_bloqueio = CASE
          WHEN pcs.pedido_anterior_valor > 0
            AND pcs.valor_total / NULLIF(pcs.pedido_anterior_valor, 0) > 1 + (
              (SELECT fh.delta_max_perc FROM fornecedor_habilitado_reposicao fh
               WHERE fh.empresa = pcs.empresa AND fh.fornecedor_nome = pcs.fornecedor_nome) / 100.0
            )
          THEN 'Variação acima do delta máximo — forward buying promocional inflou pedido, revisar'
          ELSE pcs.mensagem_bloqueio END
    WHERE pcs.empresa = p_empresa
      AND pcs.data_ciclo = p_data_ciclo
      AND pcs.status IN ('pendente_aprovacao', 'bloqueado_guardrail')
      AND pcs.tipo_ciclo = 'normal'                                    -- [H5]
      AND EXISTS (
        SELECT 1 FROM pedido_compra_item pci
        WHERE pci.pedido_id = pcs.id AND pci.modo_promocao = 'forward_buying'
      )
    RETURNING id, status
  )
  SELECT COUNT(*) FILTER (WHERE status = 'bloqueado_guardrail') INTO v_bloqueados FROM reavaliacao;

  RETURN QUERY SELECT v_flat, v_fb, v_pedidos, v_economia, v_bloqueados;
END;
$function$;

-- Mesma forma da entrada de 2 argumentos: delega e registra a recusa. Lista ausente ou vazia não passa: seria aprovar sem conferir.
CREATE OR REPLACE FUNCTION public.aprovar_pedido_conferido(p_pedido_id bigint, p_usuario text, p_itens_vistos jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_res jsonb;
BEGIN
  IF auth.uid() IS NOT NULL AND NOT private.cap_compras_ler(auth.uid()) THEN
    RAISE EXCEPTION 'Acesso negado: requer capacidade de compras' USING ERRCODE = '42501';
  END IF;
  -- Sem número não segue: a aposentadoria abaixo, com nulo, vale para TODOS os pedidos.
  IF p_pedido_id IS NULL THEN
    v_res := jsonb_build_object('error', 'pedido não encontrado');
  ELSIF p_itens_vistos IS NULL OR jsonb_typeof(p_itens_vistos) IS DISTINCT FROM 'array' OR jsonb_array_length(p_itens_vistos) = 0 THEN
    v_res := jsonb_build_object('error', 'itens conferidos ausentes: recarregue a tela');
  ELSE
    -- Preço lido em condição que já mudou sai aqui, com o pedido travado; a comparação abaixo então recusa. Cobre o preço que
    -- outra transação gravava enquanto a condição nova entrava, que o gatilho da leitura não enxerga.
    PERFORM public.reposicao_aposentar_preco_portal(p_pedido_id);
    v_res := public.aprovar_pedido_sugerido(p_pedido_id, p_usuario, p_itens_vistos);
  END IF;
  -- O registro não pode mudar a resposta: id nulo fica de fora, e falha ao registrar vira aviso no log do servidor.
  IF v_res ? 'error' AND p_pedido_id IS NOT NULL THEN
    BEGIN
      PERFORM private.registrar_evento_pedido_sugerido(p_pedido_id, 'aprovacao_recusada', p_usuario, jsonb_build_object('erro', v_res -> 'error'));
    EXCEPTION WHEN OTHERS THEN
      RAISE WARNING 'aprovar_pedido_conferido: recusa do pedido % sem trilha (% %)', p_pedido_id, SQLSTATE, SQLERRM;
    END;
  END IF;
  RETURN v_res;
END;
$function$;
REVOKE ALL ON FUNCTION public.aprovar_pedido_conferido(bigint, text, jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.aprovar_pedido_conferido(bigint, text, jsonb) TO authenticated, service_role;

DO $post$
BEGIN
  IF has_function_privilege('anon', 'public.aprovar_pedido_conferido(bigint,text,jsonb)', 'EXECUTE')
     OR NOT has_function_privilege('authenticated', 'public.aprovar_pedido_conferido(bigint,text,jsonb)', 'EXECUTE') THEN
    RAISE EXCEPTION 'POST FALHOU: permissão da aprovação conferida';
  END IF;
  IF (SELECT count(*) FROM pg_proc p JOIN _acl_antes a USING (oid) WHERE p.proacl IS NOT DISTINCT FROM a.proacl) IS DISTINCT FROM 2 THEN
    RAISE EXCEPTION 'POST FALHOU: permissão de uma das funções mudou';
  END IF;
  IF (SELECT count(*) FROM pg_proc p JOIN _acl_antes a USING (oid) WHERE p.prosrc LIKE '%[MINIMO]%' OR p.prosrc LIKE '%[TRAVA]%') IS DISTINCT FROM 2 THEN
    RAISE EXCEPTION 'POST FALHOU: corpo antigo';
  END IF;
END
$post$;
