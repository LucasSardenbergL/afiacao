-- ============================================================================
-- Dados que alimentam o motor de compras: escrita só do MASTER (2026-12-23)
-- ============================================================================
-- Continuação do lote 8 do scanner. Lá o funcionário deixou de alterar o PEDIDO; aqui deixa de alterar o que o
-- motor lê para gerar o pedido (estoque, parâmetros, preços, promoções, embalagem, prazos). Sem isto, ligar
-- reposicao_auto_aprovacao_ativa daria a ele o pedido de volta, por dentro do cálculo.
--
--   1. 18 tabelas: INSERT/UPDATE/DELETE por private.cap_compras_escrever. A leitura de staff não muda.
--   2. sku_leadtime_history e purchase_orders_tracking tinham UMA policy ALL de staff, que também dava a leitura:
--      a ALL passa a master e nasce uma policy só de SELECT com o predicado de staff.
--   3. 4 RPCs SECURITY DEFINER que gravam nesses dados com gate de staff: o gate passa a master (cron e
--      service_role seguem onde já passavam). O resto do corpo é o de produção, byte a byte.
--
-- Edges e crons gravam como service_role/postgres e não passam por estas policies.
-- Em produção nenhuma linha dessas tabelas tem autoria de funcionário (medido por id e por e-mail).
-- SEM envelope BEGIN/COMMIT: a transação é do `bun run db:aplicar`. Nada de dado é apagado.
-- ============================================================================

SET LOCAL lock_timeout = '5s';

-- ─── TRAVA: segura cada função antes de a PRE ler o corpo vivo ───
DO $trava$
BEGIN
  IF to_regprocedure('public.consolidar_demanda_sku(text,text,text)') IS NOT NULL THEN
    ALTER FUNCTION public.consolidar_demanda_sku(text,text,text) VOLATILE;
  END IF;
  IF to_regprocedure('public.converter_sugestao_em_campanha_flat(bigint,numeric,numeric,text,date,text,text,text,text)') IS NOT NULL THEN
    ALTER FUNCTION public.converter_sugestao_em_campanha_flat(bigint,numeric,numeric,text,date,text,text,text,text) VOLATILE;
  END IF;
  IF to_regprocedure('public.promover_candidato_primeira_compra(text,bigint)') IS NOT NULL THEN
    ALTER FUNCTION public.promover_candidato_primeira_compra(text,bigint) VOLATILE;
  END IF;
  IF to_regprocedure('public.reposicao_sincronizar_embalagem_wp(text)') IS NOT NULL THEN
    ALTER FUNCTION public.reposicao_sincronizar_embalagem_wp(text) VOLATILE;
  END IF;
END
$trava$;

-- ─── PRE: o corpo vivo é o predecessor revisado (produção, 2026-12-23) ou já é este ───
DO $pre$
DECLARE
  r record;
BEGIN
  FOR r IN
    SELECT x.alvo, (SELECT md5(p.prosrc) FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure(x.alvo)) AS vivo, x.predecessor, x.este
      FROM (VALUES
        ('public.consolidar_demanda_sku(text,text,text)',
         '71eec951604952e5cf919d137dd0751d', '9b02a8b3e66e4ae05adc206865361b31'),
        ('public.converter_sugestao_em_campanha_flat(bigint,numeric,numeric,text,date,text,text,text,text)',
         '73b8588851724e8c2aee0be7f4d3f457', 'da7abb999a3a6fafb65682c192ffc133'),
        ('public.promover_candidato_primeira_compra(text,bigint)',
         'a663095534ee351e6d3430a2d362fa4d', 'b568855a574a2cc428eb960d27b2f9d2'),
        ('public.reposicao_sincronizar_embalagem_wp(text)',
         'f201f94a74b9371478653ddcb825b86a', 'e574b46160338c8d430eabc02be0bb45')
      ) AS x(alvo, predecessor, este)
  LOOP
    IF r.vivo IS NULL OR r.vivo NOT IN (r.predecessor, r.este) THEN
      RAISE EXCEPTION 'PRE FALHOU: % vivo (md5 %) não é o predecessor revisado nem este', r.alvo, r.vivo;
    END IF;
  END LOOP;
END
$pre$;

-- ─── 1. Escrita das tabelas: só quem tem a capacidade de compras ───
ALTER POLICY staff_empresa_configuracao_custos_delete ON public.empresa_configuracao_custos
  USING ((SELECT private.cap_compras_escrever((SELECT auth.uid()))));
ALTER POLICY staff_empresa_configuracao_custos_insert ON public.empresa_configuracao_custos
  WITH CHECK ((SELECT private.cap_compras_escrever((SELECT auth.uid()))));
ALTER POLICY staff_empresa_configuracao_custos_update ON public.empresa_configuracao_custos
  USING ((SELECT private.cap_compras_escrever((SELECT auth.uid()))))
  WITH CHECK ((SELECT private.cap_compras_escrever((SELECT auth.uid()))));
ALTER POLICY staff_familia_nao_comprada_delete ON public.familia_nao_comprada
  USING ((SELECT private.cap_compras_escrever((SELECT auth.uid()))));
ALTER POLICY staff_familia_nao_comprada_insert ON public.familia_nao_comprada
  WITH CHECK ((SELECT private.cap_compras_escrever((SELECT auth.uid()))));
ALTER POLICY staff_familia_nao_comprada_update ON public.familia_nao_comprada
  USING ((SELECT private.cap_compras_escrever((SELECT auth.uid()))))
  WITH CHECK ((SELECT private.cap_compras_escrever((SELECT auth.uid()))));
ALTER POLICY staff_fornecedor_cadeia_logistica_delete ON public.fornecedor_cadeia_logistica
  USING ((SELECT private.cap_compras_escrever((SELECT auth.uid()))));
ALTER POLICY staff_fornecedor_cadeia_logistica_insert ON public.fornecedor_cadeia_logistica
  WITH CHECK ((SELECT private.cap_compras_escrever((SELECT auth.uid()))));
ALTER POLICY staff_fornecedor_cadeia_logistica_update ON public.fornecedor_cadeia_logistica
  USING ((SELECT private.cap_compras_escrever((SELECT auth.uid()))))
  WITH CHECK ((SELECT private.cap_compras_escrever((SELECT auth.uid()))));
ALTER POLICY staff_fornecedor_calendario_operacao_delete ON public.fornecedor_calendario_operacao
  USING ((SELECT private.cap_compras_escrever((SELECT auth.uid()))));
ALTER POLICY staff_fornecedor_calendario_operacao_insert ON public.fornecedor_calendario_operacao
  WITH CHECK ((SELECT private.cap_compras_escrever((SELECT auth.uid()))));
ALTER POLICY staff_fornecedor_calendario_operacao_update ON public.fornecedor_calendario_operacao
  USING ((SELECT private.cap_compras_escrever((SELECT auth.uid()))))
  WITH CHECK ((SELECT private.cap_compras_escrever((SELECT auth.uid()))));
ALTER POLICY staff_fornecedor_condicao_pagamento_padrao_delete ON public.fornecedor_condicao_pagamento_padrao
  USING ((SELECT private.cap_compras_escrever((SELECT auth.uid()))));
ALTER POLICY staff_fornecedor_condicao_pagamento_padrao_insert ON public.fornecedor_condicao_pagamento_padrao
  WITH CHECK ((SELECT private.cap_compras_escrever((SELECT auth.uid()))));
ALTER POLICY staff_fornecedor_condicao_pagamento_padrao_update ON public.fornecedor_condicao_pagamento_padrao
  USING ((SELECT private.cap_compras_escrever((SELECT auth.uid()))))
  WITH CHECK ((SELECT private.cap_compras_escrever((SELECT auth.uid()))));
ALTER POLICY staff_fornecedor_grupo_producao_delete ON public.fornecedor_grupo_producao
  USING ((SELECT private.cap_compras_escrever((SELECT auth.uid()))));
ALTER POLICY staff_fornecedor_grupo_producao_insert ON public.fornecedor_grupo_producao
  WITH CHECK ((SELECT private.cap_compras_escrever((SELECT auth.uid()))));
ALTER POLICY staff_fornecedor_grupo_producao_update ON public.fornecedor_grupo_producao
  USING ((SELECT private.cap_compras_escrever((SELECT auth.uid()))))
  WITH CHECK ((SELECT private.cap_compras_escrever((SELECT auth.uid()))));
ALTER POLICY staff_fornecedor_habilitado_reposicao_delete ON public.fornecedor_habilitado_reposicao
  USING ((SELECT private.cap_compras_escrever((SELECT auth.uid()))));
ALTER POLICY staff_fornecedor_habilitado_reposicao_insert ON public.fornecedor_habilitado_reposicao
  WITH CHECK ((SELECT private.cap_compras_escrever((SELECT auth.uid()))));
ALTER POLICY staff_fornecedor_habilitado_reposicao_update ON public.fornecedor_habilitado_reposicao
  USING ((SELECT private.cap_compras_escrever((SELECT auth.uid()))))
  WITH CHECK ((SELECT private.cap_compras_escrever((SELECT auth.uid()))));
ALTER POLICY staff_fornecedor_promocao_delete ON public.fornecedor_promocao
  USING ((SELECT private.cap_compras_escrever((SELECT auth.uid()))));
ALTER POLICY staff_fornecedor_promocao_insert ON public.fornecedor_promocao
  WITH CHECK ((SELECT private.cap_compras_escrever((SELECT auth.uid()))));
ALTER POLICY staff_fornecedor_promocao_update ON public.fornecedor_promocao
  USING ((SELECT private.cap_compras_escrever((SELECT auth.uid()))))
  WITH CHECK ((SELECT private.cap_compras_escrever((SELECT auth.uid()))));
ALTER POLICY staff_purchase_orders_tracking_all ON public.purchase_orders_tracking
  USING ((SELECT private.cap_compras_escrever((SELECT auth.uid()))))
  WITH CHECK ((SELECT private.cap_compras_escrever((SELECT auth.uid()))));
ALTER POLICY staff_sku_emb_equiv_delete ON public.sku_embalagem_equivalencia
  USING ((SELECT private.cap_compras_escrever((SELECT auth.uid()))));
ALTER POLICY staff_sku_emb_equiv_insert ON public.sku_embalagem_equivalencia
  WITH CHECK ((SELECT private.cap_compras_escrever((SELECT auth.uid()))));
ALTER POLICY staff_sku_emb_equiv_update ON public.sku_embalagem_equivalencia
  USING ((SELECT private.cap_compras_escrever((SELECT auth.uid()))))
  WITH CHECK ((SELECT private.cap_compras_escrever((SELECT auth.uid()))));
ALTER POLICY staff_sku_estoque_atual_delete ON public.sku_estoque_atual
  USING ((SELECT private.cap_compras_escrever((SELECT auth.uid()))));
ALTER POLICY staff_sku_estoque_atual_insert ON public.sku_estoque_atual
  WITH CHECK ((SELECT private.cap_compras_escrever((SELECT auth.uid()))));
ALTER POLICY staff_sku_estoque_atual_update ON public.sku_estoque_atual
  USING ((SELECT private.cap_compras_escrever((SELECT auth.uid()))))
  WITH CHECK ((SELECT private.cap_compras_escrever((SELECT auth.uid()))));
ALTER POLICY "Staff can delete sku mapping" ON public.sku_fornecedor_externo
  USING ((SELECT private.cap_compras_escrever((SELECT auth.uid()))));
ALTER POLICY "Staff can insert sku mapping" ON public.sku_fornecedor_externo
  WITH CHECK ((SELECT private.cap_compras_escrever((SELECT auth.uid()))));
ALTER POLICY "Staff can update sku mapping" ON public.sku_fornecedor_externo
  USING ((SELECT private.cap_compras_escrever((SELECT auth.uid()))))
  WITH CHECK ((SELECT private.cap_compras_escrever((SELECT auth.uid()))));
ALTER POLICY staff_sku_grupo_producao_delete ON public.sku_grupo_producao
  USING ((SELECT private.cap_compras_escrever((SELECT auth.uid()))));
ALTER POLICY staff_sku_grupo_producao_insert ON public.sku_grupo_producao
  WITH CHECK ((SELECT private.cap_compras_escrever((SELECT auth.uid()))));
ALTER POLICY staff_sku_grupo_producao_update ON public.sku_grupo_producao
  USING ((SELECT private.cap_compras_escrever((SELECT auth.uid()))))
  WITH CHECK ((SELECT private.cap_compras_escrever((SELECT auth.uid()))));
ALTER POLICY staff_sku_leadtime_history_all ON public.sku_leadtime_history
  USING ((SELECT private.cap_compras_escrever((SELECT auth.uid()))))
  WITH CHECK ((SELECT private.cap_compras_escrever((SELECT auth.uid()))));
ALTER POLICY "staff can update sku_parametros" ON public.sku_parametros
  USING ((SELECT private.cap_compras_escrever((SELECT auth.uid()))))
  WITH CHECK ((SELECT private.cap_compras_escrever((SELECT auth.uid()))));
ALTER POLICY staff_sku_preco_cap_delete ON public.sku_preco_fornecedor_capturado
  USING ((SELECT private.cap_compras_escrever((SELECT auth.uid()))));
ALTER POLICY staff_sku_preco_cap_insert ON public.sku_preco_fornecedor_capturado
  WITH CHECK ((SELECT private.cap_compras_escrever((SELECT auth.uid()))));
ALTER POLICY staff_sku_preco_cap_update ON public.sku_preco_fornecedor_capturado
  USING ((SELECT private.cap_compras_escrever((SELECT auth.uid()))))
  WITH CHECK ((SELECT private.cap_compras_escrever((SELECT auth.uid()))));
ALTER POLICY staff_sku_status_omie_delete ON public.sku_status_omie
  USING ((SELECT private.cap_compras_escrever((SELECT auth.uid()))));
ALTER POLICY staff_sku_status_omie_insert ON public.sku_status_omie
  WITH CHECK ((SELECT private.cap_compras_escrever((SELECT auth.uid()))));
ALTER POLICY staff_sku_status_omie_update ON public.sku_status_omie
  USING ((SELECT private.cap_compras_escrever((SELECT auth.uid()))))
  WITH CHECK ((SELECT private.cap_compras_escrever((SELECT auth.uid()))));
ALTER POLICY staff_sku_substituicao_delete ON public.sku_substituicao
  USING ((SELECT private.cap_compras_escrever((SELECT auth.uid()))));
ALTER POLICY staff_sku_substituicao_insert ON public.sku_substituicao
  WITH CHECK ((SELECT private.cap_compras_escrever((SELECT auth.uid()))));
ALTER POLICY staff_sku_substituicao_update ON public.sku_substituicao
  USING ((SELECT private.cap_compras_escrever((SELECT auth.uid()))))
  WITH CHECK ((SELECT private.cap_compras_escrever((SELECT auth.uid()))));

-- ─── 2. A leitura de staff que vinha da policy ALL ───
DROP POLICY IF EXISTS staff_purchase_orders_tracking_select ON public.purchase_orders_tracking;
CREATE POLICY staff_purchase_orders_tracking_select ON public.purchase_orders_tracking
  FOR SELECT TO authenticated
  USING (((SELECT public.has_role((SELECT auth.uid()), 'master'::public.app_role)) OR (SELECT public.has_role((SELECT auth.uid()), 'employee'::public.app_role))));
DROP POLICY IF EXISTS staff_sku_leadtime_history_select ON public.sku_leadtime_history;
CREATE POLICY staff_sku_leadtime_history_select ON public.sku_leadtime_history
  FOR SELECT TO authenticated
  USING (((SELECT public.has_role((SELECT auth.uid()), 'master'::public.app_role)) OR (SELECT public.has_role((SELECT auth.uid()), 'employee'::public.app_role))));

-- ─── 3. RPCs SECURITY DEFINER: gate de staff → master ───
CREATE OR REPLACE FUNCTION public.consolidar_demanda_sku(p_empresa text, p_sku_antigo text, p_sku_novo text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_antigo bigint;
  v_novo   bigint;
  v_n      int;
BEGIN
  -- Gate de staff (⚠️ confirmar o helper canônico no pré-flight — provável is_staff()/has_role).
  IF NOT (
    auth.role() = 'service_role'
    OR private.cap_compras_escrever(auth.uid())
  ) THEN
    RAISE EXCEPTION 'não autorizado' USING ERRCODE = '42501';
  END IF;

  -- [Codex P2] numérico + TAMANHO ≤18 díg. (evita overflow do ::bigint abortar o recompute).
  IF p_sku_antigo !~ '^\d{1,18}$' OR p_sku_novo !~ '^\d{1,18}$' THEN
    RAISE EXCEPTION 'código de SKU deve ser numérico ≤18 díg. (antigo=%, novo=%)', p_sku_antigo, p_sku_novo
      USING ERRCODE = 'ZR003';
  END IF;

  -- [Codex P1] CANONICALIZA (leading zeros): a view casa por v.sku_codigo_omie::text (canônico).
  -- Gravar '08040' não casaria '8040' (demanda não consolida) MAS descontinuaria o 8040 → RUPTURA.
  v_antigo := p_sku_antigo::bigint;
  v_novo   := p_sku_novo::bigint;

  -- [Codex P1] serializa cadastros por empresa → o guard de cadeia vê estado consistente (concorrência).
  PERFORM pg_advisory_xact_lock(hashtext('consolidar_demanda:'||p_empresa));

  IF v_antigo = v_novo THEN
    RAISE EXCEPTION 'auto-referência: antigo = novo (%)', v_antigo USING ERRCODE = 'ZR001';
  END IF;

  -- Cadeia transitiva (1 nível; o trigger estrutural abaixo é o backstop p/ INSERT direto).
  -- Só considera mapas de consolidação (o de-para filtra acao_parametros='consolidar_demanda').
  IF EXISTS (SELECT 1 FROM public.sku_substituicao
              WHERE empresa = p_empresa AND status = 'aplicada' AND acao_parametros = 'consolidar_demanda'
                AND (sku_codigo_antigo = v_novo::text OR sku_codigo_novo = v_antigo::text)) THEN
    RAISE EXCEPTION 'cadeia transitiva envolvendo % → % (multi-nível fora de escopo)', v_antigo, v_novo
      USING ERRCODE = 'ZR002';
  END IF;

  -- [Codex P1] DESTINO precisa ser comprável, senão a demanda vai p/ SKU que o motor não compra.
  IF NOT EXISTS (SELECT 1 FROM public.sku_parametros
                  WHERE empresa = p_empresa AND sku_codigo_omie = v_novo
                    AND ativo = true AND COALESCE(tipo_reposicao,'') <> 'descontinuado') THEN
    RAISE EXCEPTION 'destino % inexistente/inativo/descontinuado em sku_parametros', v_novo
      USING ERRCODE = 'ZR004';
  END IF;

  INSERT INTO public.sku_substituicao
    (empresa, sku_codigo_antigo, sku_codigo_novo, acao_parametros, status, aplicado_em, data_substituicao)
  VALUES
    (p_empresa, v_antigo::text, v_novo::text, 'consolidar_demanda', 'aplicada', now(), (now() AT TIME ZONE 'America/Sao_Paulo')::date)
  ON CONFLICT (empresa, sku_codigo_antigo, status)
  -- [Codex P1] REIVINDICA um mapa legado ('transferir') p/ o de-para (senão a linha segue invisível
  -- mas o antigo é descontinuado): força acao_parametros + destino + datas.
  DO UPDATE SET sku_codigo_novo   = EXCLUDED.sku_codigo_novo,
                acao_parametros   = 'consolidar_demanda',
                data_substituicao = (now() AT TIME ZONE 'America/Sao_Paulo')::date,
                aplicado_em       = now();

  -- Descontinua o antigo — os DOIS campos (espelho do reativarPayload; motor barra por tipo).
  UPDATE public.sku_parametros
     SET tipo_reposicao = 'descontinuado',
         habilitado_reposicao_automatica = false
   WHERE empresa = p_empresa AND sku_codigo_omie = v_antigo;
  GET DIAGNOSTICS v_n = ROW_COUNT;   -- [Codex P1] o antigo TEM de existir (senão descontinuou nada)
  IF v_n <> 1 THEN
    RAISE EXCEPTION 'antigo % não encontrado em sku_parametros (linhas afetadas=%)', v_antigo, v_n
      USING ERRCODE = 'ZR005';
  END IF;
END $function$;

CREATE OR REPLACE FUNCTION public.converter_sugestao_em_campanha_flat(p_sugestao_id bigint, p_desconto_perc numeric, p_volume_minimo numeric, p_volume_unidade text, p_data_fim date, p_sku_codigo_fornecedor text, p_responsavel_nome text DEFAULT NULL::text, p_canal text DEFAULT 'ligacao'::text, p_observacoes text DEFAULT NULL::text)
 RETURNS bigint
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_sugestao record;
  v_campanha_id bigint;
  -- o dia de SÃO PAULO: o instante da transação levado à data de SP (a sessão da prod é UTC)
  v_hoje date := (now() AT TIME ZONE 'America/Sao_Paulo')::date;
  v_codigo text := nullif(btrim(p_sku_codigo_fornecedor), '');
BEGIN
  IF auth.uid() IS NULL OR NOT (private.cap_compras_escrever(auth.uid())) THEN
    RAISE EXCEPTION 'Acesso negado: só o master altera os dados de compras' USING ERRCODE = '42501';
  END IF;
  IF v_codigo IS NULL THEN
    RAISE EXCEPTION 'Informe o código Sayerlack do produto' USING ERRCODE = '22023';
  END IF;
  IF p_data_fim IS NULL OR p_data_fim < v_hoje THEN
    RAISE EXCEPTION 'A data fim (%) não pode ser anterior a hoje (%)', p_data_fim, v_hoje USING ERRCODE = '22023';
  END IF;
  SELECT * INTO v_sugestao FROM sugestao_negociacao_paralela WHERE id = p_sugestao_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Sugestão % não encontrada', p_sugestao_id; END IF;
  IF v_sugestao.campanha_id_gerada IS NOT NULL THEN
    RAISE EXCEPTION 'Sugestão % já foi convertida na campanha %', p_sugestao_id, v_sugestao.campanha_id_gerada;
  END IF;
  IF v_sugestao.sku_codigo_omie !~ '^[0-9]+$' THEN
    RAISE EXCEPTION 'O SKU % da sugestão não é um código Omie numérico', v_sugestao.sku_codigo_omie USING ERRCODE = '22023';
  END IF;
  INSERT INTO promocao_campanha (
    empresa, fornecedor_nome, nome, tipo_origem, estado,
    data_inicio, data_fim, data_corte_pedido, data_corte_faturamento,
    responsavel_oferta_nome, canal_oferta, data_oferta,
    volume_minimo_condicional, volume_minimo_unidade,
    status_aceite, observacoes_negociacao, permite_pedido_oportunidade
  ) VALUES (
    v_sugestao.empresa, 'RENNER SAYERLACK S/A',
    format('Desconto Flat Condicional - %s', v_sugestao.sku_codigo_omie),
    'desconto_flat_condicional', 'negociando',
    v_hoje, p_data_fim, p_data_fim,
    (date_trunc('month', p_data_fim::timestamp) + interval '2 months - 1 day')::date,
    p_responsavel_nome, p_canal, v_hoje,
    p_volume_minimo, p_volume_unidade,
    'aceita', p_observacoes, false
  ) RETURNING id INTO v_campanha_id;
  -- descricao_produto_fornecedor fica NULL: a negociação não traz texto do fornecedor, e a
  -- descrição do SKU se lê pelo sku_codigo_omie
  INSERT INTO promocao_item (
    campanha_id, sku_codigo_fornecedor, sku_codigo_omie,
    mapeamento_qualidade, desconto_perc, confirmado, ativo, observacoes
  ) VALUES (
    v_campanha_id, v_codigo, v_sugestao.sku_codigo_omie::bigint,
    'manual_confirmado', p_desconto_perc, true, true,
    format('Convertido da sugestão de negociação paralela #%s', p_sugestao_id)
  );
  UPDATE sugestao_negociacao_paralela
  SET status = 'fechada_desconto', campanha_id_gerada = v_campanha_id,
      data_acao = now(), observacoes = p_observacoes, atualizado_em = now()
  WHERE id = p_sugestao_id;
  RETURN v_campanha_id;
END;
$function$;

CREATE OR REPLACE FUNCTION public.promover_candidato_primeira_compra(p_empresa text, p_sku bigint)
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_atualizados int := 0;
BEGIN
  IF NOT (private.cap_compras_escrever(auth.uid())) THEN
    RAISE EXCEPTION 'Acesso negado: só o master altera os dados de compras' USING ERRCODE = '42501';
  END IF;

  UPDATE public.sku_parametros sp
  SET
    demanda_media_diaria       = c.demanda_media_diaria,
    demanda_desvio_padrao      = c.demanda_sigma_diario,
    demanda_coef_variacao      = c.coef_variacao_ordem,
    demanda_dias_com_movimento = c.dias_com_movimento,
    valor_vendido_90d          = c.valor_total_90d,
    lt_medio_dias_uteis        = c.lead_time_medio,
    lt_desvio_padrao_dias      = c.lead_time_desvio,
    lt_p95_dias                = c.lt_p95_dias,
    fonte_leadtime             = c.fonte_leadtime,
    z_score                    = c.z_aplicado,
    estoque_seguranca          = 0,
    ponto_pedido               = c.primeira_compra_ponto_pedido,
    estoque_maximo             = c.primeira_compra_estoque_maximo,
    cobertura_alvo_dias        = c.primeira_compra_cap_dias,
    habilitado_reposicao_automatica = TRUE,
    tipo_reposicao             = 'automatica',
    aprovado_em                = now(),
    aprovado_por               = COALESCE((SELECT email FROM public.profiles WHERE user_id = auth.uid()),
                                          'primeira_compra:' || COALESCE(auth.uid()::text, 'sistema')),
    justificativa_aprovacao    = 'Primeira compra (cold-start): qtde-teste capada, promovida pra reposição',
    ultima_atualizacao_calculo = now()
  FROM public.v_sku_candidatos_primeira_compra c
  WHERE sp.empresa = c.empresa
    AND sp.sku_codigo_omie = c.sku_codigo_omie
    AND sp.empresa = p_empresa
    AND sp.sku_codigo_omie = p_sku
    AND sp.ponto_pedido IS NULL
    AND sp.estoque_maximo IS NULL;

  GET DIAGNOSTICS v_atualizados = ROW_COUNT;
  RETURN v_atualizados;
END;
$function$;

CREATE OR REPLACE FUNCTION public.reposicao_sincronizar_embalagem_wp(p_empresa text DEFAULT 'oben'::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_uid uuid := auth.uid();
  v_disparado_por text;
  v_cores int := 0;
  v_linhas int := 0;
  v_ins int;
  r record;
  v_grupo uuid;
BEGIN
  -- Gate cron-or-master: usuário logado exige a capacidade de compras; cron (auth.uid()=NULL) passa.
  IF v_uid IS NOT NULL
     AND NOT (private.cap_compras_escrever(v_uid)) THEN
    RAISE EXCEPTION 'não autorizado' USING ERRCODE = '42501';
  END IF;
  v_disparado_por := CASE WHEN v_uid IS NULL THEN 'cron' ELSE 'manual:'||v_uid::text END;

  FOR r IN
    WITH wp AS (
      SELECT substring(descricao FROM '^(WP[0-9]+\.[0-9]+)') AS cor,
             substring(descricao FROM '^WP[0-9]+\.[0-9]+([A-Z0-9]+)') AS sufixo,
             omie_codigo_produto, unidade
      FROM public.omie_products
      WHERE account = p_empresa AND ativo
        AND descricao ~ '^WP[0-9]+\.[0-9]+(QT|GL) '
    )
    SELECT cor,
           max(omie_codigo_produto) FILTER (WHERE sufixo='QT') AS qt,
           max(omie_codigo_produto) FILTER (WHERE sufixo='GL') AS gl,
           -- [UNIDADES #2849] 0,81 L/QT e 3,24 L/GL só valem com a cor em LITROS no Omie; fora disso NULL e o
           -- motor fica no fator relativo (a conta de antes) — nunca um litro presumido.
           COALESCE(bool_and(upper(btrim(unidade)) = 'L'), false) AS em_litros
    FROM wp GROUP BY cor
    HAVING count(*) FILTER (WHERE sufixo='QT') = 1
       AND count(*) FILTER (WHERE sufixo='GL') = 1
  LOOP
    v_cores := v_cores + 1;
    -- Reusa o grupo da cor se já cadastrada; senão gera novo.
    SELECT grupo_id INTO v_grupo
    FROM public.sku_embalagem_equivalencia
    WHERE empresa = p_empresa AND ativo AND sku_codigo_omie IN (r.qt::text, r.gl::text)
    LIMIT 1;
    IF v_grupo IS NULL THEN v_grupo := gen_random_uuid(); END IF;

    -- Insere só as embalagens faltantes (idempotente; ON CONFLICT é atômico no índice).
    INSERT INTO public.sku_embalagem_equivalencia
      (empresa, grupo_id, sku_codigo_omie, unidade_base, fator_para_base, fornecedor_nome, ativo, criado_por,
       unidades_omie_por_embalagem)
    SELECT p_empresa, v_grupo, x.sku::text, 'QT', x.fator, 'Sayerlack', true, 'auto:embalagem-wp',
           CASE WHEN r.em_litros THEN x.unidades END
    FROM (VALUES (r.qt, 1::numeric, 0.81::numeric), (r.gl, 4::numeric, 3.24::numeric)) AS x(sku, fator, unidades)
    ON CONFLICT (empresa, sku_codigo_omie) WHERE ativo DO NOTHING;
    GET DIAGNOSTICS v_ins = ROW_COUNT;
    v_linhas := v_linhas + v_ins;
  END LOOP;

  INSERT INTO public.reposicao_embalagem_sync_log (empresa, disparado_por, cores_elegiveis, linhas_inseridas)
  VALUES (p_empresa, v_disparado_por, v_cores, v_linhas);

  RETURN jsonb_build_object('empresa', p_empresa, 'cores_elegiveis', v_cores, 'linhas_inseridas', v_linhas);
END $function$;

-- ─── PÓS ───
DO $post$
DECLARE
  r record;
  v_n integer;
BEGIN
  -- A1: nenhuma policy de escrita destas tabelas, para papel de API, passa por outra coisa que a capacidade
  FOR r IN
    SELECT p.tablename, p.policyname, p.cmd
      FROM pg_catalog.pg_policies p
     WHERE p.schemaname = 'public'
       AND p.tablename = ANY (ARRAY[
        'empresa_configuracao_custos',
        'familia_nao_comprada',
        'fornecedor_cadeia_logistica',
        'fornecedor_calendario_operacao',
        'fornecedor_condicao_pagamento_padrao',
        'fornecedor_grupo_producao',
        'fornecedor_habilitado_reposicao',
        'fornecedor_promocao',
        'purchase_orders_tracking',
        'sku_embalagem_equivalencia',
        'sku_estoque_atual',
        'sku_fornecedor_externo',
        'sku_grupo_producao',
        'sku_leadtime_history',
        'sku_parametros',
        'sku_preco_fornecedor_capturado',
        'sku_status_omie',
        'sku_substituicao'
       ])
       AND p.cmd <> 'SELECT'
       AND p.roles <> ARRAY['service_role']::name[]
       AND NOT (
         (p.cmd IN ('INSERT') OR coalesce(p.qual, '') ~ 'cap_compras_escrever' OR (p.tablename = 'sku_fornecedor_externo' AND p.cmd = 'DELETE' AND p.qual !~ 'employee'))
         AND (p.cmd = 'DELETE' OR coalesce(p.with_check, '') ~ 'cap_compras_escrever')
         AND coalesce(p.qual, '') || coalesce(p.with_check, '') !~ 'employee')
  LOOP
    RAISE EXCEPTION 'A1 FALHOU: %.% (%) ainda deixa gravar quem não é master', r.tablename, r.policyname, r.cmd;
  END LOOP;

  -- A2: staff continua LENDO as 18 (uma policy de SELECT com employee em cada)
  SELECT count(DISTINCT p.tablename) INTO v_n
    FROM pg_catalog.pg_policies p
   WHERE p.schemaname = 'public'
     AND p.tablename = ANY (ARRAY[
        'empresa_configuracao_custos',
        'familia_nao_comprada',
        'fornecedor_cadeia_logistica',
        'fornecedor_calendario_operacao',
        'fornecedor_condicao_pagamento_padrao',
        'fornecedor_grupo_producao',
        'fornecedor_habilitado_reposicao',
        'fornecedor_promocao',
        'purchase_orders_tracking',
        'sku_embalagem_equivalencia',
        'sku_estoque_atual',
        'sku_fornecedor_externo',
        'sku_grupo_producao',
        'sku_leadtime_history',
        'sku_parametros',
        'sku_preco_fornecedor_capturado',
        'sku_status_omie',
        'sku_substituicao'
     ])
     AND p.cmd = 'SELECT' AND p.qual ~ 'employee';
  IF v_n <> 18 THEN
    RAISE EXCEPTION 'A2 FALHOU: staff lê só % das 18 tabelas', v_n;
  END IF;

  -- A3: RLS ligada em todas (policy sem RLS não nega nada)
  SELECT count(*) INTO v_n
    FROM pg_catalog.pg_class c
   WHERE c.relnamespace = 'public'::regnamespace AND c.relrowsecurity
     AND c.relname = ANY (ARRAY[
        'empresa_configuracao_custos',
        'familia_nao_comprada',
        'fornecedor_cadeia_logistica',
        'fornecedor_calendario_operacao',
        'fornecedor_condicao_pagamento_padrao',
        'fornecedor_grupo_producao',
        'fornecedor_habilitado_reposicao',
        'fornecedor_promocao',
        'purchase_orders_tracking',
        'sku_embalagem_equivalencia',
        'sku_estoque_atual',
        'sku_fornecedor_externo',
        'sku_grupo_producao',
        'sku_leadtime_history',
        'sku_parametros',
        'sku_preco_fornecedor_capturado',
        'sku_status_omie',
        'sku_substituicao'
     ]);
  IF v_n <> 18 THEN
    RAISE EXCEPTION 'A3 FALHOU: RLS ligada em só % das 18 tabelas', v_n;
  END IF;

  -- A4: as 4 funções são estas, SECURITY DEFINER, e anon não executa
  FOR r IN
    SELECT x.alvo, x.este, p.prosrc, p.prosecdef, p.oid
      FROM (VALUES
        ('public.consolidar_demanda_sku(text,text,text)', '9b02a8b3e66e4ae05adc206865361b31'),
        ('public.converter_sugestao_em_campanha_flat(bigint,numeric,numeric,text,date,text,text,text,text)', 'da7abb999a3a6fafb65682c192ffc133'),
        ('public.promover_candidato_primeira_compra(text,bigint)', 'b568855a574a2cc428eb960d27b2f9d2'),
        ('public.reposicao_sincronizar_embalagem_wp(text)', 'e574b46160338c8d430eabc02be0bb45')
      ) AS x(alvo, este)
      LEFT JOIN pg_catalog.pg_proc p ON p.oid = to_regprocedure(x.alvo)
  LOOP
    IF r.oid IS NULL OR md5(r.prosrc) <> r.este OR NOT r.prosecdef
       OR has_function_privilege('anon', r.oid, 'EXECUTE') THEN
      RAISE EXCEPTION 'A4 FALHOU: % não está no corpo, no modo ou no grant esperado', r.alvo;
    END IF;
  END LOOP;
END
$post$;
