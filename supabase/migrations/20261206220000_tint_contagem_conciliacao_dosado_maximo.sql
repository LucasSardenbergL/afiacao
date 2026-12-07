-- ============================================================================================================
-- Giro de corante, Fase 2: o sensor contado × estimado passa a medir o MESMO dosado que o estimador WP lê.
--
-- Desde a corretiva 20261205180000 (#4507, recibo db_aplicacoes #1796) o estimador usa, por preparação,
-- greatest(dose atual, maior já vista) (tint_estoque_wp_doses + tint_consumo_dose_maxima): editar ou apagar uma dose
-- nunca sobe a posição. O sensor (20261205140000 / 20261205203000) seguia somando o consumo BRUTO: com uma dose
-- editada, comparava o contado com um estimado diferente do que o motor lê.
--
-- Recria SÓ tint_contagem_conciliacao_em_interno, com a mesma assinatura e as mesmas colunas (o agregado, os wrappers
-- SECURITY DEFINER, as views e o ACL ficam como estão; o REPLACE preserva o ACL). O corpo é o da 20261205203000 com
-- duas mudanças:
--   1. DOSADO: o helper tint_estoque_wp_doses com o MESMO filtro do estimador (v_jan @> data AND v_cob @> data). A dose
--      editada para baixo conta pelo máximo; a dose rejeitada ou apagada na origem, que já teve máximo, continua contando
--      (o estimador a mantém). Cobertura: a data testada é a do helper (a mais tardia já vista, cortada no fim do
--      trecho), a mesma do estimador; num par medido a cobertura contém o trecho inteiro, então a escolha não muda soma.
--   2. DOSE REDATADA NA BORDA → desconhecido (motivo dose_redatada_na_borda, sem dosado nem desvio): o intervalo das
--      datas já vistas da preparação toca o trecho (t1, t2] sem caber nele. O estimador a conta em cada trecho que o
--      intervalo toca; o par não sabe de qual contagem ela é, e contá-la nos dois vizinhos esconde uma perda do mesmo
--      tamanho num deles (coerência fabricada). Na dúvida, desconhecido.
-- Prova: db/test-tint-contagem-conciliacao.sh (PG17, C e pt_BR, com falsificação; S20 e S21 novos).
-- Aplicação: `bun run db:aplicar` (sem BEGIN/COMMIT aqui: a transação é do executor).
-- Pré-flight (psql-ro, 06/12): md5 do prosrc em prod = os esperados do PRE abaixo.
-- ============================================================================================================

-- ── PRE anti-deriva: o sensor como a 20261205203000 o deixou e o helper como a 20261205180000 o deixou ─────────────
DO $pre$
DECLARE
  r record;
  v_md5 text;
BEGIN
  FOR r IN
    SELECT * FROM (VALUES
      ('public.tint_contagem_conciliacao_em_interno(text,timestamptz)', '6a7e65783fc0f78a41db10b5fc908ecf'),
      ('public.tint_estoque_wp_doses(text,text,uuid,timestamptz,timestamptz)', '0e992ad9bed89499fb425aa0d9f49e66'))
      AS t(f, md5)
  LOOP
    SELECT md5(p.prosrc) INTO v_md5 FROM pg_proc p WHERE p.oid = to_regprocedure(r.f);
    IF v_md5 IS DISTINCT FROM r.md5 THEN
      RAISE EXCEPTION 'PRE FALHOU: % com prosrc % (esperado %): outra migration recriou a função; refaça a base',
        r.f, COALESCE(v_md5, 'AUSENTE'), r.md5;
    END IF;
  END LOOP;
  IF to_regclass('public.tint_consumo_dose_maxima') IS NULL THEN
    RAISE EXCEPTION 'PRE FALHOU: tint_consumo_dose_maxima ausente (a corretiva 20261205180000 não foi aplicada)';
  END IF;
END
$pre$;

-- ── Pares por WP (só o dono executa: lido de dentro das funções SECURITY DEFINER) ────────────────────────────
-- Estados (precedência de cima para baixo):
--   primeira_contagem  → o WP não tem contagem anterior: não há par
--   desconhecido       → NF de WP sem litros ou com recebimento divergente no horizonte, livro inconsistente,
--                        leitura de canister faltando para máquina ativa, dose válida sem corante no trecho coberto,
--                        dose redatada na borda do trecho, duas contagens no mesmo instante, contagem antes do início
--                        do livro, entrada negativa ou empresa sem origem cadastrada: sem desvio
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
  v_redatada boolean;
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
    v_redatada := false;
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

      -- Dosado: o MESMO do estimador WP desde a corretiva 20261205180000 (o helper e o filtro de trecho e de cobertura
      -- do tint_estoque_wp_estimado_em_interno, palavra por palavra). Por preparação, greatest(dose atual, maior já
      -- vista), inclusive a que a origem rejeitou ou apagou depois, datada pela data mais tardia já vista (cortada no
      -- fim do trecho). Num par medido a cobertura contém o trecho inteiro, então a data testada nela não muda a soma.
      SELECT v_dos + COALESCE(sum(ds.ml), 0) INTO v_dos
        FROM public.tint_estoque_wp_doses(v_or.account, v_or.store_code, v_p.wp, v_lo, v_hi) ds
       WHERE v_jan @> ds.data_dosagem AND v_cob @> ds.data_dosagem;

      -- Dose redatada na borda: o intervalo das datas já vistas da preparação ([menor, maior], com a atual do
      -- cabeçalho) toca o trecho sem caber nele. O estimador a conta em CADA trecho que o intervalo toca (lado seguro
      -- dele); o par não sabe de qual contagem ela é, e contá-la nos dois vizinhos esconderia uma perda do mesmo tamanho
      -- num deles. Mesmo recorte de preparações do tint_estoque_wp_doses (a válida com dose atual, ou a que tem máximo).
      IF EXISTS (SELECT 1
                   FROM public.tint_consumo_preparacao p
                   LEFT JOIN public.tint_consumo_dose_maxima mx
                     ON mx.account = p.account AND mx.store_code = p.store_code AND mx.preparacao_id = p.preparacao_id
                    AND mx.tint_corante_id = v_p.wp
                   CROSS JOIN LATERAL (SELECT tstzrange(least(p.data_dosagem, mx.data_min),
                                                        greatest(p.data_dosagem, mx.data_max), '[]') AS vistas) d
                  WHERE p.account = v_or.account AND p.store_code = v_or.store_code
                    AND ((p.situacao = 'valida'
                          AND EXISTS (SELECT 1 FROM public.tint_consumo_corante c
                                       WHERE c.account = p.account AND c.store_code = p.store_code
                                         AND c.preparacao_id = p.preparacao_id AND c.tint_corante_id = v_p.wp))
                         OR mx.qtd_ml_max IS NOT NULL)
                    AND d.vistas && v_jan AND NOT (v_jan @> d.vistas)) THEN
        v_redatada := true;
      END IF;
    END LOOP;
    lacuna_horas := round(v_gap / 3600, 2);

    entradas_ml := v_l2.incorporado_ml - v_l1.incorporado_ml;
    dosado_ml := v_dos;
    IF v_sem_corante THEN
      motivos := array_append(motivos, 'dose_sem_corante'::text);
      v_desconhecido := true;
    END IF;
    IF v_redatada THEN
      motivos := array_append(motivos, 'dose_redatada_na_borda'::text);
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
      IF v_incompleto OR v_sem_corante OR v_redatada THEN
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

REVOKE ALL ON FUNCTION public.tint_contagem_conciliacao_em_interno(text, timestamptz)
  FROM PUBLIC, anon, authenticated, service_role;

-- ── PÓS: a função mudou, segue só do dono e INVOKER, e EXECUTA (pares e agregado) em toda empresa com depósito ──
-- Em 06/12 prod tem 0 contagens: o laço por par não roda aqui; o corpo dele é provado EXECUTANDO no PG17.
DO $post$
DECLARE
  v_f text := 'public.tint_contagem_conciliacao_em_interno(text,timestamptz)';
  v_md5 text;
  v_e text;
  v_n bigint;
BEGIN
  IF to_regprocedure(v_f) IS NULL THEN
    RAISE EXCEPTION 'PÓS: % ausente', v_f;
  END IF;
  SELECT md5(p.prosrc) INTO v_md5 FROM pg_proc p WHERE p.oid = to_regprocedure(v_f);
  IF v_md5 = '6a7e65783fc0f78a41db10b5fc908ecf' THEN
    RAISE EXCEPTION 'PÓS: % não foi recriada (prosrc igual ao da 20261205203000)', v_f;
  END IF;
  IF has_function_privilege('anon', v_f, 'EXECUTE') OR has_function_privilege('public', v_f, 'EXECUTE')
     OR has_function_privilege('authenticated', v_f, 'EXECUTE')
     OR has_function_privilege('service_role', v_f, 'EXECUTE') THEN
    RAISE EXCEPTION 'PÓS: % executável fora do dono', v_f;
  END IF;
  IF (SELECT p.prosecdef FROM pg_proc p WHERE p.oid = to_regprocedure(v_f)) THEN
    RAISE EXCEPTION 'PÓS: % deveria ser SECURITY INVOKER', v_f;
  END IF;
  FOR v_e IN SELECT DISTINCT d.empresa FROM public.tint_estoque_deposito d ORDER BY 1 LOOP
    SELECT count(*) INTO v_n FROM public.tint_contagem_conciliacao_em_interno(v_e, now());
    SELECT count(*) INTO v_n FROM public.tint_contagem_conciliacao_agregado_em_interno(v_e, now());
  END LOOP;
END
$post$;
