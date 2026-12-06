-- ============================================================================================================
-- Giro de corante, Fase 2, PR 4: sensor CONTADO × ESTIMADO (substitui o critério 2 do §11 da Fase 1).
--
-- Spec: docs/superpowers/specs/2026-12-05-giro-corante-fase2-design.md §9 (sensor), §4.3 (livro de entradas),
-- §4.4 (chegada vista na contagem), §11 item 4. Prova: db/test-tint-contagem-conciliacao.sh (PG17, com falsificação).
--
-- A cada contagem C2 (em t2) de um WP com contagem anterior C1 (em t1):
--   estimado           = C1 + entradas(t1, t2] − dosado(t1, t2]
--   desvio             = C2 − estimado
--   retirada_implicita = C1 + entradas(t1, t2] − C2
-- entradas = incorporado(t2) − incorporado(t1) do livro cronológico do PR 2, no MESMO horizonte
-- H = max(01/10, min(t1, t2 − 30 d) − 30 d). O incorporado em t2 já inclui o que C2 viu de NF pendente e o "chegou"
-- sem NF (a lata que chegou entre as contagens entra nas DUAS pontas: sem isso, C1 = 0 + 1 GL contado em C2 seria
-- deriva positiva de 3,24 L).
--
-- O sensor é CALCULADO no instante pedido (p_agora), nunca gravado: o par é reavaliado sozinho quando a cobertura do
-- trecho chega (a extração só conta pela completa_em ≤ p_agora) ou quando entra uma contagem offline intermediária
-- (o par passa a ser C1→Cmeio e Cmeio→C2). Um `nao_medido` gravado no instante da contagem viraria permanente.
--
-- Só ACRESCENTA objetos novos. Nenhum objeto do PR 2 (20261205110000) é recriado: este arquivo só CHAMA
-- tint_entrada_wp_livro, tint_estoque_wp_catalogo e tint_estoque_wp_constantes. O motor não lê nada daqui (§9: o
-- sensor não decide a compra; pede conciliação e mostra deriva). Aplicação: `bun run db:aplicar` (sem BEGIN/COMMIT
-- aqui: a transação é do executor).
--
-- Ausente ≠ zero: par sem contagem anterior, com trecho sem cobertura ou com litros desconhecidos no livro NÃO tem
-- desvio (NULL), e o estado diz por quê. Nunca "divergência 0".
-- ============================================================================================================

-- ── Constantes do veredito agregado (§9) ───────────────────────────────────────────────────────────────────
-- A tolerância por WP usa as constantes do PR 2 (tol_base_ml 50, tol_sobra_ml 405, tol_frac 10 %).
CREATE OR REPLACE FUNCTION public.tint_conciliacao_constantes()
RETURNS TABLE (retirada_min_ml numeric, wp_min integer, razao_min numeric, razao_max numeric)
LANGUAGE sql IMMUTABLE
SET search_path = public, pg_temp
AS $$
  SELECT 500::numeric,            -- WP entra na razão com retirada implícita ≥ 0,5 L
         5,                       -- menos de 5 WP assim = nao_medido
         0.90::numeric, 1.10::numeric   -- Σ dosado ÷ Σ retirada dentro da faixa = passa
$$;

-- ── Pares por WP (só o dono executa: lido de dentro das funções SECURITY DEFINER) ────────────────────────────
-- Estados (precedência de cima para baixo):
--   primeira_contagem  → o WP não tem contagem anterior: não há par
--   desconhecido       → NF de WP sem litros ou com recebimento divergente no horizonte, livro inconsistente, ou
--                        leitura de canister faltando para máquina ativa: sem entradas confiáveis, sem desvio
--   nao_medido         → algum trecho de (t1, t2] sem cobertura de alguma origem esperada: sem dosado, sem desvio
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
BEGIN
  SELECT * INTO k FROM public.tint_estoque_wp_constantes();
  IF NOT EXISTS (SELECT 1 FROM public.tint_estoque_deposito d WHERE d.empresa = p_empresa) THEN
    RETURN;
  END IF;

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

    -- Dosado e cobertura por origem: só os trechos de (t1, t2] que a origem cobriu (extração COMPLETA até p_agora).
    -- A origem vale em [ativa_desde, desativada_em); origem fora do trecho dá janela vazia (nunca tstzrange invertido).
    v_gap := 0;
    v_dos := 0;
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

      SELECT COALESCE(sum(extract(epoch FROM upper(r) - lower(r))), 0) INTO v_x
        FROM unnest(tstzmultirange(v_jan) - v_cob) r;
      v_gap := v_gap + v_x;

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
    retirada_implicita_ml := anterior_ml + entradas_ml - contado_ml;
    estimado_ml := anterior_ml + entradas_ml - dosado_ml;
    desvio_ml := contado_ml - estimado_ml;
    tolerancia_ml := greatest(
      k.tol_base_ml
        + CASE WHEN v_p.a_sobra > 0 THEN k.tol_sobra_ml ELSE 0 END
        + CASE WHEN v_p.sobra_quartos > 0 THEN k.tol_sobra_ml ELSE 0 END
        + v_p.a_resol + v_p.resol_ml,
      k.tol_frac * abs(retirada_implicita_ml));

    IF v_gap > 0 THEN
      motivos := array_append(motivos, 'cobertura_incompleta'::text);
    END IF;

    IF v_desconhecido THEN
      estado := 'desconhecido';
      entradas_ml := NULL; estimado_ml := NULL; desvio_ml := NULL; retirada_implicita_ml := NULL; tolerancia_ml := NULL;
      IF v_gap > 0 THEN
        dosado_ml := NULL;
      END IF;
    ELSIF v_gap > 0 THEN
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
  ), decl AS (
    SELECT DISTINCT c.tint_corante_id AS wp, c.wp_codigo
      FROM public.tint_estoque_wp_catalogo(p_empresa) c
     WHERE p_declarados IS NULL OR c.tint_corante_id = ANY (p_declarados)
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
    SELECT agg.*,
           CASE WHEN agg.s_ret > 0 THEN round(agg.s_dos / agg.s_ret, 4) END AS raz
      FROM agg
  )
  SELECT v.c_id, v.c_em,
         CASE WHEN v.n_exige > 0 THEN 'reprova'
              WHEN cardinality(v.decl_nao) > 0 THEN 'nao_medido'
              WHEN v.n_ret < k.wp_min THEN 'nao_medido'
              WHEN v.raz BETWEEN k.razao_min AND k.razao_max THEN 'passa'
              ELSE 'reprova' END,
         CASE WHEN v.n_exige > 0 THEN 'wp_exige_conciliacao'
              WHEN cardinality(v.decl_nao) > 0 THEN 'wp_declarado_nao_medido'
              WHEN v.n_ret < k.wp_min THEN 'poucos_wp_com_retirada'
              WHEN v.raz BETWEEN k.razao_min AND k.razao_max THEN 'razao_na_faixa'
              ELSE 'razao_fora_da_faixa' END,
         v.n, v.n_coer, v.n_exige, v.n_nao, v.decl_nao, v.n_ret, v.s_dos, v.s_ret, v.raz
    FROM v CROSS JOIN k
   ORDER BY v.c_em, v.c_id
$$;

-- ── Leitura para a aba: SECURITY DEFINER com gate na fronteira ──────────────────────────────────────────────
-- O livro lê pedido_compra_item (RLS master-only): como INVOKER, o funcionário veria entradas erradas (lição do PR 2).
CREATE OR REPLACE FUNCTION public.tint_contagem_conciliacao_em(p_empresa text, p_agora timestamptz)
RETURNS TABLE (
  contagem_id uuid, contado_em timestamptz, tint_corante_id uuid, wp_codigo text,
  contagem_anterior_id uuid, contagem_anterior_em timestamptz,
  estado text, lado text, motivos text[],
  anterior_ml numeric, contado_ml numeric, entradas_ml numeric, dosado_ml numeric,
  estimado_ml numeric, desvio_ml numeric, retirada_implicita_ml numeric, tolerancia_ml numeric,
  lacuna_horas numeric
)
LANGUAGE plpgsql STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF NOT (COALESCE(auth.role() = 'service_role', false)
          OR COALESCE(public.has_role(auth.uid(), 'master'::public.app_role), false)
          OR COALESCE(public.has_role(auth.uid(), 'employee'::public.app_role), false)) THEN
    RAISE EXCEPTION 'tint_contagem_conciliacao_em: sem permissão' USING ERRCODE = '42501';
  END IF;
  RETURN QUERY SELECT * FROM public.tint_contagem_conciliacao_em_interno(p_empresa, p_agora);
END
$$;

CREATE OR REPLACE FUNCTION public.tint_contagem_conciliacao_agregado_em(
  p_empresa text, p_agora timestamptz, p_declarados uuid[] DEFAULT NULL)
RETURNS TABLE (
  contagem_id uuid, contado_em timestamptz, veredito text, motivo text,
  wp_contados integer, wp_coerentes integer, wp_exige_conciliacao integer, wp_nao_medidos integer,
  declarados_nao_medidos text[], wp_com_retirada integer, dosado_ml numeric, retirada_ml numeric, razao numeric
)
LANGUAGE plpgsql STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF NOT (COALESCE(auth.role() = 'service_role', false)
          OR COALESCE(public.has_role(auth.uid(), 'master'::public.app_role), false)
          OR COALESCE(public.has_role(auth.uid(), 'employee'::public.app_role), false)) THEN
    RAISE EXCEPTION 'tint_contagem_conciliacao_agregado_em: sem permissão' USING ERRCODE = '42501';
  END IF;
  RETURN QUERY SELECT * FROM public.tint_contagem_conciliacao_agregado_em_interno(p_empresa, p_agora, p_declarados);
END
$$;

-- ── Views: onde cada par "fica" (§9), sempre no instante da leitura ──────────────────────────────────────────
-- security_invoker EXPLÍCITO: a RLS de tint_estoque_deposito (staff) e o gate das funções valem para quem lê.
CREATE OR REPLACE VIEW public.tint_contagem_conciliacao WITH (security_invoker = on) AS
  SELECT d.empresa, c.*
    FROM public.tint_estoque_deposito d
    CROSS JOIN LATERAL public.tint_contagem_conciliacao_em(d.empresa, now()) c;

CREATE OR REPLACE VIEW public.tint_contagem_conciliacao_agregado WITH (security_invoker = on) AS
  SELECT d.empresa, a.*
    FROM public.tint_estoque_deposito d
    CROSS JOIN LATERAL public.tint_contagem_conciliacao_agregado_em(d.empresa, now(), NULL) a;

-- ── ACL ────────────────────────────────────────────────────────────────────────────────────────────────────
REVOKE ALL ON FUNCTION public.tint_conciliacao_constantes() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.tint_conciliacao_constantes() TO authenticated, service_role;
-- Por dentro: só o dono (as DEFINER abaixo).
REVOKE ALL ON FUNCTION public.tint_contagem_conciliacao_em_interno(text, timestamptz)
  FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.tint_contagem_conciliacao_agregado_em_interno(text, timestamptz, uuid[])
  FROM PUBLIC, anon, authenticated, service_role;
-- Leitura com gate: staff ou service_role.
REVOKE ALL ON FUNCTION public.tint_contagem_conciliacao_em(text, timestamptz) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.tint_contagem_conciliacao_agregado_em(text, timestamptz, uuid[]) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.tint_contagem_conciliacao_em(text, timestamptz) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.tint_contagem_conciliacao_agregado_em(text, timestamptz, uuid[]) TO authenticated, service_role;
-- Views: só leitura, nunca anon.
REVOKE ALL ON public.tint_contagem_conciliacao, public.tint_contagem_conciliacao_agregado
  FROM PUBLIC, anon, authenticated, service_role;
GRANT SELECT ON public.tint_contagem_conciliacao, public.tint_contagem_conciliacao_agregado TO authenticated, service_role;

-- ── PÓS ────────────────────────────────────────────────────────────────────────────────────────────────────
DO $post$
DECLARE
  v_f text;
  v_v text;
BEGIN
  FOREACH v_f IN ARRAY ARRAY['public.tint_contagem_conciliacao_em(text,timestamptz)',
                             'public.tint_contagem_conciliacao_agregado_em(text,timestamptz,uuid[])']
  LOOP
    IF to_regprocedure(v_f) IS NULL THEN
      RAISE EXCEPTION 'PÓS: % ausente', v_f;
    END IF;
    IF has_function_privilege('anon', v_f, 'EXECUTE') OR has_function_privilege('public', v_f, 'EXECUTE')
       OR NOT has_function_privilege('authenticated', v_f, 'EXECUTE')
       OR NOT has_function_privilege('service_role', v_f, 'EXECUTE') THEN
      RAISE EXCEPTION 'PÓS: ACL errada em %', v_f;
    END IF;
    IF NOT (SELECT p.prosecdef FROM pg_proc p WHERE p.oid = to_regprocedure(v_f)) THEN
      RAISE EXCEPTION 'PÓS: % deveria ser SECURITY DEFINER', v_f;
    END IF;
  END LOOP;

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

  IF to_regprocedure('public.tint_conciliacao_constantes()') IS NULL
     OR has_function_privilege('anon', 'public.tint_conciliacao_constantes()', 'EXECUTE')
     OR has_function_privilege('public', 'public.tint_conciliacao_constantes()', 'EXECUTE') THEN
    RAISE EXCEPTION 'PÓS: tint_conciliacao_constantes ausente ou executável por anon';
  END IF;

  FOREACH v_v IN ARRAY ARRAY['tint_contagem_conciliacao', 'tint_contagem_conciliacao_agregado']
  LOOP
    IF NOT EXISTS (SELECT 1 FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
                    WHERE n.nspname = 'public' AND c.relname = v_v AND c.relkind = 'v'
                      AND 'security_invoker=on' = ANY (COALESCE(c.reloptions, '{}'::text[]))) THEN
      RAISE EXCEPTION 'PÓS: view % ausente ou sem security_invoker=on', v_v;
    END IF;
    IF has_table_privilege('anon', 'public.' || v_v, 'SELECT')
       OR has_table_privilege('authenticated', 'public.' || v_v, 'INSERT')
       OR NOT has_table_privilege('authenticated', 'public.' || v_v, 'SELECT') THEN
      RAISE EXCEPTION 'PÓS: ACL errada na view %', v_v;
    END IF;
  END LOOP;
END
$post$;
