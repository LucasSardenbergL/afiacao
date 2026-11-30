-- ============================================================
-- Crédito-IA rodada 2 · PR 5 — pacote P de calibração e UX.
--
-- Medido na 1ª leva (prod, psql-ro 2026-11-29):
--  * 16 grupos com risco BAIXO e limite 0: 12 porque floor(3 × compra média / 100) × 100 = 0 quando
--    a compra média < R$ 33,34; 4 porque a IA propôs R$ 70–85 e o degrau de R$ 100 arredondou a 0.
--  * maior_prazo_honrado_dias ≤ 0 (20 negativos, 124 zeros) é venda à vista/antecipada — não prova
--    prazo — e caía no degrau 7 como se fosse evidência ruim.
--  * a fila de /credito/limites recusava o status `aplicada_auto_reducao` (a trilha da redução 5b
--    ficava invisível na tela).
--  * proposta presa pela guarda `ficha_superada` (6 das 9 pendentes) espera 7 d pela reavaliação.
--
-- O que muda:
--  * credito_ficha (sobre o corpo do PR 3 — a guarda exige o PR 3 aplicado):
--    - prazo honrado ≤ 0 ⇒ ausente (NULL ⇒ a regra do ausente: degrau 28);
--    - teto 0 com evidência suficiente e cadastro não irregular ⇒ R$ 100 (um degrau). O piso de
--      inadimplência (teto 0/alto) e o risco forçado continuam valendo por cima.
--  * credito_fila_propostas aceita `aplicada_auto_reducao`.
--  * credito_reavaliar_grupo(raiz): só o aprovador; recoloca a raiz na fila do laço da IA (zera a
--    data da última proposta e o backoff). Não escreve limite nem proposta; a IA re-propõe e a
--    pendente velha sai como expirada, como em toda reavaliação.
--
-- Fora daqui (declarado): a IA propor R$ 70–85 e o degrau arredondar a 0 é trava da EDGE
-- (credito-ia-avaliar, aplicarTravas) — fica para decisão do founder (arredondar para cima até o teto?).
--
-- Prova: db/test-credito-pacote-p.sh (PG17, migration real, falsificação, 2 locales).
-- Reversão: re-aplicar o corpo da ficha do PR 3 e o da fila de prod (md5 abaixo); DROP da RPC nova.
-- ============================================================

DO $guarda$
DECLARE
  r record;
  v_md5 text;
BEGIN
  FOR r IN SELECT * FROM (VALUES
      ('public.credito_ficha(uuid)',            'a9b7dfc2c5069a92fc88088e5fa6df07', '5a51def99f33206812bca5e3ee3542fa'),
      ('public.credito_fila_propostas(text)',   '1101d6490880c9d1158ec17b0f8679ca', '818a27a349db890edc9daae1112eeddb')
    ) v(fn, base, novo) LOOP
    SELECT md5(prosrc) INTO v_md5 FROM pg_proc WHERE oid = to_regprocedure(r.fn);
    IF v_md5 IS NULL OR v_md5 NOT IN (r.base, r.novo) THEN
      RAISE EXCEPTION 'GUARDA credito-pacote-p: % ausente ou divergente (md5 %) — a ficha exige o PR 3 (20261129220000) aplicado', r.fn, v_md5;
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

  -- rodada 2 PR 5: prazo honrado ≤ 0 é AUSENTE, não "honrou 0 dia". Vencimento no dia da emissão
  -- (ou antes) é venda à vista/antecipada: não prova prazo nenhum. Antes caía no degrau 7 como se
  -- fosse evidência ruim (20 negativos e 124 zeros na 1ª leva); agora segue a regra do ausente.
  IF v_honrado <= 0 THEN
    v_honrado := NULL;
  END IF;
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
      -- rodada 2 PR 5: compra média < R$ 33,34 dava teto 0 a cliente com histórico e risco baixo (12 dos
      -- 16 grupos "baixo com limite 0" da 1ª leva). Piso de UM degrau (R$ 100) só com evidência
      -- suficiente e cadastro não irregular; o risco forçado e o piso de inadimplência seguem por cima.
      IF v_teto_lim = 0 AND v_evid AND v_cad IS DISTINCT FROM 'irregular' THEN
        v_teto_lim := 100;
      END IF;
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

CREATE OR REPLACE FUNCTION public.credito_fila_propostas(p_status text DEFAULT 'pendente'::text)
 RETURNS TABLE(id uuid, grupo_user_id uuid, nome text, documento text, status text, limite_sugerido_brl numeric, prazo_max_dias integer, risco text, confianca numeric, ficha jsonb, saida_ia jsonb, travas jsonb, modelo text, versao_politica text, ficha_calculada_em timestamp with time zone, created_at timestamp with time zone, decidido_em timestamp with time zone, motivo_decisao text, limite_vigente_brl numeric, prazo_vigente_dias integer, versao_vigente integer)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
BEGIN
  IF NOT COALESCE(public.pode_ver_carteira_completa((SELECT auth.uid())), false) THEN
    RAISE EXCEPTION 'credito_fila_propostas: só gestor/master' USING ERRCODE = '42501';
  END IF;
  IF p_status IS NULL OR p_status NOT IN ('pendente','aprovada','recusada','expirada','aplicada_auto_reducao') THEN
    RAISE EXCEPTION 'credito_fila_propostas: status inválido' USING ERRCODE = '22023';
  END IF;
  RETURN QUERY
  SELECT p.id, p.grupo_user_id,
         (SELECT COALESCE(NULLIF(btrim(pr.razao_social), ''), pr.name) FROM public.profiles pr
           WHERE pr.user_id = p.grupo_user_id LIMIT 1),
         (SELECT pr.document FROM public.profiles pr WHERE pr.user_id = p.grupo_user_id LIMIT 1),
         p.status, p.limite_sugerido_brl, p.prazo_max_dias, p.risco, p.confianca,
         p.ficha, p.saida_ia, p.travas, p.modelo, p.versao_politica,
         p.ficha_calculada_em, p.created_at, p.decidido_em, p.motivo_decisao,
         l.limite_brl, l.prazo_max_dias, l.versao
    FROM public.credito_limite_proposta p
    LEFT JOIN public.credito_limite l ON l.grupo_user_id = p.grupo_user_id
   WHERE p.status = p_status
   ORDER BY p.created_at DESC, p.id;
END;
$function$;

-- recoloca a raiz na fila do laço da IA (o botão "Reavaliar este grupo" de /credito/limites)
CREATE OR REPLACE FUNCTION public.credito_reavaliar_grupo(p_raiz uuid)
RETURNS jsonb
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_n integer;
BEGIN
  IF NOT (COALESCE(private.cap_credito_escrever(v_uid), false)
          AND EXISTS (SELECT 1 FROM public.credito_aprovador a WHERE a.user_id = v_uid)) THEN
    RAISE EXCEPTION 'credito_reavaliar_grupo: só o aprovador de crédito decide' USING ERRCODE = '42501';
  END IF;
  IF p_raiz IS NULL THEN
    RAISE EXCEPTION 'credito_reavaliar_grupo: raiz obrigatória' USING ERRCODE = '22023';
  END IF;
  -- mesma fila do registro e da aprovação; a reivindicação VIVA da edge não é tocada
  PERFORM pg_advisory_xact_lock(hashtextextended('credito_grupo:' || p_raiz::text, 0));
  UPDATE public.credito_avaliacao
     SET ultima_proposta_em = NULL, proxima_tentativa_em = NULL, tentativas = 0
   WHERE raiz = p_raiz AND (token IS NULL OR reivindicada_ate IS NULL OR reivindicada_ate < now());
  GET DIAGNOSTICS v_n = ROW_COUNT;
  RETURN jsonb_build_object('raiz', p_raiz, 'recolocada', v_n = 1,
    'motivo', CASE WHEN v_n = 1 THEN NULL
                   WHEN EXISTS (SELECT 1 FROM public.credito_avaliacao WHERE raiz = p_raiz) THEN 'em_avaliacao_agora'
                   ELSE 'sem_avaliacao' END);
END;
$$;
DO $acl$
DECLARE
  g record;
BEGIN
  REVOKE ALL ON FUNCTION public.credito_reavaliar_grupo(uuid) FROM PUBLIC, anon, service_role;
  FOR g IN SELECT DISTINCT a.grantee::regrole::text AS papel
             FROM pg_proc p CROSS JOIN LATERAL aclexplode(p.proacl) a
            WHERE p.oid = 'public.credito_reavaliar_grupo(uuid)'::regprocedure
              AND a.grantee <> 0 AND a.grantee <> p.proowner AND a.grantee::regrole::text <> 'authenticated' LOOP
    EXECUTE format('REVOKE ALL ON FUNCTION public.credito_reavaliar_grupo(uuid) FROM %s', g.papel);
  END LOOP;
  GRANT EXECUTE ON FUNCTION public.credito_reavaliar_grupo(uuid) TO authenticated;
END
$acl$;

DO $pos$
DECLARE
  g text;
BEGIN
  IF position('v_honrado := NULL' IN (SELECT prosrc FROM pg_proc WHERE oid = 'public.credito_ficha(uuid)'::regprocedure)) = 0
     OR position('v_teto_lim := 100' IN (SELECT prosrc FROM pg_proc WHERE oid = 'public.credito_ficha(uuid)'::regprocedure)) = 0
     OR position('aplicada_auto_reducao' IN (SELECT prosrc FROM pg_proc WHERE oid = 'public.credito_fila_propostas(text)'::regprocedure)) = 0 THEN
    RAISE EXCEPTION 'POS FALHOU: algum corpo não carrega o delta do pacote P';
  END IF;
  FOREACH g IN ARRAY ARRAY['anon','service_role']
                     || ARRAY(SELECT rolname::text FROM pg_roles WHERE rolname LIKE 'sandbox_exec%') LOOP
    IF has_function_privilege(g, 'public.credito_reavaliar_grupo(uuid)', 'EXECUTE') THEN
      RAISE EXCEPTION 'POS FALHOU: credito_reavaliar_grupo executável por %', g;
    END IF;
  END LOOP;
  IF NOT has_function_privilege('authenticated', 'public.credito_reavaliar_grupo(uuid)', 'EXECUTE') THEN
    RAISE EXCEPTION 'POS FALHOU: authenticated (o founder pela tela) sem EXECUTE na RPC';
  END IF;
  RAISE NOTICE 'credito-pacote-p: OK';
END
$pos$;
