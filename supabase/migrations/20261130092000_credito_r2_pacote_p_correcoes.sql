-- ============================================================
-- Crédito-IA rodada 2 · CORRETIVA da 20261129230000 (pacote P). Aplicar LOGO DEPOIS dela, na mesma ida
-- ao SQL Editor, e ANTES do Publish do pacote P.
--
-- Achados da revisão (Fable, 2026-11-29), corrigidos aqui (a 230000 é imutável: o repo é DR):
--  1. (BLOQUEANTE) `maior_prazo_honrado_dias ≤ 0` virava NULL e o teto seguia a regra do AUSENTE:
--     private.credito_teto_prazo(NULL) = 28, o degrau mais permissivo. Prod (psql-ro 2026-11-29): 141
--     dos 514 vigentes só compraram à vista (≤ 0) — ganhariam até 28 d de prazo na próxima proposta da
--     IA. Agora: o CAMPO continua NULL na ficha (não é "honrou 0 dia"), o TETO usa 7 (o degrau que
--     credito_teto_prazo(0) já dava) e `motivos_ausencia` ganha `prazo_honrado_nao_positivo`
--     (casa a regex da edge `^[a-z_]+(:[a-z_]+)?$`).
--  2. `credito_reavaliar_grupo` devolvia `recolocada:true` também para raiz que o laço da IA NÃO pega
--     (vigente íntegro, fora da carteira) — a pendente ficava presa e a tela dizia "recolocado". Agora,
--     depois de zerar a data/backoff, confere `private.credito_raizes_elegiveis()`; fora dela, DESFAZ o
--     reset e devolve `recolocada:false, motivo:'fora_da_fila'` (o front orienta a recusar).
--
-- Prova: db/test-credito-pacote-p.sh (PG17, migrations reais 220000 + 230000 + esta; diferencial com
-- teto 7 NULL-safe; cadastro irregular semeado; não-aprovador real M2/G ⇒ 42501; falsificação uma
-- camada por vez, 2 locales).
--  3. (2ª opinião Fable, 2026-12-01) honrado NULL COM pagamento observado (nenhuma parcela dentro de 5 d)
--     também caía no 28: agora teto 7 + motivo `prazo_nunca_honrado`. Prod: 14 vigentes; 5 com prazo > 7
--     (R$ 2.200) deixam de se reconfirmar e voltam à IA/founder.
-- Reversão: re-aplicar os 2 corpos da 230000 SEM o bloco $guarda$ (a guarda dela recusa o corpo desta).
-- ============================================================

DO $guarda$
DECLARE
  r record;
  v_md5 text;
BEGIN
  FOR r IN SELECT * FROM (VALUES
      ('public.credito_ficha(uuid)',            '5a51def99f33206812bca5e3ee3542fa', '2b710b605f4cdb3841b8d809f3900593'),
      ('public.credito_reavaliar_grupo(uuid)',  '08b5127904b75a61547ffe27a60d1c1e', 'f53b23f74eaa0c4ddfe20e431a6c0163')
    ) v(fn, base, novo) LOOP
    SELECT md5(prosrc) INTO v_md5 FROM pg_proc WHERE oid = to_regprocedure(r.fn);
    IF v_md5 IS NULL OR v_md5 NOT IN (r.base, r.novo) THEN
      RAISE EXCEPTION 'GUARDA credito-pacote-p-correcoes: % ausente ou divergente da 230000 (md5 %) — aplique antes a 20261129230000', r.fn, v_md5;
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
  v_honrado_nao_positivo boolean := false;   -- corretiva 20261130092000
  v_prazo_nunca_honrado boolean := false;    -- corretiva 20261130092000 (2ª opinião Fable)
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

  -- rodada 2 PR 5: prazo honrado ≤ 0 não é "honrou 0 dia": vencimento no dia da emissão (ou antes) é
  -- venda à vista/antecipada e não prova prazo nenhum ⇒ o CAMPO fica ausente (NULL) na ficha.
  -- Corretiva 20261130092000: mas o TETO não segue a regra do ausente (28, o mais permissivo) — quem só
  -- comprou à vista não provou prazo ⇒ teto 7 (o degrau que já tinha) e o motivo fica registrado.
  IF v_honrado <= 0 THEN
    v_honrado := NULL;
    v_honrado_nao_positivo := true;
    v_motivos := v_motivos || 'prazo_honrado_nao_positivo'::text;
  ELSIF v_honrado IS NULL AND COALESCE(v_pg_n, 0) > 0 THEN
    -- pagou, mas NENHUMA parcela dentro de 5 d de atraso: não é "sem dado de prazo" — é prazo nunca
    -- honrado. Sem isto o pior pagador caía na regra do ausente (28), o degrau mais permissivo.
    v_prazo_nunca_honrado := true;
    v_motivos := v_motivos || 'prazo_nunca_honrado'::text;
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
      v_teto_prazo := CASE WHEN v_honrado_nao_positivo OR v_prazo_nunca_honrado THEN 7 ELSE private.credito_teto_prazo(v_honrado) END;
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
-- recoloca a raiz na fila do laço da IA — e só diz que recolocou se o laço vai de fato pegá-la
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
  BEGIN
    UPDATE public.credito_avaliacao
       SET ultima_proposta_em = NULL, proxima_tentativa_em = NULL, tentativas = 0
     WHERE raiz = p_raiz AND (token IS NULL OR reivindicada_ate IS NULL OR reivindicada_ate < now());
    GET DIAGNOSTICS v_n = ROW_COUNT;
    -- corretiva 20261130092000: zerar a data não basta — vigente íntegro / fora da carteira não entra no
    -- laço. Fora da fila ⇒ desfaz o reset (o sub-bloco volta) e diz a verdade.
    IF v_n = 1 AND NOT EXISTS (SELECT 1 FROM private.credito_raizes_elegiveis() e WHERE e.raiz = p_raiz) THEN
      RAISE EXCEPTION 'credito_reavaliar_grupo: fora_da_fila' USING ERRCODE = 'CRF01';
    END IF;
  EXCEPTION WHEN SQLSTATE 'CRF01' THEN
    RETURN jsonb_build_object('raiz', p_raiz, 'recolocada', false, 'motivo', 'fora_da_fila');
  END;
  RETURN jsonb_build_object('raiz', p_raiz, 'recolocada', v_n = 1,
    'motivo', CASE WHEN v_n = 1 THEN NULL
                   WHEN EXISTS (SELECT 1 FROM public.credito_avaliacao WHERE raiz = p_raiz) THEN 'em_avaliacao_agora'
                   ELSE 'sem_avaliacao' END);
END;
$$;

DO $pos$
DECLARE
  g text;
  v_f text := (SELECT prosrc FROM pg_proc WHERE oid = 'public.credito_ficha(uuid)'::regprocedure);
BEGIN
  IF position('v_honrado_nao_positivo := true' IN v_f) = 0
     OR position('WHEN v_honrado_nao_positivo OR v_prazo_nunca_honrado THEN 7' IN v_f) = 0
     OR position('v_prazo_nunca_honrado := true' IN v_f) = 0
     OR position('prazo_honrado_nao_positivo' IN v_f) = 0
     OR position('fora_da_fila' IN (SELECT prosrc FROM pg_proc WHERE oid = 'public.credito_reavaliar_grupo(uuid)'::regprocedure)) = 0 THEN
    RAISE EXCEPTION 'POS FALHOU: algum corpo não carrega o delta da corretiva do pacote P';
  END IF;
  -- CREATE OR REPLACE preserva o ACL da 230000; re-confere
  FOREACH g IN ARRAY ARRAY['anon','service_role']
                     || ARRAY(SELECT rolname::text FROM pg_roles WHERE rolname LIKE 'sandbox_exec%') LOOP
    IF has_function_privilege(g, 'public.credito_reavaliar_grupo(uuid)', 'EXECUTE') THEN
      RAISE EXCEPTION 'POS FALHOU: credito_reavaliar_grupo executável por %', g;
    END IF;
  END LOOP;
  IF NOT has_function_privilege('authenticated', 'public.credito_reavaliar_grupo(uuid)', 'EXECUTE') THEN
    RAISE EXCEPTION 'POS FALHOU: authenticated (o founder pela tela) sem EXECUTE na RPC';
  END IF;
  RAISE NOTICE 'credito-pacote-p-correcoes: OK';
END
$pos$;
