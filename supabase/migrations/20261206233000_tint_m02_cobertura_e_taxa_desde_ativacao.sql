-- ============================================================================================================
-- Giro de corante, Fase 2, PR 6 (A3): o go-live da M02 não apaga o giro do depósito nem dilui a taxa dela.
--
-- Spec: docs/superpowers/specs/2026-12-05-giro-corante-fase2-design.md §10 e §11 item 6. Histórico:
-- docs/historico/giro-corante-fase2.md §PR 6. Achados da revisão independente (Fable) da A1/A2, dois P1 que só
-- aparecem no dia em que a M02 for ligada (hoje não existe M02: a prod com uma origem só não muda; paridade M8).
--
--   1. Cobertura do depósito (A1, tint_corante_cobertura_deposito_em): cada origem só cobria a partir da 1ª dose
--      DELA. A M02 ativada antes de dosar deixava os dias entre a ativação e a 1ª dose "esperados e não cobertos", e
--      a ilha do depósito recomeçava na 1ª dose da M02 (o mesmo numa desativação no meio do dia). Agora a origem
--      cobre o trecho ATIVO dela no dia, e a trava contra a pré-história é a 1ª dose do DEPÓSITO.
--   2. Taxa do estimador (A2, tint_estoque_wp_estimado_em_interno): a cobertura da taxa não era recortada pela
--      ativação. A M02 nova, com a carga desde o piso de 400 dias, ganhava logo 90 dias "cobertos" e uma taxa própria
--      diluída, sem 'projetada'. Agora só conta o tempo em que a origem está ativa. Nada mais muda no estimador.
--
-- PRE: md5 do corpo vivo ∈ {predecessor medido na prod em 2026-12-06 via psql-ro, este}.
-- CREATE OR REPLACE preserva ACL e atributos; a PÓS confere os dois e EXECUTA as duas funções.
-- Aplicação: `bun run db:aplicar` (sem BEGIN/COMMIT aqui: a transação é do executor).
-- ============================================================================================================

-- ── TRAVA, antes de ler: ALTER sem efeito nas funções vivas que a PRE guarda ───────────────────────────────────
DO $trava$
BEGIN
  IF to_regprocedure('public.tint_corante_cobertura_deposito_em(text, timestamptz)') IS NOT NULL THEN
    ALTER FUNCTION public.tint_corante_cobertura_deposito_em(text, timestamptz) STABLE;
  END IF;
  IF to_regprocedure('public.tint_estoque_wp_estimado_em_interno(text, timestamptz)') IS NOT NULL THEN
    ALTER FUNCTION public.tint_estoque_wp_estimado_em_interno(text, timestamptz) STABLE;
  END IF;
END
$trava$;

-- ── PRE: md5 EXATO do corpo vivo ∈ {predecessor, este}. Ausente ou outro ABORTA ────────────────────────────────
DO $pre$
DECLARE
  r record;
BEGIN
  FOR r IN
    SELECT x.alvo, (SELECT md5(p.prosrc) FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure('public.' || x.alvo)) AS vivo,
           x.pred, x.este
      FROM (VALUES
        ('tint_corante_cobertura_deposito_em(text, timestamptz)', 'd68896358bb0ef4973366f17fadceddd', 'b052e6e5a6a7b0e38116594bea409286'),
        ('tint_estoque_wp_estimado_em_interno(text, timestamptz)', 'd16fc9b3a8e2816457b214c730a9a535', 'b83a04e66a56e0e6a443ba96cec51bcc')
      ) AS x(alvo, pred, este)
  LOOP
    IF r.vivo IS NULL OR r.vivo NOT IN (r.pred, r.este) THEN
      RAISE EXCEPTION 'PRE FALHOU: % vivo (md5 %) não é o predecessor revisado nem este — reconcilie antes de aplicar',
        r.alvo, COALESCE(r.vivo, 'AUSENTE');
    END IF;
  END LOOP;
END
$pre$;

-- ── 1. Cobertura do DEPÓSITO desde a ATIVAÇÃO (P1 da A1) ───────────────────────────────────────────────────────
-- Dia coberto = toda origem esperada no dia (ativa em algum instante do dia SP) com a sua extração cobrindo o trecho
-- ATIVO dela no dia: de max(início do dia, ativa_desde) a min(fim do dia, desativada_em). A trava contra a
-- pré-história deixa de ser a 1ª dose de CADA origem e passa a ser a 1ª dose do DEPÓSITO (a menor, entre as origens,
-- do maior entre a 1ª dose e o dia da ativação): uma máquina ativada e ainda sem dose tem zero legítimo nos dias que a
-- extração dela cobre, porque as outras já dosavam. Antes, a M02 ligada numa segunda e com a 1ª dose na quinta
-- deixava segunda a quarta "esperadas e não cobertas" para sempre, e a ilha do depósito recomeçava na quinta (giro
-- em cobertura_insuficiente por ~60 dias no go-live); o mesmo numa desativação no meio do dia. Origem sem extração
-- nenhuma segue sem cobrir (ausente ≠ zero). Com uma origem só, reproduz a cobertura dela (paridade, cenário M8).
CREATE OR REPLACE FUNCTION public.tint_corante_cobertura_deposito_em(p_empresa text, p_agora timestamptz)
RETURNS TABLE (account text, primeiro_dia_coberto date, ultimo_dia_coberto date, coberto_ate timestamptz)
LANGUAGE sql
STABLE
SECURITY INVOKER
SET search_path = public, pg_temp
AS $fn$
  WITH dep AS (
    SELECT d.account FROM public.tint_estoque_deposito d WHERE d.empresa = p_empresa
  ), cob AS (
    SELECT * FROM public.tint_consumo_cobertura_em(p_agora)
  ), ori AS (
    SELECT o.ativa_desde, o.desativada_em, c.primeira_dosagem_dia AS primeira, c.ilha_desde, c.ilha_ate
      FROM public.tint_estoque_origem o
      LEFT JOIN cob c ON c.account = o.account AND c.store_code = o.store_code
     WHERE o.empresa = p_empresa AND o.ativa_desde <= p_agora
  ), base AS (
    -- 1º dia do depósito = a 1ª dose do depósito, nunca antes do piso; sem dose nenhuma, NULL (nada coberto)
    SELECT CASE WHEN x.primeira IS NULL THEN NULL ELSE greatest(x.primeira, x.piso_dia) END AS desde,
           x.ate
      FROM (SELECT (SELECT min(greatest(o.primeira, (o.ativa_desde AT TIME ZONE 'America/Sao_Paulo')::date))
                               FILTER (WHERE o.primeira IS NOT NULL)  -- greatest ignora NULL: origem sem dose não conta
                          FROM ori o) AS primeira,
                   ((p_agora AT TIME ZONE 'America/Sao_Paulo')::date - k.piso_dias) AS piso_dia,
                   (SELECT max((o.ilha_ate AT TIME ZONE 'America/Sao_Paulo')::date - 1) FROM ori o) AS ate
              FROM public.tint_corante_constantes() k) x
  ), agora AS (
    SELECT CASE WHEN count(*) = 0 OR bool_or(o.ilha_ate IS NULL) THEN NULL ELSE min(o.ilha_ate) END AS coberto_ate
      FROM ori o WHERE o.desativada_em IS NULL OR o.desativada_em > p_agora
  ), dias AS (
    SELECT g::date AS dia,
           (g::date::timestamp AT TIME ZONE 'America/Sao_Paulo') AS ini,
           ((g::date + 1)::timestamp AT TIME ZONE 'America/Sao_Paulo') AS fim
      FROM base b, generate_series(b.desde::timestamp, b.ate::timestamp, interval '1 day') g
  ), cobertos AS (
    SELECT d.dia
      FROM dias d
      JOIN ori o ON o.ativa_desde < d.fim AND (o.desativada_em IS NULL OR o.desativada_em > d.ini)
     GROUP BY d.dia
    HAVING bool_and(o.ilha_desde IS NOT NULL
                    AND o.ilha_desde <= greatest(d.ini, o.ativa_desde)
                    AND o.ilha_ate >= least(d.fim, COALESCE(o.desativada_em, 'infinity'::timestamptz)))
  ), ilha AS (
    SELECT c.dia, c.dia - (row_number() OVER (ORDER BY c.dia))::int AS g FROM cobertos c
  ), recente AS (
    SELECT min(i.dia) AS pd, max(i.dia) AS ud
      FROM ilha i WHERE i.g = (SELECT i2.g FROM ilha i2 ORDER BY i2.dia DESC LIMIT 1)
  )
  SELECT dep.account, r.pd, r.ud, a.coberto_ate
    FROM dep CROSS JOIN agora a CROSS JOIN recente r
$fn$;

-- ── 2. Estimador: a taxa própria conta só o tempo ATIVO da origem (P1 da A2) ──────────────────────────────────────
CREATE OR REPLACE FUNCTION public.tint_estoque_wp_estimado_em_interno(p_empresa text, p_agora timestamptz)
RETURNS TABLE (
  tint_corante_id uuid, wp_codigo text, estado text, motivos text[],
  contagem_id uuid, contado_em timestamptz,
  contado_ml numeric, entradas_ml numeric, dosado_ml numeric, projetado_ml numeric,
  total_ml numeric, lacrado_ml numeric, sobra_ml numeric, canister_ml numeric,
  indisponivel_ml numeric, total_util_ml numeric, tolerancia_ml numeric,
  a_caminho_ml numeric, vencido_ml numeric, canisters jsonb
)
LANGUAGE plpgsql STABLE
SET search_path = public, pg_temp
AS $$
DECLARE
  k record;
  v_dep public.tint_estoque_deposito%ROWTYPE;
  v_liv record;
  v_item public.tint_contagem_item%ROWTYPE;
  v_or record;
  v_cob tstzmultirange;
  v_jan tstzrange;
  v_lo timestamptz;
  v_hi timestamptz;
  v_desc tstzmultirange;
  v_dur numeric;
  v_maior numeric;
  v_dos numeric;
  v_d numeric;
  v_can0 numeric;
  v_rec numeric;
  v_morto numeric;
  v_res numeric;
  v_can numeric;
  v_resol numeric;
  v_rec_lata numeric;
  v_rec_sobra_entra numeric;
  v_rec_sobra_sai numeric;
  v_desconhecido boolean;
  v_projetada boolean;
  v_morto_ausente boolean;
  v_taxas jsonb;
  v_proprias jsonb;
  v_fim numeric;
  v_descartado numeric;
  v_transferido numeric;
  v_desc_total numeric;
  v_transf_total numeric;
BEGIN
  SELECT * INTO k FROM public.tint_estoque_wp_constantes();
  SELECT * INTO v_dep FROM public.tint_estoque_deposito d WHERE d.empresa = p_empresa;
  IF NOT FOUND THEN
    RETURN;
  END IF;

  -- Taxa diária por origem e WP (d_origem): média nos trechos cobertos dos últimos 90 dias em que a origem está ATIVA
  -- ([ativa_desde, desativada_em)): a carga desde o piso cobre dias em que a máquina nem existia, e contá-los diluía a
  -- taxa da M02 nova (10 dias a 90 ml/d viravam 10 ml/d, sem 'projetada'). Com menos de 30 dias cobertos e ativos a
  -- origem não tem taxa própria e usa a média das outras origens para o WP (§10); sem nenhuma, NULL.
  -- A visibilidade histórica é só pela completa_em da extração; a dose é a maior já vista (tint_estoque_wp_doses).
  -- (Chave do jsonb: account|store_code|wp.)
  WITH taxa AS (
    SELECT o.account, o.store_code, cat.tint_corante_id,
           CASE WHEN cj.dias >= k.taxa_min_dias THEN
             COALESCE((SELECT sum(ds.ml)
                         FROM public.tint_estoque_wp_doses(o.account, o.store_code, cat.tint_corante_id,
                                                           p_agora - make_interval(days => k.taxa_janela_dias),
                                                           p_agora) ds
                        WHERE cj.cob @> ds.data_dosagem), 0) / cj.dias
           END AS ml_dia
      FROM public.tint_estoque_origem o
      CROSS JOIN LATERAL (
        SELECT x.cob, COALESCE((SELECT sum(extract(epoch FROM upper(r) - lower(r))) FROM unnest(x.cob) r), 0) / 86400 AS dias
          FROM (SELECT COALESCE(range_agg(tstzrange(e.janela_desde, e.janela_ate, '[)')), '{}'::tstzmultirange)
                       * tstzmultirange(tstzrange(p_agora - make_interval(days => k.taxa_janela_dias), p_agora, '[)'))
                       * tstzmultirange(tstzrange(o.ativa_desde, COALESCE(o.desativada_em, 'infinity'::timestamptz), '[)'))
                       AS cob
                  FROM public.tint_consumo_extracoes e
                 WHERE e.account = o.account AND e.store_code = o.store_code
                   AND e.completa_em IS NOT NULL AND e.completa_em <= p_agora) x
      ) cj
      CROSS JOIN (SELECT DISTINCT c.tint_corante_id FROM public.tint_estoque_wp_catalogo(p_empresa) c) cat
     WHERE o.empresa = p_empresa
  )
  SELECT COALESCE(jsonb_object_agg(t.account || '|' || t.store_code || '|' || t.tint_corante_id::text,
                                   COALESCE(t.ml_dia,
                                            (SELECT avg(t2.ml_dia) FROM taxa t2
                                              WHERE t2.tint_corante_id = t.tint_corante_id AND t2.ml_dia IS NOT NULL
                                                AND (t2.account, t2.store_code) <> (t.account, t.store_code)))),
                  '{}'::jsonb),
         -- origens com taxa PRÓPRIA (≥ 30 d cobertos): a emprestada projeta e marca 'projetada' (§10).
         COALESCE(jsonb_object_agg(t.account || '|' || t.store_code || '|' || t.tint_corante_id::text, true)
                    FILTER (WHERE t.ml_dia IS NOT NULL), '{}'::jsonb)
    INTO v_taxas, v_proprias
    FROM taxa t;

  FOR v_liv IN SELECT * FROM public.tint_entrada_wp_em_interno(p_empresa, p_agora) ORDER BY 2
  LOOP
    tint_corante_id := v_liv.tint_corante_id;
    wp_codigo := v_liv.wp_codigo;
    a_caminho_ml := v_liv.a_caminho_ml;
    vencido_ml := v_liv.vencido_ml;
    motivos := ARRAY[]::text[];
    contagem_id := v_liv.ultima_contagem_id;
    contado_em := v_liv.ultima_contagem_em;
    contado_ml := NULL; entradas_ml := NULL; dosado_ml := NULL; projetado_ml := NULL; total_ml := NULL;
    lacrado_ml := NULL; sobra_ml := NULL; canister_ml := NULL; indisponivel_ml := NULL; total_util_ml := NULL;
    tolerancia_ml := NULL; canisters := NULL;
    v_desconhecido := false;
    v_projetada := false;
    v_morto_ausente := false;

    IF v_liv.nf_sem_litros > 0 THEN
      motivos := array_append(motivos, 'nf_unidade_desconhecida'::text);
      v_desconhecido := true;
    END IF;
    IF v_liv.nf_divergente > 0 THEN
      motivos := array_append(motivos, 'nf_recebida_diverge'::text);
      v_desconhecido := true;
    END IF;
    IF v_liv.inconsistente THEN
      motivos := array_append(motivos, 'livro_inconsistente'::text);
      v_desconhecido := true;
    END IF;
    IF v_liv.vencido_ml > 0 THEN
      motivos := array_append(motivos, 'pedido_sem_nf'::text);
    END IF;
    IF v_liv.ambiguo_ml > 0 THEN
      motivos := array_append(motivos, 'nf_absorvida_pela_contagem'::text);
    END IF;

    IF contagem_id IS NULL THEN
      estado := 'sem_contagem';
      motivos := array_append(motivos, 'sem_contagem'::text);
      RETURN NEXT;
      CONTINUE;
    END IF;

    SELECT * INTO v_item FROM public.tint_contagem_item ti
     WHERE ti.contagem_id = v_liv.ultima_contagem_id AND ti.tint_corante_id = v_liv.tint_corante_id;

    entradas_ml := v_liv.incorporado_ml - v_liv.incorporado_na_contagem_ml;

    -- Recargas depois da contagem (§4.2): lata aberta sai do lacrado inteira; o que não coube vai para a sobra.
    SELECT COALESCE(sum(r.latas * CASE r.origem WHEN 'lata_qt' THEN k.lata_qt_ml WHEN 'lata_gl' THEN k.lata_gl_ml ELSE 0 END), 0),
           COALESCE(sum(CASE WHEN r.origem <> 'sobra'
                             THEN r.latas * CASE r.origem WHEN 'lata_qt' THEN k.lata_qt_ml ELSE k.lata_gl_ml END - r.ml_despejado
                             ELSE 0 END), 0),
           COALESCE(sum(r.ml_despejado) FILTER (WHERE r.origem = 'sobra'), 0)
      INTO v_rec_lata, v_rec_sobra_entra, v_rec_sobra_sai
      FROM public.tint_recarga r
     WHERE r.empresa = p_empresa AND r.tint_corante_id = v_liv.tint_corante_id
       AND r.registrada_em > v_liv.ultima_contagem_em AND r.registrada_em <= p_agora;

    -- Canister por origem: contado + despejado − dosado (só nos trechos cobertos) − projetado (o complemento).
    dosado_ml := 0; projetado_ml := 0; canister_ml := 0; indisponivel_ml := 0; v_resol := 0; canisters := '[]'::jsonb;
    v_desc_total := 0; v_transf_total := 0;
    FOR v_or IN
      SELECT o.account, o.store_code, o.ativa_desde, o.desativada_em, o.destino_canister
        FROM public.tint_estoque_origem o
       WHERE o.empresa = p_empresa
       ORDER BY o.account, o.store_code
    LOOP
      SELECT cc.ml, cv.volume_morto_ml, cv.resolucao_ml INTO v_can0, v_morto, v_res
        FROM public.tint_contagem_canister cc
        JOIN public.tint_canister_conversao cv ON cv.id = cc.conversao_id
       WHERE cc.contagem_id = v_liv.ultima_contagem_id AND cc.tint_corante_id = v_liv.tint_corante_id
         AND cc.account = v_or.account AND cc.store_code = v_or.store_code;
      IF NOT FOUND THEN
        v_can0 := NULL; v_morto := NULL; v_res := 0;
      END IF;

      -- Janela da origem dentro de (c, agora]: a origem vale em [ativa_desde, desativada_em). Origem futura ou já
      -- encerrada dá janela VAZIA, nunca um tstzrange invertido (que lançaria exceção e derrubaria o depósito).
      v_lo := greatest(v_liv.ultima_contagem_em, v_or.ativa_desde);
      v_hi := least(p_agora, COALESCE(v_or.desativada_em, p_agora));
      IF v_hi < v_lo THEN
        v_jan := 'empty'::tstzrange;
      ELSE
        v_jan := tstzrange(v_lo, v_hi,
                           CASE WHEN v_or.ativa_desde > v_liv.ultima_contagem_em THEN '[' ELSE '(' END
                           || CASE WHEN v_or.desativada_em IS NOT NULL AND v_or.desativada_em <= p_agora THEN ')' ELSE ']' END);
      END IF;
      IF v_can0 IS NULL AND (isempty(v_jan) OR v_or.ativa_desde > p_agora) THEN
        CONTINUE;   -- origem que não existia na contagem nem depois dela
      END IF;
      IF v_can0 IS NULL AND v_or.ativa_desde <= v_liv.ultima_contagem_em
         AND (v_or.desativada_em IS NULL OR v_or.desativada_em > v_liv.ultima_contagem_em) THEN
        -- Ativa na hora da contagem e sem leitura: a RPC recusa isto; se aparecer, não se supõe canister vazio.
        motivos := array_append(motivos, 'canister_sem_leitura'::text);
        v_desconhecido := true;
      ELSIF v_can0 IS NULL THEN
        -- Ativada DEPOIS da contagem (P0 do Codex retroativo): o volume morto vem da tabela de conversão vigente em
        -- p_agora (a mesma escolha da leitura: a do WP vence a do modelo), nunca da contagem, em que ela não existia.
        SELECT cv.volume_morto_ml, cv.resolucao_ml INTO v_morto, v_res
          FROM public.tint_canister_conversao cv
         WHERE cv.account = v_or.account AND cv.store_code = v_or.store_code
           AND (cv.tint_corante_id = v_liv.tint_corante_id OR cv.tint_corante_id IS NULL)
           AND cv.vigente_desde <= p_agora
         ORDER BY (cv.tint_corante_id IS NULL), cv.vigente_desde DESC, cv.versao DESC
         LIMIT 1;
        IF NOT FOUND THEN
          v_morto := NULL; v_res := 0;
        END IF;
      END IF;

      SELECT COALESCE(range_agg(tstzrange(e.janela_desde, e.janela_ate, '[)')), '{}'::tstzmultirange) INTO v_cob
        FROM public.tint_consumo_extracoes e
       WHERE e.account = v_or.account AND e.store_code = v_or.store_code
         AND e.completa_em IS NOT NULL AND e.completa_em <= p_agora;

      IF isempty(v_jan) THEN
        v_dos := 0; v_dur := 0; v_maior := 0;
      ELSE
        SELECT COALESCE(sum(ds.ml), 0) INTO v_dos
          FROM public.tint_estoque_wp_doses(v_or.account, v_or.store_code, v_liv.tint_corante_id, v_lo, v_hi) ds
         WHERE v_jan @> ds.data_dosagem AND v_cob @> ds.data_dosagem;
        v_desc := tstzmultirange(v_jan) - v_cob;
        SELECT COALESCE(sum(extract(epoch FROM upper(r) - lower(r))), 0) / 86400,
               COALESCE(max(extract(epoch FROM upper(r) - lower(r))), 0) / 86400
          INTO v_dur, v_maior
          FROM unnest(v_desc) r;
      END IF;

      v_d := (v_taxas ->> (v_or.account || '|' || v_or.store_code || '|' || v_liv.tint_corante_id::text))::numeric;
      IF v_dur > 0 AND v_d IS NULL THEN
        motivos := array_append(motivos, 'sem_taxa_para_projetar'::text);
        v_desconhecido := true;
      END IF;
      IF v_maior >= k.lacuna_alerta_dias THEN
        v_projetada := true;
      END IF;
      -- Origem sem taxa própria (menos de 30 d cobertos) projeta com a média das outras: estimativa, não medida.
      IF v_dur > 0 AND v_d IS NOT NULL
         AND NOT (v_proprias ? (v_or.account || '|' || v_or.store_code || '|' || v_liv.tint_corante_id::text)) THEN
        v_projetada := true;
        motivos := array_append(motivos, 'taxa_de_outra_origem'::text);
      END IF;

      SELECT COALESCE(sum(r.ml_despejado), 0) INTO v_rec
        FROM public.tint_recarga r
       WHERE r.empresa = p_empresa AND r.tint_corante_id = v_liv.tint_corante_id
         AND r.account = v_or.account AND r.store_code = v_or.store_code
         AND r.registrada_em > v_liv.ultima_contagem_em AND r.registrada_em <= p_agora;

      v_can := COALESCE(v_can0, 0) + v_rec - v_dos - CASE WHEN v_dur > 0 THEN v_dur * v_d ELSE 0 END;
      -- Desativação formal DEPOIS da contagem (§10): o líquido que restava no canister sai da máquina. Descartado
      -- sai do total; transferido continua no depósito, fora de máquina (vai para a sobra e não tem volume morto).
      -- Canister negativo (recarga não registrada) não tem líquido a mover: fica como está.
      -- Destino NULL (a CHECK da base o aceita: NULL IN (...) é NULL) é descartado, nunca transferido (3º Codex).
      -- Descarte depois da contagem deixa o WP DESCONHECIDO até recontar: uma recarga não registrada antes dele (§10)
      -- faria o descarte levar zero e o lacrado já despejado seguir no total (810 úteis para 0). Transferido não:
      -- o líquido continua no depósito.
      v_descartado := 0; v_transferido := 0;
      IF v_or.desativada_em IS NOT NULL AND v_or.desativada_em > v_liv.ultima_contagem_em
         AND v_or.desativada_em <= p_agora THEN
        v_fim := greatest(v_can, 0);
        IF v_or.destino_canister = 'transferido' THEN
          v_transferido := v_fim;
        ELSE
          v_descartado := v_fim;
          IF NOT ('canister_descartado' = ANY (motivos)) THEN
            motivos := array_append(motivos, 'canister_descartado'::text);
          END IF;
          v_desconhecido := true;
        END IF;
        v_can := v_can - v_fim;
        v_desc_total := v_desc_total + v_descartado;
        v_transf_total := v_transf_total + v_transferido;
      END IF;
      -- Volume morto ausente com líquido no canister: desconhecido, nunca zero (P0 do Codex retroativo).
      IF v_morto IS NULL AND v_can > 0 THEN
        v_morto_ausente := true;
        IF NOT ('canister_sem_leitura' = ANY (motivos)) THEN
          motivos := array_append(motivos, 'canister_sem_calibracao'::text);
        END IF;
        v_desconhecido := true;
      END IF;
      dosado_ml := dosado_ml + v_dos;
      projetado_ml := projetado_ml + CASE WHEN v_dur > 0 THEN v_dur * v_d ELSE 0 END;
      canister_ml := canister_ml + v_can;
      indisponivel_ml := indisponivel_ml + least(COALESCE(v_morto, 0), greatest(v_can, 0));
      v_resol := v_resol + COALESCE(v_res, 0);
      canisters := canisters || jsonb_build_object(
        'account', v_or.account, 'store_code', v_or.store_code,
        'contado_ml', v_can0, 'despejado_ml', v_rec, 'dosado_ml', v_dos,
        'dias_projetados', round(v_dur, 4), 'taxa_ml_dia', v_d, 'canister_ml', v_can,
        'volume_morto_ml', v_morto, 'destino', v_or.destino_canister,
        'descartado_ml', v_descartado, 'transferido_ml', v_transferido);
    END LOOP;

    contado_ml := v_item.ml_lacrado + v_item.ml_sobra
                  + COALESCE((SELECT sum(cc.ml) FROM public.tint_contagem_canister cc
                               WHERE cc.contagem_id = v_liv.ultima_contagem_id
                                 AND cc.tint_corante_id = v_liv.tint_corante_id), 0);
    lacrado_ml := v_item.ml_lacrado + entradas_ml - v_rec_lata;
    sobra_ml := v_item.ml_sobra + v_rec_sobra_entra - v_rec_sobra_sai + v_transf_total;
    total_ml := contado_ml + entradas_ml - dosado_ml - projetado_ml - v_desc_total;
    tolerancia_ml := greatest(k.tol_base_ml + CASE WHEN v_item.sobra_quartos > 0 THEN k.tol_sobra_ml ELSE 0 END + v_resol,
                              k.tol_frac * abs(entradas_ml - dosado_ml - projetado_ml));

    IF v_desconhecido THEN
      -- Sem taxa para projetar não há total honesto: NULL (ausente ≠ zero). O motor usa o provisório (§4.5).
      IF 'sem_taxa_para_projetar' = ANY (motivos) THEN
        total_ml := NULL; canister_ml := NULL; indisponivel_ml := NULL; projetado_ml := NULL;
      END IF;
    END IF;
    IF v_morto_ausente THEN
      indisponivel_ml := NULL;
    END IF;
    total_util_ml := total_ml - indisponivel_ml;

    IF total_util_ml < -tolerancia_ml THEN
      motivos := array_append(motivos, 'negativo'::text);
    END IF;
    IF v_liv.ultima_contagem_em < p_agora - make_interval(days => k.contagem_validade_dias) THEN
      motivos := array_append(motivos, 'vencida'::text);
    END IF;
    IF v_projetada THEN
      motivos := array_append(motivos, 'projetada'::text);
    END IF;

    estado := CASE
      WHEN v_desconhecido THEN 'desconhecido'
      WHEN 'negativo' = ANY (motivos) THEN 'negativo'
      WHEN 'vencida' = ANY (motivos) THEN 'vencida'
      WHEN v_projetada THEN 'projetada'
      ELSE 'ok' END;
    RETURN NEXT;
  END LOOP;
END
$$;

-- ── PÓS: corpos = estes, atributos e ACL preservados, e as duas funções RODAM ───────────────────────────────────
DO $pos$
DECLARE
  r record;
  v_r text;
BEGIN
  FOR r IN
    SELECT x.alvo, x.este, p.prosrc, p.prosecdef, p.provolatile, array_to_string(p.proconfig, ';') AS cfg
      FROM (VALUES
        ('tint_corante_cobertura_deposito_em(text, timestamptz)', 'b052e6e5a6a7b0e38116594bea409286'),
        ('tint_estoque_wp_estimado_em_interno(text, timestamptz)', 'b83a04e66a56e0e6a443ba96cec51bcc')
      ) AS x(alvo, este)
      LEFT JOIN pg_catalog.pg_proc p ON p.oid = to_regprocedure('public.' || x.alvo)
  LOOP
    IF md5(r.prosrc) IS DISTINCT FROM r.este THEN
      RAISE EXCEPTION 'POS FALHOU: % não é o corpo desta migration (md5 %)', r.alvo, md5(r.prosrc);
    END IF;
    IF r.prosecdef OR r.provolatile IS DISTINCT FROM 's' OR r.cfg IS DISTINCT FROM 'search_path=public, pg_temp' THEN
      RAISE EXCEPTION 'POS FALHOU: atributos de % mudaram', r.alvo;
    END IF;
  END LOOP;
  -- cobertura: authenticated executa (as views do giro leem por ela), anon não
  IF has_function_privilege('anon', 'public.tint_corante_cobertura_deposito_em(text, timestamptz)', 'EXECUTE')
     OR NOT has_function_privilege('authenticated', 'public.tint_corante_cobertura_deposito_em(text, timestamptz)', 'EXECUTE') THEN
    RAISE EXCEPTION 'POS FALHOU: ACL de tint_corante_cobertura_deposito_em mudou';
  END IF;
  -- estimador interno: nenhum papel de API
  FOREACH v_r IN ARRAY ARRAY['anon', 'authenticated', 'service_role'] LOOP
    IF has_function_privilege(v_r, 'public.tint_estoque_wp_estimado_em_interno(text, timestamptz)', 'EXECUTE') THEN
      RAISE EXCEPTION 'POS FALHOU: % executa o estimador interno', v_r;
    END IF;
  END LOOP;
  PERFORM count(*) FROM public.tint_corante_cobertura_deposito_em('OBEN', now());
  PERFORM count(*) FROM public.tint_corante_giro_em('OBEN', now());
  PERFORM count(*) FROM public.tint_estoque_wp_estimado_em_interno('OBEN', now());
END
$pos$;
