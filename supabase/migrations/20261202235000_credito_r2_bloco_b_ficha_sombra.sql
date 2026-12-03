-- ============================================================
-- Crédito-IA rodada 2 · BLOCO B da revisão Codex retroativa (2026-12-02): motor da ficha e da sombra.
-- Recria 2 funções a partir do corpo de PROD (pg_get_functiondef via psql-ro, 2026-12-02 23:4x UTC):
--   public.credito_ficha(uuid)                         prod md5(prosrc) 2b710b605f4cdb3841b8d809f3900593
--   private.credito_sombra_avaliar(uuid,text,bigint,numeric,integer)  prod c9e700abc0d56d2ed6b3e8ca0c681c6d
--
-- Achados corrigidos (ordem de prioridade do handoff):
--  B3 (ausente ≠ zero) · ficha: faturamento 180 d / compra média = 0 sem cobertura da fonte (CR
--     defasado ou nunca sincronizado numa empresa com par) ⇒ agora NULL + motivo
--     `faturamento_sem_cobertura`. Valor POSITIVO com fonte defasada segue (é piso observado, e piso
--     subestima — teto conservador). O estado e os tetos não mudam (0 e NULL já davam
--     historico_inconclusivo); muda o número que a IA e a tela leem.
--     · sombra: `exposicao_titulos_brl` = soma parcial com `v_indet > 0` ⇒ agora NULL (a faixa já era
--     amarelo/exposicao_indeterminada; credito_sombra_decisao.exposicao_titulos_brl é NULLable e o
--     front — src/lib/credito/fila.ts usoPosPedido — já trata NULL). Idem `exposicao_reservas_brl`
--     quando há PV do grupo sem reserva da versão corrente (`v_pv_indet`; revisão Codex do diff).
--  B2 · ficha: frescor do CR comparava round(horas, 1) ≤ 48 (48h02 passava). Agora compara o
--     timestamp bruto, nas duas pontas (0 ≤ idade ≤ 48 h: sync no futuro não é cobertura); `horas`
--     segue arredondado só para exibir. Baixa com data futura não entra nas parcelas pagas.
--  B5 · ficha: baixa paga em dia COM vencimento e SEM emissão saía do max(honrado) e virava
--     `prazo_nunca_honrado`. Agora `nunca_honrado` exige 0 parcela pontual e 0 parcela sem vencimento;
--     pagamento pontual sem emissão (ou parcela sem vencimento) = `prazo_honrado_indeterminado`,
--     campo NULL e teto 7 (desconhecido não ganha o 28 do ausente — precisão > recall).
--  B4 · ficha: parcela paga sem vencimento sumia da agregação (melhorava o histórico). Agora entra com
--     atraso NULL: conta em n_parcelas_pagas_365d e deixa pct_valor_atrasado / p50 / p80 NULL
--     (⇒ `valor_pago_indeterminado`, evidência insuficiente).
--
-- Alcance medido em PROD (psql-ro 2026-12-02 23:4x UTC): 0 caso em cada achado — 0 baixa 365 d de
-- título RECEBIDO sem vencimento (B4), 0 com vencimento e sem emissão (B5), 0 título aberto com saldo
-- indeterminado (B3 sombra), CR das 3 empresas a 9–15 h (B2/B3 ficha); 686 decisões, 0
-- `exposicao_indeterminada`. Correção LATENTE: nenhuma ficha, decisão ou vigente muda hoje.
--
-- Guarda do alerta Omie: 20261202120000 e 20261202210000 conferem md5(avaliar) = c9e700ab…. Esta
-- migration muda o avaliar ⇒ RE-aplicar aquelas duas DEPOIS desta aborta na guarda (por desenho: elas
-- foram conferidas contra o corpo antigo). Na ordem do repo (DR/replay) elas rodam ANTES desta e
-- passam. Decisão (2026-12-02): aceitar e documentar, sem recriar as funções do alerta aqui.
--
-- Fora daqui (anotado no histórico): o gate dormente private.credito_avaliar_reservar grava a mesma
-- soma parcial com v_indet > 0 em credito_decisao_pedido (enforcement dormente, 0 linha); B1/B6/P2-7
-- são régua/latentes; B7 sem efeito (o writer recusa teto ausente).
--
-- Prova: db/test-credito-r2-bloco-b.sh (PG17, migrations reais; falsificação uma camada por vez com
-- controle verde na mesma invocação; LC_ALL=C e pt_BR.UTF-8).
-- Reversão: re-aplicar os 2 corpos de prod (pg_get_functiondef de antes) SEM o bloco $guarda$.
-- ACL: CREATE OR REPLACE preserva (prod: ficha = postgres + service_role; avaliar = só postgres).
-- Caminho: bun run db:aplicar (sem BEGIN/COMMIT — a transação é do executor).
-- ============================================================

DO $guarda$
DECLARE
  r record;
  v_md5 text;
BEGIN
  FOR r IN SELECT * FROM (VALUES
      ('public.credito_ficha(uuid)',                                       '2b710b605f4cdb3841b8d809f3900593', '2f1be84d8af55e580374dca523daaead'),
      ('private.credito_sombra_avaliar(uuid,text,bigint,numeric,integer)', 'c9e700abc0d56d2ed6b3e8ca0c681c6d', 'f4525db8652b1bc494f68564fd99def0')
    ) v(fn, prod, novo) LOOP
    SELECT md5(prosrc) INTO v_md5 FROM pg_proc WHERE oid = to_regprocedure(r.fn);
    IF v_md5 IS NULL OR v_md5 NOT IN (r.prod, r.novo) THEN
      RAISE EXCEPTION 'GUARDA credito-r2-bloco-b: % ausente ou divergente do pré-flight (md5 %)', r.fn, v_md5;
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
  v_fresco boolean;                          -- B2 (bloco B): timestamp bruto, não o arredondado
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
  v_prazo_indeterminado boolean := false;    -- bloco B / B4-B5: há pagamento que não se classifica
  v_pg_pontual integer;                      -- bloco B / B5: parcelas pagas em ≤ 5 d, com ou sem emissão
  v_pg_sem_venc integer;                     -- bloco B / B4: parcelas pagas sem vencimento (atraso desconhecido)
  v_pg_pontual_sem_em integer;               -- bloco B / B5: pontuais sem emissão (duração desconhecida)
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
    -- bloco B / B2: a decisão compara o TIMESTAMP bruto com 48 h; o arredondado é só exibição
    -- (antes: round(…, 1) ≤ 48 deixava passar até 48h02min59s como fresco; e last_sync_at no FUTURO,
    -- idade negativa, também passava — revisão Codex do diff, P1)
    SELECT round((extract(epoch FROM now() - max(s.last_sync_at)) / 3600)::numeric, 1),
           now() - max(s.last_sync_at) BETWEEN interval '0' AND interval '48 hours'   -- sync no futuro não é cobertura
      INTO v_h, v_fresco
      FROM public.sync_state s
     WHERE s.account = v_co AND s.entity_type = 'fin_cr_incremental_ok';
    v_fresco := COALESCE(v_fresco, false);
    v_n_co := COALESCE((v_pares ->> v_co)::integer, 0);
    v_sync := v_sync || jsonb_build_object(v_co, jsonb_build_object('horas', v_h, 'fresco', v_fresco));
    IF NOT v_fresco THEN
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
       AND b.data_baixa_final::date <= v_hoje   -- bloco B (Codex diff P2): baixa no futuro não é pagamento observado
       -- bloco B / B4: parcela sem vencimento NÃO sai (antes sumia e melhorava o histórico): entra com
       -- atraso NULL, conta como paga e deixa proporção/percentis indeterminados
     ORDER BY f.company, f.omie_codigo_lancamento, b.data_baixa_final DESC
  ), pg AS (
    SELECT count(*) AS n,
           -- bloco B / B4: percentil sobre o subconjunto classificável é otimista ⇒ NULL se faltar atraso
           CASE WHEN NOT bool_or(atraso IS NULL)
                THEN round(percentile_cont(0.5) WITHIN GROUP (ORDER BY atraso)::numeric, 1) END AS p50,
           CASE WHEN NOT bool_or(atraso IS NULL)
                THEN round(percentile_cont(0.8) WITHIN GROUP (ORDER BY atraso)::numeric, 1) END AS p80,
           CASE WHEN COALESCE(sum(valor_documento), 0) > 0 AND NOT bool_or(valor_documento IS NULL)
                     AND NOT bool_or(atraso IS NULL)
                -- 0 parcela atrasada ENTRE parcelas observadas é zero observado (o FILTER vazio dá NULL)
                THEN round(COALESCE(sum(valor_documento) FILTER (WHERE atraso > 5), 0) / sum(valor_documento), 4) END AS pct,
           max(data_vencimento - data_emissao) FILTER (WHERE atraso <= 5 AND data_emissao IS NOT NULL) AS honrado,
           count(*) FILTER (WHERE atraso <= 5) AS pontual,
           count(*) FILTER (WHERE atraso <= 5 AND data_emissao IS NULL) AS pontual_sem_em,
           count(*) FILTER (WHERE atraso IS NULL) AS sem_venc
      FROM parc
  ), sb AS (
    SELECT count(*) AS n FROM f
     WHERE f.status_titulo = 'RECEBIDO'
       AND NOT EXISTS (SELECT 1 FROM b WHERE b.company = f.company AND b.omie_codigo_lancamento = f.omie_codigo_lancamento)
  )
  SELECT fat.n, fat.v, fat.indet, hist.n, hist.prim, pg.n, pg.p50, pg.p80, pg.pct, pg.honrado, sb.n,
         pg.pontual, pg.sem_venc, pg.pontual_sem_em
    INTO v_fat_n, v_fat, v_fat_indet, v_hist_n, v_prim, v_pg_n, v_p50, v_p80, v_pct, v_honrado, v_sem_baixa,
         v_pg_pontual, v_pg_sem_venc, v_pg_pontual_sem_em
    FROM fat, hist, pg, sb;
  IF v_fat_indet THEN
    v_fat := NULL;
    v_motivos := v_motivos || 'faturamento_indeterminado'::text;
  ELSIF COALESCE(v_fat, 0) = 0 AND NOT v_sync_ok THEN
    -- bloco B / B3: zero sem cobertura não é zero (CR defasado/nunca sincronizado numa empresa com par)
    v_fat := NULL;
    v_motivos := v_motivos || 'faturamento_sem_cobertura'::text;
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
  ELSIF v_honrado IS NULL AND COALESCE(v_pg_n, 0) > 0
        AND COALESCE(v_pg_pontual, 0) = 0 AND COALESCE(v_pg_sem_venc, 0) = 0 THEN
    -- pagou, mas NENHUMA parcela dentro de 5 d de atraso: não é "sem dado de prazo" — é prazo nunca
    -- honrado. Sem isto o pior pagador caía na regra do ausente (28), o degrau mais permissivo.
    v_prazo_nunca_honrado := true;
    v_motivos := v_motivos || 'prazo_nunca_honrado'::text;
  END IF;
  -- bloco B / B5-B4: pagou em dia sem emissão (duração do prazo desconhecida) ou há parcela sem
  -- vencimento: NÃO é "nunca honrou". A duração fica desconhecida (campo NULL) e o teto segue
  -- conservador (7), porque desconhecido não ganha o 28 do ausente. Vale também no histórico misto
  -- (à vista + pontual sem emissão: o motivo do à vista não esconde o desconhecido — Codex diff P2).
  IF v_honrado IS NULL AND COALESCE(v_pg_n, 0) > 0 AND NOT v_prazo_nunca_honrado
     AND (COALESCE(v_pg_pontual_sem_em, 0) > 0 OR COALESCE(v_pg_sem_venc, 0) > 0) THEN
    v_prazo_indeterminado := true;
    v_motivos := v_motivos || 'prazo_honrado_indeterminado'::text;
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
      v_teto_prazo := CASE WHEN v_honrado_nao_positivo OR v_prazo_nunca_honrado OR v_prazo_indeterminado THEN 7 ELSE private.credito_teto_prazo(v_honrado) END;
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
$function$
;

CREATE OR REPLACE FUNCTION private.credito_sombra_avaliar(p_sales_order_id uuid, p_company text, p_codigo bigint, p_valor numeric, p_prazo_dias integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_corte date := ((now() AT TIME ZONE 'America/Sao_Paulo')::date - 60);
  v_raiz jsonb;
  v_root uuid;
  v_assin text;
  v_piso jsonb;
  v_numero_pv text;
  v_proprio numeric;          -- Σ títulos do próprio PV (NULL = vínculo não comprovável → nada sai da soma)
  v_titulos numeric;
  v_titulos_pv numeric;
  v_indet integer;
  v_piso_indet integer;
  v_venc60 integer;
  v_venc60_fora_piso integer;
  v_sync jsonb;
  v_reservas numeric := 0;
  v_pv_indet boolean := false;
  v_lim public.credito_limite%ROWTYPE;
  v_tem_lim boolean := false;
  v_pre_faixa text;           -- decisão tomada ANTES dos testes de prazo (NULL = seguir)
  v_pre_motivo text;
  v_faixa text; v_motivo text;           -- passa 1: a decisão (com prazo)
  v_faixa_sp text; v_motivo_sp text;     -- passa 2: sem os testes de prazo (calibração)
BEGIN
  IF p_sales_order_id IS NULL OR p_company IS NULL OR p_company NOT IN ('oben','colacor','colacor_sc') THEN
    RAISE EXCEPTION 'credito_sombra_avaliar: pedido/empresa inválidos' USING ERRCODE = '22023';
  END IF;
  IF p_valor IS NULL OR NOT (p_valor > 0 AND p_valor < 1e12) THEN
    RAISE EXCEPTION 'credito_sombra_avaliar: valor ausente, não positivo ou não finito' USING ERRCODE = '22023';
  END IF;

  v_raiz := public.credito_grupo_raiz(p_company, p_codigo);
  v_root := (v_raiz ->> 'raiz')::uuid;
  IF v_root IS NOT NULL THEN
    v_assin := public.credito_grupo_assinatura(v_root);
  END IF;

  v_piso := public.venda_gate_credito_grupo(p_sales_order_id, p_company, p_codigo);

  SELECT s.omie_numero_pedido INTO v_numero_pv
    FROM public.sales_orders s WHERE s.id = p_sales_order_id AND s.account = p_company;
  v_proprio := private.credito_sombra_titulos_pv(p_company, p_codigo, v_numero_pv);

  -- mesma leitura de títulos do núcleo vigente (20261124170000) + a parte do próprio PV
  WITH escopo AS (
    SELECT p_company AS company, p_codigo AS codigo
    UNION
    SELECT g.company, g.omie_codigo_cliente FROM public.credito_grupo_pares(v_root) g WHERE v_root IS NOT NULL
  )
  SELECT COALESCE(sum(f.saldo) FILTER (WHERE f.saldo > 0), 0),
         COALESCE(sum(f.saldo) FILTER (WHERE f.saldo > 0 AND v_proprio IS NOT NULL
                                          AND f.company = p_company AND f.omie_codigo_cliente = p_codigo
                                          AND f.numero_pedido = v_numero_pv), 0),
         -- saldo ausente, ou PAGTO PARCIAL sem saldo positivo (resíduo comprovado e não medido)
         count(*) FILTER (WHERE f.saldo IS NULL OR (f.status_titulo = 'PAGTO PARCIAL' AND NOT f.saldo > 0)),
         count(*) FILTER (WHERE (f.saldo IS NULL OR f.data_vencimento IS NULL)
                            AND (f.data_vencimento IS NULL OR f.data_vencimento <= v_corte)),
         count(*) FILTER (WHERE (f.saldo > 0 OR f.status_titulo = 'PAGTO PARCIAL') AND f.data_vencimento <= v_corte),
         count(*) FILTER (WHERE (f.saldo > 0 OR f.status_titulo = 'PAGTO PARCIAL') AND f.data_vencimento <= v_corte
                            AND f.status_titulo NOT IN ('A VENCER','ATRASADO','VENCE HOJE','ABERTO','VENCIDO','PARCIAL'))
    INTO v_titulos, v_titulos_pv, v_indet, v_piso_indet, v_venc60, v_venc60_fora_piso
    FROM escopo e
    JOIN public.fin_contas_receber f ON f.company = e.company AND f.omie_codigo_cliente = e.codigo
   WHERE e.codigo IS NOT NULL
     AND f.status_titulo IN ('A VENCER','ATRASADO','VENCE HOJE','ABERTO','VENCIDO','PARCIAL','PAGTO PARCIAL');
  -- só sai da soma o que o PV cobre; título próprio acima do valor avaliado continua exposição
  v_titulos := v_titulos - least(v_titulos_pv, p_valor);

  v_sync := private.credito_sombra_sync(ARRAY(
    SELECT p_company
    UNION
    SELECT g.company FROM public.credito_grupo_pares(v_root) g WHERE v_root IS NOT NULL
    ORDER BY 1));

  -- ordem: dívida comprovada → piso indeterminado → identidade → sync → limite → prazo → exposição
  IF ((v_piso ->> 'bloqueado')::boolean AND COALESCE((v_piso ->> 'titulos_comprovados')::integer, 1) > 0)
     OR v_venc60_fora_piso > 0
     OR (v_venc60 > 0 AND v_piso ->> 'motivo' <> 'excecao_valida') THEN
    v_pre_faixa := 'vermelho'; v_pre_motivo := 'piso_vencido_60d';
  ELSIF v_piso_indet > 0 OR (v_piso ->> 'bloqueado')::boolean THEN
    v_pre_faixa := 'amarelo'; v_pre_motivo := 'piso_indeterminado';
  ELSIF v_root IS NULL THEN
    v_pre_faixa := 'amarelo'; v_pre_motivo := v_raiz ->> 'motivo';
  ELSIF NOT COALESCE((v_sync ->> 'ok')::boolean, false) THEN
    v_pre_faixa := 'amarelo'; v_pre_motivo := 'sync_defasado';
  ELSE
    SELECT * INTO v_lim FROM public.credito_limite l WHERE l.grupo_user_id = v_root;
    v_tem_lim := FOUND;
    IF NOT v_tem_lim THEN
      v_pre_faixa := 'amarelo'; v_pre_motivo := 'sem_limite';
    ELSIF v_lim.grupo_assinatura IS DISTINCT FROM v_assin THEN
      v_pre_faixa := 'amarelo'; v_pre_motivo := 'grupo_mudou';
    -- rodada 2 PR 1: a frescura é a ficha aprovada OU a reconfirmação determinística da MESMA versão
    ELSIF private.credito_limite_fresco_em(v_lim.grupo_user_id, v_lim.versao, v_lim.ficha_calculada_em)
          < now() - interval '14 days' THEN
      v_pre_faixa := 'amarelo'; v_pre_motivo := 'limite_desatualizado';
    ELSIF v_lim.risco IN ('alto','sem_evidencia') THEN
      v_pre_faixa := 'amarelo'; v_pre_motivo := 'risco_' || v_lim.risco;
    END IF;
  END IF;

  IF v_root IS NOT NULL THEN
    -- reservas sombra de OUTROS PVs do grupo (par atual OU raiz gravada), pelo que ocupam HOJE:
    -- ativas, e transferidas recentes (título cancelado depois faz o residual voltar — Codex P1)
    WITH escopo AS (
      SELECT p_company AS company, p_codigo AS codigo
      UNION
      SELECT g.company, g.omie_codigo_cliente FROM public.credito_grupo_pares(v_root) g
    )
    SELECT COALESCE(sum(private.credito_sombra_residual(r.valor_brl, r.company, r.omie_codigo_cliente, r.sales_order_id)), 0)
      INTO v_reservas
      FROM public.credito_sombra_reserva r
      JOIN public.sales_orders s ON s.id = r.sales_order_id
     WHERE (r.status = 'ativa'
            OR (r.status = 'transferida' AND r.encerrada_em > now() - interval '120 days' AND s.status <> 'cancelado'))
       AND (r.grupo_user_id = v_root
            OR EXISTS (SELECT 1 FROM escopo e WHERE e.company = r.company AND e.codigo = r.omie_codigo_cliente))
       AND NOT (r.sales_order_id = p_sales_order_id AND r.company = p_company);
    -- exposição que ninguém mede (Codex P1): PV de venda do grupo (inclusive faturado e excluído no
    -- app) fora do histórico congelado, sem reserva da VERSÃO CORRENTE — ainda não avaliado, valor
    -- ilegível, ou mudou desde a reserva
    SELECT EXISTS (
      SELECT 1 FROM public.sales_orders s
        JOIN public.credito_grupo_pares(v_root) g ON g.user_id = s.customer_user_id AND g.company = s.account
        LEFT JOIN public.credito_sombra_carga k ON k.sales_order_id = s.id
       WHERE s.id <> p_sales_order_id
         AND s.status NOT IN ('cancelado','rascunho','pendente','orcamento')
         AND (k.sales_order_id IS NULL OR k.situacao <> 'historico')
         AND NOT EXISTS (
           SELECT 1 FROM public.credito_sombra_reserva r
             JOIN public.credito_sombra_decisao d ON d.id = r.decisao_id
            WHERE r.sales_order_id = s.id AND r.company = s.account
              AND r.status IN ('ativa','transferida')
              AND d.conteudo_md5 = private.credito_sombra_versao(s.id) ->> 'md5'))
      INTO v_pv_indet;
  END IF;

  FOR i IN 1..2 LOOP
    IF v_pre_faixa IS NOT NULL THEN
      v_faixa_sp := v_pre_faixa; v_motivo_sp := v_pre_motivo;
    ELSIF i = 1 AND p_prazo_dias IS NULL THEN
      v_faixa_sp := 'amarelo'; v_motivo_sp := 'prazo_ilegivel';
    ELSIF i = 1 AND p_prazo_dias > v_lim.prazo_max_dias THEN
      v_faixa_sp := 'amarelo'; v_motivo_sp := 'prazo_acima';
    ELSIF v_indet > 0 OR v_pv_indet THEN
      v_faixa_sp := 'amarelo'; v_motivo_sp := 'exposicao_indeterminada';
    ELSIF v_titulos + v_reservas + p_valor > v_lim.limite_brl THEN
      v_faixa_sp := 'amarelo'; v_motivo_sp := 'estoura_limite';
    ELSE
      v_faixa_sp := 'verde'; v_motivo_sp := 'dentro_limite';
    END IF;
    IF i = 1 THEN
      v_faixa := v_faixa_sp; v_motivo := v_motivo_sp;
    END IF;
  END LOOP;

  RETURN jsonb_build_object(
    'faixa', v_faixa, 'motivo', v_motivo,
    'faixa_sem_prazo', v_faixa_sp, 'motivo_sem_prazo', v_motivo_sp,
    'grupo_user_id', v_root, 'grupo_assinatura', v_assin,
    -- bloco B / B3: com resíduo indeterminado (saldo ausente / PAGTO PARCIAL sem saldo) a soma não é a
    -- exposição — devolve NULL, não o parcial (a faixa já era amarelo exposicao_indeterminada)
    'exposicao_titulos_brl', CASE WHEN v_indet > 0 THEN NULL ELSE v_titulos END,
    -- (Codex diff P1) PV do grupo sem reserva da versão corrente: a soma de reservas não é a ocupação
    'exposicao_reservas_brl', CASE WHEN v_pv_indet THEN NULL ELSE v_reservas END,
    'limite_brl', CASE WHEN v_tem_lim THEN v_lim.limite_brl END,
    'prazo_max_dias', CASE WHEN v_tem_lim THEN v_lim.prazo_max_dias END,
    'limite_versao', CASE WHEN v_tem_lim THEN v_lim.versao END,
    'piso', v_piso, 'sync', v_sync);
END;
$function$
;

DO $pos$
DECLARE
  r record;
BEGIN
  FOR r IN SELECT * FROM (VALUES
      ('public.credito_ficha(uuid)',                                       '2f1be84d8af55e580374dca523daaead', ARRAY['postgres','service_role']),
      ('private.credito_sombra_avaliar(uuid,text,bigint,numeric,integer)', 'f4525db8652b1bc494f68564fd99def0',  ARRAY['postgres'])
    ) v(fn, novo, quem) LOOP
    IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = to_regprocedure(r.fn)) IS DISTINCT FROM r.novo THEN
      RAISE EXCEPTION 'POS credito-r2-bloco-b: corpo de % não é o desta migration', r.fn;
    END IF;
    IF (SELECT prosecdef FROM pg_proc WHERE oid = to_regprocedure(r.fn)) IS DISTINCT FROM true THEN
      RAISE EXCEPTION 'POS credito-r2-bloco-b: % perdeu SECURITY DEFINER', r.fn;
    END IF;
    -- PUBLIC (grantee 0) e anon nunca executam; quem executa é exatamente o conjunto de prod
    IF EXISTS (SELECT 1 FROM pg_proc p, aclexplode(COALESCE(p.proacl, acldefault('f', p.proowner))) a
                WHERE p.oid = to_regprocedure(r.fn) AND a.privilege_type = 'EXECUTE'
                  AND (a.grantee = 0 OR a.grantee = (SELECT oid FROM pg_roles WHERE rolname = 'anon')))
       OR has_function_privilege('anon', r.fn, 'EXECUTE')
       OR has_function_privilege('authenticated', r.fn, 'EXECUTE') THEN
      RAISE EXCEPTION 'POS credito-r2-bloco-b: % executável por PUBLIC/anon/authenticated', r.fn;
    END IF;
    IF (SELECT array_agg(DISTINCT pg_get_userbyid(a.grantee)::text ORDER BY pg_get_userbyid(a.grantee)::text)
          FROM pg_proc p, aclexplode(COALESCE(p.proacl, acldefault('f', p.proowner))) a
         WHERE p.oid = to_regprocedure(r.fn) AND a.privilege_type = 'EXECUTE')
       IS DISTINCT FROM r.quem THEN
      RAISE EXCEPTION 'POS credito-r2-bloco-b: ACL de % divergente da de prod', r.fn;
    END IF;
  END LOOP;
  RAISE NOTICE 'credito-r2-bloco-b: ficha e avaliar com os corpos novos, ACL de prod preservado';
END
$pos$;
