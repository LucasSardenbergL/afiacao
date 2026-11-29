-- ============================================================
-- Crédito-IA rodada 2 · PR 3 — a ficha numa passada só e o lote de aprovação que sobrevive ao 57014.
--
-- O problema (prod, psql-ro 2026-11-29):
--  * public.credito_ficha lia os pares do grupo 5× e fin_contas_receber 4×; duas dessas leituras
--    juntavam public.v_titulo_baixas, que NÃO empurra o filtro: cada uso materializa o
--    fin_movimentacoes inteiro (~120 mil linhas, ~1,1 s medido com EXPLAIN ANALYZE). ≈ 2,5 s por ficha.
--  * credito_aprovar_proposta recalcula a ficha; o lote aprova id a id ⇒ com o statement_timeout de
--    8 s do authenticated, cabiam ~3 por chamada — por isso o front manda blocos de 3.
--  * WHEN OTHERS não captura query_canceled (57014): o timeout desfazia o lote INTEIRO e nada do
--    bloco ficava aprovado (a lição da redução 5b).
--
-- O que muda:
--  * credito_ficha: os pares UMA vez (arrays), os títulos não cancelados do grupo e as baixas de
--    título deles UMA vez (MATERIALIZED), e os 4 agregados saem do mesmo conjunto, cada um com o
--    predicado exato de antes. A saída é IDÊNTICA (provado contra a ficha antiga, diferencial com
--    dados aleatórios); a view de baixas é usada 1× em vez de 2× (não é espelhada: nada a derivar).
--  * credito_aprovar_propostas_lote: ramo `query_canceled` antes do WHEN OTHERS — desfaz só o id em
--    voo, mantém os já aprovados e devolve `interrompido` + `pendentes` (na ordem de entrada) para o
--    front reenviar. Gate, limite de 50 e ordem de lock por raiz intactos.
--
-- Prova: db/test-credito-ficha-lote.sh (PG17, migration real, diferencial + 57014 real, falsificação).
-- Reversão: re-aplicar os 2 corpos de prod (md5 prosrc abaixo). ACL preservado (CREATE OR REPLACE).
-- ============================================================

DO $guarda$
DECLARE
  r record;
  v_md5 text;
BEGIN
  FOR r IN SELECT * FROM (VALUES
      ('public.credito_ficha(uuid)',                         '5ccf05740093f97b730bef9d408a9a1f', 'a9b7dfc2c5069a92fc88088e5fa6df07'),
      ('public.credito_aprovar_propostas_lote(uuid[],text)', '38c42ca0f28e979d6f98eafd0c527ce1', 'e91651c24fbf9baea37ced0c02eb8b2d')
    ) v(fn, prod, novo) LOOP
    SELECT md5(prosrc) INTO v_md5 FROM pg_proc WHERE oid = to_regprocedure(r.fn);
    IF v_md5 IS NULL OR v_md5 NOT IN (r.prod, r.novo) THEN
      RAISE EXCEPTION 'GUARDA credito-ficha-lote: % ausente ou divergente do pre-flight (md5 %)', r.fn, v_md5;
    END IF;
  END LOOP;
END
$guarda$;

CREATE OR REPLACE FUNCTION public.credito_ficha(p_raiz uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_hoje date := (now() AT TIME ZONE 'America/Sao_Paulo')::date;
  v_motivos text[] := ARRAY[]::text[];
  v_pares jsonb;
  v_sync jsonb := '{}'::jsonb;
  v_sync_ok boolean := true;
  v_sync_ok_todas boolean := true;
  v_co text;
  v_h numeric;
  v_n_co integer;
  v_s jsonb;
  v_fat numeric;
  v_fat_n integer;
  v_fat_indet boolean;
  v_cm numeric;
  v_hist_n integer;
  v_prim date;
  v_estado text;
  v_pg_n integer;
  v_p50 numeric;
  v_p80 numeric;
  v_pct numeric;
  v_honrado integer;
  v_sem_baixa integer;
  v_doc text;
  v_d text;
  v_cands text[];
  v_vig text;
  v_sit text;
  v_cad text;
  v_lim record;
  v_evid boolean;
  v_teto_lim numeric;
  v_teto_prazo integer;
  v_par_co text[];
  v_par_cod bigint[];
  v_risco_forcado text;
BEGIN
  IF p_raiz IS NULL THEN
    RAISE EXCEPTION 'credito_ficha: raiz obrigatória' USING ERRCODE = '22023';
  END IF;
  IF EXISTS (SELECT 1 FROM public.customer_canonical_alias a
              WHERE a.alias_user_id = p_raiz AND a.status = 'active') THEN
    RAISE EXCEPTION 'credito_ficha: % é alias, não raiz', p_raiz USING ERRCODE = '22023';
  END IF;

  -- rodada 2 PR 3: os pares do grupo UMA vez (antes: 5 chamadas à função de pares)
  SELECT array_agg(g.company ORDER BY g.company, g.omie_codigo_cliente),
         array_agg(g.omie_codigo_cliente ORDER BY g.company, g.omie_codigo_cliente)
    INTO v_par_co, v_par_cod
    FROM (SELECT DISTINCT g.company, g.omie_codigo_cliente FROM public.credito_grupo_pares(p_raiz) g) g;
  SELECT jsonb_object_agg(x.company, x.n) INTO v_pares
    FROM (SELECT p.company, count(*) AS n FROM unnest(v_par_co, v_par_cod) AS p(company, codigo)
           GROUP BY p.company) x;
  IF v_pares IS NULL THEN
    RAISE EXCEPTION 'credito_ficha: grupo sem par Omie comprovado' USING ERRCODE = '22023';
  END IF;

  -- frescor do CR por empresa (> 48 h ou ausente ⇒ defasado); "todas" = as 3 (prova de novo)
  FOREACH v_co IN ARRAY ARRAY['oben','colacor','colacor_sc'] LOOP
    SELECT round((extract(epoch FROM now() - max(s.last_sync_at)) / 3600)::numeric, 1) INTO v_h
      FROM public.sync_state s
     WHERE s.account = v_co AND s.entity_type = 'fin_cr_incremental_ok';
    v_n_co := COALESCE((v_pares ->> v_co)::integer, 0);
    v_sync := v_sync || jsonb_build_object(v_co, jsonb_build_object('horas', v_h, 'fresco', COALESCE(v_h <= 48, false)));
    IF NOT COALESCE(v_h <= 48, false) THEN
      v_sync_ok_todas := false;
      IF v_n_co > 0 THEN
        v_sync_ok := false;
        v_motivos := v_motivos || ('sync_defasado:' || v_co);
      END IF;
    END IF;
  END LOOP;

  v_s := private.credito_sinais_grupo(p_raiz);
  IF v_s ->> 'em_aberto_brl' IS NULL THEN
    v_motivos := v_motivos || 'exposicao_indeterminada'::text;
  END IF;

  -- rodada 2 PR 3: UMA passada. Os títulos não cancelados do grupo e as baixas de título deles são
  -- lidos uma vez (MATERIALIZED) e cada agregado da ficha antiga sai do mesmo conjunto, com o MESMO
  -- predicado de antes: faturamento (180 d, 1.01.*, presente no Omie), histórico (tudo), parcelas
  -- pagas (365 d de baixa, a mais recente por lançamento) e recebidos sem baixa. Equivalência provada
  -- contra a ficha antiga em db/test-credito-ficha-lote.sh (diferencial com dados aleatórios).
  WITH f AS MATERIALIZED (
    SELECT f.company, f.omie_codigo_lancamento, f.status_titulo, f.data_emissao, f.data_vencimento,
           f.valor_documento, f.ausente_omie_desde, f.categoria_codigo
      FROM unnest(v_par_co, v_par_cod) AS p(company, codigo)
      JOIN public.fin_contas_receber f ON f.company = p.company AND f.omie_codigo_cliente = p.codigo
     WHERE f.status_titulo IS DISTINCT FROM 'CANCELADO'
  ), b AS MATERIALIZED (
    SELECT b.company, b.omie_codigo_lancamento, b.data_baixa_final
      FROM public.v_titulo_baixas b
     WHERE b.tipo = 'CR' AND b.origem_baixa = 'titulo' AND b.data_baixa_final IS NOT NULL
       AND (b.company, b.omie_codigo_lancamento) IN
           (SELECT f.company, f.omie_codigo_lancamento FROM f WHERE f.status_titulo = 'RECEBIDO')
  ), fat AS (
    SELECT count(*) FILTER (WHERE f.data_emissao > v_hoje - 180 AND f.data_emissao <= v_hoje) AS n,
           sum(f.valor_documento) FILTER (WHERE f.data_emissao > v_hoje - 180 AND f.data_emissao <= v_hoje) AS v,
           COALESCE(bool_or(f.data_emissao IS NULL
                            OR (f.data_emissao > v_hoje - 180 AND f.valor_documento IS NULL)), false) AS indet
      FROM f
     WHERE f.ausente_omie_desde IS NULL AND f.categoria_codigo LIKE '1.01.%'
  ), hist AS (
    SELECT count(*) AS n, min(f.data_emissao) AS prim FROM f
  ), parc AS (
    SELECT DISTINCT ON (f.company, f.omie_codigo_lancamento)
           f.valor_documento, f.data_vencimento, f.data_emissao, b.data_baixa_final,
           (b.data_baixa_final::date - f.data_vencimento) AS atraso
      FROM f
      JOIN b ON b.company = f.company AND b.omie_codigo_lancamento = f.omie_codigo_lancamento
     WHERE f.status_titulo = 'RECEBIDO'
       AND b.data_baixa_final::date >= v_hoje - 365
       AND f.data_vencimento IS NOT NULL
     ORDER BY f.company, f.omie_codigo_lancamento, b.data_baixa_final DESC
  ), pg AS (
    SELECT count(*) AS n,
           round(percentile_cont(0.5) WITHIN GROUP (ORDER BY atraso)::numeric, 1) AS p50,
           round(percentile_cont(0.8) WITHIN GROUP (ORDER BY atraso)::numeric, 1) AS p80,
           CASE WHEN COALESCE(sum(valor_documento), 0) > 0 AND NOT bool_or(valor_documento IS NULL)
                -- 0 parcela atrasada ENTRE parcelas observadas é zero observado (o FILTER vazio dá NULL)
                THEN round(COALESCE(sum(valor_documento) FILTER (WHERE atraso > 5), 0) / sum(valor_documento), 4) END AS pct,
           max(data_vencimento - data_emissao) FILTER (WHERE atraso <= 5 AND data_emissao IS NOT NULL) AS honrado
      FROM parc
  ), sb AS (
    SELECT count(*) AS n FROM f
     WHERE f.status_titulo = 'RECEBIDO'
       AND NOT EXISTS (SELECT 1 FROM b WHERE b.company = f.company AND b.omie_codigo_lancamento = f.omie_codigo_lancamento)
  )
  SELECT fat.n, fat.v, fat.indet, hist.n, hist.prim, pg.n, pg.p50, pg.p80, pg.pct, pg.honrado, sb.n
    INTO v_fat_n, v_fat, v_fat_indet, v_hist_n, v_prim, v_pg_n, v_p50, v_p80, v_pct, v_honrado, v_sem_baixa
    FROM fat, hist, pg, sb;
  IF v_fat_indet THEN
    v_fat := NULL;
    v_motivos := v_motivos || 'faturamento_indeterminado'::text;
  ELSE
    v_fat := COALESCE(v_fat, 0);   -- 0 título na janela com fonte íntegra é zero observado
  END IF;
  v_cm := CASE WHEN v_fat IS NULL THEN NULL ELSE round(v_fat / 6, 2) END;

  v_estado := CASE
    WHEN v_hist_n = 0 AND v_sync_ok_todas THEN 'novo_comprovado'
    WHEN v_cm IS NOT NULL AND v_cm > 0 THEN 'com_historico'
    ELSE 'historico_inconclusivo' END;

  IF COALESCE(v_pg_n, 0) = 0 THEN
    v_motivos := v_motivos || 'sem_pagamento_observado'::text;
  ELSIF v_pct IS NULL THEN
    v_motivos := v_motivos || 'valor_pago_indeterminado'::text;
  END IF;

  -- situação cadastral da raiz (lote PUBLICADO do Radar; ausência é ausência, não "ativa")
  -- espelho de cliente_situacao_receita (20261030000642): lote PUBLICADO = situação aplicada no
  -- fechamento VIGENTE (reprocessamento troca finalizado_em); CNPJ só-dígitos ∪ alfanumérico.
  SELECT p.document INTO v_doc FROM public.profiles p WHERE p.user_id = p_raiz LIMIT 1;
  SELECT max(i.mes_referencia) INTO v_vig FROM public.radar_ingest_state i
   WHERE i.status = 'complete'
     AND i.situacao_aplicada_fechamento IS NOT NULL
     AND i.situacao_aplicada_fechamento = i.finalizado_em;
  v_d := btrim(upper(COALESCE(v_doc, '')));
  SELECT array_agg(DISTINCT c) INTO v_cands
    FROM (SELECT regexp_replace(COALESCE(v_doc, ''), '[^0-9]', '', 'g') AS c
          UNION ALL
          SELECT regexp_replace(v_d, '[-./]', '', 'g')
           WHERE v_d ~ '^[0-9A-Z]{12}[0-9]{2}$'
              OR v_d ~ '^[0-9A-Z]{2}[.][0-9A-Z]{3}[.][0-9A-Z]{3}/[0-9A-Z]{4}-[0-9]{2}$') x
   WHERE c ~ '^[0-9A-Z]{12}[0-9]{2}$';
  IF v_d = '' THEN
    v_cad := 'sem_documento';
  ELSIF v_cands IS NULL THEN
    v_cad := 'sem_cnpj';
  ELSIF v_vig IS NULL THEN
    v_cad := 'sem_dado';
  ELSE
    SELECT s.situacao INTO v_sit FROM public.radar_situacao_cadastral s
     WHERE s.cnpj = ANY (v_cands) AND s.lote <= v_vig ORDER BY s.lote DESC, s.cnpj LIMIT 1;
    v_cad := CASE WHEN v_sit IS NULL THEN 'sem_dado'
                  WHEN v_sit IN ('03','04','08') THEN 'irregular'
                  WHEN v_sit = '02' THEN 'ativa'
                  ELSE 'outra' END;
  END IF;

  SELECT l.versao, l.limite_brl, l.prazo_max_dias, l.risco INTO v_lim
    FROM public.credito_limite l WHERE l.grupo_user_id = p_raiz;

  -- evidência suficiente: fonte fresca, exposição conhecida e, para quem tem histórico, compra média
  -- e pagamento observados. O "novo" já exige as 3 empresas em dia na própria definição.
  v_evid := v_sync_ok
            AND (v_s ->> 'em_aberto_brl') IS NOT NULL
            AND (v_estado = 'novo_comprovado'
                 OR (v_estado = 'com_historico' AND COALESCE(v_pg_n, 0) > 0 AND v_pct IS NOT NULL));

  -- tetos e risco forçado — a política inteira num lugar (a edge e o writer leem DAQUI)
  IF v_s ->> 'piso_estado' <> 'livre' THEN
    v_teto_lim := 0; v_teto_prazo := 0; v_risco_forcado := 'alto';
  ELSIF v_estado = 'historico_inconclusivo' THEN
    v_teto_lim := 0; v_teto_prazo := 0; v_risco_forcado := 'sem_evidencia';
  ELSE
    IF v_estado = 'novo_comprovado' THEN
      v_teto_lim := 5000; v_teto_prazo := 28;
    ELSE
      v_teto_lim := floor(3 * v_cm / 100) * 100;
      v_teto_prazo := private.credito_teto_prazo(v_honrado);
    END IF;
    v_risco_forcado := CASE WHEN v_cad = 'irregular' THEN 'alto'
                            WHEN NOT v_evid THEN 'sem_evidencia' END;
  END IF;

  RETURN jsonb_build_object(
    'versao_ficha', 1,
    'raiz', p_raiz,
    'assinatura', public.credito_grupo_assinatura(p_raiz),
    'limite_versao_base', v_lim.versao,
    'calculada_em', now(),
    'hoje_sp', v_hoje,
    'pares', v_pares,
    'sync', v_sync,
    'piso_estado', v_s ->> 'piso_estado',
    'n_titulos_vencidos_60d', (v_s ->> 'n_titulos_vencidos_60d')::integer,
    'vencido_60d_brl', (v_s ->> 'vencido_60d_brl')::numeric,
    'n_titulos_vencidos_15d', (v_s ->> 'n_titulos_vencidos_15d')::integer,
    'vencido_15d_brl', (v_s ->> 'vencido_15d_brl')::numeric,
    'n_titulos_abertos', (v_s ->> 'n_titulos_abertos')::integer,
    'em_aberto_brl', (v_s ->> 'em_aberto_brl')::numeric,
    'faturamento_180d_brl', v_fat,
    'n_titulos_180d', v_fat_n,
    'compra_media_mensal_brl', v_cm,
    'estado_historico', v_estado,
    'n_titulos_historico', v_hist_n,
    'antiguidade_dias', CASE WHEN v_prim IS NULL THEN NULL ELSE v_hoje - v_prim END,
    'n_parcelas_pagas_365d', COALESCE(v_pg_n, 0),
    'atraso_p50_dias', v_p50,
    'atraso_p80_dias', v_p80,
    'pct_valor_atrasado', v_pct,
    'maior_prazo_honrado_dias', v_honrado,
    'n_recebidos_sem_baixa', v_sem_baixa,
    'situacao_cadastral', v_cad,
    'limite_vigente_brl', v_lim.limite_brl,
    'prazo_vigente_dias', v_lim.prazo_max_dias,
    'risco_vigente', v_lim.risco,
    'evidencia_suficiente', v_evid,
    'teto_limite_brl', v_teto_lim,
    'teto_prazo_dias', v_teto_prazo,
    'risco_forcado', v_risco_forcado,
    'motivos_ausencia', to_jsonb(v_motivos)
  );
END;
$function$;

CREATE OR REPLACE FUNCTION public.credito_aprovar_propostas_lote(p_ids uuid[], p_motivo text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_uid uuid := auth.uid();
  r record;
  v_res jsonb := '[]'::jsonb;
  v_ok integer := 0;
  v_ret jsonb;
  v_state text;
  v_msg text;
  v_feitos uuid[] := ARRAY[]::uuid[];
  v_interrompido boolean := false;
BEGIN
  IF NOT (COALESCE(private.cap_credito_escrever(v_uid), false)
          AND EXISTS (SELECT 1 FROM public.credito_aprovador a WHERE a.user_id = v_uid)) THEN
    RAISE EXCEPTION 'credito_aprovar_propostas_lote: só o aprovador de crédito decide' USING ERRCODE = '42501';
  END IF;
  IF p_ids IS NULL OR cardinality(p_ids) = 0 OR cardinality(p_ids) > 50 THEN
    RAISE EXCEPTION 'credito_aprovar_propostas_lote: de 1 a 50 ids por chamada' USING ERRCODE = '22023';
  END IF;
  -- ordem de RAIZ: dois lotes sobrepostos pegam os locks na mesma ordem (sem deadlock)
  FOR r IN SELECT DISTINCT i.id, p.grupo_user_id
             FROM unnest(p_ids) AS i(id)
             LEFT JOIN public.credito_limite_proposta p ON p.id = i.id
            WHERE i.id IS NOT NULL
            ORDER BY p.grupo_user_id NULLS LAST, i.id LOOP
    BEGIN
      v_ret := public.credito_aprovar_proposta(r.id, p_motivo);
      v_feitos := v_feitos || r.id;
      v_ok := v_ok + 1;
      v_res := v_res || jsonb_build_object('id', r.id, 'ok', true, 'versao', v_ret -> 'versao');
    EXCEPTION WHEN query_canceled THEN
      -- rodada 2 PR 3: o statement_timeout do authenticated (8 s) cancelou ESTE id. WHEN OTHERS não pega
      -- 57014 (lição da 5b): sem este ramo, o lote inteiro voltava e NADA do bloco ficava aprovado. O
      -- sub-bloco desfaz só este id; os já aprovados ficam, e o resto volta ao front como `pendentes`.
      v_interrompido := true;
      EXIT;
    WHEN OTHERS THEN
      v_feitos := v_feitos || r.id;
      -- resultado POR ID (não é teste): o erro de um não desfaz os outros; o front reconcilia
      GET STACKED DIAGNOSTICS v_state = RETURNED_SQLSTATE, v_msg = MESSAGE_TEXT;
      v_res := v_res || jsonb_build_object('id', r.id, 'ok', false, 'sqlstate', v_state, 'erro', left(v_msg, 300));
    END;
  END LOOP;
  RETURN jsonb_build_object('aprovadas', v_ok, 'resultados', v_res, 'interrompido', v_interrompido,
    -- na ordem de entrada, sem repetir, os ids que este lote não chegou a decidir
    'pendentes', COALESCE((SELECT jsonb_agg(x.id ORDER BY x.ord)
                             FROM (SELECT DISTINCT ON (i.id) i.id, i.ord
                                     FROM unnest(p_ids) WITH ORDINALITY AS i(id, ord)
                                    WHERE i.id IS NOT NULL AND NOT (i.id = ANY (v_feitos))
                                    ORDER BY i.id, i.ord) x), '[]'::jsonb));
END;
$function$;

DO $pos$
DECLARE
  v_src text;
BEGIN
  SELECT prosrc INTO v_src FROM pg_proc WHERE oid = to_regprocedure('public.credito_ficha(uuid)');
  IF (length(v_src) - length(replace(v_src, 'v_titulo_baixas', ''))) / length('v_titulo_baixas') <> 1
     OR (length(v_src) - length(replace(v_src, 'credito_grupo_pares', ''))) / length('credito_grupo_pares') <> 1 THEN
    RAISE EXCEPTION 'POS FALHOU: credito_ficha não está numa passada (view de baixas e pares 1× cada)';
  END IF;
  SELECT prosrc INTO v_src FROM pg_proc WHERE oid = to_regprocedure('public.credito_aprovar_propostas_lote(uuid[],text)');
  IF position('WHEN query_canceled' IN v_src) = 0 OR position('pendentes' IN v_src) = 0 THEN
    RAISE EXCEPTION 'POS FALHOU: lote sem o ramo de 57014';
  END IF;
  IF NOT has_function_privilege('authenticated', 'public.credito_aprovar_propostas_lote(uuid[],text)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.credito_aprovar_propostas_lote(uuid[],text)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public.credito_ficha(uuid)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.credito_ficha(uuid)', 'EXECUTE') THEN
    RAISE EXCEPTION 'POS FALHOU: ACL mudou (lote: só authenticated; ficha: fechada a anon/authenticated)';
  END IF;
  RAISE NOTICE 'credito-ficha-lote: OK';
END
$pos$;
