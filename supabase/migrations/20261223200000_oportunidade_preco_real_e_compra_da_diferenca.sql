-- Ciclo de oportunidade: o aumento evitado não baixa mais o preço do pedido, e a compra anterior desconta da nova em
-- vez de bloquear o SKU inteiro.
--
-- 1) Preço. O item gravava preço × (1 - desconto da promoção - AUMENTO EVITADO). Comprar antes do aumento é pagar o
--    preço de hoje (preco_item_eoq, o custo atual que o sistema conhece), não um menor: num aumento de 8%, o item de R$ 11,00 saía a R$ 10,12 e ia assim para o Omie. Agora
--    só o desconto da promoção baixa o preço (preco_unitario, valor_linha, desconto_perc_aplicado; NULL sem promoção).
--    O aumento evitado segue na economia estimada. E o total do cabeçalho passa a ser a soma dos itens (ignorava o
--    desconto).
-- 2) Diferença. 20261223150000 bloqueava o SKU enquanto a compra de oportunidade anterior cobrisse a demanda. Qualquer
--    sobra na véspera do aumento seguinte tirava o SKU inteiro, e a véspera é a única chance: com a quantidade
--    arredondada para cima, quase todo SKU tem sobra. Agora o ciclo calcula o que ainda resta dessas compras
--    (comprado - demanda × dias, compra por compra) e pede só o que falta. A sobra já impede a compra dupla, então o
--    piso de 7 dias sai para pedido de oportunidade (corte e véspera na mesma semana perdiam o aumento); no MESMO dia
--    segue bloqueando, para não reoferecer o que quem aprovou acabou de reduzir. Pedido normal: 7 dias, como antes.
--    A diferença arredonda para baixo: a necessidade já vem arredondada para cima, e a fração viraria 1 un a mais.
--    Faixa com volume mínimo: se há aumento e a diferença não chega ao mínimo, a compra fica só pelo aumento (sem um
--    desconto que o fornecedor não daria); sem aumento, se ainda falta algo da quantidade do ciclo, compra o mínimo.
--    SKU sem quantidade de ciclo calculada: qualquer sobra segue bloqueando a faixa (não dá para saber se falta).
--
-- O resto do corpo é o da prod (20261223150000). Em prod (2026-12-23): 0 pedidos de oportunidade até hoje — latente.
-- Prova: db/test-oportunidade-preco-e-diferenca.sh. Aplicação: bun run db:aplicar (sem BEGIN/COMMIT: a transação é
-- do executor).

DO $trava$
BEGIN
  IF to_regprocedure('public.gerar_pedidos_oportunidade_ciclo(text, date, text[])') IS NOT NULL THEN
    ALTER FUNCTION public.gerar_pedidos_oportunidade_ciclo(text, date, text[]) VOLATILE;
  END IF;
END
$trava$;

DO $pre$
DECLARE
  v_vivo text;
BEGIN
  SELECT md5(p.prosrc) INTO v_vivo FROM pg_catalog.pg_proc p
   WHERE p.oid = to_regprocedure('public.gerar_pedidos_oportunidade_ciclo(text, date, text[])');
  IF v_vivo IS NULL OR v_vivo NOT IN ('16787913939710dadcdf8e3d62b6b852', 'dff509aeaabb9146050370664cd1c655') THEN
    RAISE EXCEPTION 'PRE FALHOU: gerar_pedidos_oportunidade_ciclo viva (md5 %) não é a predecessora revisada nem esta — reconcilie antes de aplicar', coalesce(v_vivo, 'ausente');
  END IF;
  CREATE TEMP TABLE oport_preco_dif_acl_antes ON COMMIT DROP AS
    SELECT p.proacl::text AS acl FROM pg_catalog.pg_proc p
     WHERE p.oid = to_regprocedure('public.gerar_pedidos_oportunidade_ciclo(text, date, text[])');
END
$pre$;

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
           v.custo_capital_efetivo_perc
      FROM v_oportunidade_economica_hoje v
      LEFT JOIN promocao_item piv ON piv.id = v.promo_item_id
     CROSS JOIN LATERAL (
           SELECT GREATEST(COALESCE(max(ac.comprado - v.demanda_diaria * ac.dias), 0), 0) AS sobra
             FROM acumulado ac WHERE ac.sku = v.sku_codigo_omie::text
           ) r
     CROSS JOIN LATERAL (
           SELECT CASE WHEN r.sobra = 0 THEN v.qtde_oportunidade
                       WHEN v.cenario = 'promo_volume' THEN
                         CASE WHEN floor(v.qtde_base - r.sobra) > 0 THEN GREATEST(floor(v.qtde_base - r.sobra), piv.volume_minimo) ELSE 0 END
                       ELSE floor(v.qtde_oportunidade - r.sobra) END AS qtde
           ) q
     CROSS JOIN LATERAL (
           SELECT v.campanha_id IS NOT NULL AND v.aumento_evitado_perc IS NOT NULL
                  AND (COALESCE(q.qtde < piv.volume_minimo, false)
                       OR NOT EXISTS (SELECT 1 FROM promocao_campanha pcx
                                       WHERE pcx.id = v.campanha_id AND pcx.permite_pedido_oportunidade = true)) AS so_aumento
           ) x
     WHERE v.empresa = p_empresa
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
      -- oportunidade só bloqueia no MESMO dia (não reoferecer o que quem aprovou acabou de reduzir): nos outros dias o
      -- que resta dele já saiu da quantidade, acima.
      AND NOT EXISTS (
            SELECT 1 FROM compras_ativas ca
            WHERE ca.sku = voeh.sku_codigo_omie::text
              AND ca.dias <= CASE WHEN ca.oportunidade AND NOT ca.do_par THEN 0 ELSE 7 END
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
    economia_estimada_valor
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
    o.economia_bruta_estimada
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

DO $post$
DECLARE
  v_oid oid := to_regprocedure('public.gerar_pedidos_oportunidade_ciclo(text, date, text[])');
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_proc p
                  WHERE p.oid = v_oid AND md5(p.prosrc) = 'dff509aeaabb9146050370664cd1c655'
                    AND md5(pg_catalog.pg_get_function_arguments(p.oid)) = 'f2421d91e5db95f85974a9326e1867b0') THEN
    RAISE EXCEPTION 'POS1 FALHOU: a função instalada não é a desta migration (argumentos ou corpo)';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_proc p
                  WHERE p.oid = v_oid AND p.provolatile = 'v' AND NOT p.prosecdef
                    AND array_to_string(p.proconfig, ';') = 'search_path=public, pg_temp') THEN
    RAISE EXCEPTION 'POS2 FALHOU: a função mudou de atributo — esperado VOLATILE, INVOKER, search_path=public, pg_temp';
  END IF;
  IF (SELECT p.proacl::text FROM pg_catalog.pg_proc p WHERE p.oid = v_oid)
     IS DISTINCT FROM (SELECT acl FROM oport_preco_dif_acl_antes) THEN
    RAISE EXCEPTION 'POS3 FALHOU: o ACL da função mudou no replace';
  END IF;
END
$post$;
