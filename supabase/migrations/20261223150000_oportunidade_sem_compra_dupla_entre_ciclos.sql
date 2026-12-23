-- Ciclo de oportunidade: não compra de novo o que outra compra de OPORTUNIDADE ainda cobre, e campanha sem
-- permissão não bloqueia a compra pelo aumento do mesmo SKU.
--
-- 1) O anti-compra-dupla de gerar_pedidos_oportunidade_ciclo só olhava pedido NORMAL. O ciclo roda no dia de corte
--    da promoção e na véspera do aumento: aprovado o pedido do corte, a véspera comprava os mesmos SKUs de novo,
--    pela quantidade cheia (ela é demanda × dias, não desconta o que já está a caminho). Também valia para gerar 2
--    vezes no mesmo dia com o 1º pedido já aprovado. Agora qualquer pedido ativo bloqueia.
--    Janela: 7 dias para pedido normal, como antes. Para pedido de oportunidade, enquanto a quantidade comprada
--    ainda cobre a demanda (quantidade ÷ demanda diária), com piso de 7 dias: a compra antecipada vale por semanas, e
--    corte e véspera podem estar a mais de 7 dias um do outro. Pedido dividido por pedido_compra_split: o filho nasce
--    'normal', então o tipo vem também do pai. Cancelado (inclusive depois do disparo) não bloqueia.
--    O SKU bloqueado fica de fora inteiro (a diferença não é comprada), como já era com pedido normal.
-- 2) Campanha com permite_pedido_oportunidade = false + aumento do mesmo SKU: a view traz uma linha só, com as duas
--    coisas, e o filtro de permissão derrubava também a compra pelo aumento. Agora a linha entra só com o aumento:
--    desconto, economia e evento dele, sem a campanha.
--
-- O resto do corpo é o da prod (20261222193000). Em prod (2026-12-23): 0 pedidos de oportunidade até hoje —
-- latente. Prova: db/test-oportunidade-sem-compra-dupla.sh. Aplicação: bun run db:aplicar (sem BEGIN/COMMIT: a
-- transação é do executor). Reverter = migration compensatória.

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
  IF v_vivo IS NULL OR v_vivo NOT IN ('a8c86c0dd9734e85991b3077f712ea15', '16787913939710dadcdf8e3d62b6b852') THEN
    RAISE EXCEPTION 'PRE FALHOU: gerar_pedidos_oportunidade_ciclo viva (md5 %) não é a predecessora revisada nem esta — reconcilie antes de aplicar', coalesce(v_vivo, 'ausente');
  END IF;
  CREATE TEMP TABLE oport_compra_dupla_acl_antes ON COMMIT DROP AS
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
  -- gerar-pedidos-diario expira de manhã; se ela falhar, bloqueiam o SKU.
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
  -- [PERMISSÃO] campanha que não permite oportunidade + aumento do mesmo SKU: sobra a compra pelo AUMENTO, com os
  -- números só dele (a quantidade de promo_e_aumento já é a do aumento). Sem aumento, o filtro abaixo a exclui.
  ofertas AS (
    SELECT v.empresa, v.sku_codigo_omie, v.sku_descricao, v.fornecedor_nome,
           CASE WHEN x.so_aumento THEN 'aumento_apenas' ELSE v.cenario END AS cenario,
           CASE WHEN x.so_aumento THEN v.aumento_evitado_perc ELSE v.desconto_total_perc END AS desconto_total_perc,
           CASE WHEN x.so_aumento THEN NULL ELSE v.campanha_id END AS campanha_id,
           CASE WHEN x.so_aumento THEN NULL ELSE v.promo_item_id END AS promo_item_id,
           v.aumentos_json, v.demanda_diaria, v.qtde_base, v.qtde_oportunidade, v.preco_item_eoq,
           CASE WHEN x.so_aumento THEN round(v.qtde_oportunidade * v.preco_item_eoq * v.aumento_evitado_perc / 100, 2)
                ELSE v.economia_bruta_estimada END AS economia_bruta_estimada,
           v.custo_capital_efetivo_perc
      FROM v_oportunidade_economica_hoje v
     CROSS JOIN LATERAL (
           SELECT v.campanha_id IS NOT NULL AND v.aumento_evitado_perc IS NOT NULL
                  AND NOT EXISTS (SELECT 1 FROM promocao_campanha pcx
                                   WHERE pcx.id = v.campanha_id AND pcx.permite_pedido_oportunidade = true) AS so_aumento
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
      -- [SIMETRIA-NORMAL] não oferecer SKU que JÁ está em pedido economicamente ativo, NORMAL ou de OPORTUNIDADE
      -- (espelha o NOT EXISTS 4/4 da RPC normal, na direção inversa — anti compra dupla).
      AND NOT EXISTS (
            SELECT 1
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
              -- [OPORTUNIDADE] a compra antecipada bloqueia enquanto cobre a demanda, não só por 7 dias. "<" estrito: no
              -- dia em que a cobertura acaba (véspera do aumento seguinte) o SKU volta a ser ofertado. O filho de um
              -- pedido dividido nasce 'normal': o tipo vem também do pai. Compara dias (não data - n): demanda mínima
              -- daria uma data fora do calendário. ATENÇÃO ao ligar o piloto WP: se pcin é do sku_par, a quantidade está
              -- na unidade do par e a cobertura sai errada (10 galões ÷ demanda do quartinho); converter pelo fator.
              AND ((p_data_ciclo - pcsn.data_ciclo) <= 7
                   OR ((pcsn.tipo_ciclo LIKE 'oportunidade_%' OR pcsp.tipo_ciclo LIKE 'oportunidade_%')
                       AND (p_data_ciclo - pcsn.data_ciclo) < pcin.qtde_final / NULLIF(voeh.demanda_diaria, 0)))
              -- [POLÍTICA WP] para WP com piloto ligado a reserva é do GRUPO (QT+GL): a sugestão normal de QUALQUER
              -- embalagem do grupo atende a mesma necessidade. Desligado, wp_piloto é vazio = o predicado de antes.
              AND (pcin.sku_codigo_omie = voeh.sku_codigo_omie::text
                   OR pcin.sku_codigo_omie IN (SELECT wpp.sku_par FROM wp_piloto wpp WHERE wpp.sku = voeh.sku_codigo_omie::text))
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
      SUM(o.qtde_oportunidade * o.preco_item_eoq),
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
    o.preco_item_eoq * (1 - o.desconto_total_perc / 100),
    o.qtde_oportunidade * o.preco_item_eoq * (1 - o.desconto_total_perc / 100),
    false,
    CASE
      WHEN o.cenario IN ('promo_flat') THEN 'flat'
      WHEN o.cenario IN ('promo_volume', 'promo_e_aumento') THEN 'forward_buying'
      ELSE NULL
    END,
    o.promo_item_id,
    o.preco_item_eoq,
    o.desconto_total_perc,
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
                  WHERE p.oid = v_oid AND md5(p.prosrc) = '16787913939710dadcdf8e3d62b6b852'
                    AND md5(pg_catalog.pg_get_function_arguments(p.oid)) = 'f2421d91e5db95f85974a9326e1867b0') THEN
    RAISE EXCEPTION 'POS1 FALHOU: a função instalada não é a desta migration (argumentos ou corpo)';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_proc p
                  WHERE p.oid = v_oid AND p.provolatile = 'v' AND NOT p.prosecdef
                    AND array_to_string(p.proconfig, ';') = 'search_path=public, pg_temp') THEN
    RAISE EXCEPTION 'POS2 FALHOU: a função mudou de atributo — esperado VOLATILE, INVOKER, search_path=public, pg_temp';
  END IF;
  IF (SELECT p.proacl::text FROM pg_catalog.pg_proc p WHERE p.oid = v_oid)
     IS DISTINCT FROM (SELECT acl FROM oport_compra_dupla_acl_antes) THEN
    RAISE EXCEPTION 'POS3 FALHOU: o ACL da função mudou no replace';
  END IF;
END
$post$;
