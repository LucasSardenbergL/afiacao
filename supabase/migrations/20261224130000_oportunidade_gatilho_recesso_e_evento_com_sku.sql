-- Ciclo de oportunidade: o gatilho respeita o recesso da empresa, usa o fornecedor do SKU e só roda por evento que compra algo.
-- Achados da revisão do PR 4795 (2026-12-24), reproduzidos em PG17. Os três ficam em ciclo_oportunidade_eventos.
--
-- 1) Recesso. O gatilho antecipava o ciclo só pelo calendário do FORNECEDOR. Com a Oben fechada de 18/12 a 01/01 e a Sayerlack
--    aberta em parte desses dias, campanha com prazo em 31/12 gerava pedido só em 30 e 31/12: ninguém para aprovar, e o pedido
--    expira na manhã seguinte. Agora conta o dia útil COMUM (oportunidade_proximo_dia_util), e o ciclo já roda em 17/12.
--    A mesma conta vale para [MESMO PRAZO] em gerar_pedidos_oportunidade_ciclo: pelo dia do fornecedor, o que o comprador
--    cortou em 17/12 voltaria a ser oferecido no dia 18, com a empresa fechada.
-- 2) Evento sem compra. Aumento sem SKU mapeado disparava o ciclo inteiro e comprava as promoções dias antes do prazo. O evento
--    agora sai da MESMA view que o gerador lê: conta quando há ao menos um SKU com economia. SKU preso por trava de compra
--    ainda conta, de propósito: é o alerta do ciclo que avisa quem ficou fora.
-- 3) Fornecedor. O nome no aumento é digitado; um nome diferente não casava com o calendário e perdia o último dia útil. Vale
--    o fornecedor do SKU, que é o do pedido; o do evento só cobre SKU sem fornecedor.
--
-- Calendário sem resposta continua valendo só no próprio prazo. O resto do gerador é o vivo da prod.
-- Prova: db/test-oportunidade-gatilho-recesso.sh. Aplicação: bun run db:aplicar (sem BEGIN/COMMIT: a transação é do executor).

-- Trava ANTES de ler, para nenhuma outra sessão trocar os objetos entre a PRÉ e o replace.
DO $trava$
BEGIN
  IF to_regprocedure('public.gerar_pedidos_oportunidade_ciclo(text, date, text[])') IS NOT NULL THEN
    ALTER FUNCTION public.gerar_pedidos_oportunidade_ciclo(text, date, text[]) VOLATILE;
  END IF;
  IF to_regprocedure('public.ciclo_oportunidade_eventos(text, date)') IS NOT NULL THEN
    ALTER FUNCTION public.ciclo_oportunidade_eventos(text, date) STABLE;
  END IF;
END
$trava$;

DO $pre$
DECLARE
  v_fn text; v_ev text; v_vw text;
BEGIN
  SELECT md5(p.prosrc) INTO v_fn FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure('public.gerar_pedidos_oportunidade_ciclo(text, date, text[])');
  SELECT md5(p.prosrc) INTO v_ev FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure('public.ciclo_oportunidade_eventos(text, date)');
  SELECT md5(pg_catalog.pg_get_viewdef(c.oid, true)) INTO v_vw FROM pg_catalog.pg_class c WHERE c.oid = to_regclass('public.v_oportunidade_economica_hoje');
  IF v_fn IS NULL OR v_fn NOT IN ('c0661f6d84e6a51a543d6ea151041e0f', 'a05891feb1b53c61c9306008c6c1aec0')
     OR v_ev IS NULL OR v_ev NOT IN ('3682e32e2e36c3f424d57b5ac8105858', '1e3c3e927fdd37b7c61e9e8de39e889b')
     OR v_vw IS DISTINCT FROM 'c9b9a15aae63cfcc62a70adf410626a0' THEN
    RAISE EXCEPTION 'PRE FALHOU: objeto vivo não é a predecessora revisada nem este (função %, eventos %, view %) — reconcilie antes de aplicar',
      coalesce(v_fn, 'ausente'), coalesce(v_ev, 'ausente'), coalesce(v_vw, 'ausente');
  END IF;
  IF to_regprocedure('public.calendario_somar_dias_uteis_fornecedor(text, text, date, integer)') IS NULL
     OR to_regprocedure('public.calendario_proximo_dia_recebimento(text, date)') IS NULL THEN
    RAISE EXCEPTION 'PRE FALHOU: faltam as funções do calendário de operação';
  END IF;
  CREATE TEMP TABLE oport_recesso_acl_antes ON COMMIT DROP AS
    SELECT p.oid, p.proacl::text AS acl FROM pg_catalog.pg_proc p
     WHERE p.oid IN (to_regprocedure('public.gerar_pedidos_oportunidade_ciclo(text, date, text[])'), to_regprocedure('public.ciclo_oportunidade_eventos(text, date)'));
END
$pre$;

-- O primeiro dia depois de p_de em que a empresa E o fornecedor trabalham (NULL = calendário sem resposta). Cada lado segue a
-- sua regra: dias úteis do fornecedor e dias abertos da empresa, incluindo meia equipe.
CREATE OR REPLACE FUNCTION public.oportunidade_proximo_dia_util(p_empresa text, p_fornecedor text, p_de date)
 RETURNS date
 LANGUAGE plpgsql
 STABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_d      date := public.calendario_somar_dias_uteis_fornecedor(p_empresa, p_fornecedor, p_de, 1);
  v_aberto date;
BEGIN
  WHILE v_d IS NOT NULL LOOP
    v_aberto := public.calendario_proximo_dia_recebimento(p_empresa, v_d);   -- o 1º dia em que a empresa abre, de v_d em diante
    IF v_aberto IS NULL OR v_aberto = v_d THEN
      RETURN v_aberto;
    END IF;
    v_d := public.calendario_somar_dias_uteis_fornecedor(p_empresa, p_fornecedor, v_aberto - 1, 1);
  END LOOP;
  RETURN NULL;
END;
$function$;
REVOKE ALL ON FUNCTION public.oportunidade_proximo_dia_util(text, text, date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.oportunidade_proximo_dia_util(text, text, date) TO authenticated, service_role;

-- Quantos eventos pedem o ciclo no dia: campanha que permite oportunidade e aumento, cada um com ao menos um SKU em que a view
-- vê economia, do último dia útil comum até o prazo (corte ou data fim; véspera da vigência do item, no aumento).
CREATE OR REPLACE FUNCTION public.ciclo_oportunidade_eventos(p_empresa text DEFAULT 'OBEN'::text, p_data_ciclo date DEFAULT ((now() AT TIME ZONE 'America/Sao_Paulo'::text))::date)
 RETURNS TABLE(campanhas integer, aumentos integer)
 LANGUAGE sql
 STABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
  WITH ofertas AS MATERIALIZED (
    SELECT v.campanha_id, v.promo_data_corte_pedido, v.aumentos_json, NULLIF(btrim(v.fornecedor_nome), '') AS fornecedor_nome
      FROM v_oportunidade_economica_hoje v
     WHERE v.empresa = p_empresa AND v.economia_bruta_estimada > 0
       -- sem campanha nem aumento ativo a view é vazia: não a calcula (segundos, a cada abertura da tela)
       AND (EXISTS (SELECT 1 FROM promocao_campanha c WHERE c.empresa = p_empresa AND c.estado = 'ativa')
            OR EXISTS (SELECT 1 FROM fornecedor_aumento_anunciado a WHERE lower(a.empresa) = lower(p_empresa) AND a.estado IN ('ativo', 'vigente')))
  ), eventos AS MATERIALIZED (
    SELECT 'campanha' AS tipo, pc.id, COALESCE(o.fornecedor_nome, pc.fornecedor_nome) AS fornecedor_nome, o.promo_data_corte_pedido AS prazo
      FROM ofertas o
      JOIN promocao_campanha pc ON pc.id = o.campanha_id AND pc.permite_pedido_oportunidade = true
    UNION
    -- aumentos_json é uma lista de listas: um grupo por aumento e vigência, um elemento por categoria
    SELECT 'aumento', fa.id, COALESCE(o.fornecedor_nome, fa.fornecedor_nome), (a.item ->> 'vigencia')::date - 1
      FROM ofertas o
     CROSS JOIN LATERAL jsonb_array_elements(o.aumentos_json) AS g(grupo)
     CROSS JOIN LATERAL jsonb_array_elements(g.grupo) AS a(item)
      JOIN fornecedor_aumento_anunciado fa ON fa.id = (a.item ->> 'aumento_id')::bigint
     WHERE (a.item ->> 'perc')::numeric > 0
  ), proximo AS MATERIALIZED (
    SELECT f.fornecedor_nome, public.oportunidade_proximo_dia_util(p_empresa, f.fornecedor_nome, p_data_ciclo) AS dia
      FROM (SELECT DISTINCT e.fornecedor_nome FROM eventos e WHERE e.prazo > p_data_ciclo) f
  ), do_dia AS (
    SELECT DISTINCT e.tipo, e.id
      FROM eventos e
      LEFT JOIN proximo p ON p.fornecedor_nome = e.fornecedor_nome
     WHERE e.prazo = p_data_ciclo OR (e.prazo > p_data_ciclo AND p.dia > e.prazo)
  )
  SELECT (count(*) FILTER (WHERE tipo = 'campanha'))::int, (count(*) FILTER (WHERE tipo = 'aumento'))::int FROM do_dia
$function$;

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

DO $post$
DECLARE
  v_fn oid := to_regprocedure('public.gerar_pedidos_oportunidade_ciclo(text, date, text[])');
  v_ev oid := to_regprocedure('public.ciclo_oportunidade_eventos(text, date)');
  v_du oid := to_regprocedure('public.oportunidade_proximo_dia_util(text, text, date)');
BEGIN
  IF (SELECT md5(p.prosrc) FROM pg_catalog.pg_proc p WHERE p.oid = v_fn) IS DISTINCT FROM 'a05891feb1b53c61c9306008c6c1aec0'
     OR (SELECT md5(p.prosrc) FROM pg_catalog.pg_proc p WHERE p.oid = v_ev) IS DISTINCT FROM '1e3c3e927fdd37b7c61e9e8de39e889b'
     OR (SELECT md5(p.prosrc) FROM pg_catalog.pg_proc p WHERE p.oid = v_du) IS DISTINCT FROM '5e39b6ec665d2c2d7cbfcb9668dd5f3f' THEN
    RAISE EXCEPTION 'POS1 FALHOU: as funções instaladas não são as desta migration';
  END IF;
  IF (SELECT count(*) FROM pg_catalog.pg_proc p
       WHERE p.oid IN (v_fn, v_ev, v_du) AND NOT p.prosecdef
         AND array_to_string(p.proconfig, ';') = 'search_path=public, pg_temp') <> 3 THEN
    RAISE EXCEPTION 'POS2 FALHOU: esperado INVOKER com search_path=public, pg_temp nas 3 funções';
  END IF;
  IF EXISTS (SELECT 1 FROM oport_recesso_acl_antes a JOIN pg_catalog.pg_proc p ON p.oid = a.oid WHERE a.acl IS DISTINCT FROM p.proacl::text) THEN
    RAISE EXCEPTION 'POS3 FALHOU: o ACL mudou no replace';
  END IF;
  IF has_function_privilege('anon', v_du, 'EXECUTE') OR NOT has_function_privilege('authenticated', v_du, 'EXECUTE')
     OR NOT has_function_privilege('service_role', v_du, 'EXECUTE') THEN
    RAISE EXCEPTION 'POS4 FALHOU: função nova aberta a anon ou fechada a authenticated ou service_role';
  END IF;
END
$post$;
