-- ============================================================================================================
-- Reposição: a Sayerlack não recebe sugestão de compra enquanto o portal dela está fechado (Lucas, 2026-12-27).
--
-- O portal fica fora do ar de sábado 12:00 a segunda 06:00 (SP). O disparo e a busca de preço já respeitavam a janela; os
-- geradores não: em 60 dias, 36 sugestões da Sayerlack nasceram nela e nenhuma foi enviada. Segunda 06:15 a primeira rodada
-- recalcula. Os outros fornecedores não mudam (vão por WhatsApp).
--   1. reposicao_portal_fechado_para: a janela, em um lugar no banco;
--   2. motor e oportunidade não inserem a linha, e o log de compra evitada por suspensão não a conta (não sairia de qualquer modo);
--   3. o reenvio automático de pedido em falha espera o primeiro cálculo depois da reabertura (achado do Codex).
--
-- Prova: db/test-sayerlack-portal-fechado.sh. Molde TRAVA → PRE anti-deriva → CREATE → PÓS. A cauda é a da 20261226040000 (as
-- provas irmãs carregam daqui para baixo: db/embalagem-motor-rpc.sql é a cópia do CREATE do motor até o FIM).
-- ============================================================================================================

DO $trava$
BEGIN
  IF to_regprocedure('public.gerar_pedidos_sugeridos_ciclo(text, date)') IS NOT NULL THEN
    ALTER FUNCTION public.gerar_pedidos_sugeridos_ciclo(text, date) VOLATILE;
  END IF;
  IF to_regprocedure('public.gerar_pedidos_oportunidade_ciclo(text, date, text[])') IS NOT NULL THEN
    ALTER FUNCTION public.gerar_pedidos_oportunidade_ciclo(text, date, text[]) VOLATILE;
  END IF;
  IF to_regprocedure('public.sayerlack_retry_orfaos()') IS NOT NULL THEN
    ALTER FUNCTION public.sayerlack_retry_orfaos() VOLATILE;
  END IF;
END
$trava$;

-- ── PRE: md5 EXATO do corpo vivo ∈ {predecessor revisado, este}. Ausente ou outro ABORTA ─────────────────────
DO $pre$
DECLARE
  r record;
BEGIN
  FOR r IN
    SELECT e.assinatura, e.aceitos, (SELECT md5(p.prosrc) FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure(e.assinatura)) AS vivo
      FROM (VALUES
        ('public.gerar_pedidos_sugeridos_ciclo(text, date)', ARRAY['0d8550beba80593ac1d922d8b57b50d2', 'de2e4a5b1ed38c421b3de0b7bcfbb7e9']),
        ('public.gerar_pedidos_oportunidade_ciclo(text, date, text[])', ARRAY['0da0a0a7e589a7818161c831c7710f9d', '8201ddb0288d278f057474f75cf9a898']),
        ('public.sayerlack_retry_orfaos()', ARRAY['d0fa836a5ec68f77d378fb984465404d', '2a1ef316bab7def72daf0a12888f2505'])
      ) AS e(assinatura, aceitos)
  LOOP
    IF r.vivo IS NULL OR NOT (r.vivo = ANY (r.aceitos)) THEN
      RAISE EXCEPTION 'PRE FALHOU: % vivo (md5 %) não é o predecessor revisado nem este — reconcilie antes de aplicar', r.assinatura, r.vivo;
    END IF;
  END LOOP;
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
  -- [EM ENVIO] SKUs do que está sendo digitado no portal agora (reposicao_skus_em_envio): nenhuma compra nova até o desfecho.
  v_em_envio text[];
BEGIN
  -- [CONCORRÊNCIA] cron e botão ao mesmo tempo: o DELETE de um não via o INSERT ainda não commitado do outro, e ficavam
  -- dois pedidos pendentes iguais. Quem chega depois espera, e o DELETE abaixo já enxerga o que o primeiro gravou.
  -- [TRAVA ÚNICA] a do motor: com travas separadas, os dois geradores decidiam ao mesmo tempo sem ver o pedido do outro.
  PERFORM pg_advisory_xact_lock(hashtext('gerar_pedidos_sugeridos_ciclo:' || lower(p_empresa)));
  v_em_envio := ARRAY(SELECT e.sku FROM public.reposicao_skus_em_envio(p_empresa) e);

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
      -- [EM ENVIO] antes da idade e da sobra: pedido antigo reenviado agora escapava das duas.
      AND NOT (voeh.sku_codigo_omie::text = ANY (v_em_envio))
      -- [PORTAL FECHADO] a mesma regra do ciclo normal.
      AND NOT public.reposicao_portal_fechado_para(voeh.empresa, voeh.fornecedor_nome, now())
      -- [SIMETRIA-NORMAL] pedido normal (ou da outra embalagem WP) dos últimos 7 dias bloqueia o SKU, como antes. Pedido de
      -- oportunidade só bloqueia até o próximo dia útil comum à empresa e ao fornecedor (não reoferecer o que quem aprovou acabou de reduzir): depois o
      -- que resta dele já saiu da quantidade, acima.
      AND NOT EXISTS (
            SELECT 1 FROM compras_ativas ca
            WHERE ca.sku = voeh.sku_codigo_omie::text
              AND (ca.dias <= CASE WHEN ca.oportunidade AND NOT ca.do_par THEN 0 ELSE 7 END
                   -- [MESMO PRAZO] o ciclo roda do último dia útil comum até o prazo: sem isto, o que o comprador
                   -- cortou na sexta voltava no sábado, no domingo e em cada dia do recesso (empresa sem dia aberto: o do fornecedor), e a faixa de volume recomprava o mínimo.
                   OR (ca.oportunidade AND NOT ca.do_par
                       AND COALESCE(public.oportunidade_proximo_dia_util(p_empresa, voeh.fornecedor_nome, p_data_ciclo - ca.dias) > p_data_ciclo,
                                    public.calendario_somar_dias_uteis_fornecedor(p_empresa, voeh.fornecedor_nome, p_data_ciclo - ca.dias, 1) > p_data_ciclo, false)))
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

-- PÓS da oportunidade (a do motor fica na cauda): corpo exato, INVOKER, e o acesso de antes (REPLACE preserva o ACL).
DO $pos_op$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_proc p
                  WHERE p.oid = to_regprocedure('public.gerar_pedidos_oportunidade_ciclo(text, date, text[])')
                    AND md5(p.prosrc) = '8201ddb0288d278f057474f75cf9a898' AND NOT p.prosecdef)
     OR NOT has_function_privilege('service_role', 'public.gerar_pedidos_oportunidade_ciclo(text, date, text[])', 'EXECUTE')
     OR NOT has_function_privilege('authenticated', 'public.gerar_pedidos_oportunidade_ciclo(text, date, text[])', 'EXECUTE') THEN
    RAISE EXCEPTION 'POS-PF0 FALHOU: a oportunidade não ficou com o corpo e o acesso esperados';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_proc p
                  WHERE p.oid = to_regprocedure('public.sayerlack_retry_orfaos()') AND md5(p.prosrc) = '2a1ef316bab7def72daf0a12888f2505' AND p.prosecdef)
     OR has_function_privilege('anon', 'public.sayerlack_retry_orfaos()', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public.sayerlack_retry_orfaos()', 'EXECUTE') THEN
    RAISE EXCEPTION 'POS-PF4 FALHOU: o reenvio automático não ficou com o corpo e o acesso esperados';
  END IF;
END
$pos_op$;

CREATE OR REPLACE FUNCTION public.gerar_pedidos_sugeridos_ciclo(p_empresa text DEFAULT 'OBEN'::text, p_data_ciclo date DEFAULT ((now() AT TIME ZONE 'America/Sao_Paulo'::text))::date)
 RETURNS TABLE(pedidos_gerados integer, skus_incluidos integer, valor_total_ciclo numeric, bloqueados integer)
 LANGUAGE plpgsql
 SET search_path TO 'public', 'pg_temp'
 SET statement_timeout TO '120s'
AS $function$
DECLARE
  v_pedidos INT := 0;
  v_skus INT := 0;
  v_valor NUMERIC := 0;
  v_bloqueados INT := 0;
  v_stale_dias INT := 45;  -- motor confia no preço-app por N dias (painel usa 24h; manual precisa folga). Config abaixo.
  v_run_id uuid := gen_random_uuid();  -- [GATE estoque-não-confirmado] carimba os suprimidos desta execução no log
  -- [TETO cobertura] NULL = classe sem teto (cap desligado). Flag por empresa nasce false; dias só valem com a flag.
  v_teto_ativo boolean := false;
  v_teto_b numeric := NULL;
  v_teto_c numeric := NULL;
  -- [COMPROMETIDO] janela de frescor da RELEITURA do pedido de venda no Omie. CONSTANTE de propósito: 7d seria
  -- outra análise (Codex 2026-10-10), não um ajuste de config. O que a config faz é só DESLIGAR (v_comp_ativo).
  v_comp_horas CONSTANT int := 36;
  v_comp_ativo boolean := false;
  -- [POLÍTICA WP] (giro de corante, Fase 2, §8) desligador global por empresa, fail-off (ausente/≠'true' = desligado), e a
  -- decisão por âncora QT lida UMA vez por execução, num passo PL/pgSQL separado: desligado, o motor nem planeja a chamada
  -- a tint_politica_wp_decisao_em, e todo SKU sai idêntico ao de antes (paridade por EXCEPT ALL em
  -- db/test-tint-politica-wp-motor.sh).
  v_wp_ativo boolean := false;
  v_wp jsonb := '[]'::jsonb;
  -- [RETRATO FORA DO SYNC] o retrato mais novo da empresa (o último run do omie-sync-estoque que gravou). Linha mais
  -- de 24 h atrás dele NÃO entrou nos runs recentes (o sync só renova habilitado ∪ membro de grupo): SKU recém
  -- re-habilitado antes do próximo sync, ou membro que sumiu da listagem com linha antiga de outra origem. Esse
  -- número é de OUTRA época — desconhecido, não estoque confirmado (ausente ≠ zero). NULL = sem retrato = gate não
  -- morde. RELATIVO de propósito: o sync inteiro parado move a referência junto e é o selo de frescor/Sentinela que
  -- avisa — aqui ele suprimiria todas as compras de uma vez.
  v_retrato_ref timestamptz;
  -- [DATA IMPOSSÍVEL] acima daqui a data não diz quando o número foi lido: vale como sem data (época desconhecida). A 1 h é
  -- folga: now() é o início da transação, e o sync pode gravar enquanto o motor espera a trava; edge e banco também divergem.
  v_retrato_teto timestamptz;
  -- [EM ENVIO, BLOQUEIO] SKUs do que está sendo digitado no portal agora (reposicao_skus_em_envio). Contar como a caminho
  -- não bastava: o mínimo forçado, o arredondamento e o código substituído ainda compravam. Nada novo até o desfecho.
  v_em_envio text[];
BEGIN
  -- [INTRADAY 1/4] serializa execuções concorrentes (cron 2/2h × botão "Recalcular" × retry).
  PERFORM pg_advisory_xact_lock(hashtext('gerar_pedidos_sugeridos_ciclo:' || lower(p_empresa)));
  v_em_envio := ARRAY(SELECT e.sku FROM public.reposicao_skus_em_envio(p_empresa) e);

  -- [RELÓGIO ADIANTADO] data no futuro em MINORIA das linhas recentes é linha isolada: a referência para em agora, e ela não
  -- suprime as outras. Em MAIORIA, quem adiantou foi o relógio do sync: vale o max cru, porque o desvio é igual para todas e
  -- a comparação entre elas segue certa (parar em agora faria o retrato velho parecer fresco, e ele compraria).
  SELECT CASE WHEN max(ultima_sincronizacao) > now()
               AND 2 * count(*) FILTER (WHERE ultima_sincronizacao > now())
                   <= count(*) FILTER (WHERE ultima_sincronizacao > now() - INTERVAL '24 hours')
              THEN now() ELSE max(ultima_sincronizacao) END INTO v_retrato_ref
    FROM public.sku_estoque_atual
   WHERE empresa = p_empresa AND fonte_sync LIKE 'ListarPosEstoque%';
  v_retrato_teto := GREATEST(v_retrato_ref, now()) + INTERVAL '1 hour';

  IF (SELECT count(*) FILTER (WHERE tipo_produto IS NOT NULL) FROM public.omie_products WHERE account = lower(p_empresa)) = 0 THEN
    RAISE EXCEPTION 'tipo_produto_unhealthy: sinal de classificação ausente em omie_products(account=%) — recusando gerar compras p/ não tratar Produto Acabado como comprável', lower(p_empresa);
  END IF;

  -- Janela de frescor do preço-app que o motor aceita p/ trocar a embalagem (decisão B da spec). Global.
  SELECT COALESCE((SELECT NULLIF(btrim(value), '')::int
                   FROM company_config WHERE key = 'embalagem_preco_motor_stale_dias' LIMIT 1), 45)
    INTO v_stale_dias;

  -- [TETO cobertura] Config POR EMPRESA, fail-off: flag ausente/≠true → cap desligado; dias com parse blindado
  -- (regex antes do cast — valor lixo NUNCA aborta o recálculo, só desliga o teto daquela classe). '0' → NULL.
  SELECT COALESCE((SELECT lower(btrim(value)) = 'true' FROM company_config
                   WHERE key = 'reposicao_teto_cobertura_' || lower(p_empresa) || '_ativa' LIMIT 1), false)
    INTO v_teto_ativo;
  IF v_teto_ativo THEN
    SELECT NULLIF((SELECT CASE WHEN btrim(value) ~ '^[0-9]+$' THEN btrim(value)::numeric END
                   FROM company_config
                   WHERE key = 'reposicao_teto_cobertura_' || lower(p_empresa) || '_dias_b' LIMIT 1), 0)
      INTO v_teto_b;
    SELECT NULLIF((SELECT CASE WHEN btrim(value) ~ '^[0-9]+$' THEN btrim(value)::numeric END
                   FROM company_config
                   WHERE key = 'reposicao_teto_cobertura_' || lower(p_empresa) || '_dias_c' LIMIT 1), 0)
      INTO v_teto_c;
  END IF;

  -- [COMPROMETIDO] Desligador POR EMPRESA: 'true' liga, qualquer outro valor desliga (= o motor de antes). Chave
  -- ausente (ou valor NULL) → ligado SÓ na oben, a única empresa onde a unidade e o Omie foram medidos.
  SELECT COALESCE((SELECT lower(btrim(value)) = 'true' FROM company_config
                   WHERE key = 'reposicao_comprometido_' || lower(p_empresa) || '_ativo' LIMIT 1),
                  lower(p_empresa) = 'oben')
    INTO v_comp_ativo;

  -- [POLÍTICA WP] chave company_config reposicao_politica_wp_<empresa>_ativo; os WP ligados ficam em tint_politica_wp_config.
  SELECT COALESCE((SELECT lower(btrim(value)) = 'true' FROM company_config
                   WHERE key = 'reposicao_politica_wp_' || lower(p_empresa) || '_ativo' LIMIT 1), false)
    INTO v_wp_ativo;
  IF v_wp_ativo THEN
    SELECT COALESCE(jsonb_agg(to_jsonb(d)), '[]'::jsonb) INTO v_wp
      FROM public.tint_politica_wp_decisao_em(p_empresa, now()) d;
  END IF;

  -- [INTRADAY 2/4] expira pendentes NORMAIS de ciclos anteriores (zumbis pós-corte).
  UPDATE pedido_compra_sugerido
  SET status = 'expirado_sem_aprovacao', atualizado_em = now()
  WHERE empresa = p_empresa
    AND data_ciclo < p_data_ciclo
    AND status = 'pendente_aprovacao'
    AND COALESCE(tipo_ciclo, 'normal') = 'normal';

  -- [INTRADAY 3/4] limpeza do dia: só ciclo NORMAL (preserva oportunidade/promoção pendentes) e
  -- INCLUI bloqueado_guardrail do dia (re-avaliado a cada rodada; anti compra dupla).
  DELETE FROM pedido_compra_sugerido
  WHERE empresa = p_empresa AND data_ciclo = p_data_ciclo
    AND status IN ('pendente_aprovacao', 'bloqueado_guardrail')
    AND COALESCE(tipo_ciclo, 'normal') = 'normal';

  WITH em_transito AS (
    SELECT pcs2.empresa, pci.sku_codigo_omie::text AS sku_codigo_omie, SUM(pci.qtde_final) AS qtde
    FROM pedido_compra_item pci
    JOIN pedido_compra_sugerido pcs2 ON pcs2.id = pci.pedido_id
    -- [RELÓGIO ÚNICO] o retrato que o motor lê (1 linha por SKU: pkey empresa+sku — o LEFT JOIN não duplica item).
    LEFT JOIN sku_estoque_atual sea_c ON sea_c.empresa = pcs2.empresa AND sea_c.sku_codigo_omie = pci.sku_codigo_omie::text
    WHERE pcs2.empresa = p_empresa
      AND (
        -- [SIMULADO] 'disparado_simulado' É pedido real: o dry_run da edge chama IncluirPedCompra no Omie.
        -- Fora desta lista ele sumia do "a caminho" (o 2º ramo exige nº Omie NULL) → compra dupla.
        -- [RELÓGIO ÚNICO] O corte dos pedidos do app é o do SYNC que publicou o pendente, não o do ciclo. O
        -- omie-sync-estoque tira do pendente os pedidos do app com data_ciclo >= (dia SP em que rodou) − 7 e grava
        -- ultima_sincronizacao na MESMA linha e no MESMO upsert do pendente; cortar aqui pelo dia do ciclo deixava o
        -- vão [S−7, D−8] fora dos dois lados quando o sync do dia falhava = contado 0× = COMPRA DUPLA (medido:
        -- 06/11 e 11/11/2026, 6 e 3 pedidos no vão). Dia do retrato com 1 h de folga (run que cruza a meia-noite
        -- grava depois de ler: erra para contar 2×, o lado recuperável) e nunca depois do corte de antes (LEAST:
        -- este conserto só ACRESCENTA a caminho). Retrato sem data (NULL): LEAST ignora NULL = o corte de antes. Por SKU: o
        -- upsert do sync é por linha (gravação parcial deixa linhas de retratos diferentes).
        -- Prova: db/test-acaminho-relogio-unico.sh.
        (pcs2.status IN ('aprovado_aguardando_disparo','disparado','disparado_simulado','concluido_recebido') AND pcs2.data_ciclo >= (LEAST(p_data_ciclo, ((sea_c.ultima_sincronizacao - INTERVAL '1 hour') AT TIME ZONE 'America/Sao_Paulo')::date) - 7)
         -- [FANTASMA] Erro TERMINAL do portal NÃO é estoque a caminho. 'erro_nao_retentavel' só é alcançado
         -- com efetivarAttempted=false — o resultado AMBÍGUO tem estado PRÓPRIO (aceito_portal_sem_protocolo
         -- / indeterminado_requer_conciliacao), então este status significa "nada foi colocado no fornecedor".
         -- Contá-lo inflava o estoque efetivo e SUPRIMIA a recompra por 7 dias (pedido #1276: 4 SKUs no ou
         -- abaixo do ponto de pedido ficaram 7 dias sem sugestão, 3 deles classe A).
         -- As 3 guardas são fail-CLOSED: basta UM sinal de que algo chegou (protocolo do portal ou nº do
         -- pedido no Omie) para seguir contando. Subcomprar é recuperável; comprar duas vezes queima caixa.
         -- IS NOT DISTINCT FROM, não "=": negação é NULL-blind. Com "=" e status_envio_portal NULL o
         -- predicado interno vira NULL, NOT(NULL) é NULL, e o pedido SAUDÁVEL some desta CTE — o motor
         -- recompraria TODO SKU em pedido aprovado ainda não disparado (compra dupla em escala, não só no
         -- caso fantasma). Com IS NOT DISTINCT FROM, NULL dá false → NOT(false) → segue contando.
         -- Pego pelo db/test-em-transito-erro-terminal.sh (S7 + falsificação F5).
         AND NOT (
           pcs2.status = 'aprovado_aguardando_disparo'
           AND pcs2.status_envio_portal IS NOT DISTINCT FROM 'erro_nao_retentavel'
           AND pcs2.portal_protocolo IS NULL
           AND pcs2.omie_pedido_compra_numero IS NULL
         ))
        OR (pcs2.status_envio_portal IN ('sucesso_portal','enviado_portal') AND pcs2.portal_protocolo IS NOT NULL AND pcs2.omie_pedido_compra_numero IS NULL AND pcs2.status NOT IN ('cancelado','expirado_sem_aprovacao'))
        -- [EM ENVIO] 'falha_envio' não conta como a caminho, mas o que está AGORA sendo digitado no portal pode virar
        -- compra a qualquer segundo (o robô leva até ~5 min). Fora daqui, o motor recomprava o SKU no meio do envio e as
        -- duas compras valiam. Sem limite de idade porque o estado é passageiro: o watchdog o encerra. Com nº no Omie o
        -- pedido já está no pendente do Omie. O outro lado (motor antes do envio) é da reserva, envio_portal_claim_ids.
        OR (pcs2.status = 'falha_envio' AND pcs2.status_envio_portal = 'enviando_portal' AND pcs2.omie_pedido_compra_numero IS NULL)
      )
    GROUP BY pcs2.empresa, pci.sku_codigo_omie
  ),
  -- [COMPROMETIDO] Estoque já VENDIDO em pedido de venda ABERTO no Omie. O Omie da Oben não reserva (disponível =
  -- físico em 500/500 SKUs, 2026-10-10) e só baixa o físico na NF: sem isto o motor via como livre o que já
  -- tem dono e não comprava. Abertos = os 3 status pré-NF (etapa 10 → importado, 20 → enviado, 50 → separacao).
  -- PRECISÃO > RECALL: subcontar é o motor de antes (seguro); supercontar fabrica compra. Por isso só conta:
  --   · a linha CANÔNICA importada do Omie (hash_payload 'omie_…'); o gêmeo push do app fica fora (dupla contagem);
  --   · pedido RELIDO pelo Omie nas últimas 36 h (omie_reconciliado_em). Há ~2.500 pedidos velhos parados em status
  --     aberto sem releitura — lixo que fabricaria compra. A releitura é a ListarPedidos por inclusão OU alteração
  --     (2/2h, janela 7d; 1×/dia, 30d): faturar/cancelar/editar é alteração e volta a ser lido. A janela é "visto
  --     há pouco", não prova de que segue aberto: NF emitida entre a releitura e o sync do físico conta 2× por até
  --     ~2h, e pedido EXCLUÍDO no Omie (não volta na listagem) conta até 36 h — o freio é a aprovação humana, que vê
  --     o desconto no item (estoque_comprometido);
  --   · pedido sem irmão de MESMO número (o faturamento parcial — ver [PARCIAL] abaixo);
  --   · quantidade numérica > 0 (ausente/texto/negativa = item ignorado, nunca 0 fabricado nem soma negativa).
  --     Limite conhecido do PRODUTOR: o sync grava `quantidade || 1` (0/ausente no Omie vira 1) — sem efeito medido.
  -- Unidade: a do Omie do SKU, a MESMA do estoque/ponto/máximo — por isso só o caminho SEM grupo de equivalência
  -- o desconta (sku_base): no concentrado WP a venda vem ora em litro, ora em embalagem (medido), e adivinhar é
  -- fabricar. RLS de sales_orders vale (função INVOKER): staff e o cron veem tudo; customer só o seu → subconta.
  comprometido AS (
    SELECT x.sku, SUM(x.q) AS qtde
    FROM (
      -- O cast só sob o CASE: a ordem de avaliação do WHERE não é garantida (o planner pode castar antes de filtrar).
      SELECT it->>'omie_codigo_produto' AS sku,
             CASE WHEN jsonb_typeof(it->'quantidade') = 'number' THEN (it->>'quantidade')::numeric END AS q
      FROM sales_orders so
      CROSS JOIN LATERAL jsonb_array_elements(CASE WHEN jsonb_typeof(so.items) = 'array' THEN so.items ELSE '[]'::jsonb END) it
      WHERE v_comp_ativo
        AND so.account = lower(p_empresa)
        AND so.deleted_at IS NULL
        AND so.hash_payload LIKE 'omie\_%'
        AND so.status IN ('importado', 'separacao', 'enviado')
        AND so.omie_reconciliado_em > now() - make_interval(hours => v_comp_horas)
        -- [PARCIAL] O faturamento parcial do Omie gera OUTRO pedido com o MESMO número, e a origem pode seguir aberta
        -- com a quantidade ORIGINAL (medido: nº 12580 — origem 'importado' e irmão 'faturado' com itens idênticos).
        -- Sem saldo por item não há como separar: número repetido entre os importados da conta → a origem não conta
        -- (1 em 2.323 pedidos em 180 dias). Sem número não dá para conferir → não conta.
        AND so.omie_numero_pedido IS NOT NULL
        AND NOT EXISTS (SELECT 1 FROM sales_orders s2
                         WHERE s2.account = so.account AND s2.omie_numero_pedido = so.omie_numero_pedido
                           AND s2.hash_payload LIKE 'omie\_%' AND s2.id <> so.id)
    ) x
    WHERE x.q > 0 AND x.q < 1e9   -- ausente/texto/zero/negativa = item ignorado (nunca 0 fabricado nem soma negativa)
    GROUP BY 1
  ),
  -- [DEDUP-NFE] 1 obs por (empresa, NFe, SKU); antes: 1 por LINHA de sku_leadtime_history, o que
  -- ponderava o AVG pela multiplicidade (NFe que fatura N pedidos regravava o item N×).
  -- [2 CONSUMIDORES] O filtro de preço saiu do WHERE e virou FILTER na agregação — de propósito.
  -- Esta CTE serve a DOIS consumidores, que fazem perguntas DIFERENTES:
  --   · preco_unitario → "quanto custou?"  ⇒ agrega só a obs precificável (FILTER). Sem nenhuma
  --     ⇒ NULL, e o COALESCE(cmc, …) decide. Ausente ≠ zero.
  --   · n (lido SÓ como `pm.n IS NULL` ⇒ primeira_compra) → "já foi comprado?" ⇒ conta TODA obs.
  --     COMPRAR ≠ SABER QUANTO CUSTOU. Com o filtro no WHERE, a obs cuja quantidade a view NULLa
  --     (cópias divergem) derrubaria o SKU INTEIRO da CTE ⇒ o badge mentiria "primeira compra"
  --     num SKU já comprado. Não é hipótese: medido ZERO no pré-flight e DOIS poucas horas
  --     depois, na MESMA sessão — o resíduo se move (o sync grava). Com o FILTER, o conjunto de
  --     primeira_compra fica IDÊNTICO ao de hoje (medido nos dois sentidos: nenhum SKU entra,
  --     nenhum sai), enquanto o preço passa a ser o deduplicado. É o único ponto em que esta
  --     migration se afasta do "trocar só o FROM" — e é o que a impede de trocar viés por mentira.
  preco_medio AS (
    SELECT slh.empresa::text AS empresa, slh.sku_codigo_omie::text AS sku_codigo_omie,
           AVG(slh.valor_total / NULLIF(slh.quantidade_recebida, 0))
             FILTER (WHERE slh.quantidade_recebida > 0 AND slh.valor_total > 0) AS preco_unitario,
           COUNT(*) AS n
    FROM v_sku_leadtime_efetivo slh
    GROUP BY slh.empresa, slh.sku_codigo_omie
  ),
  -- ── EMBALAGEM (novo) ─────────────────────────────────────────────────────────────────────
  -- Membros ativos dos grupos de equivalência (empresa = lower).
  -- [UNIDADES #2849] conv = unidades Omie (o que o estoque, o ponto e o máximo contam) por embalagem comprada
  -- (o que qtde_final, o em trânsito e o PO contam). Concentrado WP: estoque em L, QT = 0,81 L e GL = 3,24 L.
  -- Vale só com o grupo INTEIRO cadastrado e COERENTE com o fator (u/fator igual em todos os membros: a
  -- escolha QT↔GL compara custo por fator, a quantidade divide por conv — os dois têm de concordar). Senão o
  -- grupo todo volta ao fator relativo, que é a conta de antes (cadastro ausente ≠ 1 L por embalagem).
  equiv AS (
    SELECT q.grupo_id, q.sku, q.fator_para_base,
           CASE WHEN bool_and(q.u IS NOT NULL AND q.u > 0 AND q.u < 1e9) OVER (PARTITION BY q.grupo_id)
                 AND min(q.u / q.fator_para_base) OVER (PARTITION BY q.grupo_id)
                   = max(q.u / q.fator_para_base) OVER (PARTITION BY q.grupo_id)
                THEN q.u ELSE q.fator_para_base END AS conv
    FROM (SELECT grupo_id, sku_codigo_omie::text AS sku, fator_para_base, unidades_omie_por_embalagem AS u
          FROM sku_embalagem_equivalencia
          WHERE empresa = lower(p_empresa) AND ativo = TRUE AND fator_para_base > 0) q
  ),
  -- Só grupos com >= 2 membros têm decisão de embalagem.
  equiv_grupos AS (
    SELECT grupo_id FROM equiv GROUP BY grupo_id HAVING count(*) >= 2
  ),
  -- Preço-app mais recente por SKU (empresa = lower), líquido e > 0.
  preco_app AS (
    SELECT DISTINCT ON (sku_codigo_omie) sku_codigo_omie::text AS sku, preco, capturado_em
    FROM sku_preco_fornecedor_capturado
    WHERE empresa = lower(p_empresa) AND status = 'ok' AND preco > 0
    ORDER BY sku_codigo_omie, capturado_em DESC
  ),
  -- Portal-map ativo por SKU (empresa = upper). Sem map → não dá pra emitir ao portal → inelegível.
  portal_map AS (
    SELECT DISTINCT sku_omie::text AS sku
    FROM sku_fornecedor_externo
    WHERE empresa = p_empresa AND ativo = TRUE AND sku_portal IS NOT NULL AND btrim(sku_portal) <> ''
  ),
  -- [EMBALAGEM PORTAL] fator_conversao = unidades do PORTAL por unidade do OMIE (0,2 = litro → balde 5 L).
  -- Só fator ATIVO, finito e > 0, DIFERENTE de 1, chaveado por (empresa, fornecedor, sku) — a UNIQUE da tabela.
  -- O join adiante exige fornecedor_nome = o da linha (sp.fornecedor_nome): precisão > recall — de-para de
  -- OUTRO fornecedor nunca decide a embalagem desta compra. Fator ≤ 0/NaN/Infinity é ignorado aqui (status quo em L);
  -- a edge, que tem efeito externo, é quem lança (fail-closed na fronteira).
  portal_fator AS (
    SELECT sku_omie::text AS sku, fornecedor_nome, fator_conversao AS fator
    FROM sku_fornecedor_externo
    WHERE empresa = p_empresa AND ativo = TRUE
      AND fator_conversao IS NOT NULL AND fator_conversao > 0 AND fator_conversao <> 1
      AND fator_conversao < 1e9   -- UMA guarda de finitude: NaN e Infinity ordenam ACIMA de todo número em numeric (NaN > 0 é TRUE)
  ),
  -- [P0-a] Saldo físico do Omie por SKU (account-aware; 1 linha/SKU, a mais recente). As 2 fontes de estoque
  -- DIVERGEM: inventory_position tem alguns galões (WP87/WP04), sku_estoque_atual tem outros (WP01). GREATEST
  -- (adiante) pega o galão real de onde estiver.
  inv_saldo AS (
    SELECT DISTINCT ON (omie_codigo_produto) omie_codigo_produto::text AS sku, saldo, synced_at
    FROM inventory_position
    WHERE account = ANY (CASE lower(p_empresa)
            WHEN 'oben' THEN ARRAY['vendas'::text,'oben'::text]
            WHEN 'colacor' THEN ARRAY['colacor_vendas'::text,'colacor'::text]
            WHEN 'colacor_sc' THEN ARRAY['servicos'::text,'colacor_sc'::text]
            ELSE ARRAY[lower(p_empresa)] END)
    ORDER BY omie_codigo_produto, synced_at DESC NULLS LAST
  ),
  -- [CÓDIGO ANTIGO] saldo que ainda resta no código SUBSTITUÍDO, somado ao estoque do código novo. A demanda dele já é
  -- consolidada no novo (sku_substituicao, acao 'consolidar_demanda'): sem o saldo, o motor comprava para uma demanda que
  -- a prateleira ainda atende (2026-12-24: 13 galões sugeridos com 8 do código antigo em estoque).
  -- PRECISÃO > RECALL, aqui ao contrário do comprometido: supercontar é SUBCOMPRAR. Na dúvida não soma (= a conta de antes):
  --   · só a posição do Omie (inv_saldo) do MESMO retrato (24 h). Nunca o sku_estoque_atual: o sync não renova SKU
  --     desabilitado e o número do antigo fica congelado (medido: 6 num retrato de 85 dias, com 0 na posição);
  --   · menos o já vendido em aberto do próprio antigo (nunca negativo: a dívida do antigo não vira compra do novo aqui);
  --   · antigo membro de grupo de embalagem fica fora (o grupo já soma o estoque dele), e só linha SEM grupo recebe;
  --   · um antigo com dois novos não soma em nenhum (não há como repartir);
  --   · só antigo ATIVO e com venda em 90 dias (a janela da demanda que ele leva ao novo): saldo parado não atende
  --     demanda nenhuma e calaria a compra do novo para sempre, sem log.
  -- 1:1, a conversão da consolidação de demanda. O a caminho do antigo não entra: sem retrato dele, contaria o já recebido.
  residual_antigo AS (
    SELECT ss.novo AS sku, SUM(GREATEST(0, inv.saldo - COALESCE(cpa.qtde, 0))) AS qtde
    FROM (SELECT btrim(sku_codigo_antigo) AS antigo, min(btrim(sku_codigo_novo)) AS novo
            FROM sku_substituicao
           WHERE empresa = p_empresa AND status = 'aplicada' AND acao_parametros = 'consolidar_demanda'
             AND btrim(sku_codigo_novo) <> btrim(sku_codigo_antigo)
           GROUP BY 1
          HAVING count(DISTINCT btrim(sku_codigo_novo)) = 1) ss
    JOIN inv_saldo inv ON inv.sku = ss.antigo AND inv.saldo > 0
                      AND inv.synced_at >= v_retrato_ref - INTERVAL '24 hours' AND inv.synced_at <= v_retrato_teto
    LEFT JOIN comprometido cpa ON cpa.sku = ss.antigo
    WHERE NOT EXISTS (SELECT 1 FROM equiv eqa WHERE eqa.sku = ss.antigo)
      AND NOT EXISTS (SELECT 1 FROM omie_products opa WHERE opa.omie_codigo_produto::text = ss.antigo
                        AND opa.account = lower(p_empresa) AND opa.ativo = false)
      AND NOT EXISTS (SELECT 1 FROM sku_status_omie ssa WHERE ssa.empresa = p_empresa AND ssa.sku_codigo_omie = ss.antigo
                        AND ssa.ativo_no_omie = false)
      AND EXISTS (SELECT 1 FROM venda_items_history vh
                   WHERE vh.empresa = p_empresa AND vh.quantidade > 0 AND vh.data_emissao >= p_data_ciclo - 90
                     AND vh.sku_codigo_omie = CASE WHEN ss.antigo ~ '^[0-9]{1,18}$' THEN ss.antigo::bigint END)
    GROUP BY ss.novo
  ),
  -- [NOTA A CAMINHO] mercadoria já FATURADA pelo fornecedor e ainda não recebida, comprada SEM pedido no Omie. O pendente
  -- do Omie e o em_transito só enxergam pedido: a nota sem PC valia 0 até a entrada = COMPRA DUPLA (medido em prod
  -- 2026-12-25: havia nota viva sem PC e o motor sugeria comprar o mesmo item de novo).
  --   · só nota SEM pedido (numero_pedido NULL, e nenhuma outra linha da MESMA chave com pedido): a com PC já está no pendente;
  --   · vale só o que PASSA do já contado (pendente + em_transito): nota e pedido da mesma compra nunca somam;
  --   · recebida sai da conta, salvo se o retrato do estoque é ANTERIOR à entrada (o físico dele ainda não a tem). Vale para
  --     a CHAVE: recebimento lançado 2x no Omie, um concluído e um parado, é uma mercadoria só e já está no físico;
  --   · emitida há até 30 dias, o alcance da revisita que grava o recebimento (REVISITA_NFES_DIAS): além disso o sistema não
  --     sabe se chegou, e nota esquecida não segura a compra;
  --   · quantidade_recebida = nQtdeRecebida do Omie, na unidade do estoque (quantidade_pedida é a da nota). Ausente não conta.
  -- Só o caminho SEM grupo de equivalência (sku_base), como o comprometido: no grupo a unidade é outra.
  nota_a_caminho AS (
    SELECT n.sku, SUM(n.q) - COALESCE(MAX(n.pendente), 0) - COALESCE(MAX(etn.qtde), 0) AS qtde
    FROM (
      SELECT h.sku_codigo_omie::text AS sku, COALESCE(po.nfe_chave_acesso, po.id::text) AS nota,
             MAX(h.quantidade_recebida) AS q, MAX(sen.estoque_pendente_entrada) AS pendente
      FROM purchase_orders_tracking po
      JOIN sku_leadtime_history h ON h.tracking_id = po.id
      LEFT JOIN sku_estoque_atual sen ON sen.empresa = p_empresa AND sen.sku_codigo_omie = h.sku_codigo_omie::text
      WHERE po.empresa::text = p_empresa
        AND po.numero_pedido IS NULL
        AND po.status::text IS DISTINCT FROM 'CANCELADO'
        AND po.t2_data_faturamento >= p_data_ciclo - 30
        AND (po.t4_data_recebimento IS NULL OR po.t4_data_recebimento > sen.ultima_sincronizacao)
        AND h.quantidade_recebida > 0
        AND NOT EXISTS (SELECT 1 FROM purchase_orders_tracking pc
                         WHERE pc.empresa = po.empresa AND pc.nfe_chave_acesso = po.nfe_chave_acesso
                           AND (pc.numero_pedido IS NOT NULL OR pc.t4_data_recebimento <= sen.ultima_sincronizacao))
      GROUP BY 1, 2
    ) n
    LEFT JOIN em_transito etn ON etn.sku_codigo_omie = n.sku
    GROUP BY n.sku
  ),
  -- [P1-f] Membro ELEGÍVEL p/ a decisão: preço-app FRESCO + portal-map + CATÁLOGO OK (ativo, tipo≠04, família
  -- comprável, ativo_no_omie) — os MESMOS filtros que protegem a âncora, agora também no SKU que pode ser escolhido.
  membro_elegivel AS (
    SELECT e.grupo_id, e.sku, e.fator_para_base, e.conv, pa.preco,
           (pa.preco / e.fator_para_base) AS custo_base
    FROM equiv e
    JOIN equiv_grupos eg ON eg.grupo_id = e.grupo_id
    JOIN preco_app pa ON pa.sku = e.sku AND pa.capturado_em >= now() - make_interval(days => v_stale_dias)
    JOIN portal_map pm ON pm.sku = e.sku
    JOIN omie_products opm ON opm.omie_codigo_produto::text = e.sku AND opm.account = lower(p_empresa)
    LEFT JOIN sku_status_omie ssom ON ssom.empresa = p_empresa AND ssom.sku_codigo_omie = e.sku
    LEFT JOIN familia_nao_comprada fncm ON fncm.empresa = p_empresa AND fncm.familia = opm.familia
    WHERE COALESCE(opm.ativo, TRUE) = TRUE
      AND COALESCE(ssom.ativo_no_omie, TRUE) = TRUE
      AND fncm.id IS NULL
      AND COALESCE(opm.tipo_produto, opm.metadata->>'tipo_produto', '') <> '04'
      AND COALESCE(opm.descricao, '') NOT ILIKE '%450ML'   -- [P1-f] os MESMOS filtros de catálogo da âncora
      AND COALESCE(opm.descricao, '') NOT ILIKE '%405ML'
  ),
  -- Melhor embalagem do grupo (menor custo_base; empate → embalagem maior).
  embalagem_escolhida AS (
    SELECT DISTINCT ON (grupo_id)
           grupo_id, sku AS sku_escolhido, fator_para_base AS fator_escolhido,
           preco AS preco_escolhido, custo_base AS custo_base_escolhido, conv AS conv_escolhido
    FROM membro_elegivel
    ORDER BY grupo_id, custo_base ASC, fator_para_base DESC
  ),
  -- [P0-a/P0-b] Estoque consolidado por grupo (escala unidades-âncora):
  --   físico = Σ GREATEST(inv.saldo, sea.estoque_fisico)   ← pega o galão real de onde estiver
  --   a caminho = Σ [pendente(sea) + em_transito × conv]   ← embalagem em voo conta em unidades Omie (2 GL = 6,48 L no WP; 8 sem cadastro)
  grupo_estoque AS (
    SELECT e.grupo_id,
           SUM(GREATEST(COALESCE(inv.saldo, 0), COALESCE(sea.estoque_fisico, 0)))                              AS fisico_grupo,
           SUM(COALESCE(sea.estoque_pendente_entrada, 0) + COALESCE(et.qtde, 0) * e.conv)           AS acaminho_grupo,
           SUM(GREATEST(COALESCE(inv.saldo, 0), COALESCE(sea.estoque_fisico, 0))
               + COALESCE(sea.estoque_pendente_entrada, 0) + COALESCE(et.qtde, 0) * e.conv)         AS estoque_grupo,
           -- [GATE estoque-não-confirmado] grupo NÃO-CONFIRMADO se QUALQUER membro ATIVO tem seed (cold_start_seed)
           -- sem inventory_position — pode ter saldo real que mudaria a decisão. NÃO conta "sem linha de sea" (galão
           -- legitimamente vive sem sea próprio; o estoque vem de outro membro — só a LINHA isolada gateia sea ausente).
           -- inv por PRESENÇA da linha (não saldo, que pode ser NULL — Codex P1, casa a LINHA); membro INATIVO no Omie
           -- NÃO vota — senão um galão descontinuado seed-only envenenaria o grupo ativo p/ sempre (Codex P1).
           bool_or(COALESCE(sea.fonte_sync, '') = 'cold_start_seed'
                   AND inv.sku IS NULL
                   AND COALESCE(ssg.ativo_no_omie, true) = true)                                               AS grupo_nao_confirmado,
           -- [RETRATO FORA DO SYNC] membro ATIVO com linha de outra época: o GREATEST acima somaria o físico velho ao
           -- grupo. Sem linha de sea não vota (mesma razão do seed); inv presente NÃO salva (o sea velho ainda entra no
           -- GREATEST e pode estar ACIMA do real). COALESCE(…, false): data NULL não vira NULL no bool_or.
           bool_or(COALESCE(sea.ultima_sincronizacao < v_retrato_ref - INTERVAL '24 hours', false)
                   AND COALESCE(ssg.ativo_no_omie, true) = true)
           -- [MEMBRO INATIVO VELHO] o INATIVO também vota, mas só quando SOMA número velho: retrato fora do sync com
           -- contribuição ≠ 0, ou posição (inv) sem data ou de mais de 24 h atrás do último sync acima do físico do retrato. Somar
           -- calaria a compra; tirar da soma faria do desconhecido um zero e fabricaria compra. Suprimido e logado, a
           -- saída é humana (desativar o membro em Embalagem econômica). Contribuição zero não vota: descontinuado sem
           -- saldo não trava o grupo para sempre.
           OR bool_or(COALESCE(ssg.ativo_no_omie, true) = false
                      AND (COALESCE(sea.ultima_sincronizacao < v_retrato_ref - INTERVAL '24 hours', false)
                           AND GREATEST(COALESCE(inv.saldo, 0), COALESCE(sea.estoque_fisico, 0))
                               + COALESCE(sea.estoque_pendente_entrada, 0) + COALESCE(et.qtde, 0) * e.conv <> 0
                           OR COALESCE(COALESCE(CASE WHEN inv.synced_at <= v_retrato_teto THEN inv.synced_at END, '-infinity'::timestamptz) < v_retrato_ref - INTERVAL '24 hours'
                                       AND inv.saldo > GREATEST(COALESCE(sea.estoque_fisico, 0), 0), false)))      AS grupo_retrato_fora_do_sync
    FROM equiv e
    -- [SEM DATA] linha sem data é de época desconhecida: vale como a mais velha. Linha AUSENTE segue NULL (não vota).
    LEFT JOIN (SELECT empresa, sku_codigo_omie, estoque_fisico, estoque_pendente_entrada, fonte_sync,
                      COALESCE(CASE WHEN ultima_sincronizacao <= v_retrato_teto THEN ultima_sincronizacao END, '-infinity'::timestamptz) AS ultima_sincronizacao
                 FROM sku_estoque_atual) sea ON sea.empresa = p_empresa AND sea.sku_codigo_omie = e.sku
    LEFT JOIN inv_saldo inv        ON inv.sku = e.sku
    LEFT JOIN em_transito et       ON et.sku_codigo_omie = e.sku
    LEFT JOIN sku_status_omie ssg  ON ssg.empresa = p_empresa AND ssg.sku_codigo_omie = e.sku  -- [GATE] inativo não vota
    GROUP BY e.grupo_id
  ),
  -- [POLÍTICA WP] §8.1: a decisão UMA vez por âncora QT: pp/máx da versão aplicada (L) e a decomposição físico + a caminho
  -- que o motor usa como posição (no provisório o físico é o do Omie, lido abaixo). Os pontos que leem ponto, máximo,
  -- estoque, físico ou a caminho da âncora leem COALESCE(<efetivo>, <legado>). Vazio quando desligado.
  decisao_wp AS (
    SELECT x.* FROM jsonb_to_recordset(v_wp) AS x(
      ancora_sku text, politica_wp_id bigint, pp_ef numeric, max_ef numeric, posicao_ef numeric,
      fisico_ef numeric, acaminho_ef numeric, estoque_fonte text, estimativa_estado text, estoque_wp_total_l numeric)
  ),
  -- [POLÍTICA WP] §7.3: o GL elegível do grupo (preço-app fresco + portal + catálogo ok), para comparar o DESEMBOLSO com
  -- o QT pela mesma fonte de preço. Lido só na linha com decisão WP.
  wp_gl AS (
    SELECT DISTINCT ON (me.grupo_id) me.grupo_id, me.sku, me.preco, me.conv
    FROM membro_elegivel me
    WHERE me.fator_para_base > 1
    ORDER BY me.grupo_id, me.fator_para_base DESC, me.sku
  ),
  -- ── BASE: 1 linha por ÂNCORA (SKU com sku_parametros, i.e. o quartinho) que dispara ──────────
  sku_base AS (
    SELECT sp.empresa, sp.sku_codigo_omie::text AS ancora_sku, sp.sku_descricao, sp.fornecedor_nome,
           sg.grupo_codigo,
           COALESCE(dw.pp_ef, sp.ponto_pedido) AS ponto_pedido,       -- [POLÍTICA WP] pp/máx da versão aplicada (L)
           COALESCE(dw.max_ef, sp.estoque_maximo) AS estoque_maximo,
           sp.minimo_forcado_manual,
           -- [TETO cobertura] demanda + teto da classe EFETIVA (forcada→abc; hoje forcada é 100% NULL em prod).
           -- teto NULL = linha sem cap (classe A, classe ausente, ou flag/config desligada).
           sp.demanda_media_diaria AS demanda_diaria_linha,
           substring(COALESCE(NULLIF(btrim(sp.classe_forcada), ''), sp.classe_abc::text) FROM 1 FOR 1) AS classe_abc_efetiva,
           CASE substring(COALESCE(NULLIF(btrim(sp.classe_forcada), ''), sp.classe_abc::text) FROM 1 FOR 1)
             WHEN 'B' THEN v_teto_b WHEN 'C' THEN v_teto_c ELSE NULL END AS teto_dias_linha,
           COALESCE(sea.estoque_fisico, 0) AS estoque_fisico_proprio,
           (COALESCE(sea.estoque_pendente_entrada, 0) + COALESCE(et.qtde, 0) + COALESCE(na.qtde, 0)) AS acaminho_proprio,
           ea.grupo_id AS equiv_grupo,
           -- [POLÍTICA WP] no grupo WP com decisão, físico e a caminho são os da decisão (o livro de entradas WP, nunca o
           -- pendente do Omie + em_transito crus); no provisório o físico segue o do Omie (fisico_grupo).
           COALESCE(wpx.fisico + wpx.acaminho, ge.estoque_grupo) AS estoque_grupo,
           COALESCE(wpx.fisico, ge.fisico_grupo) AS fisico_grupo,
           COALESCE(wpx.acaminho, ge.acaminho_grupo) AS acaminho_grupo,
           -- estoque efetivo: do GRUPO quando a âncora pertence a um grupo; senão o próprio (no-op p/ a maioria).
           -- [COMPROMETIDO] só na linha SEM grupo (cp casa só ea.grupo_id IS NULL): − o vendido em aberto. Pode ficar
           -- NEGATIVO (vendido > físico): a compra cobre o pedido E repõe o máximo.
           COALESCE(wpx.fisico + wpx.acaminho, ge.estoque_grupo,
                    COALESCE(sea.estoque_fisico, 0) + COALESCE(sea.estoque_pendente_entrada, 0) + COALESCE(et.qtde, 0) + COALESCE(na.qtde, 0)
                    - COALESCE(cp.qtde, 0) + COALESCE(ra.qtde, 0)) AS estoque_efetivo,   -- [CÓDIGO ANTIGO] ra só sem grupo
           ra.qtde AS estoque_codigo_antigo,   -- rastro: NULL = nada do código antigo entrou na conta
           -- rastro: NULL = desconto não se aplica (SKU de grupo ou desligado); 0 = aplicado, nada em aberto.
           CASE WHEN ea.grupo_id IS NULL AND v_comp_ativo THEN COALESCE(cp.qtde, 0) END AS estoque_comprometido,
           ee.sku_escolhido, ee.fator_escolhido, ee.preco_escolhido, ee.custo_base_escolhido,
           ee.conv_escolhido, ea.conv AS conv_ancora,   -- [UNIDADES #2849] NULL p/ SKU sem grupo
           me_anc.custo_base AS ancora_custo_base,  -- NULL = âncora não-elegível → estrito (não troca)
           -- custo da linha p/ a ÂNCORA: cmc account-aware, senão preço médio histórico, senão NULL.
           -- [PRECO-AUSENTE] ausente≠zero — NÃO fabrica R$0 (o gate de auto-aprovação e o disparo já barram custo desconhecido).
           COALESCE(
             ( SELECT ipc.cmc FROM inventory_position ipc
               WHERE ipc.omie_codigo_produto::text = sp.sku_codigo_omie::text
                 AND ipc.account = ANY (CASE lower(p_empresa)
                       WHEN 'oben' THEN ARRAY['vendas'::text,'oben'::text]
                       WHEN 'colacor' THEN ARRAY['colacor_vendas'::text,'colacor'::text]
                       WHEN 'colacor_sc' THEN ARRAY['servicos'::text,'colacor_sc'::text]
                       ELSE ARRAY[lower(p_empresa)] END)
                 AND ipc.cmc > 0
               ORDER BY ipc.synced_at DESC NULLS LAST
               LIMIT 1 ),
             pm.preco_unitario) AS preco_unitario_ancora,   -- [PRECO-AUSENTE] sem fallback 0
           (pm.n IS NULL) AS primeira_compra,
           fh.horario_corte_pedido, fh.valor_maximo_mensal, fh.delta_max_perc,
           -- [GATE estoque-não-confirmado] confirmação por LINHA (SKU isolado): seed-only OU sem linha de estoque
           -- (Codex P1: sea AUSENTE é estoque desconhecido, não zero confirmado), sem inventory_position.
           -- inv via isl = inv_saldo (account-aware ['vendas','oben']), NÃO o ip órfão (account=lower(empresa) só):
           -- o estoque da OBEN vive em 'vendas'; PRESENÇA da linha de inv (isl.sku), p/ casar o gate de grupo.
           ((sea.sku_codigo_omie IS NULL OR COALESCE(sea.fonte_sync, '') = 'cold_start_seed') AND isl.sku IS NULL) AS linha_nao_confirmada,
           -- [POLÍTICA WP] §8.3: o gate de estoque não confirmado vale para o provisório (lê o físico do Omie); na
           -- estimativa o físico vem da contagem.
           CASE WHEN dw.estoque_fonte = 'estimado' THEN false ELSE ge.grupo_nao_confirmado END AS grupo_nao_confirmado,
           -- [RETRATO FORA DO SYNC] a linha isolada só lê o sea (a inv não entra na conta da linha), então inv presente
           -- não confirma o número velho. Nunca NULL: COALESCE(…, false) — sea ausente já é o gate de cima.
           COALESCE(sea.ultima_sincronizacao < v_retrato_ref - INTERVAL '24 hours', false) AS linha_retrato_fora_do_sync,
           CASE WHEN dw.estoque_fonte = 'estimado' THEN false ELSE ge.grupo_retrato_fora_do_sync END AS grupo_retrato_fora_do_sync,
           sea.fonte_sync AS linha_fonte_sync,
           pf.fator AS fator_portal,  -- [EMBALAGEM PORTAL] NULL = sem de-para com fator ≠ 1 p/ este fornecedor
           -- [POLÍTICA WP] rastro (§8.6) e os preços-app de QT e GL (mesma fonte, §7.3). Tudo NULL fora da decisão WP.
           dw.politica_wp_id, dw.estoque_fonte, dw.estimativa_estado, dw.estoque_wp_total_l,
           me_anc.preco AS wp_qt_preco, wg.sku AS wp_gl_sku, wg.preco AS wp_gl_preco, wg.conv AS wp_gl_conv
    FROM sku_parametros sp
    LEFT JOIN sku_grupo_producao sg ON sg.empresa = sp.empresa AND sg.sku_codigo_omie = sp.sku_codigo_omie::text
    LEFT JOIN (SELECT empresa, sku_codigo_omie, estoque_fisico, estoque_pendente_entrada, fonte_sync,
                      COALESCE(CASE WHEN ultima_sincronizacao <= v_retrato_teto THEN ultima_sincronizacao END, '-infinity'::timestamptz) AS ultima_sincronizacao
                 FROM sku_estoque_atual) sea ON sea.empresa = sp.empresa AND sea.sku_codigo_omie = sp.sku_codigo_omie::text
    LEFT JOIN fornecedor_habilitado_reposicao fh ON fh.empresa = sp.empresa AND fh.fornecedor_nome = sp.fornecedor_nome
    LEFT JOIN omie_products op ON op.omie_codigo_produto::text = sp.sku_codigo_omie::text AND op.account = lower(p_empresa)
    LEFT JOIN familia_nao_comprada fnc ON fnc.empresa = sp.empresa AND fnc.familia = op.familia
    LEFT JOIN em_transito et ON et.empresa = sp.empresa AND et.sku_codigo_omie = sp.sku_codigo_omie::text
    LEFT JOIN preco_medio pm ON pm.empresa = sp.empresa AND pm.sku_codigo_omie = sp.sku_codigo_omie::text
    LEFT JOIN inventory_position ip ON ip.omie_codigo_produto::text = sp.sku_codigo_omie::text AND ip.account = lower(p_empresa)
    LEFT JOIN inv_saldo isl ON isl.sku = sp.sku_codigo_omie::text   -- [GATE] confirmação por inventory_position (account-aware)
    LEFT JOIN sku_status_omie sso ON sso.empresa = sp.empresa AND sso.sku_codigo_omie = sp.sku_codigo_omie::text
    -- equivalência da âncora + estoque consolidado + escolha de embalagem (NULL p/ SKU sem grupo).
    LEFT JOIN equiv ea ON ea.sku = sp.sku_codigo_omie::text
    LEFT JOIN grupo_estoque ge ON ge.grupo_id = ea.grupo_id
    LEFT JOIN embalagem_escolhida ee ON ee.grupo_id = ea.grupo_id
    LEFT JOIN membro_elegivel me_anc ON me_anc.grupo_id = ea.grupo_id AND me_anc.sku = sp.sku_codigo_omie::text
    LEFT JOIN portal_fator pf ON pf.sku = sp.sku_codigo_omie::text AND pf.fornecedor_nome = sp.fornecedor_nome
    LEFT JOIN comprometido cp ON cp.sku = sp.sku_codigo_omie::text AND ea.grupo_id IS NULL   -- [COMPROMETIDO] só sem grupo
    LEFT JOIN nota_a_caminho na ON na.sku = sp.sku_codigo_omie::text AND ea.grupo_id IS NULL AND na.qtde > 0   -- [NOTA A CAMINHO]
    LEFT JOIN residual_antigo ra ON ra.sku = sp.sku_codigo_omie::text AND ea.grupo_id IS NULL AND ra.qtde > 0   -- [CÓDIGO ANTIGO]
    -- [POLÍTICA WP] a decisão só vale com o grupo de equivalência (sem ele ligariam o teto de SKU isolado e a conversão
    -- relativa). wpx = o físico e o a caminho que o motor usa nesta linha.
    LEFT JOIN decisao_wp dw ON dw.ancora_sku = sp.sku_codigo_omie::text AND ea.grupo_id IS NOT NULL
    LEFT JOIN LATERAL (
      SELECT CASE WHEN dw.estoque_fonte = 'provisorio' THEN ge.fisico_grupo ELSE dw.fisico_ef END AS fisico,
             dw.acaminho_ef AS acaminho
    ) wpx ON dw.ancora_sku IS NOT NULL
    LEFT JOIN wp_gl wg ON wg.grupo_id = ea.grupo_id AND dw.ancora_sku IS NOT NULL
    WHERE sp.empresa = p_empresa
      AND sp.habilitado_reposicao_automatica = TRUE
      AND COALESCE(sp.tipo_reposicao, 'automatica') = 'automatica'
      AND sp.fornecedor_nome IS NOT NULL
      AND btrim(sp.fornecedor_nome) <> ''
      AND fnc.id IS NULL
      AND COALESCE(op.ativo, true) = true
      AND COALESCE(sso.ativo_no_omie, true) = true
      AND COALESCE(op.descricao, '') NOT ILIKE '%450ML'
      AND COALESCE(op.descricao, '') NOT ILIKE '%405ML'
      AND COALESCE((
            SELECT COALESCE(op04.tipo_produto, op04.metadata->>'tipo_produto')
            FROM omie_products op04
            WHERE op04.omie_codigo_produto::text = sp.sku_codigo_omie::text
              AND op04.account = lower(p_empresa)
            LIMIT 1
          ), '') <> '04'
      -- [P1-c] A âncora NÃO pode ser um galão (membro fator>1 de um grupo): senão um GL com ponto/max viraria
      -- âncora E seria escolhido por outro membro → 2 linhas do mesmo GL (uma com custo CMC/0). A âncora é
      -- sempre a unidade-base (fator 1). (Hoje no-op: galões têm ponto/max NULL; isto blinda o futuro.)
      AND NOT EXISTS (
            SELECT 1 FROM equiv eg2
            WHERE eg2.sku = sp.sku_codigo_omie::text AND eg2.fator_para_base > 1
          )
      -- [INTRADAY 4/4] o anti-dup de oportunidade foi MOVIDO p/ depois da decisão (skus_necessitando), porque
      -- precisa olhar o SKU FINAL (âncora OU galão escolhido), não o candidato — senão bloquearia o quartinho
      -- mantido por causa de uma oportunidade do galão que nem vai ser comprado. [P1-d, refinado pós-re-Codex]
      -- [POLÍTICA WP] legado não nulo OU decisão WP presente (o WP69 QT tem ponto/máximo NULL e passa a poder disparar).
      AND ((sp.ponto_pedido IS NOT NULL AND sp.estoque_maximo IS NOT NULL) OR dw.ancora_sku IS NOT NULL)
      -- GATILHO consolidado: estoque do GRUPO (ou próprio, − comprometido) <= ponto_pedido da âncora.
      -- [RETRATO VELHO ALTO] OU a decisão se apoia em retrato fora do sync: "acima do ponto" com número de outra época não
      -- prova que não precisa comprar. A linha entra SÓ para ser logada — é a mesma expressão que a marca suprimida
      -- (grupo decide se há grupo; WP estimado isenta), então nunca vira pedido.
      AND (COALESCE(wpx.fisico + wpx.acaminho, ge.estoque_grupo,
                    COALESCE(sea.estoque_fisico, 0) + COALESCE(sea.estoque_pendente_entrada, 0) + COALESCE(et.qtde, 0) + COALESCE(na.qtde, 0)
                    - COALESCE(cp.qtde, 0) + COALESCE(ra.qtde, 0)) <= COALESCE(dw.pp_ef, sp.ponto_pedido)
           OR COALESCE(CASE WHEN dw.estoque_fonte = 'estimado' THEN false ELSE ge.grupo_retrato_fora_do_sync END,
                       sea.ultima_sincronizacao < v_retrato_ref - INTERVAL '24 hours', false)
           -- [SEED ALTO] o mesmo para o número de seed sem posição: acima do ponto ele calava a compra sem log. Linha
           -- ausente fica de fora: ali quem passa do ponto é pedido a caminho, não um número desconhecido.
           OR COALESCE(CASE WHEN dw.estoque_fonte = 'estimado' THEN false ELSE ge.grupo_nao_confirmado END,
                       sea.fonte_sync = 'cold_start_seed' AND isl.sku IS NULL, false))
  ),
  -- ── DECISÃO: troca p/ galão só se ESTRITAMENTE mais barato/base e a âncora também é elegível ──
  -- [EMBALAGEM PORTAL] esta CTE decide em unidades-Omie (L) ou em embalagens do grupo; o múltiplo do portal
  -- entra na CTE seguinte (skus_necessitando), que é a que os INSERTs leem.
  skus_decididos AS (
    SELECT b.empresa,
           CASE WHEN trocou THEN b.sku_troca ELSE b.ancora_sku END AS sku_codigo_omie,
           b.ancora_sku, b.equiv_grupo,   -- [COMPRA SUSPENSA] a suspensão casa pelo SKU final OU pela âncora do grupo
           CASE WHEN trocou
                THEN COALESCE((SELECT op2.descricao FROM omie_products op2
                               WHERE op2.omie_codigo_produto::text = b.sku_troca
                                 AND op2.account = lower(p_empresa) LIMIT 1), b.sku_descricao)
                ELSE b.sku_descricao END AS sku_descricao,
           b.fornecedor_nome, b.grupo_codigo, b.ponto_pedido, b.estoque_maximo,
           COALESCE(b.fisico_grupo, b.estoque_fisico_proprio)  AS estoque_fisico,
           COALESCE(b.acaminho_grupo, b.acaminho_proprio)      AS estoque_a_caminho,
           b.estoque_efetivo, b.estoque_comprometido, b.estoque_codigo_antigo,
           ceil((b.estoque_maximo - b.estoque_efetivo) / COALESCE(b.conv_ancora, 1)) AS qtde_sugerida,  -- gate >0; EMBALAGENS da âncora [UNIDADES #2849]
           -- nº de embalagens do SKU escolhido: ceil(necessidade em unidades Omie / conv) [UNIDADES #2849];
           -- SKU sem grupo divide por 1 (idêntico ao de antes).
           -- [P1-e] minimo_forcado_manual (unidades-âncora) aplicado como piso ANTES de dividir pelo fator.
           -- [TETO cobertura] só o ramo ELSE recebe o cap (trocou ⇒ tem grupo ⇒ cap NULL; min_forcado ⇒ cap NULL).
           -- LEAST na necessidade-âncora ANTES do ceil; cap 0 zera a linha (sai do pedido via skus_inseriveis + log).
           CASE
             WHEN trocou THEN ceil(GREATEST(b.estoque_maximo - b.estoque_efetivo,
                                            COALESCE(b.minimo_forcado_manual, 0)) / b.conv_troca)
             WHEN b.minimo_forcado_manual IS NOT NULL AND b.minimo_forcado_manual > 0
                  THEN ceil(GREATEST(b.estoque_maximo - b.estoque_efetivo, b.minimo_forcado_manual) / COALESCE(b.conv_ancora, 1))
             ELSE ceil(LEAST(b.estoque_maximo - b.estoque_efetivo,
                             COALESCE(b.cap_teto_ancora, b.estoque_maximo - b.estoque_efetivo)) / COALESCE(b.conv_ancora, 1))
           END AS qtde_final,
           -- [TETO cobertura] o que a linha compraria SEM o cap (mesma unidade de qtde_final — embalagens no galão):
           -- rastro p/ item/log; capada ⇔ qtde_final < qtde_sem_teto (comparação nos consumidores).
           CASE
             WHEN trocou THEN ceil(GREATEST(b.estoque_maximo - b.estoque_efetivo,
                                            COALESCE(b.minimo_forcado_manual, 0)) / b.conv_troca)
             WHEN b.minimo_forcado_manual IS NOT NULL AND b.minimo_forcado_manual > 0
                  THEN ceil(GREATEST(b.estoque_maximo - b.estoque_efetivo, b.minimo_forcado_manual) / COALESCE(b.conv_ancora, 1))
             ELSE ceil((b.estoque_maximo - b.estoque_efetivo) / COALESCE(b.conv_ancora, 1))
           END AS qtde_sem_teto,
           b.cap_teto_ancora, b.teto_dias_linha, b.demanda_diaria_linha, b.classe_abc_efetiva,
           -- custo da linha: galão → preço-app (R$/embalagem, nunca 0); quartinho → cmc (R$/unidade Omie) × conv
           -- = R$/embalagem [UNIDADES #2849]; SKU sem grupo × 1.
           -- [POLÍTICA WP] §7.3: com os dois preços da mesma fonte, o item leva o preço-app da embalagem escolhida.
           CASE WHEN trocou THEN b.preco_troca
                WHEN b.wp_cmp THEN b.wp_qt_preco
                ELSE b.preco_unitario_ancora * COALESCE(b.conv_ancora, 1) END AS preco_unitario,
           b.primeira_compra, b.horario_corte_pedido, b.valor_maximo_mensal, b.delta_max_perc,
           -- [GATE estoque-não-confirmado] espelha estoque_efetivo=COALESCE(grupo,linha): decisão pelo grupo usa a
           -- confirmação do grupo; pela linha, a da linha. Suprime quando a fonte é só seed (ausente≠zero, precisão>recall).
           -- [RETRATO FORA DO SYNC] mesmo caminho: no grupo (não-NULL) decide o grupo; sem grupo (NULL OR NULL = NULL)
           -- cai na linha. O motivo segue a mesma ordem, então o suprimido sempre leva o motivo do caminho que decidiu.
           -- [EM ENVIO, BLOQUEIO] vale para a âncora e para a embalagem escolhida, seja qual for a quantidade.
           (e.em_envio OR COALESCE(b.grupo_nao_confirmado OR b.grupo_retrato_fora_do_sync,
                    b.linha_nao_confirmada OR b.linha_retrato_fora_do_sync)) AS suprimido,
           CASE WHEN e.em_envio THEN 'pedido_em_envio_portal'
                WHEN b.grupo_nao_confirmado THEN 'grupo_membro_seed_only'
                WHEN b.grupo_retrato_fora_do_sync THEN 'grupo_membro_retrato_fora_do_sync'
                WHEN b.linha_nao_confirmada THEN 'linha_seed_only'
                WHEN b.linha_retrato_fora_do_sync THEN 'linha_retrato_fora_do_sync'
                ELSE NULL END AS motivo,
           -- [RETRATO VELHO ALTO] + [SEED ALTO] vai ao log mesmo sem quantidade a comprar.
           COALESCE(b.grupo_retrato_fora_do_sync OR b.grupo_nao_confirmado,
                    b.linha_retrato_fora_do_sync
                    OR (b.linha_nao_confirmada AND COALESCE(b.linha_fonte_sync, '') = 'cold_start_seed')) AS retrato_fora_do_sync,
           b.linha_fonte_sync,
           b.fator_embalagem,
           b.politica_wp_id, b.estoque_fonte, b.estimativa_estado, b.estoque_wp_total_l   -- [POLÍTICA WP] rastro
    FROM (
      SELECT b0.*,
             -- [EMBALAGEM PORTAL] só SKU SEM grupo de equivalência: no grupo, qtde_final já é nº de embalagens
             -- (QT↔GL) e o de-para dos concentrados tem fator 1 — aplicar aqui compraria N× a mais.
             CASE WHEN b0.equiv_grupo IS NULL THEN b0.fator_portal ELSE NULL END AS fator_embalagem,
             -- [POLÍTICA WP] §7.3: na linha com decisão WP e preço-app de QT e GL, a embalagem é a de MENOR DESEMBOLSO
             -- para a necessidade em L já com o piso (mínimo forçado): ⌈q/conv⌉ × preço de cada uma; empate → QT.
             -- Uma embalagem por linha (sem combinar GL + QT). Sem os dois preços → a regra de antes (custo por base).
             CASE WHEN b0.wp_cmp
                  THEN ceil(b0.wp_q / b0.wp_gl_conv) * b0.wp_gl_preco < ceil(b0.wp_q / b0.conv_ancora) * b0.wp_qt_preco
                  ELSE ( b0.sku_escolhido IS NOT NULL
                         AND b0.sku_escolhido <> b0.ancora_sku
                         AND b0.ancora_custo_base IS NOT NULL                 -- âncora elegível (comparável)
                         AND b0.custo_base_escolhido < b0.ancora_custo_base   -- galão estritamente mais barato/base
                       ) END AS trocou,
             CASE WHEN b0.wp_cmp THEN b0.wp_gl_sku ELSE b0.sku_escolhido END AS sku_troca,
             CASE WHEN b0.wp_cmp THEN b0.wp_gl_conv ELSE b0.conv_escolhido END AS conv_troca,
             CASE WHEN b0.wp_cmp THEN b0.wp_gl_preco ELSE b0.preco_escolhido END AS preco_troca,
             -- [TETO cobertura] cap em unidades-âncora; NULL = sem cap. Elegível só SEM grupo de embalagem
             -- (estoque consolidado QT+GL ÷ demanda só da âncora subcontaria → subcompra; Codex P1) e SEM
             -- minimo_forcado_manual (decisão humana vence). Piso de SERVIÇO ceil(pp − estoque): o cap corta o
             -- lote ACIMA do ponto de pedido, nunca a proteção — pp=1/estoque=1 compra 0 (mata o dente 1↔2),
             -- pp alto segue reposto até o pp (sem ruptura). Nunca negativo: no gatilho, estoque ≤ pp.
             CASE
               WHEN b0.teto_dias_linha IS NOT NULL
                AND b0.equiv_grupo IS NULL
                AND COALESCE(b0.minimo_forcado_manual, 0) <= 0
                AND COALESCE(b0.demanda_diaria_linha, 0) > 0
               THEN GREATEST(
                      floor(b0.teto_dias_linha * b0.demanda_diaria_linha - b0.estoque_efetivo),
                      GREATEST(0, ceil(b0.ponto_pedido - b0.estoque_efetivo))
                    )
               ELSE NULL
             END AS cap_teto_ancora
      FROM (
        SELECT sb.*,
               (sb.politica_wp_id IS NOT NULL AND sb.wp_qt_preco IS NOT NULL AND sb.wp_gl_preco IS NOT NULL
                AND sb.conv_ancora IS NOT NULL AND sb.wp_gl_conv IS NOT NULL) AS wp_cmp,
               GREATEST(sb.estoque_maximo - sb.estoque_efetivo, COALESCE(sb.minimo_forcado_manual, 0)) AS wp_q
        FROM sku_base sb
      ) b0
    ) b
    CROSS JOIN LATERAL (SELECT b.ancora_sku = ANY (v_em_envio)
                               OR (COALESCE(b.trocou, false) AND COALESCE(b.sku_troca = ANY (v_em_envio), false)) AS em_envio) e
    -- [P1-d] [INTRADAY 4/4] anti-dup de oportunidade sobre o SKU FINAL (o que SERÁ gravado: âncora ou galão).
    -- Aqui já se sabe "trocou", então não bloqueia o quartinho mantido por uma oportunidade do galão não-usado.
    WHERE NOT EXISTS (
      SELECT 1
      FROM pedido_compra_item pci9
      JOIN pedido_compra_sugerido pcs9 ON pcs9.id = pci9.pedido_id
      WHERE pcs9.empresa = b.empresa
        AND pcs9.status IN ('pendente_aprovacao', 'bloqueado_guardrail')
        AND COALESCE(pcs9.tipo_ciclo, 'normal') <> 'normal'
        AND (pci9.sku_codigo_omie = CASE WHEN b.trocou THEN b.sku_troca ELSE b.ancora_sku END
             -- [POLÍTICA WP] §8.4: na linha com decisão WP a reserva é do GRUPO (a oportunidade de GL pendente atende a
             -- mesma necessidade da sugestão de QT). Oportunidade expirada sai destes status e libera no ciclo seguinte.
             OR (b.politica_wp_id IS NOT NULL
                 AND pci9.sku_codigo_omie IN (SELECT eq9.sku FROM equiv eq9 WHERE eq9.grupo_id = b.equiv_grupo)))
    )
  ),
  -- ── [EMBALAGEM PORTAL] múltiplo da embalagem do fornecedor, ANTES da aprovação ──────────────────
  -- SKU em LITRO no Omie comprado em BALDE (fator 0,2): 36 L → ceil(7,2) = 8 BB → 40 L. É o número que a
  -- edge enviar-pedido-portal-sayerlack gravaria de qualquer forma no envio (qtdeFisicaOmie(qtdePortal()));
  -- antecipar faz o comprador aprovar o que será comprado. Fórmula espelho do helper qtde-portal.ts:
  --   trim_scale(round(GREATEST(1, ceil(round(q × fator, 6))) / fator, 6))   -- trim_scale: grava 40, não 40.000000
  -- GREATEST(1, …) = o max(1, …) de qtdePortal: necessidade > 0 nunca vira ZERO embalagens (fator minúsculo faria
  -- round(q×f,6)=0 → ceil 0 → a linha sumiria do pedido em silêncio — Codex P1-5). Domínio: 1/fator tem de ser
  -- inteiro em unidades Omie (0,2 → 5 L); com 1/3,6 o resultado 3,6 L seria integerizado depois e a edge leria
  -- 4 L como 2 galões (7,2 L) — só cadastre fator cujo inverso é inteiro.
  -- round6 ANTES do ceil: 36 × (1/3,6) em numeric = 10,000000000000000000008 → ceil 11 = um galão a mais,
  -- sem desfazer. round6 DEPOIS: 3 ÷ 0,3333333333333333 = 9,0000000000000009 → 9 (paridade com o TS).
  -- qtde_sem_teto recebe a MESMA conversão: capada ⇔ qtde_final < qtde_sem_teto compara na MESMA unidade
  -- (cap 27 L→30 L vs 36 L→40 L segue capada; cap 36→40 vs 38→40 deixa de sê-lo porque FISICAMENTE são os
  -- mesmos 8 baldes — o cap não mudou a compra). Linha capada a ZERO fica 0 (o CASE exige > 0).
  -- qtde_sugerida NÃO muda (rastro em embalagens da âncora; a tela mostra "36 → 40" com a causa certa via fator_embalagem_portal).
  -- [COMPRA SUSPENSA] decisão humana registrada em reposicao_compra_suspensa (spec 2026-10-31-reposicao-compra-suspensa):
  -- ATIVA = reativado_em IS NULL (não vence sozinha; revisar_em é data de REVISÃO, não de liberação — Codex P1).
  -- Lida UMA vez por run; a linha é segurada quando o SKU FINAL (âncora ou galão escolhido) OU a ÂNCORA do grupo
  -- está suspensa — COALESCE(âncora, final) dá UM id por linha (sem duplicar o log). Fica em skus_necessitando para
  -- que o log da compra evitada receba a MESMA qtde_final que iria ao pedido (pós-teto, pós-embalagem do portal).
  suspensas_ativas AS (
    SELECT cs.id, cs.sku_codigo_omie::text AS sku
    FROM public.reposicao_compra_suspensa cs
    WHERE cs.empresa = p_empresa AND cs.reativado_em IS NULL
  ),
  skus_necessitando AS (
    SELECT sd.empresa, sd.sku_codigo_omie, sd.sku_descricao, sd.fornecedor_nome, sd.grupo_codigo,
           sd.ponto_pedido, sd.estoque_maximo, sd.estoque_fisico, sd.estoque_a_caminho, sd.estoque_efetivo, sd.estoque_comprometido, sd.estoque_codigo_antigo,
           sd.qtde_sugerida,
           CASE WHEN sd.fator_embalagem IS NOT NULL AND sd.qtde_final > 0
                THEN trim_scale(round(GREATEST(1, ceil(round(sd.qtde_final * sd.fator_embalagem, 6))) / sd.fator_embalagem, 6))
                ELSE sd.qtde_final END AS qtde_final,
           CASE WHEN sd.fator_embalagem IS NOT NULL AND sd.qtde_sem_teto > 0
                THEN trim_scale(round(GREATEST(1, ceil(round(sd.qtde_sem_teto * sd.fator_embalagem, 6))) / sd.fator_embalagem, 6))
                ELSE sd.qtde_sem_teto END AS qtde_sem_teto,
           sd.cap_teto_ancora, sd.teto_dias_linha, sd.demanda_diaria_linha, sd.classe_abc_efetiva,
           sd.preco_unitario, sd.primeira_compra, sd.horario_corte_pedido, sd.valor_maximo_mensal, sd.delta_max_perc,
           sd.suprimido, sd.motivo, sd.retrato_fora_do_sync, sd.linha_fonte_sync,
           CASE WHEN sd.fator_embalagem IS NOT NULL AND sd.qtde_final > 0 THEN sd.fator_embalagem ELSE NULL END
             AS fator_embalagem_portal,
           sd.ancora_sku, sd.equiv_grupo,
           COALESCE(sa_anc.id, sa_fin.id) AS compra_suspensa_id,  -- [COMPRA SUSPENSA] NULL = linha livre
           sd.politica_wp_id, sd.estoque_fonte, sd.estimativa_estado, sd.estoque_wp_total_l   -- [POLÍTICA WP] rastro
    FROM skus_decididos sd
    LEFT JOIN suspensas_ativas sa_anc ON sa_anc.sku = sd.ancora_sku
    LEFT JOIN suspensas_ativas sa_fin ON sa_fin.sku = sd.sku_codigo_omie
  ),
  -- [GATE estoque-não-confirmado] LOG dos suprimidos ANTES de inserir o pedido — senão vira subcompra silenciosa.
  log_ins AS (
    INSERT INTO public.reposicao_estoque_nao_confirmado_log
      (run_id, empresa, sku_codigo_omie, sku_descricao, grupo_codigo, motivo, estoque_efetivo, ponto_pedido, fonte_sync)
    SELECT v_run_id, sn.empresa, sn.sku_codigo_omie, sn.sku_descricao, sn.grupo_codigo, sn.motivo,
           sn.estoque_efetivo, sn.ponto_pedido, sn.linha_fonte_sync
    FROM skus_necessitando sn
    -- [RETRATO VELHO ALTO] com retrato fora do sync a quantidade sai do número velho: loga mesmo quando ela dá ≤ 0.
    WHERE sn.suprimido AND (sn.qtde_sugerida > 0 OR sn.retrato_fora_do_sync)
    RETURNING 1
  ),
  -- [TETO cobertura] LOG de toda linha REDUZIDA pelo cap (parcial ou a zero) — capado_zero sai do pedido, e sem
  -- este rastro seria subcompra silenciosa (mesma lição do gate acima). Suprimido NÃO loga aqui (o gate de
  -- estoque já cobre; estoque declarado não-confiável não sustenta um 2º diagnóstico — Codex P2).
  log_teto_ins AS (
    INSERT INTO public.reposicao_teto_cobertura_log
      (run_id, empresa, sku_codigo_omie, sku_descricao, grupo_codigo, classe_abc, teto_dias, demanda_diaria,
       estoque_efetivo, ponto_pedido, estoque_maximo, cap_teto_ancora, qtde_sem_teto, qtde_final, motivo)
    SELECT v_run_id, sn.empresa, sn.sku_codigo_omie, sn.sku_descricao, sn.grupo_codigo, sn.classe_abc_efetiva,
           sn.teto_dias_linha, sn.demanda_diaria_linha, sn.estoque_efetivo, sn.ponto_pedido, sn.estoque_maximo,
           sn.cap_teto_ancora, sn.qtde_sem_teto, sn.qtde_final,
           CASE WHEN sn.qtde_final <= 0 THEN 'capado_zero' ELSE 'capado_parcial' END
    FROM skus_necessitando sn
    WHERE NOT sn.suprimido AND sn.qtde_sugerida > 0 AND sn.qtde_final < sn.qtde_sem_teto
    RETURNING 1
  ),
  -- [COMPRA SUSPENSA] LOG da compra EVITADA: só a linha que SERIA inserida (passou gate, teto>0, qtde>0) e está
  -- suspensa — bloqueio anterior (gate/teto zero) NÃO conta como evitado pela suspensão (Codex P1). valor NULL
  -- quando o preço é NULL (ausente ≠ zero). É R$ de SUGESTÃO suprimida POR RUN, não caixa economizado.
  log_suspensa_ins AS (
    INSERT INTO public.reposicao_compra_suspensa_log
      (run_id, empresa, suspensa_id, sku_codigo_omie, ancora_sku, grupo_id, sku_descricao, fornecedor_nome,
       qtde_final, preco_unitario, valor_evitado)
    SELECT v_run_id, sn.empresa, sn.compra_suspensa_id, sn.sku_codigo_omie, sn.ancora_sku, sn.equiv_grupo,
           sn.sku_descricao, sn.fornecedor_nome, sn.qtde_final, sn.preco_unitario,
           CASE WHEN sn.preco_unitario IS NOT NULL THEN sn.qtde_final * sn.preco_unitario END
    FROM skus_necessitando sn
    WHERE sn.qtde_sugerida > 0 AND sn.qtde_final > 0 AND NOT sn.suprimido AND sn.compra_suspensa_id IS NOT NULL
      -- [PORTAL FECHADO] sem a suspensão também não seria comprada agora: não é compra evitada por ela.
      AND NOT public.reposicao_portal_fechado_para(sn.empresa, sn.fornecedor_nome, now())
    RETURNING 1
  ),
  -- [TETO cobertura] Filtro ÚNICO dos dois INSERTs (Codex P0: divergência entre cabeçalho e item geraria pedido
  -- vazio ou item qtde 0). qtde_final>0 é novo: linha capada a zero fica só no log.
  -- [COMPRA SUSPENSA] compra_suspensa_id IS NULL: a linha suspensa fica só no log acima (mesmo filtro p/ cabeçalho e item).
  skus_inseriveis AS (
    SELECT * FROM skus_necessitando sn
    WHERE sn.qtde_sugerida > 0 AND sn.qtde_final > 0 AND NOT sn.suprimido AND sn.compra_suspensa_id IS NULL
      AND sn.estoque_efetivo <= sn.ponto_pedido   -- [RETRATO VELHO ALTO] 2ª camada: linha admitida só para o log nunca vira pedido
      -- [PORTAL FECHADO] sem como enviar, não sugere (Lucas, 2026-12-27). now() e não p_data_ciclo: vale a hora de quem pede.
      AND NOT public.reposicao_portal_fechado_para(sn.empresa, sn.fornecedor_nome, now())
  ),
  pedidos_por_fornecedor_grupo AS (
    INSERT INTO pedido_compra_sugerido (
      empresa, fornecedor_nome, grupo_codigo, data_ciclo, horario_corte_planejado,
      valor_total, num_skus, status, condicao_pagamento_codigo, condicao_pagamento_descricao,
      num_parcelas, dias_parcelas, condicao_origem
    )
    SELECT sn.empresa, sn.fornecedor_nome, sn.grupo_codigo, p_data_ciclo,
           ((p_data_ciclo + MAX(sn.horario_corte_pedido)) AT TIME ZONE 'America/Sao_Paulo'),
           COALESCE(SUM(sn.qtde_final * sn.preco_unitario), 0), COUNT(*),   -- [PRECO-AUSENTE] valor_total é NOT NULL; item.valor_linha segue NULL (honesto)
           'pendente_aprovacao', '000', 'À Vista', 1, NULL, 'default_a_vista'
    FROM skus_inseriveis sn
    GROUP BY sn.empresa, sn.fornecedor_nome, sn.grupo_codigo
    RETURNING id, fornecedor_nome, grupo_codigo
  )
  INSERT INTO pedido_compra_item (
    pedido_id, sku_codigo_omie, sku_descricao, estoque_atual, ponto_pedido, estoque_maximo,
    qtde_sugerida, qtde_final, preco_unitario, valor_linha, primeira_compra,
    estoque_fisico, estoque_a_caminho, qtde_sem_teto, teto_cobertura_aplicado, fator_embalagem_portal,
    estoque_comprometido, estoque_codigo_antigo, politica_wp_id, estoque_fonte, estimativa_estado, estoque_wp_total_l
  )
  SELECT pfg.id, sn.sku_codigo_omie, sn.sku_descricao, sn.estoque_efetivo, sn.ponto_pedido, sn.estoque_maximo,
         sn.qtde_sugerida, sn.qtde_final, sn.preco_unitario, sn.qtde_final * sn.preco_unitario, sn.primeira_compra,
         sn.estoque_fisico, sn.estoque_a_caminho, sn.qtde_sem_teto, (sn.qtde_final < sn.qtde_sem_teto),
         sn.fator_embalagem_portal, sn.estoque_comprometido, sn.estoque_codigo_antigo,
         sn.politica_wp_id, sn.estoque_fonte, sn.estimativa_estado, sn.estoque_wp_total_l
  FROM skus_inseriveis sn
  JOIN pedidos_por_fornecedor_grupo pfg
    -- [GRUPO-NULL] a MESMA partição do GROUP BY acima (que separa NULL de ''). COALESCE(...,'') fundia os
    -- dois: com um SKU de grupo NULL e outro de grupo '' no mesmo fornecedor, cada item casava com os 2
    -- cabeçalhos (4 itens / 16 un em vez de 2 / 8).
    ON pfg.fornecedor_nome = sn.fornecedor_nome AND pfg.grupo_codigo IS NOT DISTINCT FROM sn.grupo_codigo;

  SELECT COUNT(*), COALESCE(SUM(num_skus),0), COALESCE(SUM(valor_total),0)
  INTO v_pedidos, v_skus, v_valor
  FROM pedido_compra_sugerido
  WHERE empresa = p_empresa AND data_ciclo = p_data_ciclo AND status = 'pendente_aprovacao';

  -- [FILA estoque-não-confirmado] carimba ESTE run (limpo OU com supressão) em reposicao_motor_run, p/ a fila da
  -- tela ancorar no ÚLTIMO recálculo — não no último recálculo QUE TEVE supressão. Um run limpo não grava no log de
  -- suprimidos → sem este marcador a mensagem "N fora da compra" grudava por até 24h após o sync já ter confirmado o
  -- estoque (Codex 2026-07-08: é bug de FONTE-DE-VERDADE, não de render). Aditivo, FORA dos CTEs de decisão; mesmo
  -- role/caminho do INSERT no log acima (authenticated já escreve lá, RLS INSERT WITH CHECK true) → NÃO aborta a compra.
  INSERT INTO public.reposicao_motor_run (run_id, empresa, data_ciclo, pedidos_gerados, skus_incluidos, suprimidos_n, capados_n,
                                          suspensas_compra_n)
  VALUES (v_run_id, p_empresa, p_data_ciclo, v_pedidos, v_skus,
          (SELECT count(*) FROM public.reposicao_estoque_nao_confirmado_log WHERE run_id = v_run_id),
          (SELECT count(*) FROM public.reposicao_teto_cobertura_log WHERE run_id = v_run_id),
          (SELECT count(*) FROM public.reposicao_compra_suspensa_log WHERE run_id = v_run_id));

  RETURN QUERY SELECT v_pedidos, v_skus, v_valor, v_bloqueados;
END;
$function$;

-- ── [COMPRA SUSPENSA] o que o motor acima LÊ e ESCREVE — na cauda (depois do CREATE) porque a fonte viva
-- db/embalagem-motor-rpc.sql copia esta migration do CREATE do motor até o FIM (guard embalagem-motor-paridade) e
-- as provas irmãs a carregam como fixture: a cauda tem de ser autocontida (IF NOT EXISTS, idempotente).
-- Spec: docs/superpowers/specs/2026-10-31-reposicao-compra-suspensa-design.md (§3). 1 writer: as RPCs
-- reposicao_compra_suspender/_reativar (SECURITY DEFINER, gate cap_compras_escrever) — a tabela NÃO tem policy de escrita.
CREATE TABLE IF NOT EXISTS public.reposicao_compra_suspensa (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  empresa text NOT NULL,
  sku_codigo_omie bigint NOT NULL,
  motivo text NOT NULL,
  origem text NOT NULL CHECK (origem IN ('ciclo_ui', 'lote_cobertura', 'envelope')),
  lote_id uuid,
  suspenso_por uuid,
  suspenso_por_texto text,
  suspenso_em timestamptz NOT NULL DEFAULT now(),
  revisar_em date NOT NULL,
  reativado_em timestamptz,
  reativado_por uuid,
  motivo_reativacao text,
  foto_saldo numeric,
  foto_cmc numeric,
  foto_valor numeric,
  foto_cobertura_dias numeric,
  foto_cobertura_90d_dias numeric,
  foto_no_motor boolean,
  foto_valor_vendido_90d numeric,
  criado_em timestamptz NOT NULL DEFAULT now()
);
COMMENT ON TABLE public.reposicao_compra_suspensa IS
  'Decisão humana "segurar compra" por SKU. ATIVA = reativado_em IS NULL (não vence sozinha; revisar_em é data de revisão). O motor (gerar_pedidos_sugeridos_ciclo) segura a linha e loga a compra evitada. Escrita só pelas RPCs reposicao_compra_suspender/_reativar.';
CREATE UNIQUE INDEX IF NOT EXISTS uq_reposicao_compra_suspensa_ativa
  ON public.reposicao_compra_suspensa (empresa, sku_codigo_omie) WHERE reativado_em IS NULL;
CREATE INDEX IF NOT EXISTS idx_reposicao_compra_suspensa_emp_lote ON public.reposicao_compra_suspensa (empresa, lote_id);
ALTER TABLE public.reposicao_compra_suspensa ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.reposicao_compra_suspensa FROM PUBLIC;
REVOKE ALL ON public.reposicao_compra_suspensa FROM anon;
REVOKE ALL ON public.reposicao_compra_suspensa FROM authenticated;
-- SELECT explícito: policy sem GRANT deixaria o motor INVOKER (botão "Recalcular" como staff) abortar em 42501 (Codex P1-8).
GRANT SELECT ON public.reposicao_compra_suspensa TO authenticated;
GRANT ALL ON public.reposicao_compra_suspensa TO service_role;
DROP POLICY IF EXISTS reposicao_compra_suspensa_sel ON public.reposicao_compra_suspensa;
CREATE POLICY reposicao_compra_suspensa_sel ON public.reposicao_compra_suspensa
  FOR SELECT TO authenticated
  USING ((SELECT private.cap_compras_ler((SELECT auth.uid()))));

-- Log da compra EVITADA por run (R$ de sugestão suprimida; NÃO é caixa economizado — a mesma necessidade reaparece a
-- cada run enquanto suspensa). Mesmo padrão de ACL do reposicao_teto_cobertura_log: SELECT e INSERT via cap_compras_ler
-- (quem completa a RPC já o tem; WITH CHECK true permitiria falsificar o audit).
CREATE TABLE IF NOT EXISTS public.reposicao_compra_suspensa_log (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  run_id uuid NOT NULL,
  criado_em timestamptz NOT NULL DEFAULT now(),
  empresa text NOT NULL,
  suspensa_id uuid NOT NULL,
  sku_codigo_omie text NOT NULL,
  ancora_sku text,
  grupo_id uuid,
  sku_descricao text,
  fornecedor_nome text,
  qtde_final numeric NOT NULL,
  preco_unitario numeric,
  valor_evitado numeric
);
COMMENT ON TABLE public.reposicao_compra_suspensa_log IS
  'Linha do ciclo normal que SERIA comprada (passou gate e teto) e foi segurada por reposicao_compra_suspensa. valor_evitado NULL = preço ausente. Soma entre runs mede R$·run de sugestão suprimida, não caixa.';
CREATE INDEX IF NOT EXISTS idx_compra_suspensa_log_run ON public.reposicao_compra_suspensa_log (run_id);
CREATE INDEX IF NOT EXISTS idx_compra_suspensa_log_emp_data ON public.reposicao_compra_suspensa_log (empresa, criado_em DESC);
ALTER TABLE public.reposicao_compra_suspensa_log ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.reposicao_compra_suspensa_log FROM PUBLIC;
REVOKE ALL ON public.reposicao_compra_suspensa_log FROM anon;
REVOKE ALL ON public.reposicao_compra_suspensa_log FROM authenticated;
GRANT SELECT, INSERT ON public.reposicao_compra_suspensa_log TO authenticated;
GRANT ALL ON public.reposicao_compra_suspensa_log TO service_role;
DROP POLICY IF EXISTS compra_suspensa_log_sel ON public.reposicao_compra_suspensa_log;
CREATE POLICY compra_suspensa_log_sel ON public.reposicao_compra_suspensa_log
  FOR SELECT TO authenticated
  USING ((SELECT private.cap_compras_ler((SELECT auth.uid()))));
DROP POLICY IF EXISTS compra_suspensa_log_ins ON public.reposicao_compra_suspensa_log;
CREATE POLICY compra_suspensa_log_ins ON public.reposicao_compra_suspensa_log
  FOR INSERT TO authenticated
  WITH CHECK ((SELECT private.cap_compras_ler((SELECT auth.uid()))));

-- O que o motor já exigia nas caudas anteriores e continua exigindo (20261010210000: rastro do desconto do vendido em
-- pedido aberto e a coluna de sales_orders que o INVOKER lê como staff). Idempotente; fica aqui porque a cauda é a
-- ÚNICA fonte das provas irmãs (sem isto, test-embalagem/gate/teto/em-transito quebram no INSERT do item).
ALTER TABLE public.pedido_compra_item ADD COLUMN IF NOT EXISTS estoque_comprometido numeric;
GRANT SELECT (omie_reconciliado_em) ON public.sales_orders TO authenticated;
ALTER TABLE public.reposicao_motor_run ADD COLUMN IF NOT EXISTS suspensas_compra_n integer NOT NULL DEFAULT 0;
COMMENT ON COLUMN public.reposicao_motor_run.suspensas_compra_n IS
  'Linhas do run seguradas por reposicao_compra_suspensa (= count em reposicao_compra_suspensa_log do run).';

-- PÓS, autocontida (vale na migration inteira e na fixture carregada pelas provas): o motor instalado é ESTE
-- (lê a suspensão e escreve o log), os atributos não mudaram, e o que ele lê/escreve existe com RLS.
DO $pos$
DECLARE
  v_oid oid := to_regprocedure('public.gerar_pedidos_sugeridos_ciclo(text, date)');
  v_src text;
BEGIN
  IF v_oid IS NULL THEN
    RAISE EXCEPTION 'POS-M1 FALHOU: gerar_pedidos_sugeridos_ciclo não existe — o motor e o Cockpit quebrariam';
  END IF;
  SELECT p.prosrc INTO v_src FROM pg_catalog.pg_proc p WHERE p.oid = v_oid;
  -- (o marker suspensas_compra_n NÃO entra aqui: a prova irmã do gate sabota o INSERT do marker e recarrega a fixture)
  IF position('compra_suspensa_id IS NULL' IN v_src) = 0
     OR position('reposicao_compra_suspensa_log' IN v_src) = 0 THEN
    RAISE EXCEPTION 'POS-CS1 FALHOU: o motor instalado não lê a suspensão de compra (corpo sem compra_suspensa_id / log)';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_proc p
                  WHERE p.oid = v_oid AND p.provolatile = 'v' AND NOT p.prosecdef
                    AND array_to_string(p.proconfig, ';') = 'search_path=public, pg_temp;statement_timeout=120s'
                    AND pg_catalog.pg_get_userbyid(p.proowner) = 'postgres') THEN
    RAISE EXCEPTION 'POS-M4 FALHOU: o motor mudou de atributo — esperado VOLATILE, INVOKER, config [search_path=public, pg_temp;statement_timeout=120s], dono postgres';
  END IF;
  IF NOT (SELECT c.relrowsecurity FROM pg_catalog.pg_class c WHERE c.oid = 'public.reposicao_compra_suspensa'::regclass)
     OR NOT (SELECT c.relrowsecurity FROM pg_catalog.pg_class c WHERE c.oid = 'public.reposicao_compra_suspensa_log'::regclass) THEN
    RAISE EXCEPTION 'POS-CS2 FALHOU: tabela da suspensão sem RLS';
  END IF;
  IF (SELECT count(*) FROM pg_catalog.pg_policy WHERE polrelid = 'public.reposicao_compra_suspensa'::regclass) IS DISTINCT FROM 1
     OR (SELECT count(*) FROM pg_catalog.pg_policy WHERE polrelid = 'public.reposicao_compra_suspensa_log'::regclass) IS DISTINCT FROM 2 THEN
    RAISE EXCEPTION 'POS-CS3 FALHOU: policies da suspensão divergem (esperado 1 SELECT na decisão; SELECT+INSERT no log)';
  END IF;
  IF has_table_privilege('authenticated', 'public.reposicao_compra_suspensa', 'INSERT')
     OR has_table_privilege('authenticated', 'public.reposicao_compra_suspensa', 'UPDATE')
     OR has_table_privilege('anon', 'public.reposicao_compra_suspensa', 'SELECT')
     OR NOT has_table_privilege('authenticated', 'public.reposicao_compra_suspensa', 'SELECT') THEN
    RAISE EXCEPTION 'POS-CS4 FALHOU: ACL da decisão (authenticated só SELECT; anon nada)';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_attribute a
                  WHERE a.attrelid = 'public.reposicao_motor_run'::regclass AND a.attname = 'suspensas_compra_n' AND NOT a.attisdropped) THEN
    RAISE EXCEPTION 'POS-CS5 FALHOU: reposicao_motor_run.suspensas_compra_n ausente';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_index i JOIN pg_catalog.pg_class c ON c.oid = i.indexrelid
                  WHERE c.relname = 'uq_reposicao_compra_suspensa_ativa' AND i.indisunique AND i.indpred IS NOT NULL) THEN
    RAISE EXCEPTION 'POS-CS6 FALHOU: índice único parcial da suspensão ativa ausente';
  END IF;
  -- [RELÓGIO ÚNICO] o corte do em_transito é o do retrato, no CÓDIGO (comentário limpo antes: o predicado certo só
  -- num comentário com o velho no código não passa — falsificado em db/test-acaminho-relogio-unico.sh).
  IF position($c$pcs2.data_ciclo >= (LEAST(p_data_ciclo, ((sea_c.ultima_sincronizacao - INTERVAL '1 hour') AT TIME ZONE 'America/Sao_Paulo')::date) - 7)$c$
              IN regexp_replace(v_src, '--[^\n]*', '', 'g')) = 0
     OR position($c$pcs2.data_ciclo >= (p_data_ciclo - INTERVAL '7 days')$c$ IN regexp_replace(v_src, '--[^\n]*', '', 'g')) > 0 THEN
    RAISE EXCEPTION 'POS-RU1 FALHOU: o em_transito do motor não corta pelo relógio do retrato (sea_c.ultima_sincronizacao) — dois relógios = compra dupla quando o sync falha';
  END IF;
  RAISE NOTICE 'COMPRA-SUSPENSA-MOTOR-OK';
END
$pos$;

-- ── [POLÍTICA WP] (giro de corante, Fase 2, §8.6) rastro da decisão no item — repetido aqui porque a cauda é a ÚNICA
-- fonte das provas irmãs (fixture db/embalagem-motor-rpc.sql): sem isto o INSERT do item quebra nelas. Anuláveis.
ALTER TABLE public.pedido_compra_item ADD COLUMN IF NOT EXISTS politica_wp_id bigint;
ALTER TABLE public.pedido_compra_item ADD COLUMN IF NOT EXISTS estoque_fonte text;
ALTER TABLE public.pedido_compra_item ADD COLUMN IF NOT EXISTS estimativa_estado text;
ALTER TABLE public.pedido_compra_item ADD COLUMN IF NOT EXISTS estoque_wp_total_l numeric;
-- ACL do motor re-emitido nomeando as roles que o chamam (a edge diária como service_role; o botão como authenticated).
GRANT EXECUTE ON FUNCTION public.gerar_pedidos_sugeridos_ciclo(text, date) TO authenticated, service_role;
COMMENT ON COLUMN public.pedido_compra_item.politica_wp_id IS
  'Versão de tint_politica_wp que decidiu a linha (giro de corante Fase 2). NULL = linha sem decisão WP. O tick de auto-aprovação recusa o pedido inteiro com qualquer item não nulo aqui.';

-- PÓS da política WP no motor, autocontida (vale na migration e na fixture): a decisão é lida num passo separado, sob
-- o desligador, e o rastro chega ao INSERT do item.
DO $pos_wp$
DECLARE
  v_src text := (SELECT p.prosrc FROM pg_catalog.pg_proc p
                  WHERE p.oid = to_regprocedure('public.gerar_pedidos_sugeridos_ciclo(text, date)'));
  v_cod text;
BEGIN
  v_cod := regexp_replace(COALESCE(v_src, ''), '--[^\n]*', '', 'g');
  IF position('IF v_wp_ativo THEN' IN v_cod) = 0
     OR position('tint_politica_wp_decisao_em(p_empresa, now())' IN v_cod) < position('IF v_wp_ativo THEN' IN v_cod)
     OR position($c$'reposicao_politica_wp_' || lower(p_empresa) || '_ativo'$c$ IN v_cod) = 0 THEN
    RAISE EXCEPTION 'POS-WP1 FALHOU: o motor não lê a decisão WP sob o desligador global (passo separado)';
  END IF;
  IF position('jsonb_to_recordset(v_wp)' IN v_cod) = 0
     OR position('COALESCE(dw.pp_ef, sp.ponto_pedido)' IN v_cod) = 0
     OR position('sn.politica_wp_id, sn.estoque_fonte, sn.estimativa_estado, sn.estoque_wp_total_l' IN v_cod) = 0 THEN
    RAISE EXCEPTION 'POS-WP2 FALHOU: decisao_wp não atravessa o motor até o INSERT do item';
  END IF;
  IF (SELECT count(*) FROM pg_catalog.pg_attribute a
       WHERE a.attrelid = 'public.pedido_compra_item'::regclass AND NOT a.attisdropped
         AND a.attname IN ('politica_wp_id', 'estoque_fonte', 'estimativa_estado', 'estoque_wp_total_l')) IS DISTINCT FROM 4 THEN
    RAISE EXCEPTION 'POS-WP3 FALHOU: colunas de rastro WP ausentes em pedido_compra_item';
  END IF;
  RAISE NOTICE 'POLITICA-WP-MOTOR-OK';
END
$pos_wp$;

-- ── [RETRATO FORA DO SYNC] (2026-12-21) o log do gate aceita os 2 motivos novos. Idempotente (DROP IF EXISTS + ADD).
ALTER TABLE public.reposicao_estoque_nao_confirmado_log
  DROP CONSTRAINT IF EXISTS reposicao_estoque_nao_confirmado_log_motivo_check;
ALTER TABLE public.reposicao_estoque_nao_confirmado_log
  ADD CONSTRAINT reposicao_estoque_nao_confirmado_log_motivo_check
  CHECK (motivo = ANY (ARRAY['linha_seed_only', 'grupo_membro_seed_only',
                             'linha_retrato_fora_do_sync', 'grupo_membro_retrato_fora_do_sync',
                             'pedido_em_envio_portal']));

-- PÓS do retrato fora do sync, autocontida: a referência é lida do retrato e o gate chega ao suprimido, no CÓDIGO.
DO $pos_rf$
DECLARE
  v_cod text := regexp_replace(COALESCE((SELECT p.prosrc FROM pg_catalog.pg_proc p
                  WHERE p.oid = to_regprocedure('public.gerar_pedidos_sugeridos_ciclo(text, date)')), ''), '--[^\n]*', '', 'g');
BEGIN
  IF position($c$WHERE empresa = p_empresa AND fonte_sync LIKE 'ListarPosEstoque%'$c$ IN v_cod) = 0
     OR position($c$COALESCE(sea.ultima_sincronizacao < v_retrato_ref - INTERVAL '24 hours', false) AS linha_retrato_fora_do_sync$c$ IN v_cod) = 0
     OR position('b.linha_nao_confirmada OR b.linha_retrato_fora_do_sync)) AS suprimido' IN v_cod) = 0
     OR position('COALESCE(b.grupo_nao_confirmado OR b.grupo_retrato_fora_do_sync,' IN v_cod) = 0
     OR position($c$bool_or(COALESCE(sea.ultima_sincronizacao < v_retrato_ref - INTERVAL '24 hours', false)$c$ IN v_cod) = 0 THEN
    RAISE EXCEPTION 'POS-RF1 FALHOU: o motor não suprime a linha com retrato fora do sync (número de outra época vira estoque confirmado)';
  END IF;
  -- COALESCE: constraint AUSENTE dá NULL no LIKE e o IF não dispararia (revisão independente, P3).
  IF NOT COALESCE((SELECT pg_catalog.pg_get_constraintdef(c.oid) LIKE '%''linha_retrato_fora_do_sync''%'
                          AND pg_catalog.pg_get_constraintdef(c.oid) LIKE '%''grupo_membro_retrato_fora_do_sync''%'
                     FROM pg_catalog.pg_constraint c
                    WHERE c.conname = 'reposicao_estoque_nao_confirmado_log_motivo_check'
                      AND c.conrelid = 'public.reposicao_estoque_nao_confirmado_log'::regclass), false) THEN
    RAISE EXCEPTION 'POS-RF2 FALHOU: o log do gate recusaria o motivo novo (o INSERT do motor abortaria o recálculo)';
  END IF;
  RAISE NOTICE 'RETRATO-FORA-DO-SYNC-MOTOR-OK';
END
$pos_rf$;

-- PÓS (2026-12-22), autocontida: retrato velho ALTO chega ao log, e membro inativo que soma número velho suprime o grupo.
DO $pos_rva$
DECLARE
  v_cod text := regexp_replace(COALESCE((SELECT p.prosrc FROM pg_catalog.pg_proc p
                  WHERE p.oid = to_regprocedure('public.gerar_pedidos_sugeridos_ciclo(text, date)')), ''), '--[^\n]*', '', 'g');
BEGIN
  IF position($c$OR COALESCE(CASE WHEN dw.estoque_fonte = 'estimado' THEN false ELSE ge.grupo_retrato_fora_do_sync END,$c$ IN v_cod) = 0
     OR position('sn.suprimido AND (sn.qtde_sugerida > 0 OR sn.retrato_fora_do_sync)' IN v_cod) = 0 THEN
    RAISE EXCEPTION 'POS-RVA1 FALHOU: retrato velho acima do ponto de pedido some sem log (subcompra silenciosa)';
  END IF;
  IF position('OR bool_or(COALESCE(ssg.ativo_no_omie, true) = false' IN v_cod) = 0
     OR position('AND sn.estoque_efetivo <= sn.ponto_pedido' IN v_cod) = 0 THEN
    RAISE EXCEPTION 'POS-RVA2 FALHOU: membro inativo com número velho soma calado no grupo, ou linha acima do ponto pode virar pedido';
  END IF;
  RAISE NOTICE 'RETRATO-VELHO-ALTO-MOTOR-OK';
END
$pos_rva$;

-- PÓS (2026-12-23), autocontida: sem data = desconhecido, relógio adiantado não vira referência, seed alto chega ao log.
DO $pos_mc$
DECLARE
  v_cod text := regexp_replace(COALESCE((SELECT p.prosrc FROM pg_catalog.pg_proc p
                  WHERE p.oid = to_regprocedure('public.gerar_pedidos_sugeridos_ciclo(text, date)')), ''), '--[^\n]*', '', 'g');
BEGIN
  IF (length(v_cod) - length(replace(v_cod, $c$COALESCE(CASE WHEN ultima_sincronizacao <= v_retrato_teto THEN ultima_sincronizacao END, '-infinity'::timestamptz) AS ultima_sincronizacao$c$, '')))
       / length($c$COALESCE(CASE WHEN ultima_sincronizacao <= v_retrato_teto THEN ultima_sincronizacao END, '-infinity'::timestamptz) AS ultima_sincronizacao$c$) IS DISTINCT FROM 2
     OR position($c$COALESCE(CASE WHEN inv.synced_at <= v_retrato_teto THEN inv.synced_at END, '-infinity'::timestamptz) < v_retrato_ref$c$ IN v_cod) = 0 THEN
    RAISE EXCEPTION 'POS-MC1 FALHOU: estoque ou posição sem data volta a passar por confirmado';
  END IF;
  IF position($c$AND 2 * count(*) FILTER (WHERE ultima_sincronizacao > now())$c$ IN v_cod) = 0
     OR position($c$<= count(*) FILTER (WHERE ultima_sincronizacao > now() - INTERVAL '24 hours')$c$ IN v_cod) = 0
     OR position($c$THEN now() ELSE max(ultima_sincronizacao) END$c$ IN v_cod) = 0
     OR position($c$v_retrato_teto := GREATEST(v_retrato_ref, now()) + INTERVAL '1 hour'$c$ IN v_cod) = 0 THEN
    RAISE EXCEPTION 'POS-MC2 FALHOU: relógio adiantado volta a suprimir todas as compras ou a comprar com retrato velho';
  END IF;
  IF position($c$sea.fonte_sync = 'cold_start_seed' AND isl.sku IS NULL, false))$c$ IN v_cod) = 0
     OR position('COALESCE(b.grupo_retrato_fora_do_sync OR b.grupo_nao_confirmado,' IN v_cod) = 0 THEN
    RAISE EXCEPTION 'POS-MC3 FALHOU: seed acima do ponto de pedido some sem log';
  END IF;
  RAISE NOTICE 'MOTOR-CASOS-MENORES-OK';
END
$pos_mc$;

-- ── [CÓDIGO ANTIGO] (2026-12-24) rastro no item: quanto do efetivo veio do código substituído. NULL = nada entrou.
ALTER TABLE public.pedido_compra_item ADD COLUMN IF NOT EXISTS estoque_codigo_antigo numeric;
COMMENT ON COLUMN public.pedido_compra_item.estoque_codigo_antigo IS
  'Saldo do(s) código(s) substituído(s) (sku_substituicao aplicada, consolidar_demanda) que o motor somou ao estoque efetivo da linha, já sem o vendido em aberto deles. NULL = nada entrou na conta.';

-- PÓS, autocontida: o saldo do antigo entra nos DOIS lugares (quantidade e gatilho), só da posição fresca, e o rastro existe.
DO $pos_ca$
DECLARE
  v_cod text := regexp_replace(COALESCE((SELECT p.prosrc FROM pg_catalog.pg_proc p
                  WHERE p.oid = to_regprocedure('public.gerar_pedidos_sugeridos_ciclo(text, date)')), ''), '--[^\n]*', '', 'g');
  v_soma text := $c$- COALESCE(cp.qtde, 0) + COALESCE(ra.qtde, 0))$c$;
BEGIN
  IF (length(v_cod) - length(replace(v_cod, v_soma, ''))) / length(v_soma) IS DISTINCT FROM 2 THEN
    RAISE EXCEPTION 'POS-CA1 FALHOU: o saldo do código antigo não entra na quantidade E no gatilho';
  END IF;
  IF position($c$AND inv.synced_at >= v_retrato_ref - INTERVAL '24 hours' AND inv.synced_at <= v_retrato_teto$c$ IN v_cod) = 0
     OR position('HAVING count(DISTINCT btrim(sku_codigo_novo)) = 1' IN v_cod) = 0
     OR position('WHERE eqa.sku = ss.antigo' IN v_cod) = 0
     OR position('vh.data_emissao >= p_data_ciclo - 90' IN v_cod) = 0 OR position('ssa.ativo_no_omie = false' IN v_cod) = 0
     OR position('opa.ativo = false' IN v_cod) = 0 THEN
    RAISE EXCEPTION 'POS-CA2 FALHOU: o saldo do código antigo entra sem as travas (posição velha, dois novos, grupo, inativo ou parado) = subcompra';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_attribute a
                  WHERE a.attrelid = 'public.pedido_compra_item'::regclass AND a.attname = 'estoque_codigo_antigo' AND NOT a.attisdropped)
     OR position('sn.estoque_comprometido, sn.estoque_codigo_antigo' IN v_cod) = 0 THEN
    RAISE EXCEPTION 'POS-CA3 FALHOU: o rastro do código antigo não chega ao item';
  END IF;
  RAISE NOTICE 'MOTOR-CODIGO-ANTIGO-OK';
END
$pos_ca$;

-- PÓS (2026-12-25), autocontida: a nota sem PC entra na quantidade, no gatilho e no "a caminho" do item, com as travas.
DO $pos_nc$
DECLARE
  v_cod text := regexp_replace(COALESCE((SELECT p.prosrc FROM pg_catalog.pg_proc p
                  WHERE p.oid = to_regprocedure('public.gerar_pedidos_sugeridos_ciclo(text, date)')), ''), '--[^\n]*', '', 'g');
  v_soma text := $c$COALESCE(et.qtde, 0) + COALESCE(na.qtde, 0)$c$;
BEGIN
  IF (length(v_cod) - length(replace(v_cod, v_soma, ''))) / length(v_soma) IS DISTINCT FROM 3 THEN
    RAISE EXCEPTION 'POS-NC1 FALHOU: a nota a caminho não entra na quantidade, no gatilho E no a caminho do item = compra dupla';
  END IF;
  IF position('AND po.numero_pedido IS NULL' IN v_cod) = 0
     OR position('AND (pc.numero_pedido IS NOT NULL OR pc.t4_data_recebimento <= sen.ultima_sincronizacao)' IN v_cod) = 0
     OR position($c$SUM(n.q) - COALESCE(MAX(n.pendente), 0) - COALESCE(MAX(etn.qtde), 0)$c$ IN v_cod) = 0
     OR position('po.t2_data_faturamento >= p_data_ciclo - 30' IN v_cod) = 0
     OR position('(po.t4_data_recebimento IS NULL OR po.t4_data_recebimento > sen.ultima_sincronizacao)' IN v_cod) = 0
     OR position($c$po.status::text IS DISTINCT FROM 'CANCELADO'$c$ IN v_cod) = 0
     OR position('ea.grupo_id IS NULL AND na.qtde > 0' IN v_cod) = 0 THEN
    RAISE EXCEPTION 'POS-NC2 FALHOU: a nota a caminho entra sem as travas (com pedido, recebida, velha, cancelada ou grupo) = subcompra';
  END IF;
  RAISE NOTICE 'MOTOR-NOTA-A-CAMINHO-OK';
END
$pos_nc$;

-- PÓS (2026-12-26), autocontida: o pedido em falha que está em envio no portal conta como a caminho.
DO $pos_ev$
DECLARE
  v_cod text := regexp_replace(COALESCE((SELECT p.prosrc FROM pg_catalog.pg_proc p
                  WHERE p.oid = to_regprocedure('public.gerar_pedidos_sugeridos_ciclo(text, date)')), ''), '--[^\n]*', '', 'g');
BEGIN
  IF position($c$OR (pcs2.status = 'falha_envio' AND pcs2.status_envio_portal = 'enviando_portal' AND pcs2.omie_pedido_compra_numero IS NULL)$c$ IN v_cod) = 0 THEN
    RAISE EXCEPTION 'POS-EV1 FALHOU: o pedido em envio no portal não conta como a caminho = compra dupla';
  END IF;
  RAISE NOTICE 'MOTOR-EM-ENVIO-OK';
END
$pos_ev$;

-- ── [EM ENVIO, BLOQUEIO] o que o motor e a oportunidade leem. Na cauda porque as provas irmãs carregam daqui para baixo.
CREATE OR REPLACE FUNCTION public.reposicao_skus_em_envio(p_empresa text)
 RETURNS TABLE(sku text)
 LANGUAGE sql
 STABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
  -- UNION (não ALL): cada SKU entra uma vez, então cadeia e ciclo de substituição terminam.
  WITH RECURSIVE alcance(sku) AS (
    SELECT i.sku_codigo_omie::text
      FROM public.pedido_compra_sugerido p
      JOIN public.pedido_compra_item i ON i.pedido_id = p.id
     WHERE p.empresa = p_empresa
       -- os dois últimos: a fábrica pode ter recebido e ninguém confirmou (regra do Lucas, 2026-12-27). Segura até
       -- conciliar (vira sucesso_portal com protocolo e conta como a caminho). cancelar_pedido_sugerido recusa este estado.
       AND p.status_envio_portal IN ('enviando_portal', 'indeterminado_requer_conciliacao', 'aceito_portal_sem_protocolo')
       AND p.status NOT IN ('cancelado', 'expirado_sem_aprovacao')
       -- com nº no Omie o portal já respondeu e o pedido está no pendente do Omie
       AND NULLIF(btrim(p.omie_pedido_compra_numero), '') IS NULL
    UNION
    SELECT v.para
      FROM alcance a
      JOIN (
        -- o código antigo e o que o substituiu atendem a mesma demanda, nos dois sentidos
        SELECT btrim(s.sku_codigo_antigo) AS de, btrim(s.sku_codigo_novo) AS para
          FROM public.sku_substituicao s
         WHERE s.empresa = p_empresa AND s.status = 'aplicada' AND s.acao_parametros = 'consolidar_demanda'
        UNION ALL
        SELECT btrim(s.sku_codigo_novo), btrim(s.sku_codigo_antigo)
          FROM public.sku_substituicao s
         WHERE s.empresa = p_empresa AND s.status = 'aplicada' AND s.acao_parametros = 'consolidar_demanda'
        UNION ALL
        -- embalagens do mesmo grupo (inclui a política WP)
        SELECT meu.sku_codigo_omie::text, par.sku_codigo_omie::text
          FROM public.sku_embalagem_equivalencia meu
          JOIN public.sku_embalagem_equivalencia par ON par.empresa = meu.empresa AND par.grupo_id = meu.grupo_id AND par.ativo
         WHERE meu.empresa = lower(p_empresa) AND meu.ativo
      ) v ON v.de = a.sku
  )
  SELECT alcance.sku FROM alcance WHERE alcance.sku IS NOT NULL
$function$;
REVOKE ALL ON FUNCTION public.reposicao_skus_em_envio(text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.reposicao_skus_em_envio(text) TO authenticated, service_role;
COMMENT ON FUNCTION public.reposicao_skus_em_envio(text) IS
  'SKUs que não podem ser comprados agora: os do pedido que está sendo digitado no portal ou cujo resultado lá é incerto (até conciliar), os códigos que os substituem (ou substituíram) e as embalagens do mesmo grupo. Lida pelos dois geradores depois da trava.';

-- PÓS do bloqueio no motor, autocontida: lê os SKUs em envio e o resultado chega ao suprimido, no CÓDIGO.
DO $pos_bq$
DECLARE
  v_cod text := regexp_replace(COALESCE((SELECT p.prosrc FROM pg_catalog.pg_proc p
                  WHERE p.oid = to_regprocedure('public.gerar_pedidos_sugeridos_ciclo(text, date)')), ''), '--[^\n]*', '', 'g');
BEGIN
  IF position('v_em_envio := ARRAY(SELECT e.sku FROM public.reposicao_skus_em_envio(p_empresa) e);' IN v_cod) = 0
     OR position('(e.em_envio OR COALESCE(b.grupo_nao_confirmado' IN v_cod) = 0
     OR to_regprocedure('public.reposicao_skus_em_envio(text)') IS NULL THEN
    RAISE EXCEPTION 'POS-BQ1 FALHOU: o motor não bloqueia o item em envio no portal';
  END IF;
  IF has_function_privilege('anon', 'public.reposicao_skus_em_envio(text)', 'EXECUTE')
     OR NOT has_function_privilege('authenticated', 'public.reposicao_skus_em_envio(text)', 'EXECUTE') THEN
    RAISE EXCEPTION 'POS-BQ2 FALHOU: acesso errado em reposicao_skus_em_envio';
  END IF;
  IF position($c$IN ('enviando_portal', 'indeterminado_requer_conciliacao', 'aceito_portal_sem_protocolo')$c$ IN
              (SELECT p.prosrc FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure('public.reposicao_skus_em_envio(text)'))) = 0 THEN
    RAISE EXCEPTION 'POS-BQ3 FALHOU: pedido com resultado incerto no portal não segura compra nova';
  END IF;
  RAISE NOTICE 'BLOQUEIO-EM-ENVIO-OK';
END
$pos_bq$;

-- ── [PORTAL FECHADO] a janela, lida pelos dois geradores. Na cauda porque as provas irmãs carregam daqui para baixo.
-- Espelha portalSayerlackFechado (supabase/functions/disparar-pedidos-aprovados/janela-portal.ts); a prova compara hora a hora.
CREATE OR REPLACE FUNCTION public.reposicao_portal_fechado_para(p_empresa text, p_fornecedor_nome text, p_momento timestamptz)
 RETURNS boolean
 LANGUAGE sql
 STABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
  -- dow: 0 domingo · 1 segunda · 6 sábado. NULL em qualquer entrada = não bloqueia, como na edge.
  SELECT COALESCE(p_empresa = 'OBEN' AND p_fornecedor_nome ILIKE '%SAYERLACK%'
                  AND CASE extract(dow FROM sp.t) WHEN 0 THEN true
                                                  WHEN 6 THEN extract(hour FROM sp.t) >= 12
                                                  WHEN 1 THEN extract(hour FROM sp.t) < 6
                                                  ELSE false END, false)
    FROM (SELECT p_momento AT TIME ZONE 'America/Sao_Paulo' AS t) sp
$function$;
REVOKE ALL ON FUNCTION public.reposicao_portal_fechado_para(text, text, timestamptz) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.reposicao_portal_fechado_para(text, text, timestamptz) TO authenticated, service_role;
COMMENT ON FUNCTION public.reposicao_portal_fechado_para(text, text, timestamptz) IS
  'true = o portal deste fornecedor está fora do ar no momento dado (Sayerlack: sábado 12:00 a segunda 06:00, SP), então os geradores não sugerem compra dele.';

-- PÓS, autocontida: o motor consulta a janela no filtro único de cabeçalho e item, e a janela responde certo.
DO $pos_pf$
DECLARE
  v_cod text := regexp_replace(COALESCE((SELECT p.prosrc FROM pg_catalog.pg_proc p
                  WHERE p.oid = to_regprocedure('public.gerar_pedidos_sugeridos_ciclo(text, date)')), ''), '--[^\n]*', '', 'g');
  v_filtro text := 'AND NOT public.reposicao_portal_fechado_para(sn.empresa, sn.fornecedor_nome, now())';
BEGIN
  IF (length(v_cod) - length(replace(v_cod, v_filtro, ''))) / length(v_filtro) IS DISTINCT FROM 2 THEN
    RAISE EXCEPTION 'POS-PF1 FALHOU: o motor sugere Sayerlack com o portal fechado, ou a conta como evitada pela suspensão';
  END IF;
  IF has_function_privilege('anon', 'public.reposicao_portal_fechado_para(text, text, timestamptz)', 'EXECUTE')
     OR NOT has_function_privilege('authenticated', 'public.reposicao_portal_fechado_para(text, text, timestamptz)', 'EXECUTE')
     OR NOT has_function_privilege('service_role', 'public.reposicao_portal_fechado_para(text, text, timestamptz)', 'EXECUTE') THEN
    RAISE EXCEPTION 'POS-PF2 FALHOU: acesso errado em reposicao_portal_fechado_para';
  END IF;
  IF (SELECT string_agg(public.reposicao_portal_fechado_para(e.emp, e.forn, e.t::timestamptz)::text, ' ' ORDER BY e.n)
        FROM (VALUES (1, 'OBEN', 'RENNER SAYERLACK S/A', '2026-12-26 11:59:59-03'), (2, 'OBEN', 'RENNER SAYERLACK S/A', '2026-12-26 12:00:00-03'),
                     (3, 'OBEN', 'RENNER SAYERLACK S/A', '2026-12-28 05:59:59-03'), (4, 'OBEN', 'RENNER SAYERLACK S/A', '2026-12-28 06:00:00-03'),
                     (5, 'OBEN', 'MIRKA BRASIL LTDA', '2026-12-27 12:00:00-03')) AS e(n, emp, forn, t))
     IS DISTINCT FROM 'false true true false false' THEN
    RAISE EXCEPTION 'POS-PF3 FALHOU: a janela do portal responde errado (libera fechado ou trava aberto)';
  END IF;
  RAISE NOTICE 'PORTAL-FECHADO-MOTOR-OK';
END
$pos_pf$;
