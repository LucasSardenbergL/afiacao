-- Corpos vivos de produção (pg_get_functiondef, 2026-12-23), antes da 20261223190000. Só para a prova.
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
    OR EXISTS (SELECT 1 FROM public.user_roles ur
                WHERE ur.user_id = auth.uid() AND ur.role IN ('employee','master'))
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
    (p_empresa, v_antigo::text, v_novo::text, 'consolidar_demanda', 'aplicada', now(), CURRENT_DATE)
  ON CONFLICT (empresa, sku_codigo_antigo, status)
  -- [Codex P1] REIVINDICA um mapa legado ('transferir') p/ o de-para (senão a linha segue invisível
  -- mas o antigo é descontinuado): força acao_parametros + destino + datas.
  DO UPDATE SET sku_codigo_novo   = EXCLUDED.sku_codigo_novo,
                acao_parametros   = 'consolidar_demanda',
                data_substituicao = CURRENT_DATE,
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
  IF auth.uid() IS NULL OR NOT (public.has_role(auth.uid(), 'employee'::app_role) OR public.has_role(auth.uid(), 'master'::app_role)) THEN
    RAISE EXCEPTION 'Acesso negado: requer perfil staff' USING ERRCODE = '42501';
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
  IF NOT EXISTS (
    SELECT 1 FROM public.user_roles
    WHERE user_id = auth.uid() AND role IN ('master', 'employee')
  ) THEN
    RAISE EXCEPTION 'forbidden';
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
  -- Gate cron-or-staff: usuário logado exige staff; cron (auth.uid()=NULL) passa.
  IF v_uid IS NOT NULL
     AND NOT (has_role(v_uid,'employee'::app_role) OR has_role(v_uid,'master'::app_role)) THEN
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

-- ACL de produção (has_function_privilege, 2026-12-23): anon não executa nenhuma.
REVOKE ALL ON FUNCTION public.consolidar_demanda_sku(text,text,text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.consolidar_demanda_sku(text,text,text) TO authenticated, service_role;
REVOKE ALL ON FUNCTION public.converter_sugestao_em_campanha_flat(bigint,numeric,numeric,text,date,text,text,text,text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.converter_sugestao_em_campanha_flat(bigint,numeric,numeric,text,date,text,text,text,text) TO authenticated, service_role;
REVOKE ALL ON FUNCTION public.promover_candidato_primeira_compra(text,bigint) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.promover_candidato_primeira_compra(text,bigint) TO authenticated, service_role;
REVOKE ALL ON FUNCTION public.reposicao_sincronizar_embalagem_wp(text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.reposicao_sincronizar_embalagem_wp(text) TO authenticated, service_role;
