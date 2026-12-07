-- ============================================================================================================
-- Giro de corante, Fase 2, PR 6 (A2): o estimador marca 'projetada' quando a origem projeta com taxa emprestada.
--
-- Spec: docs/superpowers/specs/2026-12-05-giro-corante-fase2-design.md §10 e §11 item 6. Histórico:
-- docs/historico/giro-corante-fase2.md §PR 6.
--
-- Uma origem nova (M02) com menos de 30 dias cobertos não tem taxa própria: o estimador já projeta a lacuna dela com a
-- média das outras origens para o mesmo WP. Até aqui o estado só virava 'projetada' por lacuna longa. Com esta
-- migration, projetar com a taxa de OUTRA origem também marca 'projetada' e acrescenta o motivo
-- 'taxa_de_outra_origem': é estimativa, não medida.
--
-- Nada mais muda. O destino do canister na desativação formal (descartado sai do total e deixa o WP desconhecido;
-- transferido vai para a sobra) já entrou pela corretiva 20261205180000 (#4507, recibo db:aplicar #1796), e o corpo
-- abaixo é o dela com só este acréscimo. Com uma origem só (hoje, M01), toda taxa é própria e o resultado é idêntico
-- (paridade provada no harness, cenário M8). Nenhuma M02 é cadastrada.
--
-- PRE: md5 do corpo vivo ∈ {corretiva medida na prod em 2026-12-06 depois do apply #1796 = ed7c989c…, este}.
-- CREATE OR REPLACE preserva ACL (só o dono executa; nenhum papel de API) e atributos; a PÓS confere os dois.
-- Aplicação: `bun run db:aplicar` (sem BEGIN/COMMIT aqui: a transação é do executor).
-- ============================================================================================================

-- ── TRAVA, antes de ler: ALTER sem efeito na função viva que a PRE guarda ───────────────────────────────────────
DO $trava$
BEGIN
  IF to_regprocedure('public.tint_estoque_wp_estimado_em_interno(text, timestamptz)') IS NOT NULL THEN
    ALTER FUNCTION public.tint_estoque_wp_estimado_em_interno(text, timestamptz) STABLE;
  END IF;
END
$trava$;

-- ── PRE: md5 EXATO do corpo vivo ∈ {corretiva, este}. Ausente ou outro ABORTA ───────────────────────────────────
DO $pre$
DECLARE
  v_vivo text;
BEGIN
  SELECT md5(p.prosrc) INTO v_vivo FROM pg_catalog.pg_proc p
   WHERE p.oid = to_regprocedure('public.tint_estoque_wp_estimado_em_interno(text, timestamptz)');
  IF v_vivo IS NULL OR v_vivo NOT IN ('ed7c989c3f5898bf320f5874f9e59305', 'd16fc9b3a8e2816457b214c730a9a535') THEN
    RAISE EXCEPTION 'PRE FALHOU: tint_estoque_wp_estimado_em_interno com prosrc % (esperado o da corretiva 20261205180000)',
      COALESCE(v_vivo, 'AUSENTE');
  END IF;
END
$pre$;

-- ── Estimador ───────────────────────────────────────────────────────────────────────────────────────────────────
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

  -- Taxa diária por origem e WP (d_origem): média nos trechos cobertos dos últimos 90 dias. Com menos de 30 dias
  -- cobertos a origem não tem taxa própria e usa a média das outras origens para o WP (§10); sem nenhuma, NULL.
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
                       * tstzmultirange(tstzrange(p_agora - make_interval(days => k.taxa_janela_dias), p_agora, '[)')) AS cob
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

-- ── PÓS: corpo = este, atributos e ACL preservados, e o estimador RODA (PL/pgSQL é late-bound) ─────────────────
DO $pos$
DECLARE
  r record;
  v_r text;
BEGIN
  SELECT p.prosrc, p.prosecdef, p.provolatile, array_to_string(p.proconfig, ';') AS cfg INTO r
    FROM pg_catalog.pg_proc p
   WHERE p.oid = to_regprocedure('public.tint_estoque_wp_estimado_em_interno(text, timestamptz)');
  IF md5(r.prosrc) IS DISTINCT FROM 'd16fc9b3a8e2816457b214c730a9a535' THEN
    RAISE EXCEPTION 'POS FALHOU: o estimador não é o corpo desta migration (md5 %)', md5(r.prosrc);
  END IF;
  IF r.prosecdef OR r.provolatile <> 's' OR r.cfg IS DISTINCT FROM 'search_path=public, pg_temp' THEN
    RAISE EXCEPTION 'POS FALHOU: atributos do estimador mudaram';
  END IF;
  FOREACH v_r IN ARRAY ARRAY['anon', 'authenticated', 'service_role'] LOOP
    IF has_function_privilege(v_r, 'public.tint_estoque_wp_estimado_em_interno(text, timestamptz)', 'EXECUTE') THEN
      RAISE EXCEPTION 'POS FALHOU: % executa o estimador interno', v_r;
    END IF;
  END LOOP;
  PERFORM count(*) FROM public.tint_estoque_wp_estimado_em_interno('OBEN', now());
END
$pos$;
