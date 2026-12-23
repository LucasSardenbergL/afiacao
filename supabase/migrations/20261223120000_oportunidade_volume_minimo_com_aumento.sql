-- Promoção com volume mínimo + aumento anunciado: o desconto da promoção só entra se a compra atinge o mínimo.
--
-- v_oportunidade_economica_hoje soma o desconto da promoção ao aumento evitado (cenário promo_e_aumento), e a
-- quantidade desse cenário vem SÓ do aumento: cobrir a demanda até o fim do mês seguinte à vigência. O volume mínimo
-- da faixa não era conferido. Com mínimo de 600 e compra de 98, a linha saía com o desconto das 600: economia
-- fabricada na tela, no contador e em "comprar mais?", e preço do item de gerar_pedidos_oportunidade_ciclo com um
-- desconto que o fornecedor não daria.
--
-- Agora a faixa não atingida fica fora da junção. Sobram as faixas atingidas; se nenhuma for, o SKU fica com UMA
-- linha aumento_apenas (não uma por faixa), com o desconto, o prazo e o evento só do aumento. A quantidade NÃO é
-- inflada até o mínimo: comprar estoque a mais por uma faixa maior é decisão de quem compra. Não mudam: promoção sem
-- volume mínimo, promoção sem aumento (promo_volume continua sugerindo o mínimo) e aumento sozinho. Demanda ausente:
-- não há quantidade que prove o mínimo, então a faixa também não entra (essa linha já não gerava compra).
--
-- Aumento que JÁ entrou em vigor também sai da conta: v_sku_aumento_vigente o mantém por 7 dias, e a view somava como
-- "evitado" um aumento que já está no preço (com prazo de ação no passado). Sem isso, a regra acima ainda esconderia,
-- nesses 7 dias, a oferta por volume legítima do SKU. Com um aumento vencido e outro futuro, vale só o futuro.
--
-- Em prod (2026-12-23): 0 campanhas ativas e 0 aumentos, nada muda hoje. Prova: db/test-oportunidade-volume-minimo.sh.
-- Aplicação: bun run db:aplicar (a transação é do executor: sem BEGIN/COMMIT aqui). Reverter = migration compensatória.

-- Trava ANTES de ler, para nenhuma outra sessão trocar a view entre a PRÉ e o replace.
DO $trava$
BEGIN
  IF to_regclass('public.v_oportunidade_economica_hoje') IS NOT NULL THEN
    ALTER VIEW public.v_oportunidade_economica_hoje SET (security_invoker = on);
  END IF;
END
$trava$;

-- A view viva tem de ser a predecessora revisada (md5 EXATO da prod em 2026-12-23) ou já esta.
DO $pre$
DECLARE
  v_vivo text;
BEGIN
  SELECT md5(pg_catalog.pg_get_viewdef(c.oid, true)) INTO v_vivo
    FROM pg_catalog.pg_class c WHERE c.oid = to_regclass('public.v_oportunidade_economica_hoje');
  IF v_vivo IS NULL OR v_vivo NOT IN ('e09dd154a4c9fa7d57c43f5d590500bf', '68977638ffd379d618d9008364b9ca1b') THEN
    RAISE EXCEPTION 'PRE FALHOU: a view public.v_oportunidade_economica_hoje viva (md5 %) não é a predecessora revisada nem esta — outra mudança chegou antes; reconcilie antes de aplicar', coalesce(v_vivo, 'ausente');
  END IF;
  CREATE TEMP TABLE oport_volume_acl_antes ON COMMIT DROP AS
    SELECT c.relacl::text AS acl FROM pg_catalog.pg_class c
     WHERE c.oid = to_regclass('public.v_oportunidade_economica_hoje');
END
$pre$;

-- O texto VIVO da prod; muda o recorte de `aumento_por_sku` (só vigência futura) e a junção em `base`: o aumento vem antes da promoção, e a faixa com volume mínimo
-- exige que a quantidade do aumento (a MESMA conta de qtde_oportunidade) o atinja. Colunas, ordem e tipos iguais;
-- security_invoker repetido (omiti-lo num replace RESETA a opção).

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
          WHERE v_sku_aumento_vigente.data_vigencia_efetiva > (now() AT TIME ZONE 'America/Sao_Paulo'::text)::date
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
             LEFT JOIN aumento_agregado_sku a ON lower(sp.empresa) = a.empresa_lower AND sp.sku_codigo_omie = a.sku_codigo_omie
             LEFT JOIN promo_por_sku p ON p.empresa = sp.empresa AND p.sku_codigo_omie = sp.sku_codigo_omie AND (p.volume_minimo IS NULL OR a.aumento_evitado_perc IS NULL OR ceil(sp.demanda_media_diaria * ((date_trunc('month'::text, a.proxima_vigencia_aumento::timestamp with time zone) + '2 mons'::interval - '1 day'::interval)::date - (now() AT TIME ZONE 'America/Sao_Paulo'::text)::date)::numeric) >= p.volume_minimo)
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

DO $post$
DECLARE
  v_oid oid := to_regclass('public.v_oportunidade_economica_hoje');
BEGIN
  IF v_oid IS NULL OR md5(pg_catalog.pg_get_viewdef(v_oid, true)) <> '68977638ffd379d618d9008364b9ca1b' THEN
    RAISE EXCEPTION 'POS1 FALHOU: a definição instalada não é a desta migration (md5 %)', md5(pg_catalog.pg_get_viewdef(v_oid, true));
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_class c, unnest(c.reloptions) o
                  WHERE c.oid = v_oid AND lower(o) IN ('security_invoker=on', 'security_invoker=true')) THEN
    RAISE EXCEPTION 'POS2 FALHOU: a view perdeu security_invoker — passaria a ler como dono, sem RLS';
  END IF;
  IF (SELECT c.relacl::text FROM pg_catalog.pg_class c WHERE c.oid = v_oid)
     IS DISTINCT FROM (SELECT a.acl FROM oport_volume_acl_antes a) THEN
    RAISE EXCEPTION 'POS3 FALHOU: o ACL da view mudou no replace';
  END IF;
END
$post$;
