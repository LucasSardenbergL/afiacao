-- ============================================================================================================
-- Giro de corante, Fase 2, PR 4b: o sensor contado × estimado corrigido pela revisão do Codex (2026-12-05).
--
-- Recria SÓ as duas funções internas da 20261205140000 (assinatura e colunas idênticas; os wrappers SECURITY DEFINER,
-- as views e o ACL ficam como estão, e o REPLACE preserva o ACL). Nenhum objeto do PR 2 é tocado.
-- Prova: db/test-tint-contagem-conciliacao.sh (PG17, C e pt_BR, com falsificação).
--
-- O que muda — cada item é um caminho de "coerente" ou "passa" falso que o Codex achou:
--   pares
--     · cobertura decidida por CONTENÇÃO (cob @> janela), não pela duração do buraco: faltar só o instante t2
--       dava lacuna 0 com a dose de t2 fora da soma;
--     · dose válida sem corante vinculado no trecho coberto → desconhecido (dose_sem_corante): ela pode ser deste WP;
--     · duas contagens do WP no MESMO instante → desconhecido (contagens_mesmo_instante): a janela (t, t] é vazia;
--     · contagem anterior ao início do livro → desconhecido (antes_do_livro): entrada antes dele não é vista;
--     · entrada negativa (o livro reclassificou uma NF entre t1 e t2) → desconhecido (entrada_negativa);
--     · empresa sem nenhuma origem cadastrada → desconhecido (sem_origem): sem origem não há dosado a medir.
--   agregado
--     · p_declarados parte do PRÓPRIO array: WP declarado que saiu do catálogo continua "declarado não medido"
--       (aparece pelo uuid), em vez de sumir e deixar passar;
--     · a faixa da razão compara as SOMAS em precisão integral (0,89996 arredondava para 0,9000 e passava); a razão
--       arredondada fica só para exibir.
-- Aplicação: `bun run db:aplicar` (sem BEGIN/COMMIT aqui: a transação é do executor).
-- ============================================================================================================

-- ── Pares por WP (só o dono executa: lido de dentro das funções SECURITY DEFINER) ────────────────────────────
-- Estados (precedência de cima para baixo):
--   primeira_contagem  → o WP não tem contagem anterior: não há par
--   desconhecido       → NF de WP sem litros ou com recebimento divergente no horizonte, livro inconsistente,
--                        leitura de canister faltando para máquina ativa, dose válida sem corante no trecho coberto,
--                        duas contagens no mesmo instante, contagem antes do início do livro, entrada negativa ou
--                        empresa sem origem cadastrada: sem entradas ou dosado confiáveis, sem desvio
--   nao_medido         → algum trecho (ou instante) de (t1, t2] fora da cobertura de alguma origem esperada
--   coerente           → |desvio| ≤ tolerância
--   exige_conciliacao  → senão, com o lado: deriva_negativa (contado menor) ou deriva_positiva (contado maior)
-- Tolerância: max(50 + 405·[sobra em C1] + 405·[sobra em C2] + Σ resolução dos canisters de C1 e de C2,
--                 10 % × |retirada_implicita|) — as duas leituras podem errar em sentidos opostos.
CREATE OR REPLACE FUNCTION public.tint_contagem_conciliacao_em_interno(p_empresa text, p_agora timestamptz)
RETURNS TABLE (
  contagem_id uuid, contado_em timestamptz, tint_corante_id uuid, wp_codigo text,
  contagem_anterior_id uuid, contagem_anterior_em timestamptz,
  estado text, lado text, motivos text[],
  anterior_ml numeric, contado_ml numeric, entradas_ml numeric, dosado_ml numeric,
  estimado_ml numeric, desvio_ml numeric, retirada_implicita_ml numeric, tolerancia_ml numeric,
  lacuna_horas numeric
)
LANGUAGE plpgsql STABLE
SET search_path = public, pg_temp
AS $$
DECLARE
  k record;
  v_p record;
  v_or record;
  v_l1 record;
  v_l2 record;
  v_h timestamptz;
  v_lo timestamptz;
  v_hi timestamptz;
  v_jan tstzrange;
  v_cob tstzmultirange;
  v_gap numeric;
  v_x numeric;
  v_dos numeric;
  v_desconhecido boolean;
  v_incompleto boolean;
  v_sem_corante boolean;
  v_tem_origem boolean;
BEGIN
  SELECT * INTO k FROM public.tint_estoque_wp_constantes();
  IF NOT EXISTS (SELECT 1 FROM public.tint_estoque_deposito d WHERE d.empresa = p_empresa) THEN
    RETURN;
  END IF;
  -- Origem desativada continua cadastrada (é "nenhuma máquina dosou"); NENHUMA origem é falta de configuração.
  v_tem_origem := EXISTS (SELECT 1 FROM public.tint_estoque_origem o WHERE o.empresa = p_empresa);

  FOR v_p IN
    WITH cat AS (
      SELECT DISTINCT c.tint_corante_id AS wp, c.wp_codigo FROM public.tint_estoque_wp_catalogo(p_empresa) c
    ), it AS (
      -- Cada item de contagem: o total BRUTO contado (lacrado + sobra + líquido de cada canister) e a incerteza da leitura.
      SELECT tc.id AS c_id, tc.contado_em AS c_em, tc.criado_em AS c_criado, ti.tint_corante_id AS wp, cat.wp_codigo,
             ti.ml_lacrado + ti.ml_sobra
               + COALESCE((SELECT sum(cc.ml) FROM public.tint_contagem_canister cc
                            WHERE cc.contagem_id = tc.id AND cc.tint_corante_id = ti.tint_corante_id), 0) AS total_ml,
             ti.sobra_quartos,
             COALESCE((SELECT sum(cv.resolucao_ml)
                         FROM public.tint_contagem_canister cc
                         JOIN public.tint_canister_conversao cv ON cv.id = cc.conversao_id
                        WHERE cc.contagem_id = tc.id AND cc.tint_corante_id = ti.tint_corante_id), 0) AS resol_ml,
             -- Máquina ativa no instante da contagem sem leitura: a RPC recusa isto; se aparecer, não se supõe vazio.
             EXISTS (SELECT 1 FROM public.tint_estoque_origem o
                      WHERE o.empresa = p_empresa AND o.ativa_desde <= tc.contado_em
                        AND (o.desativada_em IS NULL OR o.desativada_em > tc.contado_em)
                        AND NOT EXISTS (SELECT 1 FROM public.tint_contagem_canister cc
                                         WHERE cc.contagem_id = tc.id AND cc.tint_corante_id = ti.tint_corante_id
                                           AND cc.account = o.account AND cc.store_code = o.store_code)) AS falta_canister
        FROM public.tint_contagem tc
        JOIN public.tint_contagem_item ti ON ti.contagem_id = tc.id
        JOIN cat ON cat.wp = ti.tint_corante_id
       WHERE tc.empresa = p_empresa AND tc.contado_em <= p_agora
    )
    SELECT i2.*, i1.c_id AS a_id, i1.c_em AS a_em, i1.total_ml AS a_total, i1.sobra_quartos AS a_sobra,
           i1.resol_ml AS a_resol, i1.falta_canister AS a_falta_canister
      FROM it i2
      LEFT JOIN LATERAL (
        SELECT i.* FROM it i
         WHERE i.wp = i2.wp AND (i.c_em, i.c_criado, i.c_id) < (i2.c_em, i2.c_criado, i2.c_id)
         ORDER BY i.c_em DESC, i.c_criado DESC, i.c_id DESC
         LIMIT 1) i1 ON true
     ORDER BY i2.wp_codigo, i2.c_em, i2.c_criado, i2.c_id
  LOOP
    contagem_id := v_p.c_id;
    contado_em := v_p.c_em;
    tint_corante_id := v_p.wp;
    wp_codigo := v_p.wp_codigo;
    contagem_anterior_id := v_p.a_id;
    contagem_anterior_em := v_p.a_em;
    contado_ml := v_p.total_ml;
    anterior_ml := v_p.a_total;
    lado := NULL;
    motivos := ARRAY[]::text[];
    entradas_ml := NULL; dosado_ml := NULL; estimado_ml := NULL; desvio_ml := NULL;
    retirada_implicita_ml := NULL; tolerancia_ml := NULL; lacuna_horas := NULL;

    IF v_p.a_id IS NULL THEN
      estado := 'primeira_contagem';
      motivos := ARRAY['primeira_contagem']::text[];
      RETURN NEXT;
      CONTINUE;
    END IF;

    -- Entradas: o livro do PR 2 nas duas pontas, no mesmo horizonte (as contagens até cada ponta, inclusive ela).
    v_h := greatest(k.livro_inicio,
                    least(v_p.a_em, v_p.c_em - make_interval(days => k.pedido_validade_dias))
                      - make_interval(days => k.pedido_validade_dias));
    SELECT * INTO v_l1 FROM public.tint_entrada_wp_livro(p_empresa, v_p.wp, v_h, v_p.a_em) l WHERE l.tipo = 'saldo';
    SELECT * INTO v_l2 FROM public.tint_entrada_wp_livro(p_empresa, v_p.wp, v_h, v_p.c_em) l WHERE l.tipo = 'saldo';

    v_desconhecido := false;
    IF v_l2.nf_sem_litros > 0 THEN
      motivos := array_append(motivos, 'nf_unidade_desconhecida'::text);
      v_desconhecido := true;
    END IF;
    IF v_l2.nf_divergente > 0 THEN
      motivos := array_append(motivos, 'nf_recebida_diverge'::text);
      v_desconhecido := true;
    END IF;
    IF v_l1.inconsistente OR v_l2.inconsistente THEN
      motivos := array_append(motivos, 'livro_inconsistente'::text);
      v_desconhecido := true;
    END IF;
    IF v_p.falta_canister OR v_p.a_falta_canister THEN
      motivos := array_append(motivos, 'canister_sem_leitura'::text);
      v_desconhecido := true;
    END IF;
    -- Mesmo instante: a janela (t, t] é vazia e o par sairia medido sem nada medir; e o livro só vê t.
    IF v_p.a_em = v_p.c_em THEN
      motivos := array_append(motivos, 'contagens_mesmo_instante'::text);
      v_desconhecido := true;
    END IF;
    -- Antes do livro: a entrada de antes do início dele não aparece em nenhuma das duas pontas.
    IF v_p.a_em < k.livro_inicio THEN
      motivos := array_append(motivos, 'antes_do_livro'::text);
      v_desconhecido := true;
    END IF;
    IF NOT v_tem_origem THEN
      motivos := array_append(motivos, 'sem_origem'::text);
      v_desconhecido := true;
    END IF;

    -- Dosado e cobertura por origem: só os trechos de (t1, t2] que a origem cobriu (extração COMPLETA até p_agora).
    -- A origem vale em [ativa_desde, desativada_em); origem fora do trecho dá janela vazia (nunca tstzrange invertido).
    -- A DECISÃO é por contenção (um instante descoberto, de duração zero, também conta); a duração só é exibida.
    v_gap := 0;
    v_dos := 0;
    v_incompleto := false;
    v_sem_corante := false;
    FOR v_or IN
      SELECT o.account, o.store_code, o.ativa_desde, o.desativada_em
        FROM public.tint_estoque_origem o
       WHERE o.empresa = p_empresa
       ORDER BY o.account, o.store_code
    LOOP
      v_lo := greatest(v_p.a_em, v_or.ativa_desde);
      v_hi := least(v_p.c_em, COALESCE(v_or.desativada_em, v_p.c_em));
      CONTINUE WHEN v_hi < v_lo;
      v_jan := tstzrange(v_lo, v_hi,
                         CASE WHEN v_or.ativa_desde > v_p.a_em THEN '[' ELSE '(' END
                         || CASE WHEN v_or.desativada_em IS NOT NULL AND v_or.desativada_em <= v_p.c_em THEN ')' ELSE ']' END);
      CONTINUE WHEN isempty(v_jan);

      SELECT COALESCE(range_agg(tstzrange(e.janela_desde, e.janela_ate, '[)')), '{}'::tstzmultirange) INTO v_cob
        FROM public.tint_consumo_extracoes e
       WHERE e.account = v_or.account AND e.store_code = v_or.store_code
         AND e.completa_em IS NOT NULL AND e.completa_em <= p_agora;

      IF NOT (v_cob @> v_jan) THEN
        v_incompleto := true;
      END IF;
      SELECT COALESCE(sum(extract(epoch FROM upper(r) - lower(r))), 0) INTO v_x
        FROM unnest(tstzmultirange(v_jan) - v_cob) r;
      v_gap := v_gap + v_x;

      -- Dose válida de corante não identificado no trecho coberto: pode ser deste WP, então o dosado não fecha.
      IF EXISTS (SELECT 1
                   FROM public.tint_consumo_corante c
                   JOIN public.tint_consumo_preparacao p
                     ON p.account = c.account AND p.store_code = c.store_code AND p.preparacao_id = c.preparacao_id
                  WHERE c.account = v_or.account AND c.store_code = v_or.store_code
                    AND c.tint_corante_id IS NULL AND p.situacao = 'valida'
                    AND v_jan @> c.data_dosagem AND v_cob @> c.data_dosagem) THEN
        v_sem_corante := true;
      END IF;

      SELECT v_dos + COALESCE(sum(c.qtd_ml), 0) INTO v_dos
        FROM public.tint_consumo_corante c
        JOIN public.tint_consumo_preparacao p
          ON p.account = c.account AND p.store_code = c.store_code AND p.preparacao_id = c.preparacao_id
       WHERE c.account = v_or.account AND c.store_code = v_or.store_code
         AND c.tint_corante_id = v_p.wp AND p.situacao = 'valida'
         AND v_jan @> c.data_dosagem AND v_cob @> c.data_dosagem;
    END LOOP;
    lacuna_horas := round(v_gap / 3600, 2);

    entradas_ml := v_l2.incorporado_ml - v_l1.incorporado_ml;
    dosado_ml := v_dos;
    IF v_sem_corante THEN
      motivos := array_append(motivos, 'dose_sem_corante'::text);
      v_desconhecido := true;
    END IF;
    -- Entrada negativa: o livro tirou de t2 o que tinha posto em t1 (reclassificou uma NF). Nunca "coerente".
    IF entradas_ml < 0 THEN
      motivos := array_append(motivos, 'entrada_negativa'::text);
      v_desconhecido := true;
    END IF;
    retirada_implicita_ml := anterior_ml + entradas_ml - contado_ml;
    estimado_ml := anterior_ml + entradas_ml - dosado_ml;
    desvio_ml := contado_ml - estimado_ml;
    tolerancia_ml := greatest(
      k.tol_base_ml
        + CASE WHEN v_p.a_sobra > 0 THEN k.tol_sobra_ml ELSE 0 END
        + CASE WHEN v_p.sobra_quartos > 0 THEN k.tol_sobra_ml ELSE 0 END
        + v_p.a_resol + v_p.resol_ml,
      k.tol_frac * abs(retirada_implicita_ml));

    IF v_incompleto THEN
      motivos := array_append(motivos, 'cobertura_incompleta'::text);
    END IF;

    IF v_desconhecido THEN
      estado := 'desconhecido';
      entradas_ml := NULL; estimado_ml := NULL; desvio_ml := NULL; retirada_implicita_ml := NULL; tolerancia_ml := NULL;
      IF v_incompleto OR v_sem_corante THEN
        dosado_ml := NULL;
      END IF;
    ELSIF v_incompleto THEN
      estado := 'nao_medido';
      dosado_ml := NULL; estimado_ml := NULL; desvio_ml := NULL; tolerancia_ml := NULL;
    ELSIF abs(desvio_ml) <= tolerancia_ml THEN
      estado := 'coerente';
    ELSE
      estado := 'exige_conciliacao';
      lado := CASE WHEN desvio_ml < 0 THEN 'deriva_negativa' ELSE 'deriva_positiva' END;
      motivos := array_append(motivos, lado);
    END IF;
    RETURN NEXT;
  END LOOP;
END
$$;

-- ── Veredito agregado por contagem (o critério 2 novo), com precedência (§9) ────────────────────────────────
-- (1) algum WP da contagem em exige_conciliacao                                  → reprova
-- (2) algum WP do conjunto declarado sem par medido nesta contagem (nao_medido,
--     desconhecido, primeira_contagem ou fora da contagem)                        → nao_medido
-- (3) menos de 5 WP medidos com retirada implícita ≥ 0,5 L                        → nao_medido
-- (4) Σ dosado ÷ Σ retirada desses WP entre 0,90 e 1,10                           → passa; senão reprova
-- Conjunto declarado: p_declarados (os WP com piloto ligado, quando o PR 5 existir); NULL = todos os WP do catálogo
-- (a medição de entrada).
CREATE OR REPLACE FUNCTION public.tint_contagem_conciliacao_agregado_em_interno(
  p_empresa text, p_agora timestamptz, p_declarados uuid[] DEFAULT NULL)
RETURNS TABLE (
  contagem_id uuid, contado_em timestamptz, veredito text, motivo text,
  wp_contados integer, wp_coerentes integer, wp_exige_conciliacao integer, wp_nao_medidos integer,
  declarados_nao_medidos text[], wp_com_retirada integer, dosado_ml numeric, retirada_ml numeric, razao numeric
)
LANGUAGE sql STABLE
SET search_path = public, pg_temp
AS $$
  WITH k AS (
    SELECT * FROM public.tint_conciliacao_constantes()
  ), par AS (
    SELECT * FROM public.tint_contagem_conciliacao_em_interno(p_empresa, p_agora)
  ), cat AS (
    SELECT DISTINCT c.tint_corante_id AS wp, c.wp_codigo FROM public.tint_estoque_wp_catalogo(p_empresa) c
  ), decl AS (
    -- Declarado explícito parte do PRÓPRIO array: o WP que saiu do catálogo continua no conjunto (pelo uuid), e
    -- nunca tem par medido, então segura o veredito em nao_medido em vez de sumir.
    SELECT DISTINCT d.wp, COALESCE(cat.wp_codigo, d.wp::text) AS wp_codigo
      FROM unnest(p_declarados) AS d(wp)
      LEFT JOIN cat ON cat.wp = d.wp
     WHERE p_declarados IS NOT NULL AND d.wp IS NOT NULL
    UNION
    SELECT cat.wp, cat.wp_codigo FROM cat WHERE p_declarados IS NULL
  ), cont AS (
    SELECT tc.id AS c_id, tc.contado_em AS c_em
      FROM public.tint_contagem tc
     WHERE tc.empresa = p_empresa AND tc.contado_em <= p_agora
  ), agg AS (
    SELECT cont.c_id, cont.c_em,
           count(par.tint_corante_id)::integer AS n,
           (count(*) FILTER (WHERE par.estado = 'coerente'))::integer AS n_coer,
           (count(*) FILTER (WHERE par.estado = 'exige_conciliacao'))::integer AS n_exige,
           (count(*) FILTER (WHERE par.estado IN ('nao_medido', 'desconhecido', 'primeira_contagem')))::integer AS n_nao,
           (count(*) FILTER (WHERE par.estado = 'coerente' AND par.retirada_implicita_ml >= k.retirada_min_ml))::integer AS n_ret,
           sum(par.dosado_ml) FILTER (WHERE par.estado = 'coerente' AND par.retirada_implicita_ml >= k.retirada_min_ml) AS s_dos,
           sum(par.retirada_implicita_ml)
             FILTER (WHERE par.estado = 'coerente' AND par.retirada_implicita_ml >= k.retirada_min_ml) AS s_ret,
           ARRAY(SELECT d.wp_codigo FROM decl d
                  WHERE NOT EXISTS (SELECT 1 FROM par p2
                                     WHERE p2.contagem_id = cont.c_id AND p2.tint_corante_id = d.wp
                                       AND p2.estado IN ('coerente', 'exige_conciliacao'))
                  ORDER BY d.wp_codigo) AS decl_nao
      FROM cont
      CROSS JOIN k
      LEFT JOIN par ON par.contagem_id = cont.c_id
     GROUP BY cont.c_id, cont.c_em, k.retirada_min_ml
  ), v AS (
    -- A faixa compara as SOMAS em precisão integral; a razão arredondada é só para exibir.
    SELECT agg.*,
           CASE WHEN agg.s_ret > 0 THEN round(agg.s_dos / agg.s_ret, 4) END AS raz,
           (agg.s_ret > 0 AND agg.s_dos >= k.razao_min * agg.s_ret AND agg.s_dos <= k.razao_max * agg.s_ret) AS na_faixa
      FROM agg CROSS JOIN k
  )
  SELECT v.c_id, v.c_em,
         CASE WHEN v.n_exige > 0 THEN 'reprova'
              WHEN cardinality(v.decl_nao) > 0 THEN 'nao_medido'
              WHEN v.n_ret < k.wp_min THEN 'nao_medido'
              WHEN v.na_faixa THEN 'passa'
              ELSE 'reprova' END,
         CASE WHEN v.n_exige > 0 THEN 'wp_exige_conciliacao'
              WHEN cardinality(v.decl_nao) > 0 THEN 'wp_declarado_nao_medido'
              WHEN v.n_ret < k.wp_min THEN 'poucos_wp_com_retirada'
              WHEN v.na_faixa THEN 'razao_na_faixa'
              ELSE 'razao_fora_da_faixa' END,
         v.n, v.n_coer, v.n_exige, v.n_nao, v.decl_nao, v.n_ret, v.s_dos, v.s_ret, v.raz
    FROM v CROSS JOIN k
   ORDER BY v.c_em, v.c_id
$$;

REVOKE ALL ON FUNCTION public.tint_contagem_conciliacao_em_interno(text, timestamptz)
  FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.tint_contagem_conciliacao_agregado_em_interno(text, timestamptz, uuid[])
  FROM PUBLIC, anon, authenticated, service_role;

-- ── PÓS: só o que este arquivo recria (as duas internas); wrappers, views e ACL deles são do PÓS da 20261205140000 ──
DO $post$
DECLARE
  v_f text;
BEGIN
  FOREACH v_f IN ARRAY ARRAY['public.tint_contagem_conciliacao_em_interno(text,timestamptz)',
                             'public.tint_contagem_conciliacao_agregado_em_interno(text,timestamptz,uuid[])']
  LOOP
    IF to_regprocedure(v_f) IS NULL THEN
      RAISE EXCEPTION 'PÓS: % ausente', v_f;
    END IF;
    IF has_function_privilege('anon', v_f, 'EXECUTE') OR has_function_privilege('public', v_f, 'EXECUTE')
       OR has_function_privilege('authenticated', v_f, 'EXECUTE')
       OR has_function_privilege('service_role', v_f, 'EXECUTE') THEN
      RAISE EXCEPTION 'PÓS: % executável fora do dono', v_f;
    END IF;
    IF (SELECT p.prosecdef FROM pg_proc p WHERE p.oid = to_regprocedure(v_f)) THEN
      RAISE EXCEPTION 'PÓS: % deveria ser SECURITY INVOKER', v_f;
    END IF;
  END LOOP;
END
$post$;
