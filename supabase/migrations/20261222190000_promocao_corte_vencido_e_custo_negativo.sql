-- Promoção com o prazo de pedido vencido deixa de valer, e custo de fornecedor não aceita valor negativo.
-- (issue 4758; achado na Onda 3 do Mercado)
--
-- 1) promocao_campanha.data_corte_pedido é o "último dia para colocar pedido dentro das regras normais"
--    (src/content/help/eventos-comerciais.md). As 2 views só olhavam data_inicio/data_fim: depois do corte e
--    antes do fim da campanha,
--      · v_oportunidade_economica_hoje seguia oferecendo a promoção ("0 dias", porque dias_ate_limite tem piso
--        0), e gerar_pedidos_oportunidade_ciclo, no dia de corte de OUTRA campanha ou na véspera de um aumento,
--        geraria pedido com ela;
--      · v_promocao_avaliacao_hoje seguia alimentando aplicar_promocoes_no_ciclo: o pedido NORMAL do dia sairia
--        com o preço da promoção e, no forward buying, com quantidade inflada.
--    Agora a promoção sai no dia SEGUINTE ao corte (no dia do corte ainda vale). Corte NULL = sem corte próprio:
--    vale até data_fim, como antes. O aumento anunciado do mesmo SKU continua: só a promoção sai da conta. Para
--    estender, basta esticar data_corte_pedido na campanha.
-- 2) fornecedor_custo_adicional_config.valor ganha CHECK (finito e ≥ 0): frete % negativo viraria crédito em
--    "comprar mais?".
--
-- Em prod (2026-12-22): 0 campanhas ativas (as 2 views vazias) e 1 custo cadastrado, 2,50 — nada muda hoje.
-- Prova: db/test-promocao-corte-vencido.sh. Aplicação: bun run db:aplicar (a transação é do executor: sem
-- BEGIN/COMMIT aqui). Reverter = migration compensatória.

-- Trava ANTES de ler: nas views na ordem dos leitores (ver 20261001023000), a tabela de custo por último.
DO $trava$
BEGIN
  IF to_regclass('public.v_promocao_avaliacao_hoje') IS NOT NULL THEN
    ALTER VIEW public.v_promocao_avaliacao_hoje SET (security_invoker = on);
  END IF;
  IF to_regclass('public.v_oportunidade_economica_hoje') IS NOT NULL THEN
    ALTER VIEW public.v_oportunidade_economica_hoje SET (security_invoker = on);
  END IF;
  LOCK TABLE public.fornecedor_custo_adicional_config IN ACCESS EXCLUSIVE MODE;
END
$trava$;

-- Cada view viva tem de ser a predecessora revisada (md5 EXATO da prod em 2026-12-22) ou já esta. O ACL é
-- fotografado para a pós-condição.
DO $pre$
DECLARE
  r record;
BEGIN
  FOR r IN
    SELECT x.alvo, x.predecessor, x.este,
           (SELECT md5(pg_catalog.pg_get_viewdef(c.oid, true))
              FROM pg_catalog.pg_class c WHERE c.oid = to_regclass('public.' || x.alvo)) AS vivo
      FROM (VALUES
        ('v_promocao_avaliacao_hoje', '613173aab13dfd59cb9dec3b8e901085', '23e775c36c826f34ac587a0649402b31'),
        ('v_oportunidade_economica_hoje', '626fc0a0fbc800fbf997830d66fe6a64', 'e09dd154a4c9fa7d57c43f5d590500bf')
      ) AS x(alvo, predecessor, este)
  LOOP
    IF r.vivo IS NULL OR r.vivo NOT IN (r.predecessor, r.este) THEN
      RAISE EXCEPTION 'PRE FALHOU: a view public.% viva (md5 %) não é a predecessora revisada nem esta — outra mudança chegou antes; reconcilie antes de aplicar', r.alvo, coalesce(r.vivo, 'ausente');
    END IF;
  END LOOP;
  IF EXISTS (SELECT 1 FROM public.fornecedor_custo_adicional_config
              WHERE NOT (valor >= 0 AND valor < 'Infinity'::numeric)) THEN
    RAISE EXCEPTION 'PRE FALHOU: há custo de fornecedor negativo ou não finito cadastrado — corrija o cadastro antes do CHECK';
  END IF;
  CREATE TEMP TABLE promo_corte_acl_antes ON COMMIT DROP AS
    SELECT c.relname::text AS alvo, c.relacl::text AS acl
      FROM pg_catalog.pg_class c
     WHERE c.relnamespace = 'public'::regnamespace
       AND c.relname IN ('v_promocao_avaliacao_hoje', 'v_oportunidade_economica_hoje');
END
$pre$;

-- As 2 views: o texto VIVO da prod com UMA condição a mais no recorte da campanha. Colunas, ordem e tipos não
-- mudam; security_invoker repetido (omiti-lo num replace RESETA a opção).

CREATE OR REPLACE VIEW public.v_promocao_avaliacao_hoje
  WITH (security_invoker = on)
  AS
 WITH campanhas_ativas AS (
         SELECT pc.id AS campanha_id,
            pc.empresa,
            pc.fornecedor_nome,
            pc.nome AS campanha_nome,
            pc.data_inicio,
            pc.data_fim,
            pc.tipo_origem
           FROM promocao_campanha pc
          WHERE pc.estado = 'ativa'::text AND (now() AT TIME ZONE 'America/Sao_Paulo'::text)::date >= pc.data_inicio AND (now() AT TIME ZONE 'America/Sao_Paulo'::text)::date <= pc.data_fim AND (pc.data_corte_pedido IS NULL OR pc.data_corte_pedido >= (now() AT TIME ZONE 'America/Sao_Paulo'::text)::date)
        ), itens_ativos AS (
         SELECT ca.campanha_id,
            ca.empresa,
            ca.fornecedor_nome,
            ca.campanha_nome,
            ca.data_inicio,
            ca.data_fim,
            ca.tipo_origem,
            pi.id AS item_id,
            pi.sku_codigo_fornecedor,
            pi.sku_codigo_omie,
            ef.desconto_efetivo AS desconto_perc,
            ef.desconto_base,
            ef.desconto_extra,
            ef.tem_negociacao_extra,
            pi.volume_minimo,
            pi.confirmado
           FROM campanhas_ativas ca
             JOIN promocao_item pi ON pi.campanha_id = ca.campanha_id
             JOIN v_promocao_item_efetivo ef ON ef.id = pi.id
          WHERE pi.ativo = true AND pi.confirmado = true AND pi.sku_codigo_omie IS NOT NULL
        ), com_parametros AS (
         SELECT ia.campanha_id,
            ia.empresa,
            ia.fornecedor_nome,
            ia.campanha_nome,
            ia.data_inicio,
            ia.data_fim,
            ia.tipo_origem,
            ia.item_id,
            ia.sku_codigo_fornecedor,
            ia.sku_codigo_omie,
            ia.desconto_perc,
            ia.desconto_base,
            ia.desconto_extra,
            ia.tem_negociacao_extra,
            ia.volume_minimo,
            ia.confirmado,
            sp.sku_descricao,
            sp.demanda_media_diaria AS d,
            vps.qtde_compra_ciclo_sugerida AS qtde_base,
            vps.custo_capital_efetivo_perc,
            vps.preco_item_eoq,
                CASE
                    WHEN ia.volume_minimo IS NULL THEN 'flat'::text
                    ELSE 'forward_buying'::text
                END AS modo_aplicacao
           FROM itens_ativos ia
             JOIN sku_parametros sp ON sp.empresa = ia.empresa AND sp.sku_codigo_omie = ia.sku_codigo_omie AND sp.ativo = true
             LEFT JOIN v_sku_parametros_sugeridos vps ON vps.empresa = sp.empresa AND vps.sku_codigo_omie = sp.sku_codigo_omie
        ), com_calculos AS (
         SELECT cp.campanha_id,
            cp.empresa,
            cp.fornecedor_nome,
            cp.campanha_nome,
            cp.data_inicio,
            cp.data_fim,
            cp.tipo_origem,
            cp.item_id,
            cp.sku_codigo_fornecedor,
            cp.sku_codigo_omie,
            cp.desconto_perc,
            cp.desconto_base,
            cp.desconto_extra,
            cp.tem_negociacao_extra,
            cp.volume_minimo,
            cp.confirmado,
            cp.sku_descricao,
            cp.d,
            cp.qtde_base,
            cp.custo_capital_efetivo_perc,
            cp.preco_item_eoq,
            cp.modo_aplicacao,
                CASE
                    WHEN cp.modo_aplicacao = 'flat'::text THEN cp.qtde_base
                    ELSE GREATEST(COALESCE(cp.qtde_base, 0::numeric), COALESCE(cp.volume_minimo, 0::numeric))
                END AS qtde_com_desconto,
                CASE
                    WHEN cp.modo_aplicacao = 'flat'::text THEN 0::numeric
                    ELSE GREATEST(COALESCE(cp.qtde_base, 0::numeric), COALESCE(cp.volume_minimo, 0::numeric)) - COALESCE(cp.qtde_base, 0::numeric)
                END AS qtde_extra,
                CASE
                    WHEN cp.modo_aplicacao = 'forward_buying'::text AND cp.d > 0::numeric THEN round((GREATEST(COALESCE(cp.qtde_base, 0::numeric), COALESCE(cp.volume_minimo, 0::numeric)) - COALESCE(cp.qtde_base, 0::numeric)) / cp.d, 1)
                    ELSE 0::numeric
                END AS dias_extra_estoque,
                CASE
                    WHEN cp.modo_aplicacao = 'forward_buying'::text AND cp.d > 0::numeric THEN round(cp.custo_capital_efetivo_perc * ((GREATEST(COALESCE(cp.qtde_base, 0::numeric), COALESCE(cp.volume_minimo, 0::numeric)) - COALESCE(cp.qtde_base, 0::numeric)) / cp.d) / 365::numeric, 3)
                    ELSE 0::numeric
                END AS custo_capital_periodo_perc
           FROM com_parametros cp
        ), com_economia AS (
         SELECT com_calculos.campanha_id,
            com_calculos.empresa,
            com_calculos.fornecedor_nome,
            com_calculos.campanha_nome,
            com_calculos.data_inicio,
            com_calculos.data_fim,
            com_calculos.tipo_origem,
            com_calculos.item_id,
            com_calculos.sku_codigo_fornecedor,
            com_calculos.sku_codigo_omie,
            com_calculos.desconto_perc,
            com_calculos.desconto_base,
            com_calculos.desconto_extra,
            com_calculos.tem_negociacao_extra,
            com_calculos.volume_minimo,
            com_calculos.confirmado,
            com_calculos.sku_descricao,
            com_calculos.d,
            com_calculos.qtde_base,
            com_calculos.custo_capital_efetivo_perc,
            com_calculos.preco_item_eoq,
            com_calculos.modo_aplicacao,
            com_calculos.qtde_com_desconto,
            com_calculos.qtde_extra,
            com_calculos.dias_extra_estoque,
            com_calculos.custo_capital_periodo_perc,
            round(com_calculos.desconto_perc - com_calculos.custo_capital_periodo_perc, 2) AS economia_liquida_perc,
                CASE
                    WHEN com_calculos.preco_item_eoq IS NOT NULL THEN round(com_calculos.qtde_com_desconto * com_calculos.preco_item_eoq * com_calculos.desconto_perc / 100::numeric, 2)
                    ELSE NULL::numeric
                END AS economia_bruta_valor,
                CASE
                    WHEN com_calculos.preco_item_eoq IS NOT NULL THEN round(com_calculos.qtde_com_desconto * com_calculos.preco_item_eoq * (com_calculos.desconto_perc - com_calculos.custo_capital_periodo_perc) / 100::numeric, 2)
                    ELSE NULL::numeric
                END AS economia_liquida_valor
           FROM com_calculos
        )
 SELECT DISTINCT ON (empresa, sku_codigo_omie) campanha_id,
    campanha_nome,
    tipo_origem,
    data_inicio,
    data_fim,
    item_id,
    sku_codigo_fornecedor,
    sku_codigo_omie,
    sku_descricao,
    empresa,
    fornecedor_nome,
    modo_aplicacao,
    desconto_perc,
    desconto_base,
    desconto_extra,
    tem_negociacao_extra,
    volume_minimo,
    qtde_base,
    qtde_com_desconto,
    qtde_extra,
    dias_extra_estoque,
    custo_capital_periodo_perc,
    economia_liquida_perc,
    economia_bruta_valor,
    economia_liquida_valor
   FROM com_economia
  WHERE modo_aplicacao = 'flat'::text OR modo_aplicacao = 'forward_buying'::text AND economia_liquida_perc > 0::numeric
  ORDER BY empresa, sku_codigo_omie, economia_liquida_valor DESC NULLS LAST, desconto_perc DESC;

CREATE OR REPLACE VIEW public.v_oportunidade_economica_hoje
  WITH (security_invoker = on)
  AS
 WITH promo_por_sku AS (
         SELECT pc.empresa,
            pc.id AS campanha_id,
            pc.nome AS campanha_nome,
            pc.data_corte_pedido,
            pc.data_corte_faturamento,
            pi.id AS item_id,
            pi.sku_codigo_omie,
            pi.volume_minimo,
            ef.desconto_efetivo AS desconto_promo_perc,
            ef.tem_negociacao_extra,
                CASE
                    WHEN pi.volume_minimo IS NULL THEN 'flat'::text
                    ELSE 'forward_buying'::text
                END AS modo_promo
           FROM promocao_campanha pc
             JOIN promocao_item pi ON pi.campanha_id = pc.id
             JOIN v_promocao_item_efetivo ef ON ef.id = pi.id
          WHERE pc.estado = 'ativa'::text AND (now() AT TIME ZONE 'America/Sao_Paulo'::text)::date >= pc.data_inicio AND (now() AT TIME ZONE 'America/Sao_Paulo'::text)::date <= pc.data_fim AND (pc.data_corte_pedido IS NULL OR pc.data_corte_pedido >= (now() AT TIME ZONE 'America/Sao_Paulo'::text)::date) AND pi.ativo = true AND pi.confirmado = true AND pi.sku_codigo_omie IS NOT NULL
        ), aumento_por_sku AS (
         SELECT lower(v_sku_aumento_vigente.empresa_lower) AS empresa_lower,
            v_sku_aumento_vigente.sku_codigo_omie,
            v_sku_aumento_vigente.aumento_id,
            v_sku_aumento_vigente.aumento_nome,
            v_sku_aumento_vigente.data_vigencia_efetiva,
            max(v_sku_aumento_vigente.aumento_perc) AS aumento_perc_max,
            jsonb_agg(jsonb_build_object('aumento_id', v_sku_aumento_vigente.aumento_id, 'categoria', v_sku_aumento_vigente.categoria_fornecedor, 'perc', v_sku_aumento_vigente.aumento_perc, 'vigencia', v_sku_aumento_vigente.data_vigencia_efetiva)) AS aumentos_detalhes
           FROM v_sku_aumento_vigente
          GROUP BY v_sku_aumento_vigente.empresa_lower, v_sku_aumento_vigente.sku_codigo_omie, v_sku_aumento_vigente.aumento_id, v_sku_aumento_vigente.aumento_nome, v_sku_aumento_vigente.data_vigencia_efetiva
        ), aumento_agregado_sku AS (
         SELECT aumento_por_sku.empresa_lower,
            aumento_por_sku.sku_codigo_omie,
            max(aumento_por_sku.aumento_perc_max) AS aumento_evitado_perc,
            min(aumento_por_sku.data_vigencia_efetiva) AS proxima_vigencia_aumento,
            jsonb_agg(aumento_por_sku.aumentos_detalhes) AS aumentos_json
           FROM aumento_por_sku
          GROUP BY aumento_por_sku.empresa_lower, aumento_por_sku.sku_codigo_omie
        ), base AS (
         SELECT sp.empresa,
            sp.sku_codigo_omie,
            sp.sku_descricao,
            sp.demanda_media_diaria AS d,
            sp.fornecedor_nome,
            vps.qtde_compra_ciclo_sugerida AS qtde_base,
            vps.custo_capital_efetivo_perc,
            vps.preco_item_eoq,
            p.campanha_id,
            p.campanha_nome,
            p.item_id AS promo_item_id,
            p.volume_minimo AS promo_volume_minimo,
            p.desconto_promo_perc,
            p.tem_negociacao_extra,
            p.modo_promo,
            p.data_corte_pedido AS promo_data_corte_pedido,
            p.data_corte_faturamento AS promo_data_corte_faturamento,
            a.aumento_evitado_perc,
            a.proxima_vigencia_aumento,
            a.aumentos_json
           FROM sku_parametros sp
             LEFT JOIN v_sku_parametros_sugeridos vps ON vps.empresa = sp.empresa AND vps.sku_codigo_omie = sp.sku_codigo_omie
             LEFT JOIN promo_por_sku p ON p.empresa = sp.empresa AND p.sku_codigo_omie = sp.sku_codigo_omie
             LEFT JOIN aumento_agregado_sku a ON lower(sp.empresa) = a.empresa_lower AND sp.sku_codigo_omie = a.sku_codigo_omie
          WHERE sp.ativo = true AND (p.item_id IS NOT NULL OR a.aumento_evitado_perc IS NOT NULL)
        ), com_decisao AS (
         SELECT base.empresa,
            base.sku_codigo_omie,
            base.sku_descricao,
            base.d,
            base.fornecedor_nome,
            base.qtde_base,
            base.custo_capital_efetivo_perc,
            base.preco_item_eoq,
            base.campanha_id,
            base.campanha_nome,
            base.promo_item_id,
            base.promo_volume_minimo,
            base.desconto_promo_perc,
            base.tem_negociacao_extra,
            base.modo_promo,
            base.promo_data_corte_pedido,
            base.promo_data_corte_faturamento,
            base.aumento_evitado_perc,
            base.proxima_vigencia_aumento,
            base.aumentos_json,
            COALESCE(base.desconto_promo_perc, 0::numeric) + COALESCE(base.aumento_evitado_perc, 0::numeric) AS desconto_total_perc,
            LEAST((base.proxima_vigencia_aumento - '1 day'::interval)::date, base.promo_data_corte_pedido) AS data_limite_acao,
                CASE
                    WHEN base.promo_item_id IS NOT NULL AND base.aumento_evitado_perc IS NOT NULL THEN 'promo_e_aumento'::text
                    WHEN base.promo_item_id IS NOT NULL THEN
                    CASE
                        WHEN base.modo_promo = 'flat'::text THEN 'promo_flat'::text
                        ELSE 'promo_volume'::text
                    END
                    ELSE 'aumento_apenas'::text
                END AS cenario
           FROM base
        ), com_calculos AS (
         SELECT com_decisao.empresa,
            com_decisao.sku_codigo_omie,
            com_decisao.sku_descricao,
            com_decisao.d,
            com_decisao.fornecedor_nome,
            com_decisao.qtde_base,
            com_decisao.custo_capital_efetivo_perc,
            com_decisao.preco_item_eoq,
            com_decisao.campanha_id,
            com_decisao.campanha_nome,
            com_decisao.promo_item_id,
            com_decisao.promo_volume_minimo,
            com_decisao.desconto_promo_perc,
            com_decisao.tem_negociacao_extra,
            com_decisao.modo_promo,
            com_decisao.promo_data_corte_pedido,
            com_decisao.promo_data_corte_faturamento,
            com_decisao.aumento_evitado_perc,
            com_decisao.proxima_vigencia_aumento,
            com_decisao.aumentos_json,
            com_decisao.desconto_total_perc,
            com_decisao.data_limite_acao,
            com_decisao.cenario,
                CASE
                    WHEN com_decisao.data_limite_acao IS NULL THEN NULL::integer
                    ELSE GREATEST(0, com_decisao.data_limite_acao - (now() AT TIME ZONE 'America/Sao_Paulo'::text)::date)
                END AS dias_ate_limite,
                CASE
                    WHEN com_decisao.cenario = 'promo_flat'::text THEN com_decisao.qtde_base
                    WHEN com_decisao.cenario = 'promo_volume'::text THEN GREATEST(COALESCE(com_decisao.qtde_base, 0::numeric), COALESCE(com_decisao.promo_volume_minimo, 0::numeric))
                    WHEN com_decisao.cenario = ANY (ARRAY['aumento_apenas'::text, 'promo_e_aumento'::text]) THEN ceil(com_decisao.d * ((date_trunc('month'::text, com_decisao.proxima_vigencia_aumento::timestamp with time zone) + '2 mons'::interval - '1 day'::interval)::date - (now() AT TIME ZONE 'America/Sao_Paulo'::text)::date)::numeric)
                    ELSE com_decisao.qtde_base
                END AS qtde_oportunidade,
                CASE
                    WHEN com_decisao.preco_item_eoq IS NOT NULL AND com_decisao.d > 0::numeric THEN round(
                    CASE
                        WHEN com_decisao.cenario = 'promo_flat'::text THEN com_decisao.qtde_base
                        WHEN com_decisao.cenario = 'promo_volume'::text THEN GREATEST(COALESCE(com_decisao.qtde_base, 0::numeric), COALESCE(com_decisao.promo_volume_minimo, 0::numeric))
                        WHEN com_decisao.cenario = ANY (ARRAY['aumento_apenas'::text, 'promo_e_aumento'::text]) THEN ceil(com_decisao.d * ((date_trunc('month'::text, com_decisao.proxima_vigencia_aumento::timestamp with time zone) + '2 mons'::interval - '1 day'::interval)::date - (now() AT TIME ZONE 'America/Sao_Paulo'::text)::date)::numeric)
                        ELSE com_decisao.qtde_base
                    END * com_decisao.preco_item_eoq * com_decisao.desconto_total_perc / 100::numeric, 2)
                    ELSE NULL::numeric
                END AS economia_bruta_estimada
           FROM com_decisao
        )
 SELECT empresa,
    sku_codigo_omie,
    sku_descricao,
    fornecedor_nome,
    cenario,
    desconto_total_perc,
    desconto_promo_perc,
    aumento_evitado_perc,
    tem_negociacao_extra,
    campanha_id,
    campanha_nome,
    promo_item_id,
    modo_promo,
    promo_data_corte_pedido,
    promo_data_corte_faturamento,
    proxima_vigencia_aumento,
    aumentos_json,
    data_limite_acao,
    dias_ate_limite,
    d AS demanda_diaria,
    qtde_base,
    qtde_oportunidade,
    preco_item_eoq,
    economia_bruta_estimada,
    custo_capital_efetivo_perc
   FROM com_calculos
  ORDER BY economia_bruta_estimada DESC NULLS LAST;

-- NaN ordena acima de Infinity em numeric: o teto barra os dois.
DO $check$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_constraint
                  WHERE conrelid = 'public.fornecedor_custo_adicional_config'::regclass
                    AND conname = 'fornecedor_custo_adicional_config_valor_valido') THEN
    ALTER TABLE public.fornecedor_custo_adicional_config
      ADD CONSTRAINT fornecedor_custo_adicional_config_valor_valido
      CHECK (valor >= 0 AND valor < 'Infinity'::numeric);
  END IF;
END
$check$;

DO $post$
DECLARE
  r record;
  v_oid oid;
BEGIN
  FOR r IN
    SELECT * FROM (VALUES
      ('v_promocao_avaliacao_hoje', '23e775c36c826f34ac587a0649402b31'),
      ('v_oportunidade_economica_hoje', 'e09dd154a4c9fa7d57c43f5d590500bf')
    ) AS x(alvo, este)
  LOOP
    v_oid := to_regclass('public.' || r.alvo);
    IF v_oid IS NULL OR md5(pg_catalog.pg_get_viewdef(v_oid, true)) <> r.este THEN
      RAISE EXCEPTION 'POS1 FALHOU: a definição instalada de % não é a desta migration (md5 %)', r.alvo, md5(pg_catalog.pg_get_viewdef(v_oid, true));
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_class c, unnest(c.reloptions) o
                    WHERE c.oid = v_oid AND lower(o) IN ('security_invoker=on', 'security_invoker=true')) THEN
      RAISE EXCEPTION 'POS2 FALHOU: % perdeu security_invoker — passaria a ler como dono, sem RLS', r.alvo;
    END IF;
    IF (SELECT c.relacl::text FROM pg_catalog.pg_class c WHERE c.oid = v_oid)
       IS DISTINCT FROM (SELECT a.acl FROM promo_corte_acl_antes a WHERE a.alvo = r.alvo) THEN
      RAISE EXCEPTION 'POS3 FALHOU: o ACL de % mudou no replace', r.alvo;
    END IF;
  END LOOP;
  IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_constraint
                  WHERE conrelid = 'public.fornecedor_custo_adicional_config'::regclass
                    AND conname = 'fornecedor_custo_adicional_config_valor_valido' AND convalidated
                    AND pg_catalog.pg_get_constraintdef(oid) = 'CHECK (((valor >= (0)::numeric) AND (valor < ''Infinity''::numeric)))') THEN
    RAISE EXCEPTION 'POS4 FALHOU: o CHECK de valor do custo de fornecedor não está instalado e validado como o desta migration';
  END IF;
END
$post$;
