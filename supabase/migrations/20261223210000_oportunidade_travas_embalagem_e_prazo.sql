-- Ciclo de oportunidade: respeita as travas do ciclo normal, sai na embalagem do portal e não perde o último dia.
-- Achados da revisão dos PRs 4721 a 4787 (2026-12-23), reproduzidos em PG17.
--
-- 1) Travas. O ciclo só olhava sku_parametros.ativo: comprava SKU com "Segurar compra" ativo, fora da reposição automática,
--    sem fornecedor ou de família não comprada. Em prod, dos 335 SKUs que um aumento geral compraria, 71 estavam segurados.
--    A regra fica em oportunidade_sku_bloqueio, que devolve o MOTIVO; o alerta do ciclo diz quantos ficaram fora e por quê.
--    Fornecedor de canal portal_b2b: SKU sem código no portal também fica fora (a edge recusaria o pedido inteiro).
-- 2) Embalagem. O item não gravava fator_embalagem_portal, e um SKU com fator diferente de 1 derrubava o envio de todos.
-- 3) Prazo. O gatilho só casava data_corte_pedido = hoje: campanha sem corte nunca disparava, corte depois da data fim
--    disparava com a promoção já fora da view, e prazo em dia sem expediente gerava um pedido que expirava antes de
--    alguém aprovar. Agora o prazo é o menor entre corte e data fim (véspera, no aumento), e o ciclo roda do último dia
--    útil do FORNECEDOR até o prazo. A tela lê o MESMO recorte (ciclo_oportunidade_eventos).
--    A vigência do aumento é a do item. O que já foi comprado nesse intervalo não volta até o próximo dia útil.
-- 4) Pedido em falha_envio há mais de 7 dias, sem sinal de que algo chegou ao Omie ou ao portal, deixa de contar como comprado.
-- 5) Cron e botão simultâneos: trava de transação, em vez de dois pedidos pendentes iguais.
--
-- O resto dos corpos é o vivo da prod. Em prod (2026-12-23): 0 pedidos de oportunidade, 0 campanhas ativas, 0 aumentos.
-- Prova: db/test-oportunidade-travas-e-prazo.sh. Aplicação: bun run db:aplicar (sem BEGIN/COMMIT: a transação é do
-- executor). Aplicar ANTES do Publish: a tela chama ciclo_oportunidade_eventos.

-- Trava ANTES de ler, para nenhuma outra sessão trocar os objetos entre a PRÉ e o replace.
DO $trava$
BEGIN
  IF to_regclass('public.v_oportunidade_economica_hoje') IS NOT NULL THEN
    ALTER VIEW public.v_oportunidade_economica_hoje SET (security_invoker = on);
  END IF;
  IF to_regprocedure('public.gerar_pedidos_oportunidade_ciclo(text, date, text[])') IS NOT NULL THEN
    ALTER FUNCTION public.gerar_pedidos_oportunidade_ciclo(text, date, text[]) VOLATILE;
  END IF;
  IF to_regprocedure('public.ciclo_oportunidade_do_dia(text, date)') IS NOT NULL THEN
    ALTER FUNCTION public.ciclo_oportunidade_do_dia(text, date) VOLATILE;
  END IF;
END
$trava$;

DO $pre$
DECLARE
  v_fn text; v_wr text; v_vw text;
BEGIN
  SELECT md5(p.prosrc) INTO v_fn FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure('public.gerar_pedidos_oportunidade_ciclo(text, date, text[])');
  SELECT md5(p.prosrc) INTO v_wr FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure('public.ciclo_oportunidade_do_dia(text, date)');
  SELECT md5(pg_catalog.pg_get_viewdef(c.oid, true)) INTO v_vw FROM pg_catalog.pg_class c WHERE c.oid = to_regclass('public.v_oportunidade_economica_hoje');
  IF v_fn IS NULL OR v_fn NOT IN ('dff509aeaabb9146050370664cd1c655', 'c0661f6d84e6a51a543d6ea151041e0f')
     OR v_wr IS NULL OR v_wr NOT IN ('7cdcfdb9161482ff739cfcd4468e8a3c', 'dac398a74fecb15db9c2082a88cc3bf9')
     OR v_vw IS NULL OR v_vw NOT IN ('68977638ffd379d618d9008364b9ca1b', 'c9b9a15aae63cfcc62a70adf410626a0') THEN
    RAISE EXCEPTION 'PRE FALHOU: objeto vivo não é a predecessora revisada nem este (função %, gatilho %, view %) — reconcilie antes de aplicar',
      coalesce(v_fn, 'ausente'), coalesce(v_wr, 'ausente'), coalesce(v_vw, 'ausente');
  END IF;
  CREATE TEMP TABLE oport_travas_acl_antes ON COMMIT DROP AS
    SELECT p.oid, p.proacl::text AS acl FROM pg_catalog.pg_proc p
     WHERE p.oid IN (to_regprocedure('public.gerar_pedidos_oportunidade_ciclo(text, date, text[])'), to_regprocedure('public.ciclo_oportunidade_do_dia(text, date)'))
    UNION ALL
    SELECT c.oid, c.relacl::text FROM pg_catalog.pg_class c WHERE c.oid = to_regclass('public.v_oportunidade_economica_hoje');
END
$pre$;

-- O prazo da promoção que a tela mostra é o que vale: o menor entre corte e data fim (LEAST ignora NULL).
CREATE OR REPLACE VIEW public.v_oportunidade_economica_hoje
  WITH (security_invoker = on)
  AS
 WITH promo_por_sku AS (
         SELECT pc.empresa,
            pc.id AS campanha_id,
            pc.nome AS campanha_nome,
            LEAST(pc.data_corte_pedido, pc.data_fim) AS data_corte_pedido,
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

-- Por que este SKU não entra em compra de oportunidade (NULL = entra). As travas do motor normal
-- (gerar_pedidos_sugeridos_ciclo) + o código do portal. INVOKER: quem gera pedido é o master, que lê todas as tabelas.
CREATE OR REPLACE FUNCTION public.oportunidade_sku_bloqueio(p_empresa text, p_sku bigint, p_fornecedor text)
 RETURNS text
 LANGUAGE sql
 STABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
  SELECT CASE
    -- Só o master lê reposicao_compra_suspensa: para os demais a RLS a mostra vazia, e o segurado sairia como livre.
    WHEN auth.uid() IS NOT NULL AND NOT private.cap_compras_ler(auth.uid()) THEN 'sem permissão para ler as travas'
    -- "Segurar compra": ativa enquanto não reativada; revisar_em é data de revisão, não vence sozinha.
    WHEN EXISTS (SELECT 1 FROM reposicao_compra_suspensa cs
                  WHERE cs.empresa = p_empresa AND cs.sku_codigo_omie = p_sku AND cs.reativado_em IS NULL) THEN 'compra segurada'
    WHEN btrim(COALESCE(p_fornecedor, '')) = '' THEN 'sem fornecedor'
    WHEN NOT EXISTS (SELECT 1 FROM sku_parametros sp
                      WHERE sp.empresa = p_empresa AND sp.sku_codigo_omie = p_sku
                        AND sp.habilitado_reposicao_automatica = true
                        AND COALESCE(sp.tipo_reposicao, 'automatica') = 'automatica') THEN 'fora da reposição automática'
    WHEN EXISTS (SELECT 1 FROM omie_products op JOIN familia_nao_comprada fnc ON fnc.empresa = p_empresa AND fnc.familia = op.familia
                  WHERE op.omie_codigo_produto = p_sku AND op.account = lower(p_empresa)) THEN 'família não comprada'
    WHEN EXISTS (SELECT 1 FROM omie_products op
                  WHERE op.omie_codigo_produto = p_sku AND op.account = lower(p_empresa)
                    AND (op.ativo = false OR op.descricao ILIKE '%450ML' OR op.descricao ILIKE '%405ML'
                         OR COALESCE(op.tipo_produto, op.metadata ->> 'tipo_produto') = '04'))
      OR EXISTS (SELECT 1 FROM sku_status_omie sso
                  WHERE sso.empresa = p_empresa AND sso.sku_codigo_omie = p_sku::text AND sso.ativo_no_omie = false) THEN 'produto inativo ou não comprado'
    WHEN EXISTS (SELECT 1 FROM fornecedor_habilitado_reposicao fh
                  WHERE fh.empresa = p_empresa AND fh.fornecedor_nome = p_fornecedor AND fh.canal_pedido = 'portal_b2b')
     AND NOT EXISTS (SELECT 1 FROM sku_fornecedor_externo sfe
                      WHERE sfe.empresa = p_empresa AND sfe.fornecedor_nome = p_fornecedor AND sfe.sku_omie::text = p_sku::text
                        AND sfe.ativo = true AND btrim(COALESCE(sfe.sku_portal, '')) <> ''
                        AND COALESCE(sfe.fator_conversao, 1) > 0 AND COALESCE(sfe.fator_conversao, 1) < 1e9) THEN 'sem código no portal'
  END
$function$;
REVOKE ALL ON FUNCTION public.oportunidade_sku_bloqueio(text, bigint, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.oportunidade_sku_bloqueio(text, bigint, text) TO authenticated, service_role;

-- Quantos eventos pedem o ciclo no dia: campanha que permite oportunidade e aumento, cada um com o seu prazo (o último dia
-- em que a view ainda o oferece). Conta do último dia útil do fornecedor até o prazo: o próximo dia útil já passa dele.
-- Calendário sem resposta (fornecedor fechado por mais de um ano) = só no próprio prazo.
CREATE OR REPLACE FUNCTION public.ciclo_oportunidade_eventos(p_empresa text DEFAULT 'OBEN'::text, p_data_ciclo date DEFAULT ((now() AT TIME ZONE 'America/Sao_Paulo'::text))::date)
 RETURNS TABLE(campanhas integer, aumentos integer)
 LANGUAGE sql
 STABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
  WITH eventos AS (
    SELECT 'campanha' AS tipo, pc.id, pc.fornecedor_nome, LEAST(pc.data_corte_pedido, pc.data_fim) AS prazo
      FROM promocao_campanha pc
     WHERE pc.empresa = p_empresa AND pc.estado = 'ativa' AND pc.permite_pedido_oportunidade = true AND pc.data_inicio <= p_data_ciclo
    UNION ALL
    -- a vigência é a do ITEM, como em v_sku_aumento_vigente: pelo cabeçalho, o item com data própria perdia a véspera
    SELECT 'aumento', fa.id, fa.fornecedor_nome, COALESCE(fai.data_vigencia_especifica, fa.data_vigencia) - 1
      FROM fornecedor_aumento_anunciado fa
      JOIN fornecedor_aumento_item fai ON fai.aumento_id = fa.id AND fai.ativo = true AND fai.confirmado = true
     WHERE fa.empresa = p_empresa AND fa.estado IN ('ativo', 'vigente')
  ), do_dia AS (
    SELECT DISTINCT e.tipo, e.id FROM eventos e
     WHERE CASE WHEN e.prazo = p_data_ciclo THEN true
                WHEN e.prazo > p_data_ciclo
                  THEN COALESCE(public.calendario_somar_dias_uteis_fornecedor(p_empresa, e.fornecedor_nome, p_data_ciclo, 1) > e.prazo, false)
                ELSE false END
  )
  SELECT (count(*) FILTER (WHERE tipo = 'campanha'))::int, (count(*) FILTER (WHERE tipo = 'aumento'))::int FROM do_dia
$function$;
REVOKE ALL ON FUNCTION public.ciclo_oportunidade_eventos(text, date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.ciclo_oportunidade_eventos(text, date) TO authenticated, service_role;


CREATE OR REPLACE FUNCTION public.gerar_pedidos_oportunidade_ciclo(p_empresa text DEFAULT 'OBEN'::text, p_data_ciclo date DEFAULT ((now() AT TIME ZONE 'America/Sao_Paulo'::text))::date, p_cenarios text[] DEFAULT ARRAY['promo_flat'::text, 'promo_volume'::text, 'promo_e_aumento'::text, 'aumento_apenas'::text])
 RETURNS TABLE(pedidos_gerados integer, skus_incluidos integer, valor_total numeric, economia_bruta numeric, cenarios_cobertos text[])
 LANGUAGE plpgsql
 SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_pedidos int := 0;
  v_skus int := 0;
  v_valor numeric := 0;
  v_economia numeric := 0;
  v_cenarios_encontrados text[];
BEGIN
  -- [CONCORRÊNCIA] cron e botão ao mesmo tempo: o DELETE de um não via o INSERT ainda não commitado do outro, e ficavam
  -- dois pedidos pendentes iguais. Quem chega depois espera, e o DELETE abaixo já enxerga o que o primeiro gravou.
  PERFORM pg_advisory_xact_lock(hashtext('gerar_pedidos_oportunidade_ciclo:' || lower(p_empresa)));

  -- Remove pedidos oportunidade pendentes do mesmo ciclo (idempotente). Os de outro dia a edge
  -- gerar-pedidos-diario expira de manhã; se ela falhar, contam como comprados.
  DELETE FROM pedido_compra_sugerido
  WHERE empresa = p_empresa
    AND data_ciclo = p_data_ciclo
    AND tipo_ciclo LIKE 'oportunidade_%'
    AND status = 'pendente_aprovacao';

  -- Identifica cenários presentes
  SELECT array_agg(DISTINCT cenario) INTO v_cenarios_encontrados
  FROM v_oportunidade_economica_hoje
  WHERE empresa = p_empresa
    AND cenario = ANY(p_cenarios)
    AND economia_bruta_estimada > 0;

  -- Gera um pedido por (fornecedor, cenário_tipo)
  -- cenário_tipo: 'promo' (inclui flat, volume, promo_e_aumento) ou 'aumento'
  -- [POLÍTICA WP] (giro de corante, Fase 2, §8.4) pares (sku, sku_par) dos grupos WP com piloto ligado; desligado = vazio.
  WITH wp_piloto AS (
    SELECT * FROM public.tint_politica_wp_skus_piloto(p_empresa)
  ),
  -- [COMPRAS] pedidos economicamente ativos, NORMAIS ou de OPORTUNIDADE (espelha o NOT EXISTS 4/4 da RPC normal, na
  -- direção inversa — anti compra dupla). O filho de um pedido dividido nasce 'normal': o tipo vem também do pai.
  itens_ativos AS (
    SELECT pcin.sku_codigo_omie AS sku, p_data_ciclo - pcsn.data_ciclo AS dias,
           COALESCE(pcsn.tipo_ciclo LIKE 'oportunidade_%', false) OR COALESCE(pcsp.tipo_ciclo LIKE 'oportunidade_%', false) AS oportunidade,
           COALESCE(pcin.qtde_final, pcin.qtde_sugerida) AS qtde
    FROM pedido_compra_item pcin
    JOIN pedido_compra_sugerido pcsn ON pcsn.id = pcin.pedido_id
    LEFT JOIN pedido_compra_sugerido pcsp ON pcsp.id = pcsn.split_parent_id
    WHERE pcsn.empresa = p_empresa
      AND pcsn.status IN ('pendente_aprovacao','bloqueado_guardrail','aprovado_aguardando_disparo','falha_envio','disparado','disparado_simulado','concluido_recebido')
      -- 'disparado_simulado' = PO REAL no Omie: o dry_run da edge disparar-pedidos-aprovados chama
      -- IncluirPedCompra. Espelha o em_transito do motor (20260925225004); fora da lista, o SKU desse
      -- PO voltava a ser ofertado aqui = compra dupla antecipada.
      -- [FANTASMA] espelha a guarda da RPC normal (migration 20260802120000, pedido #1276):
      -- erro TERMINAL do portal significa que NADA foi colocado no fornecedor, logo NAO ha
      -- compra para duplicar — e bloquear a oferta so queima a economia da promocao/aumento.
      -- Fail-CLOSED: basta UM sinal de que algo chegou (protocolo do portal ou n. do pedido
      -- no Omie) para o pedido seguir bloqueando. Comprar duas vezes queima caixa; aqui o
      -- downside e MAIOR que na RPC normal, porque a qtde de oportunidade e antecipada.
      -- IS NOT DISTINCT FROM, nao "=": negacao e NULL-blind. Com "=" e a coluna NULL o
      -- predicado inteiro vira NULL, NOT(NULL) e NULL, e o pedido SAUDAVEL desaparece do
      -- NOT EXISTS — destravando a oferta de TODO SKU em pedido aprovado (compra dupla em
      -- escala, nao so no caso fantasma). Pego pelo db/test-oportunidade-erro-terminal.sh.
      AND NOT (
            pcsn.status = 'aprovado_aguardando_disparo'
        AND pcsn.status_envio_portal IS NOT DISTINCT FROM 'erro_nao_retentavel'
        AND pcsn.portal_protocolo IS NULL
        AND pcsn.omie_pedido_compra_numero IS NULL
      )
      -- [FALHA NO ENVIO] sem protocolo e sem nº no Omie, depois da janela de 7 dias, o pedido não é compra: contá-lo
      -- para sempre reduzia a compra seguinte. O motor normal também não o conta como a caminho. Dentro dos 7 dias
      -- segue contando (ainda pode ser reenviado), e basta UM sinal de que algo pode ter chegado para contar sempre:
      -- protocolo, nº no Omie, disparo sem desfecho (disparo_claim_em fica quando o Omie não respondeu) ou estado do portal
      -- que não seja comprovadamente "não enviado".
      AND NOT (
            pcsn.status = 'falha_envio'
        AND p_data_ciclo - pcsn.data_ciclo > 7
        AND pcsn.portal_protocolo IS NULL
        AND pcsn.omie_pedido_compra_numero IS NULL
        AND pcsn.disparo_claim_em IS NULL
        AND COALESCE(pcsn.status_envio_portal, 'nao_aplicavel') IN ('nao_aplicavel', 'pendente_envio_portal', 'erro_nao_retentavel')
      )
  ),
  -- [POLÍTICA WP] para WP com piloto ligado a reserva é do GRUPO (QT+GL): a compra de QUALQUER embalagem do grupo atende
  -- a mesma necessidade. Desligado, wp_piloto é vazio = só o próprio SKU. ATENÇÃO ao ligar o piloto: a quantidade do
  -- par está na unidade DELE e a sobra sai errada (10 galões contam como 10 quartinhos); converter pelo fator, e a mesma
  -- compra abate a necessidade das duas embalagens. A lista do piloto traz também o par (sku, sku): fora daqui, senão a
  -- compra do próprio SKU contaria em dobro.
  compras_ativas AS (
    SELECT ia.sku, false AS do_par, ia.dias, ia.oportunidade, ia.qtde FROM itens_ativos ia
    UNION ALL
    SELECT wpp.sku, true, ia.dias, ia.oportunidade, ia.qtde FROM itens_ativos ia JOIN wp_piloto wpp ON wpp.sku_par = ia.sku AND wpp.sku_par <> wpp.sku
  ),
  -- [DIFERENÇA] tudo que foi comprado de oportunidade desde cada compra. O que resta hoje é o MAIOR valor de
  -- (comprado desde a compra k - demanda × dias desde k), nunca negativo: descontar a demanda de cada compra em
  -- separado contaria o mesmo consumo duas vezes, e somar tudo desde a mais antiga cobraria dias já sem estoque dela.
  acumulado AS (
    SELECT ca.sku, ca.dias, sum(ca.qtde) OVER (PARTITION BY ca.sku ORDER BY ca.dias) AS comprado
    FROM compras_ativas ca WHERE ca.oportunidade
  ),
  -- [PERMISSÃO] campanha que não permite oportunidade + aumento do mesmo SKU: sobra a compra pelo AUMENTO, com os
  -- números só dele (a quantidade de promo_e_aumento já é a do aumento). Sem aumento, o filtro abaixo a exclui. O mesmo
  -- vale quando a diferença não chega ao volume mínimo da faixa.
  ofertas AS (
    SELECT v.empresa, v.sku_codigo_omie, v.sku_descricao, v.fornecedor_nome,
           CASE WHEN x.so_aumento THEN 'aumento_apenas' ELSE v.cenario END AS cenario,
           -- desconto_total_perc = benefício econômico (promoção + aumento evitado); desconto_preco_perc = o que baixa o preço
           CASE WHEN x.so_aumento THEN v.aumento_evitado_perc ELSE v.desconto_total_perc END AS desconto_total_perc,
           CASE WHEN x.so_aumento THEN NULL ELSE v.desconto_promo_perc END AS desconto_preco_perc,
           v.preco_item_eoq * (1 - COALESCE(CASE WHEN x.so_aumento THEN NULL ELSE v.desconto_promo_perc END, 0) / 100) AS preco_compra,
           CASE WHEN x.so_aumento THEN NULL ELSE v.campanha_id END AS campanha_id,
           CASE WHEN x.so_aumento THEN NULL ELSE v.promo_item_id END AS promo_item_id,
           v.aumentos_json, v.demanda_diaria, GREATEST(v.qtde_base - r.sobra, 0) AS qtde_base, q.qtde AS qtde_oportunidade, v.preco_item_eoq,
           CASE WHEN v.demanda_diaria > 0
                THEN round(q.qtde * v.preco_item_eoq * CASE WHEN x.so_aumento THEN v.aumento_evitado_perc ELSE v.desconto_total_perc END / 100, 2)
           END AS economia_bruta_estimada,
           v.custo_capital_efetivo_perc,
           pf.fator AS fator_embalagem_portal
      FROM v_oportunidade_economica_hoje v
      LEFT JOIN promocao_item piv ON piv.id = v.promo_item_id
      -- [EMBALAGEM PORTAL] o mesmo recorte do motor normal: só fator ativo, finito, > 0 e diferente de 1, do fornecedor da
      -- linha. Sem gravá-lo no item, a edge do portal recusa o pedido INTEIRO (fator_aprovado_ausente).
      LEFT JOIN LATERAL (
           SELECT sfe.fator_conversao AS fator FROM sku_fornecedor_externo sfe
            WHERE sfe.empresa = v.empresa AND sfe.sku_omie::text = v.sku_codigo_omie::text AND sfe.fornecedor_nome = v.fornecedor_nome
              AND sfe.ativo = true AND sfe.fator_conversao > 0 AND sfe.fator_conversao <> 1 AND sfe.fator_conversao < 1e9
           ) pf ON true
     CROSS JOIN LATERAL (
           SELECT GREATEST(COALESCE(max(ac.comprado - v.demanda_diaria * ac.dias), 0), 0) AS sobra
             FROM acumulado ac WHERE ac.sku = v.sku_codigo_omie::text
           ) r
     CROSS JOIN LATERAL (
           SELECT CASE WHEN r.sobra = 0 THEN v.qtde_oportunidade
                       WHEN v.cenario = 'promo_volume' THEN
                         CASE WHEN floor(v.qtde_base - r.sobra) > 0 THEN GREATEST(floor(v.qtde_base - r.sobra), piv.volume_minimo) ELSE 0 END
                       ELSE floor(v.qtde_oportunidade - r.sobra) END AS qtde
           ) q0
     -- [EMBALAGEM PORTAL] múltiplo da embalagem ANTES da aprovação, com a conta do motor normal (round 6, ceil, mínimo 1).
     -- Diferença de compra anterior arredonda para BAIXO, como a diferença em unidades; o volume mínimo, para cima.
     CROSS JOIN LATERAL (
           SELECT CASE WHEN pf.fator IS NULL OR COALESCE(q0.qtde, 0) <= 0 THEN q0.qtde
                       WHEN r.sobra = 0 OR v.cenario = 'promo_volume'
                         THEN trim_scale(round(GREATEST(1, ceil(round(q0.qtde * pf.fator, 6))) / pf.fator, 6))
                       ELSE trim_scale(round(floor(round(q0.qtde * pf.fator, 6)) / pf.fator, 6)) END AS qtde
           ) q
     CROSS JOIN LATERAL (
           SELECT v.campanha_id IS NOT NULL AND v.aumento_evitado_perc IS NOT NULL
                  AND (COALESCE(q.qtde < piv.volume_minimo, false)
                       OR NOT EXISTS (SELECT 1 FROM promocao_campanha pcx
                                       WHERE pcx.id = v.campanha_id AND pcx.permite_pedido_oportunidade = true)) AS so_aumento
           ) x
     WHERE v.empresa = p_empresa
       -- [TRAVAS] as do ciclo normal, inclusive "Segurar compra". Sem elas o aumento de uma família comprava o que
       -- alguém mandou segurar.
       AND public.oportunidade_sku_bloqueio(v.empresa, v.sku_codigo_omie, v.fornecedor_nome) IS NULL
  ),
  -- [ITEM ÚNICO] a view traz uma linha por ITEM de promoção: o mesmo SKU em 2 campanhas, ou em 2 faixas de volume da
  -- mesma, são 2 ofertas ALTERNATIVAS da mesma necessidade, não 2 compras. Fica UMA por SKU: a de maior economia
  -- líquida do capital parado no excedente, o critério de v_promocao_avaliacao_hoje no ciclo normal. Cabeçalho e
  -- itens leem ESTA lista: os filtros abaixo valem para os dois.
  oportunidades AS (
    SELECT DISTINCT ON (voeh.sku_codigo_omie) *,
      CASE
        WHEN cenario IN ('promo_flat', 'promo_volume', 'promo_e_aumento')
          THEN 'oportunidade_promo'
        ELSE 'oportunidade_aumento'
      END AS tipo_ciclo_dest,
      CASE
        WHEN cenario IN ('promo_flat', 'promo_volume', 'promo_e_aumento')
          THEN campanha_id
        ELSE NULL
      END AS evento_promo_id,
      CASE
        WHEN cenario = 'aumento_apenas'
          THEN (aumentos_json -> 0 -> 0 ->> 'aumento_id')::bigint
        ELSE NULL
      END AS evento_aumento_id
    FROM ofertas voeh
    WHERE voeh.empresa = p_empresa
      AND voeh.cenario = ANY(p_cenarios)
      AND voeh.economia_bruta_estimada > 0
      AND voeh.qtde_oportunidade > 0
      -- [SIMETRIA-NORMAL] pedido normal (ou da outra embalagem WP) dos últimos 7 dias bloqueia o SKU, como antes. Pedido de
      -- oportunidade só bloqueia até o próximo dia útil do fornecedor (não reoferecer o que quem aprovou acabou de reduzir): depois o
      -- que resta dele já saiu da quantidade, acima.
      AND NOT EXISTS (
            SELECT 1 FROM compras_ativas ca
            WHERE ca.sku = voeh.sku_codigo_omie::text
              AND (ca.dias <= CASE WHEN ca.oportunidade AND NOT ca.do_par THEN 0 ELSE 7 END
                   -- [MESMO PRAZO] o ciclo roda do último dia útil do fornecedor até o prazo: sem isto, o que o comprador
                   -- cortou na sexta voltava no sábado e no domingo, e a faixa de volume recomprava o mínimo.
                   OR (ca.oportunidade AND NOT ca.do_par
                       AND COALESCE(public.calendario_somar_dias_uteis_fornecedor(p_empresa, voeh.fornecedor_nome, p_data_ciclo - ca.dias, 1) > p_data_ciclo, false)))
          )
      -- [PERMISSÃO] campanha com permite_pedido_oportunidade = false não gera compra de oportunidade (comentário da
      -- coluna e manual). Antes da escolha: senão a proibida venceria a permitida e o SKU sumia do pedido certo.
      AND (voeh.campanha_id IS NULL
           OR EXISTS (SELECT 1 FROM promocao_campanha pcp
                       WHERE pcp.id = voeh.campanha_id AND pcp.permite_pedido_oportunidade = true))
    -- 1º a faixa cujo volume mínimo a compra atinge (com aumento junto, a quantidade vem do aumento e pode ficar
    -- abaixo); empate ou custo de capital ausente = a de MENOR quantidade, nunca a de maior desconto por omissão.
    ORDER BY voeh.sku_codigo_omie,
             COALESCE(voeh.qtde_oportunidade >= (SELECT pim.volume_minimo FROM promocao_item pim WHERE pim.id = voeh.promo_item_id), true) DESC,
             voeh.qtde_oportunidade * voeh.preco_item_eoq
               * (voeh.desconto_total_perc
                  - voeh.custo_capital_efetivo_perc
                    * GREATEST(voeh.qtde_oportunidade - COALESCE(voeh.qtde_base, 0), 0) / NULLIF(voeh.demanda_diaria, 0) / 365) DESC NULLS LAST,
             voeh.qtde_oportunidade,
             voeh.desconto_total_perc DESC,
             voeh.promo_item_id
  ),
  pedidos_criados AS (
    INSERT INTO pedido_compra_sugerido (
      empresa, fornecedor_nome, grupo_codigo, data_ciclo,
      horario_corte_planejado, valor_total, num_skus, status,
      tipo_ciclo, origem_evento_id, origem_evento_tipo
    )
    SELECT
      o.empresa,
      o.fornecedor_nome,
      NULL,  -- oportunidade não respeita grupo; é um pedido único por fornecedor
      p_data_ciclo,
      ((p_data_ciclo + TIME '18:00') AT TIME ZONE 'America/Sao_Paulo'),
      SUM(o.qtde_oportunidade * o.preco_compra),
      COUNT(*),
      'pendente_aprovacao',
      o.tipo_ciclo_dest,
      COALESCE(o.evento_promo_id, o.evento_aumento_id),
      CASE WHEN o.evento_promo_id IS NOT NULL THEN 'campanha_promocao' ELSE 'aumento_anunciado' END
    FROM oportunidades o
    GROUP BY o.empresa, o.fornecedor_nome, o.tipo_ciclo_dest, o.evento_promo_id, o.evento_aumento_id
    RETURNING id, fornecedor_nome, tipo_ciclo, origem_evento_id, origem_evento_tipo
  )
  INSERT INTO pedido_compra_item (
    pedido_id, sku_codigo_omie, sku_descricao,
    estoque_atual, ponto_pedido, estoque_maximo,
    qtde_sugerida, qtde_final, preco_unitario, valor_linha, primeira_compra,
    modo_promocao, promocao_item_id, preco_sem_desconto, desconto_perc_aplicado,
    economia_estimada_valor, fator_embalagem_portal
  )
  SELECT
    pc.id,
    o.sku_codigo_omie,
    o.sku_descricao,
    NULL, NULL, NULL,  -- não aplicável em oportunidade
    o.qtde_oportunidade,
    o.qtde_oportunidade,
    o.preco_compra,
    o.qtde_oportunidade * o.preco_compra,
    false,
    CASE
      WHEN o.cenario IN ('promo_flat') THEN 'flat'
      WHEN o.cenario IN ('promo_volume', 'promo_e_aumento') THEN 'forward_buying'
      ELSE NULL
    END,
    o.promo_item_id,
    o.preco_item_eoq,
    o.desconto_preco_perc,
    o.economia_bruta_estimada,
    o.fator_embalagem_portal
  FROM oportunidades o
  -- [ITEM ÚNICO] a MESMA partição do GROUP BY do cabeçalho. Só por fornecedor + tipo, cada item entrava no pedido
  -- de TODAS as campanhas (ou aumentos) do fornecedor. IS NOT DISTINCT FROM: o GROUP BY junta NULL com NULL.
  JOIN pedidos_criados pc
    ON pc.fornecedor_nome IS NOT DISTINCT FROM o.fornecedor_nome
   AND pc.tipo_ciclo = o.tipo_ciclo_dest
   AND pc.origem_evento_id IS NOT DISTINCT FROM COALESCE(o.evento_promo_id, o.evento_aumento_id);

  -- Agrega retorno
  -- [FIX-AMBIGUIDADE] o corpo do snapshot fazia SUM(valor_total) sem qualificar — colide com a
  -- coluna OUT homônima do RETURNS TABLE → "column reference valor_total is ambiguous" em
  -- RUNTIME (late-bound; o CREATE passa). Como o wrapper ciclo_oportunidade_do_dia só chama
  -- esta função em dia de corte de campanha/véspera de aumento, a falha era SILENCIOSA e
  -- ocorria exatamente nos dias com evento (rollback no cron — pedido de oportunidade nunca
  -- nascia). Mesmo modo-de-falha do incidente aplicar_promocoes (§10). Pego pelo PG17 que
  -- EXECUTA a função, não só a cria.
  SELECT
    COUNT(*),
    COALESCE(SUM(pcs0.num_skus), 0),
    COALESCE(SUM(pcs0.valor_total), 0)
  INTO v_pedidos, v_skus, v_valor
  FROM pedido_compra_sugerido pcs0
  WHERE pcs0.empresa = p_empresa
    AND pcs0.data_ciclo = p_data_ciclo
    AND pcs0.tipo_ciclo LIKE 'oportunidade_%'
    AND pcs0.status = 'pendente_aprovacao';

  SELECT COALESCE(SUM(economia_estimada_valor), 0)
  INTO v_economia
  FROM pedido_compra_item pci
  JOIN pedido_compra_sugerido pcs ON pcs.id = pci.pedido_id
  WHERE pcs.empresa = p_empresa
    AND pcs.data_ciclo = p_data_ciclo
    AND pcs.tipo_ciclo LIKE 'oportunidade_%'
    AND pcs.status = 'pendente_aprovacao';

  RETURN QUERY SELECT v_pedidos, v_skus, v_valor, v_economia, v_cenarios_encontrados;
END;
$function$;

CREATE OR REPLACE FUNCTION public.ciclo_oportunidade_do_dia(p_empresa text DEFAULT 'OBEN'::text, p_data_ciclo date DEFAULT ((now() AT TIME ZONE 'America/Sao_Paulo'::text))::date)
 RETURNS TABLE(executou boolean, motivo text, pedidos_gerados integer, skus_incluidos integer, economia_estimada numeric)
 LANGUAGE plpgsql
 SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_campanhas_hoje int;
  v_aumentos_hoje int;
  v_result record;
  v_motivo text := '';
  v_fora text;
  v_inicio timestamptz := clock_timestamp();
BEGIN
  SELECT e.campanhas, e.aumentos INTO v_campanhas_hoje, v_aumentos_hoje
  FROM public.ciclo_oportunidade_eventos(p_empresa, p_data_ciclo) e;

  IF v_campanhas_hoje = 0 AND v_aumentos_hoje = 0 THEN
    PERFORM public._registrar_ciclo_oportunidade(v_inicio,
      jsonb_build_object('executou', false, 'motivo', 'sem_eventos_hoje', 'empresa', p_empresa));
    RETURN QUERY SELECT false, 'sem_eventos_hoje'::text, 0, 0, 0::numeric;
    RETURN;
  END IF;

  v_motivo := CASE
    WHEN v_campanhas_hoje > 0 AND v_aumentos_hoje > 0 THEN 'promo_e_aumento'
    WHEN v_campanhas_hoje > 0 THEN 'corte_promocao'
    ELSE 'vespera_aumento'
  END;

  SELECT * INTO v_result
  FROM gerar_pedidos_oportunidade_ciclo(p_empresa, p_data_ciclo)
  LIMIT 1;

  -- [TRAVAS] quem ficou de fora e por quê: a véspera é a única chance, e uma exclusão calada seria compra perdida.
  SELECT string_agg(x.motivo || ': ' || x.n, ', ' ORDER BY x.motivo) INTO v_fora
  FROM (
    SELECT public.oportunidade_sku_bloqueio(v.empresa, v.sku_codigo_omie, v.fornecedor_nome) AS motivo, count(DISTINCT v.sku_codigo_omie) AS n
    FROM v_oportunidade_economica_hoje v
    WHERE v.empresa = p_empresa AND v.economia_bruta_estimada > 0
    GROUP BY 1
  ) x
  WHERE x.motivo IS NOT NULL;

  INSERT INTO fornecedor_alerta (
    empresa, tipo, severidade, titulo, mensagem
  ) VALUES (
    p_empresa, 'oportunidade_calculada', 'atencao',
    'Ciclo oportunidade gerado: ' || v_motivo,
    format('Foram gerados %s pedidos cobrindo %s SKUs com economia bruta estimada de R$ %s. Revisar em /admin/reposicao/pedidos.',
           v_result.pedidos_gerados, v_result.skus_incluidos, v_result.valor_total)
      || COALESCE(' SKUs fora por trava de compra (' || v_fora || ').', '')
  );

  PERFORM public._registrar_ciclo_oportunidade(v_inicio,
    jsonb_build_object('executou', true, 'motivo', v_motivo, 'empresa', p_empresa,
                       'pedidos_gerados', v_result.pedidos_gerados,
                       'skus_incluidos', v_result.skus_incluidos,
                       'economia_estimada', v_result.valor_total));

  RETURN QUERY SELECT true, v_motivo, v_result.pedidos_gerados, v_result.skus_incluidos, v_result.valor_total;
END;
$function$;

DO $post$
DECLARE
  v_fn oid := to_regprocedure('public.gerar_pedidos_oportunidade_ciclo(text, date, text[])');
  v_wr oid := to_regprocedure('public.ciclo_oportunidade_do_dia(text, date)');
  v_vw oid := to_regclass('public.v_oportunidade_economica_hoje');
  v_novas oid[] := ARRAY[to_regprocedure('public.oportunidade_sku_bloqueio(text, bigint, text)')::oid, to_regprocedure('public.ciclo_oportunidade_eventos(text, date)')::oid];
BEGIN
  IF (SELECT md5(p.prosrc) FROM pg_catalog.pg_proc p WHERE p.oid = v_fn) IS DISTINCT FROM 'c0661f6d84e6a51a543d6ea151041e0f'
     OR (SELECT md5(p.prosrc) FROM pg_catalog.pg_proc p WHERE p.oid = v_wr) IS DISTINCT FROM 'dac398a74fecb15db9c2082a88cc3bf9'
     OR md5(pg_catalog.pg_get_viewdef(v_vw, true)) IS DISTINCT FROM 'c9b9a15aae63cfcc62a70adf410626a0' THEN
    RAISE EXCEPTION 'POS1 FALHOU: função, gatilho ou view instalados não são os desta migration (%, %, %)',
      (SELECT md5(p.prosrc) FROM pg_catalog.pg_proc p WHERE p.oid = v_fn), (SELECT md5(p.prosrc) FROM pg_catalog.pg_proc p WHERE p.oid = v_wr), md5(pg_catalog.pg_get_viewdef(v_vw, true));
  END IF;
  IF (SELECT count(*) FROM pg_catalog.pg_proc p
       WHERE p.oid = ANY (v_novas || v_fn || v_wr) AND NOT p.prosecdef
         AND array_to_string(p.proconfig, ';') = 'search_path=public, pg_temp') <> 4
     OR NOT EXISTS (SELECT 1 FROM pg_catalog.pg_class c, unnest(c.reloptions) o WHERE c.oid = v_vw AND lower(o) IN ('security_invoker=on', 'security_invoker=true')) THEN
    RAISE EXCEPTION 'POS2 FALHOU: esperado INVOKER com search_path=public, pg_temp nas 4 funções e security_invoker na view';
  END IF;
  IF EXISTS (SELECT 1 FROM oport_travas_acl_antes a
              WHERE a.acl IS DISTINCT FROM COALESCE((SELECT p.proacl::text FROM pg_catalog.pg_proc p WHERE p.oid = a.oid), (SELECT c.relacl::text FROM pg_catalog.pg_class c WHERE c.oid = a.oid))) THEN
    RAISE EXCEPTION 'POS3 FALHOU: o ACL mudou no replace';
  END IF;
  IF EXISTS (SELECT 1 FROM unnest(v_novas) o WHERE has_function_privilege('anon', o, 'EXECUTE') OR NOT has_function_privilege('authenticated', o, 'EXECUTE')) THEN
    RAISE EXCEPTION 'POS4 FALHOU: função nova aberta a anon ou fechada a authenticated';
  END IF;
END
$post$;
