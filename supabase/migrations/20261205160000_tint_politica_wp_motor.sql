-- ============================================================================================================
-- Giro de corante, Fase 2, PR 5: política WP (ponto de pedido e máximo em litros pelo consumo DOSADO), o motor de
-- compra decidindo os WP sobre o estoque TOTAL estimado, e o veto no tick de auto-aprovação.
--
-- Spec: docs/superpowers/specs/2026-12-05-giro-corante-fase2-design.md §7 (política), §8 (motor), §11 item 5 (provas).
-- Prova: db/test-tint-politica-wp-motor.sh (PG17, LC_ALL=C e pt_BR.UTF-8, com falsificação e paridade EXCEPT ALL).
-- Replay que escolheu a regra: scripts/replay-politica-wp.ts (resultado no corpo do PR e em docs/historico).
--
-- NASCE DESLIGADO. O motor só chama a decisão WP com company_config.reposicao_politica_wp_<empresa>_ativo = 'true'
-- (ausente = desligado) E o WP ligado em tint_politica_wp_config (os 14 nascem desligados). Desligado, o motor nem
-- planeja a chamada (é um passo PL/pgSQL separado, sob IF): todo SKU sai idêntico ao de antes (prova de paridade).
-- Ligar um WP exige contagem registrada, versão válida aceita por um master e o sensor contado × estimado (§9) em
-- produção (tint_politica_wp_ligar recusa sem tint_contagem_conciliacao). Todo pedido com item de política WP passa
-- por aprovação HUMANA: o tick de auto-aprovação o recusa inteiro.
--
-- Recria 3 funções VIVAS no molde TRAVA → PRE anti-deriva → CREATE → PÓS (lovable-db-operator, sql-house-style):
--   · reposicao_alerta_pedido_minimo_tick()                     — veto (§8.7)
--   · gerar_pedidos_oportunidade_ciclo(text, date, text[])     — reserva por grupo WP, sentido normal → oportunidade (§8.4)
--   · gerar_pedidos_sugeridos_ciclo(text, date)                — decisao_wp (§8.1–8.6); por ÚLTIMO: db/embalagem-motor-rpc.sql
--                                                                 é a cópia deste arquivo do CREATE do motor até o FIM
-- Predecessores (md5 do prosrc na PROD, psql-ro 2026-12-05): motor 48ae5fd128ff81ab38c860e092a86a64 (= corpo da
-- 20261118120000); tick 55cc2e3fc4f92ab775dbf29f6d310046 (= 20260615210000); oportunidade
-- 79f6881ba3144236444c2404a33ae132 (= 20261001204054). CREATE OR REPLACE preserva o ACL; a PÓS confere.
--
-- Emenda da regra pelo replay (§7.2): a fórmula aprovada, pp = max(P99 das somas em W dias, d·W, maior dose), deixou
-- 6 faltas em 67 ciclos no replay com E = 4 (91 %): a demanda vem em solavanco e o motor decide uma vez por dia, antes
-- da loja abrir, então um dia forte derruba o saldo abaixo do pp ANTES da decisão. A regra 'wp-v1' soma ao P99 a maior
-- soma diária do horizonte (pp = max(P99_W + maior_dia, d·W, maior dose)), com E = 8 e R = 7: 1 falta em 72 ciclos
-- (98,6 %) no cenário com espera de aprovação de 4 dias. O replay está em scripts/replay-politica-wp.ts.
--
-- Aplicação: `bun run db:aplicar` (sem BEGIN/COMMIT aqui: a transação é do executor).
-- ============================================================================================================

-- ── TRAVA, antes de ler: ALTER sem efeito em cada função VIVA que a PRE guarda e que este arquivo recria ─────
DO $trava$
BEGIN
  IF to_regprocedure('public.gerar_pedidos_sugeridos_ciclo(text, date)') IS NOT NULL THEN
    ALTER FUNCTION public.gerar_pedidos_sugeridos_ciclo(text, date) VOLATILE;
  END IF;
  IF to_regprocedure('public.reposicao_alerta_pedido_minimo_tick()') IS NOT NULL THEN
    ALTER FUNCTION public.reposicao_alerta_pedido_minimo_tick() VOLATILE;
  END IF;
  IF to_regprocedure('public.gerar_pedidos_oportunidade_ciclo(text, date, text[])') IS NOT NULL THEN
    ALTER FUNCTION public.gerar_pedidos_oportunidade_ciclo(text, date, text[]) VOLATILE;
  END IF;
END
$trava$;

-- ── PRE: md5 EXATO do corpo vivo ∈ {predecessor revisado, este}. Ausente ou outro ABORTA ─────────────────────
DO $pre$
DECLARE
  r record;
BEGIN
  FOR r IN
    SELECT x.alvo, x.vivo, x.predecessor, x.este
      FROM (VALUES
        ('gerar_pedidos_sugeridos_ciclo(text, date)',
         (SELECT md5(p.prosrc) FROM pg_catalog.pg_proc p
           WHERE p.oid = to_regprocedure('public.gerar_pedidos_sugeridos_ciclo(text, date)')),
         '48ae5fd128ff81ab38c860e092a86a64', 'f2a94b6d71099076b69c7cdbf812b682'),
        ('reposicao_alerta_pedido_minimo_tick()',
         (SELECT md5(p.prosrc) FROM pg_catalog.pg_proc p
           WHERE p.oid = to_regprocedure('public.reposicao_alerta_pedido_minimo_tick()')),
         '55cc2e3fc4f92ab775dbf29f6d310046', 'fbf2f58a2df761a5ddd90c011d940786'),
        ('gerar_pedidos_oportunidade_ciclo(text, date, text[])',
         (SELECT md5(p.prosrc) FROM pg_catalog.pg_proc p
           WHERE p.oid = to_regprocedure('public.gerar_pedidos_oportunidade_ciclo(text, date, text[])')),
         '79f6881ba3144236444c2404a33ae132', '8da9fd081a092868676bec761be45fb2')
      ) AS x(alvo, vivo, predecessor, este)
  LOOP
    IF r.vivo IS NULL OR r.vivo NOT IN (r.predecessor, r.este) THEN
      RAISE EXCEPTION 'PRE FALHOU: % vivo (md5 %) não é o predecessor revisado nem este — reconcilie antes de aplicar',
        r.alvo, r.vivo;
    END IF;
  END LOOP;
END
$pre$;

-- ── Regra da política (versionada: mudar um número = nova versao_regra) ────────────────────────────────────
CREATE OR REPLACE FUNCTION public.tint_politica_wp_regra()
RETURNS TABLE (
  versao_regra text, e_dias integer, r_dias integer, horizonte_dias integer, min_dias_cobertos integer,
  feed_parado_dias integer, lote_min_ml numeric, percentil numeric, fusivel numeric
)
LANGUAGE sql IMMUTABLE
SET search_path = public, pg_temp
AS $$
  SELECT 'wp-v1'::text,
         8, 7,          -- E (folga sobre o LTc) e R (dias de consumo por lote), escolhidos pelo replay (§7.2)
         365, 60,       -- horizonte: os últimos min(dias completos, 365); menos de 60 dias completos = histórico curto
         4,             -- feed parado: o último dia completo ficou ≥ 4 dias atrás de ontem
         810::numeric,  -- lote mínimo = 1 QT
         0.99::numeric, -- P99 das somas em W dias consecutivos e completos
         1.5::numeric   -- fusível de magnitude contra a versão aplicada (§7.4)
$$;

-- ── Versões da política (append-only; escritor único: tint_politica_wp_recalcular) ─────────────────────────
CREATE TABLE IF NOT EXISTS public.tint_politica_wp (
  id                bigserial PRIMARY KEY,
  empresa           text NOT NULL REFERENCES public.tint_estoque_deposito(empresa),
  tint_corante_id   uuid NOT NULL,
  wp_codigo         text NOT NULL,
  calculada_em      timestamptz NOT NULL,
  valida            boolean NOT NULL,
  motivo            text,                    -- feed_parado | historico_curto | lt_sem_fonte | sem_janela | NULL (válida)
  d_ml_dia          numeric,
  d_por_origem      jsonb,
  lt_n_du           integer,
  lt_fonte          text,                    -- QT | GL | mediana_wp
  ltc_dias          integer,
  e_dias            integer,
  w_dias            integer,
  r_dias            integer,
  p99_w_ml          numeric,
  maior_dia_ml      numeric,
  d_w_ml            numeric,
  maior_dose_ml     numeric,
  pp_ml             numeric,
  lote_ml           numeric,
  max_ml            numeric,
  pp_l              numeric,                 -- ao motor, na unidade do estoque do grupo (L), arredondado para cima em 0,01
  max_l             numeric,
  dias_cobertos     integer,
  horizonte_desde   date,
  horizonte_ate     date,
  janelas_n         integer,
  origens           jsonb,
  versao_regra      text NOT NULL,
  exige_aceite      boolean NOT NULL DEFAULT false,
  motivo_aceite     text,                    -- primeira_versao | fusivel_pp | fusivel_max | transicao_zero
  aceita_por        uuid,
  aceita_em         timestamptz,
  aplicada_em       timestamptz,             -- quando passou a valer para o motor (auto, ou no aceite)
  CONSTRAINT tint_politica_wp_valida_tem_numeros CHECK (
    NOT valida OR (pp_l IS NOT NULL AND max_l IS NOT NULL AND pp_l >= 0 AND max_l >= pp_l)),
  CONSTRAINT tint_politica_wp_aplicada_so_valida CHECK (aplicada_em IS NULL OR valida),
  CONSTRAINT tint_politica_wp_aceite_coerente CHECK ((aceita_em IS NULL) = (aceita_por IS NULL))
);
COMMENT ON TABLE public.tint_politica_wp IS
  'Versões da política WP (pp/máx em L pelo consumo dosado; spec giro-corante-fase2 §7.4). Append-only: só o aceite '
  'preenche aceita_por/aceita_em/aplicada_em uma vez. O motor lê a última versão APLICADA de cada WP.';
CREATE INDEX IF NOT EXISTS idx_tint_politica_wp_aplicada
  ON public.tint_politica_wp (empresa, tint_corante_id, aplicada_em DESC, id DESC) WHERE aplicada_em IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_tint_politica_wp_wp ON public.tint_politica_wp (empresa, tint_corante_id, id DESC);

-- Append-only: UPDATE só do aceite (uma vez, sem mexer em nada mais); DELETE nunca.
CREATE OR REPLACE FUNCTION public.tint_politica_wp_append_only()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public, pg_temp
AS $$
BEGIN
  IF TG_OP = 'DELETE' THEN
    RAISE EXCEPTION 'tint_politica_wp é append-only (DELETE recusado)' USING ERRCODE = 'TP001';
  END IF;
  IF OLD.aplicada_em IS NOT NULL
     OR (to_jsonb(NEW) - ARRAY['aceita_por', 'aceita_em', 'aplicada_em'])
        IS DISTINCT FROM (to_jsonb(OLD) - ARRAY['aceita_por', 'aceita_em', 'aplicada_em']) THEN
    RAISE EXCEPTION 'tint_politica_wp é append-only (só o aceite de uma versão ainda não aplicada)' USING ERRCODE = 'TP001';
  END IF;
  RETURN NEW;
END
$$;
DROP TRIGGER IF EXISTS tint_politica_wp_append_only ON public.tint_politica_wp;
CREATE TRIGGER tint_politica_wp_append_only BEFORE UPDATE OR DELETE ON public.tint_politica_wp
  FOR EACH ROW EXECUTE FUNCTION public.tint_politica_wp_append_only();

-- ── Ligar/desligar por WP (§7.5). Nasce com os WP do catálogo DESLIGADOS ──────────────────────────────────
CREATE TABLE IF NOT EXISTS public.tint_politica_wp_config (
  empresa          text NOT NULL REFERENCES public.tint_estoque_deposito(empresa),
  tint_corante_id  uuid NOT NULL,
  wp_codigo        text NOT NULL,
  ativo            boolean NOT NULL DEFAULT false,
  versao_aceita    bigint REFERENCES public.tint_politica_wp(id),
  ativado_por      uuid,
  ativado_em       timestamptz,
  motivo           text,
  atualizado_em    timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (empresa, tint_corante_id),
  CONSTRAINT tint_politica_wp_config_ativo_aceito CHECK (NOT ativo OR versao_aceita IS NOT NULL)
);
COMMENT ON TABLE public.tint_politica_wp_config IS
  'Piloto da política WP por WP (spec giro-corante-fase2 §7.5). Escrita só pelas RPCs tint_politica_wp_ligar/_desligar '
  '(master). O desligador global é company_config.reposicao_politica_wp_<empresa>_ativo (ausente = desligado).';
INSERT INTO public.tint_politica_wp_config (empresa, tint_corante_id, wp_codigo, ativo, motivo)
SELECT DISTINCT 'OBEN', c.tint_corante_id, c.wp_codigo, false, 'nasce desligado (PR 5 da Fase 2)'
  FROM public.tint_estoque_wp_catalogo('OBEN') c
ON CONFLICT (empresa, tint_corante_id) DO NOTHING;

-- RLS: leitura de staff; sem policy de escrita (escritor único DEFINER).
ALTER TABLE public.tint_politica_wp ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.tint_politica_wp_config ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.tint_politica_wp, public.tint_politica_wp_config FROM PUBLIC;
REVOKE ALL ON public.tint_politica_wp, public.tint_politica_wp_config FROM anon;
REVOKE ALL ON public.tint_politica_wp, public.tint_politica_wp_config FROM authenticated;
GRANT SELECT ON public.tint_politica_wp, public.tint_politica_wp_config TO authenticated;
GRANT ALL ON public.tint_politica_wp, public.tint_politica_wp_config TO service_role;
REVOKE ALL ON SEQUENCE public.tint_politica_wp_id_seq FROM PUBLIC, anon, authenticated;
DROP POLICY IF EXISTS tint_politica_wp_select_staff ON public.tint_politica_wp;
CREATE POLICY tint_politica_wp_select_staff ON public.tint_politica_wp
  FOR SELECT TO authenticated
  USING ((SELECT public.has_role((SELECT auth.uid()), 'master'::public.app_role))
         OR (SELECT public.has_role((SELECT auth.uid()), 'employee'::public.app_role)));
DROP POLICY IF EXISTS tint_politica_wp_config_select_staff ON public.tint_politica_wp_config;
CREATE POLICY tint_politica_wp_config_select_staff ON public.tint_politica_wp_config
  FOR SELECT TO authenticated
  USING ((SELECT public.has_role((SELECT auth.uid()), 'master'::public.app_role))
         OR (SELECT public.has_role((SELECT auth.uid()), 'employee'::public.app_role)));

-- Rastro no item (§8.6): colunas ANULÁVEIS (NULL em histórico, oportunidade, importação e em todo SKU sem decisão WP).
-- Repetidas na cauda do motor (a fixture das provas irmãs é a cauda); aqui porque as funções abaixo já as leem.
ALTER TABLE public.pedido_compra_item ADD COLUMN IF NOT EXISTS politica_wp_id bigint;
ALTER TABLE public.pedido_compra_item ADD COLUMN IF NOT EXISTS estoque_fonte text;
ALTER TABLE public.pedido_compra_item ADD COLUMN IF NOT EXISTS estimativa_estado text;
ALTER TABLE public.pedido_compra_item ADD COLUMN IF NOT EXISTS estoque_wp_total_l numeric;

-- ── Série diária do dosado por WP, só nos dias COMPLETOS (§7.2) ───────────────────────────────────────────
-- Dia completo = cada origem esperada naquele dia (ativa em [ativa_desde, desativada_em)) tem o trecho dela no dia
-- inteiramente coberto por extrações completas até p_agora. Dia sem nenhuma origem esperada não é completo. Só dias
-- já encerrados (até ontem, no fuso de SP). Dia completo sem dose = zero legítimo; dia incompleto NÃO entra (ausente
-- ≠ zero). Dose = preparação 'valida' resolvida para o WP, de uma origem esperada, dentro do trecho dela.
CREATE OR REPLACE FUNCTION public.tint_politica_wp_serie_em(p_empresa text, p_agora timestamptz, p_tint_corante_id uuid)
RETURNS TABLE (dia date, ml numeric, maior_dose_ml numeric, por_origem jsonb)
LANGUAGE sql STABLE
SET search_path = public, pg_temp
AS $$
  WITH ori AS (
    SELECT o.account, o.store_code, o.ativa_desde, o.desativada_em,
           (SELECT COALESCE(range_agg(tstzrange(e.janela_desde, e.janela_ate, '[)')), '{}'::tstzmultirange)
              FROM public.tint_consumo_extracoes e
             WHERE e.account = o.account AND e.store_code = o.store_code
               AND e.completa_em IS NOT NULL AND e.completa_em <= p_agora) AS cob
      FROM public.tint_estoque_origem o
     WHERE o.empresa = p_empresa
  ), lim AS (
    SELECT (p_agora AT TIME ZONE 'America/Sao_Paulo')::date - 1 AS ate,
           greatest((min(ori.ativa_desde) AT TIME ZONE 'America/Sao_Paulo')::date,
                    (p_agora AT TIME ZONE 'America/Sao_Paulo')::date - 400) AS desde
      FROM ori
  ), dias AS (
    SELECT g::date AS dia,
           (g::date::timestamp AT TIME ZONE 'America/Sao_Paulo') AS ini,
           ((g::date + 1)::timestamp AT TIME ZONE 'America/Sao_Paulo') AS fim
      FROM lim, generate_series(lim.desde::timestamp, lim.ate::timestamp, interval '1 day') g
  ), trecho AS (
    -- o trecho de cada origem esperada em cada dia
    SELECT d.dia, o.account, o.store_code, o.cob,
           tstzrange(greatest(d.ini, o.ativa_desde), least(d.fim, COALESCE(o.desativada_em, d.fim)), '[)') AS t
      FROM dias d
      JOIN ori o ON o.ativa_desde < d.fim AND (o.desativada_em IS NULL OR o.desativada_em > d.ini)
  ), completos AS (
    SELECT tr.dia FROM trecho tr GROUP BY tr.dia HAVING bool_and(tr.cob @> tr.t)
  ), cor AS MATERIALIZED (
    -- as doses válidas DESTE WP no intervalo, primeiro (pelo índice do giro): juntar a preparação a cada dia antes de
    -- filtrar o WP multiplicava dias × preparações (35 s por WP no PG17 de prova, com 1 ano de M01).
    SELECT c.account, c.store_code, c.qtd_ml, c.data_dosagem, (c.data_dosagem AT TIME ZONE 'America/Sao_Paulo')::date AS dia
      FROM public.tint_consumo_corante c
      JOIN public.tint_consumo_preparacao p
        ON p.account = c.account AND p.store_code = c.store_code AND p.preparacao_id = c.preparacao_id
       AND p.situacao = 'valida'
     WHERE c.tint_corante_id = p_tint_corante_id
       AND c.data_dosagem >= (SELECT min(d.ini) FROM dias d) AND c.data_dosagem < (SELECT max(d.fim) FROM dias d)
  ), dose AS (
    SELECT tr.dia, tr.account || '|' || tr.store_code AS origem, sum(c.qtd_ml) AS ml, max(c.qtd_ml) AS maior
      FROM cor c
      JOIN trecho tr ON tr.account = c.account AND tr.store_code = c.store_code AND tr.dia = c.dia AND tr.t @> c.data_dosagem
      JOIN completos cp ON cp.dia = tr.dia
     GROUP BY tr.dia, tr.account, tr.store_code
  )
  SELECT cp.dia,
         COALESCE((SELECT sum(x.ml) FROM dose x WHERE x.dia = cp.dia), 0),
         COALESCE((SELECT max(x.maior) FROM dose x WHERE x.dia = cp.dia), 0),
         COALESCE((SELECT jsonb_object_agg(x.origem, x.ml) FROM dose x WHERE x.dia = cp.dia), '{}'::jsonb)
    FROM completos cp
$$;

-- ── Recálculo diário (§7.2, §7.4): escritor ÚNICO de tint_politica_wp. Roda sem JWT pelo cron SQL ───────────
CREATE OR REPLACE FUNCTION public.tint_politica_wp_recalcular(p_agora timestamptz DEFAULT now())
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  k record;
  v_dep record;
  v_wp record;
  v_apl record;
  v_ini timestamptz := clock_timestamp();
  v_mediana integer;
  v_n_qt integer;
  v_n_gl integer;
  v_n integer;
  v_fonte text;
  v_ltc integer;
  v_w integer;
  v_ultimo date;
  v_dias integer;
  v_desde date;
  v_ate date;
  v_soma numeric;
  v_maior_dia numeric;
  v_maior_dose numeric;
  v_jan_n integer;
  v_p99 numeric;
  v_por_origem jsonb;
  v_origens jsonb;
  v_d numeric;
  v_pp numeric;
  v_lote numeric;
  v_max numeric;
  v_valida boolean;
  v_motivo text;
  v_exige boolean;
  v_motivo_aceite text;
  v_aplicada timestamptz;
  v_versoes integer := 0;
  v_validas integer := 0;
  v_exigem integer := 0;
BEGIN
  SELECT * INTO k FROM public.tint_politica_wp_regra();

  FOR v_dep IN SELECT d.empresa FROM public.tint_estoque_deposito d ORDER BY d.empresa
  LOOP
    -- O último dia completo do depósito (independe do WP): feed parado = ficou ≥ feed_parado_dias atrás de ontem.
    SELECT max(s.dia) INTO v_ultimo
      FROM (SELECT DISTINCT c.tint_corante_id FROM public.tint_estoque_wp_catalogo(v_dep.empresa) c LIMIT 1) w
      CROSS JOIN LATERAL public.tint_politica_wp_serie_em(v_dep.empresa, p_agora, w.tint_corante_id) s;
    SELECT COALESCE(jsonb_agg(o.account || '|' || o.store_code ORDER BY o.account, o.store_code), '[]'::jsonb)
      INTO v_origens
      FROM public.tint_estoque_origem o
     WHERE o.empresa = v_dep.empresa AND o.ativa_desde <= p_agora
       AND (o.desativada_em IS NULL OR o.desativada_em > p_agora);

    -- LT da Fase 1: n = ⌈max(LT médio, LT P95)⌉ d.u. da âncora QT → do GL → mediana dos WP; LTc = n + 2·⌈n/5⌉.
    WITH cat AS (
      SELECT c.tint_corante_id, c.sku_codigo_omie, c.ml_por_embalagem FROM public.tint_estoque_wp_catalogo(v_dep.empresa) c
    ), n AS (
      SELECT cat.tint_corante_id,
             max(ceil(greatest(sp.lt_medio_dias_uteis, sp.lt_p95_dias))) FILTER (WHERE cat.ml_por_embalagem < 1000) AS n_qt,
             max(ceil(greatest(sp.lt_medio_dias_uteis, sp.lt_p95_dias))) FILTER (WHERE cat.ml_por_embalagem >= 1000) AS n_gl
        FROM cat
        LEFT JOIN public.sku_parametros sp ON sp.empresa = v_dep.empresa AND sp.sku_codigo_omie::text = cat.sku_codigo_omie
       GROUP BY cat.tint_corante_id
    )
    SELECT percentile_disc(0.5) WITHIN GROUP (ORDER BY COALESCE(n.n_qt, n.n_gl))::integer INTO v_mediana
      FROM n WHERE COALESCE(n.n_qt, n.n_gl) IS NOT NULL;

    FOR v_wp IN
      SELECT DISTINCT c.tint_corante_id, c.wp_codigo FROM public.tint_estoque_wp_catalogo(v_dep.empresa) c ORDER BY c.wp_codigo
    LOOP
      SELECT max(ceil(greatest(sp.lt_medio_dias_uteis, sp.lt_p95_dias))) FILTER (WHERE c.ml_por_embalagem < 1000),
             max(ceil(greatest(sp.lt_medio_dias_uteis, sp.lt_p95_dias))) FILTER (WHERE c.ml_por_embalagem >= 1000)
        INTO v_n_qt, v_n_gl
        FROM public.tint_estoque_wp_catalogo(v_dep.empresa) c
        LEFT JOIN public.sku_parametros sp ON sp.empresa = v_dep.empresa AND sp.sku_codigo_omie::text = c.sku_codigo_omie
       WHERE c.tint_corante_id = v_wp.tint_corante_id;
      v_n := COALESCE(v_n_qt, v_n_gl, v_mediana);
      v_fonte := CASE WHEN v_n_qt IS NOT NULL THEN 'QT' WHEN v_n_gl IS NOT NULL THEN 'GL'
                      WHEN v_mediana IS NOT NULL THEN 'mediana_wp' END;
      v_ltc := v_n + 2 * ceil(v_n / 5.0)::integer;
      v_w := v_ltc + k.e_dias;

      -- Horizonte: os últimos min(dias completos, 365). Janelas: W dias CONSECUTIVOS, todos completos e no horizonte.
      WITH s AS (
        SELECT * FROM public.tint_politica_wp_serie_em(v_dep.empresa, p_agora, v_wp.tint_corante_id)
      ), hz AS (
        SELECT x.* FROM (SELECT s.*, row_number() OVER (ORDER BY s.dia DESC) AS rn FROM s) x WHERE x.rn <= k.horizonte_dias
      ), jan AS (
        SELECT sum(d2.ml) AS soma
          FROM hz d1 JOIN hz d2 ON d2.dia BETWEEN d1.dia - (v_w - 1) AND d1.dia
         GROUP BY d1.dia
        HAVING count(*) = v_w
      ), og AS (
        SELECT e.key AS origem, sum(e.value::numeric) AS ml FROM hz, jsonb_each_text(hz.por_origem) e GROUP BY e.key
      )
      SELECT (SELECT count(*) FROM hz), (SELECT min(hz.dia) FROM hz), (SELECT max(hz.dia) FROM hz),
             (SELECT sum(hz.ml) FROM hz), (SELECT max(hz.ml) FROM hz), (SELECT max(hz.maior_dose_ml) FROM hz),
             (SELECT count(*) FROM jan),
             round((SELECT percentile_cont(k.percentil::double precision) WITHIN GROUP (ORDER BY jan.soma) FROM jan)::numeric, 6),
             (SELECT jsonb_object_agg(og.origem, round(og.ml / NULLIF((SELECT count(*) FROM hz), 0), 4)) FROM og)
        INTO v_dias, v_desde, v_ate, v_soma, v_maior_dia, v_maior_dose, v_jan_n, v_p99, v_por_origem;

      v_d := CASE WHEN v_dias > 0 THEN v_soma / v_dias END;
      IF v_d IS NULL OR v_n IS NULL OR v_jan_n = 0 THEN
        v_pp := NULL; v_lote := NULL; v_max := NULL;
      ELSIF v_d = 0 THEN
        v_pp := 0; v_lote := 0; v_max := 0;     -- giro zero coberto: o motor não compra (§7.2)
      ELSE
        v_pp := greatest(v_p99 + v_maior_dia, v_d * v_w, v_maior_dose);
        v_lote := greatest(k.lote_min_ml, v_d * k.r_dias);
        v_max := v_pp + v_lote;
      END IF;

      v_motivo := CASE
        WHEN v_ultimo IS NULL OR ((p_agora AT TIME ZONE 'America/Sao_Paulo')::date - 1) - v_ultimo >= k.feed_parado_dias
          THEN 'feed_parado'
        WHEN COALESCE(v_dias, 0) < k.min_dias_cobertos THEN 'historico_curto'
        WHEN v_n IS NULL THEN 'lt_sem_fonte'
        WHEN COALESCE(v_jan_n, 0) = 0 THEN 'sem_janela'
      END;
      v_valida := v_motivo IS NULL;

      -- Fusível (§7.4), em ml, contra a versão APLICADA: > 1,5× para cima ou para baixo, ou de/para zero → aceite.
      v_exige := false; v_motivo_aceite := NULL; v_aplicada := NULL;
      IF v_valida THEN
        SELECT pw.pp_ml, pw.max_ml INTO v_apl
          FROM public.tint_politica_wp pw
         WHERE pw.empresa = v_dep.empresa AND pw.tint_corante_id = v_wp.tint_corante_id AND pw.aplicada_em IS NOT NULL
         ORDER BY pw.aplicada_em DESC, pw.id DESC
         LIMIT 1;
        IF NOT FOUND THEN
          v_motivo_aceite := 'primeira_versao';
        ELSIF (v_apl.pp_ml = 0) <> (v_pp = 0) OR (v_apl.max_ml = 0) <> (v_max = 0) THEN
          v_motivo_aceite := 'transicao_zero';
        ELSIF v_pp > 0 AND (v_pp > v_apl.pp_ml * k.fusivel OR v_pp * k.fusivel < v_apl.pp_ml) THEN
          v_motivo_aceite := 'fusivel_pp';
        ELSIF v_max > 0 AND (v_max > v_apl.max_ml * k.fusivel OR v_max * k.fusivel < v_apl.max_ml) THEN
          v_motivo_aceite := 'fusivel_max';
        END IF;
        v_exige := v_motivo_aceite IS NOT NULL;
        IF NOT v_exige THEN
          v_aplicada := p_agora;
        END IF;
      END IF;

      INSERT INTO public.tint_politica_wp (
        empresa, tint_corante_id, wp_codigo, calculada_em, valida, motivo, d_ml_dia, d_por_origem,
        lt_n_du, lt_fonte, ltc_dias, e_dias, w_dias, r_dias, p99_w_ml, maior_dia_ml, d_w_ml, maior_dose_ml,
        pp_ml, lote_ml, max_ml, pp_l, max_l, dias_cobertos, horizonte_desde, horizonte_ate, janelas_n, origens,
        versao_regra, exige_aceite, motivo_aceite, aplicada_em)
      VALUES (
        v_dep.empresa, v_wp.tint_corante_id, v_wp.wp_codigo, p_agora, v_valida, v_motivo, v_d, v_por_origem,
        v_n, v_fonte, v_ltc, k.e_dias, v_w, k.r_dias, v_p99, v_maior_dia, v_d * v_w, v_maior_dose,
        v_pp, v_lote, v_max,
        CASE WHEN v_valida THEN ceil(v_pp / 10) / 100 END,      -- ml → L, para CIMA em 0,01 L (§7.2)
        CASE WHEN v_valida THEN ceil(v_max / 10) / 100 END,
        v_dias, v_desde, v_ate, v_jan_n, v_origens,
        k.versao_regra, v_exige, v_motivo_aceite, v_aplicada);
      v_versoes := v_versoes + 1;
      v_validas := v_validas + CASE WHEN v_valida THEN 1 ELSE 0 END;
      v_exigem := v_exigem + CASE WHEN v_exige THEN 1 ELSE 0 END;
    END LOOP;
  END LOOP;

  -- Registro da execução (UltimaExecucao, acao 'tint.politica_wp_recalcular'); fail-open: o registro não derruba a política.
  BEGIN
    INSERT INTO public.acoes_execucoes (acao, origem, iniciado_em, finalizado_em, status, detalhes)
    VALUES ('tint.politica_wp_recalcular', 'automatica', v_ini, clock_timestamp(), 'sucesso',
            jsonb_build_object('versoes', v_versoes, 'validas', v_validas, 'exigem_aceite', v_exigem,
                               'versao_regra', k.versao_regra, 'agora', p_agora));
  EXCEPTION WHEN undefined_table OR insufficient_privilege OR not_null_violation OR check_violation THEN
    NULL;
  END;

  RETURN jsonb_build_object('versoes', v_versoes, 'validas', v_validas, 'exigem_aceite', v_exigem);
END
$$;

-- ── Decisão WP para o motor (§8.1): uma linha por âncora QT de WP com piloto ligado ────────────────────────
-- SECURITY DEFINER com gate na fronteira (§8.8): o motor é INVOKER e roda como service_role (edge diária) ou como o
-- comprador authenticated com capacidade de compras (botão "Sincronizar e recalcular"). O estimador lê compras, cuja
-- RLS é master-only; a régua aqui é a MESMA da RLS de pedido_compra_item (cap_compras_ler). Desligado = vazio ANTES do
-- gate (o motor nem chama, mas a função também não decide nada desligada).
-- Estados (§4.5): sem_contagem → sem linha (motor de hoje); desconhecido → provisório (físico do Omie, que o motor lê,
-- + a caminho do livro, uma vez); negativo → físico 0; vencida/projetada/ok → total útil. Em nenhum estado a demanda
-- é zero, e litro fracionado arredonda o estoque para BAIXO (o erro residual compra antes, nunca depois).
CREATE OR REPLACE FUNCTION public.tint_politica_wp_decisao_em(p_empresa text, p_agora timestamptz)
RETURNS TABLE (
  ancora_sku text, tint_corante_id uuid, wp_codigo text, politica_wp_id bigint,
  pp_ef numeric, max_ef numeric, posicao_ef numeric, fisico_ef numeric, acaminho_ef numeric,
  estoque_fonte text, estimativa_estado text, estoque_wp_total_l numeric
)
LANGUAGE plpgsql STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF NOT COALESCE((SELECT lower(btrim(cc.value)) = 'true' FROM public.company_config cc
                    WHERE cc.key = 'reposicao_politica_wp_' || lower(p_empresa) || '_ativo' LIMIT 1), false) THEN
    RETURN;
  END IF;
  IF NOT (COALESCE(auth.role() = 'service_role', false)
          OR COALESCE(private.cap_compras_ler(auth.uid()), false)) THEN
    RAISE EXCEPTION 'tint_politica_wp_decisao_em: sem capacidade de compras' USING ERRCODE = '42501';
  END IF;

  RETURN QUERY
  WITH dep AS (
    SELECT d.account FROM public.tint_estoque_deposito d WHERE d.empresa = p_empresa
  ), ancora AS (
    SELECT DISTINCT ON (c.tint_corante_id) c.tint_corante_id, c.sku_codigo_omie
      FROM public.tint_estoque_wp_catalogo(p_empresa) c
      JOIN dep ON true
      JOIN public.omie_products op ON op.omie_codigo_produto::text = c.sku_codigo_omie AND op.account = dep.account
     WHERE op.descricao ~ '^WP[0-9]{2}\.3900QT'
     ORDER BY c.tint_corante_id, c.sku_codigo_omie
  ), ligado AS (
    SELECT cfg.tint_corante_id, cfg.wp_codigo
      FROM public.tint_politica_wp_config cfg
     WHERE cfg.empresa = p_empresa AND cfg.ativo
  ), aplicada AS (
    SELECT DISTINCT ON (pw.tint_corante_id) pw.tint_corante_id, pw.id, pw.pp_l, pw.max_l
      FROM public.tint_politica_wp pw
     WHERE pw.empresa = p_empresa AND pw.valida AND pw.aplicada_em IS NOT NULL AND pw.aplicada_em <= p_agora
     ORDER BY pw.tint_corante_id, pw.aplicada_em DESC, pw.id DESC
  ), est AS (
    SELECT * FROM public.tint_estoque_wp_estimado_em_interno(p_empresa, p_agora)
  )
  SELECT a.sku_codigo_omie, l.tint_corante_id, l.wp_codigo, ap.id,
         ap.pp_l, ap.max_l,
         CASE WHEN e.estado = 'desconhecido' THEN NULL ELSE x.fisico + x.acaminho END,
         x.fisico, x.acaminho,
         CASE WHEN e.estado = 'desconhecido' THEN 'provisorio' ELSE 'estimado' END,
         e.estado,
         floor(e.total_ml) / 1000
    FROM ligado l
    JOIN ancora a ON a.tint_corante_id = l.tint_corante_id
    JOIN aplicada ap ON ap.tint_corante_id = l.tint_corante_id
    JOIN est e ON e.tint_corante_id = l.tint_corante_id
    CROSS JOIN LATERAL (
      SELECT CASE WHEN e.estado = 'desconhecido' THEN NULL::numeric          -- o motor põe o físico do Omie
                  WHEN e.estado = 'negativo' THEN 0::numeric
                  ELSE floor(e.total_util_ml) / 1000 END AS fisico,
             floor(COALESCE(e.a_caminho_ml, 0)) / 1000 AS acaminho
    ) x
   WHERE e.estado IN ('desconhecido', 'negativo', 'vencida', 'projetada', 'ok')
     AND (e.estado IN ('desconhecido', 'negativo') OR e.total_util_ml IS NOT NULL);
END
$$;

-- ── SKUs dos grupos WP com piloto ligado (reserva por GRUPO, §8.4): cada par (sku, sku_par) do mesmo grupo ─────
-- Lido pela oportunidade (sentido normal → oportunidade) e pelo motor (oportunidade → normal). Desligado = vazio.
CREATE OR REPLACE FUNCTION public.tint_politica_wp_skus_piloto(p_empresa text)
RETURNS TABLE (sku text, sku_par text)
LANGUAGE sql STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  WITH ligado AS (
    SELECT cfg.tint_corante_id
      FROM public.tint_politica_wp_config cfg
     WHERE cfg.empresa = p_empresa AND cfg.ativo
       AND COALESCE((SELECT lower(btrim(cc.value)) = 'true' FROM public.company_config cc
                      WHERE cc.key = 'reposicao_politica_wp_' || lower(p_empresa) || '_ativo' LIMIT 1), false)
  ), membro AS (
    SELECT c.tint_corante_id, c.sku_codigo_omie
      FROM public.tint_estoque_wp_catalogo(p_empresa) c JOIN ligado l ON l.tint_corante_id = c.tint_corante_id
  )
  SELECT m1.sku_codigo_omie, m2.sku_codigo_omie
    FROM membro m1 JOIN membro m2 ON m2.tint_corante_id = m1.tint_corante_id
$$;

-- ── Aceite de uma versão (§7.4) e ligar/desligar o piloto (§7.5): só master ───────────────────────────────
CREATE OR REPLACE FUNCTION public.tint_politica_wp_aceitar(p_politica_id bigint)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v public.tint_politica_wp%ROWTYPE;
BEGIN
  IF NOT COALESCE(public.has_role(auth.uid(), 'master'::public.app_role), false) THEN
    RAISE EXCEPTION 'tint_politica_wp_aceitar: só master' USING ERRCODE = '42501';
  END IF;
  SELECT * INTO v FROM public.tint_politica_wp WHERE id = p_politica_id FOR UPDATE;
  IF NOT FOUND OR NOT v.valida THEN
    RAISE EXCEPTION 'tint_politica_wp_aceitar: versão % inexistente ou inválida', p_politica_id USING ERRCODE = 'TP004';
  END IF;
  IF v.aplicada_em IS NULL THEN
    UPDATE public.tint_politica_wp SET aceita_por = auth.uid(), aceita_em = now(), aplicada_em = now()
     WHERE id = p_politica_id;
  END IF;
  RETURN jsonb_build_object('politica_wp_id', p_politica_id, 'ja_aplicada', v.aplicada_em IS NOT NULL);
END
$$;

CREATE OR REPLACE FUNCTION public.tint_politica_wp_ligar(p_politica_id bigint, p_motivo text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v public.tint_politica_wp%ROWTYPE;
BEGIN
  IF NOT COALESCE(public.has_role(auth.uid(), 'master'::public.app_role), false) THEN
    RAISE EXCEPTION 'tint_politica_wp_ligar: só master' USING ERRCODE = '42501';
  END IF;
  IF to_regclass('public.tint_contagem_conciliacao') IS NULL THEN
    RAISE EXCEPTION 'tint_politica_wp_ligar: o sensor contado × estimado (§9) ainda não está em produção'
      USING ERRCODE = 'TP002';
  END IF;
  SELECT * INTO v FROM public.tint_politica_wp WHERE id = p_politica_id FOR UPDATE;
  IF NOT FOUND OR NOT v.valida THEN
    RAISE EXCEPTION 'tint_politica_wp_ligar: versão % inexistente ou inválida', p_politica_id USING ERRCODE = 'TP004';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.tint_contagem tc
                   JOIN public.tint_contagem_item ti ON ti.contagem_id = tc.id
                  WHERE tc.empresa = v.empresa AND ti.tint_corante_id = v.tint_corante_id) THEN
    RAISE EXCEPTION 'tint_politica_wp_ligar: % sem contagem registrada', v.wp_codigo USING ERRCODE = 'TP003';
  END IF;
  IF v.aplicada_em IS NULL THEN
    UPDATE public.tint_politica_wp SET aceita_por = auth.uid(), aceita_em = now(), aplicada_em = now()
     WHERE id = p_politica_id;
  END IF;
  INSERT INTO public.tint_politica_wp_config AS c
    (empresa, tint_corante_id, wp_codigo, ativo, versao_aceita, ativado_por, ativado_em, motivo, atualizado_em)
  VALUES (v.empresa, v.tint_corante_id, v.wp_codigo, true, v.id, auth.uid(), now(), p_motivo, now())
  ON CONFLICT (empresa, tint_corante_id) DO UPDATE
    SET ativo = true, versao_aceita = EXCLUDED.versao_aceita, ativado_por = EXCLUDED.ativado_por,
        ativado_em = EXCLUDED.ativado_em, motivo = EXCLUDED.motivo, atualizado_em = EXCLUDED.atualizado_em;
  RETURN jsonb_build_object('wp', v.wp_codigo, 'politica_wp_id', v.id, 'ativo', true);
END
$$;

CREATE OR REPLACE FUNCTION public.tint_politica_wp_desligar(p_empresa text, p_tint_corante_id uuid, p_motivo text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF NOT COALESCE(public.has_role(auth.uid(), 'master'::public.app_role), false) THEN
    RAISE EXCEPTION 'tint_politica_wp_desligar: só master' USING ERRCODE = '42501';
  END IF;
  UPDATE public.tint_politica_wp_config
     SET ativo = false, motivo = p_motivo, atualizado_em = now()
   WHERE empresa = p_empresa AND tint_corante_id = p_tint_corante_id;
  RETURN jsonb_build_object('desligado', FOUND);
END
$$;

-- ACL (nas DUAS pontas: PUBLIC e anon; o default do Supabase dá EXECUTE a anon/authenticated/service_role).
REVOKE ALL ON FUNCTION public.tint_politica_wp_regra() FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.tint_politica_wp_append_only() FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.tint_politica_wp_serie_em(text, timestamptz, uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.tint_politica_wp_recalcular(timestamptz) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.tint_politica_wp_decisao_em(text, timestamptz) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.tint_politica_wp_skus_piloto(text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.tint_politica_wp_aceitar(bigint) FROM PUBLIC, anon, service_role;
REVOKE ALL ON FUNCTION public.tint_politica_wp_ligar(bigint, text) FROM PUBLIC, anon, service_role;
REVOKE ALL ON FUNCTION public.tint_politica_wp_desligar(text, uuid, text) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.tint_politica_wp_regra() TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.tint_politica_wp_decisao_em(text, timestamptz) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.tint_politica_wp_skus_piloto(text) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.tint_politica_wp_aceitar(bigint) TO authenticated;
GRANT EXECUTE ON FUNCTION public.tint_politica_wp_ligar(bigint, text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.tint_politica_wp_desligar(text, uuid, text) TO authenticated;

-- ── Cron SQL (sem HTTP, sem JWT): depois do omie-sync-estoque das 09:05 UTC e antes do motor das 09:15 UTC ────
SELECT cron.schedule('tint-politica-wp-recalcular', '10 9 * * *',
                     $cron$SELECT public.tint_politica_wp_recalcular(now())$cron$);

-- ── Tick de auto-aprovação: veto do pedido com item de política WP (§8.7) ─────────────────────────────────
CREATE OR REPLACE FUNCTION public.reposicao_alerta_pedido_minimo_tick()
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_threshold numeric;
  v_fornecedor text;
  r RECORD;
  -- [AUTO 1/4] estado do braço de auto-aprovação (v2: SEM janela de horário)
  v_txt text;
  v_auto_on boolean := false;
  v_delta_max numeric;
  v_cooldown numeric;
  v_suspenso boolean := false;
  v_elig jsonb;
  v_auto_ok boolean;
  v_valor_auto numeric;  -- [AUTO] valor REAL (soma dos itens) do pedido auto-aprovado
BEGIN
  -- [AUTO 1/4] Codex P2.9: serializa execuções do tick (cron */30 + hook pós-geração).
  -- Sem isto, dois ticks concorrentes não duplicam compra/log (o claim condicional cobre),
  -- mas o perdedor pode re-inserir estado ativo e mandar CTA "pronto pra aprovar" pra um
  -- pedido que o vencedor já auto-aprovou. xact-lock libera no COMMIT. Benigno pro alerta.
  PERFORM pg_advisory_xact_lock(hashtext('reposicao_alerta_pedido_minimo_tick'));

  SELECT value::numeric INTO v_threshold
  FROM public.company_config WHERE key = 'reposicao_alerta_pedido_valor_minimo';
  SELECT value INTO v_fornecedor
  FROM public.company_config WHERE key = 'reposicao_alerta_pedido_fornecedor_ilike';

  -- Config ausente/inválida = alerta DESLIGADO (régua comercial, não segurança). Sem alerta
  -- fabricado com régua 0.
  IF v_threshold IS NULL OR v_threshold <= 0
     OR v_fornecedor IS NULL OR btrim(v_fornecedor) = '' THEN
    RETURN;
  END IF;

  -- [AUTO 1/4] configs do braço de auto-aprovação. Config quebrada → braço OFF
  -- (fail-safe: o alerta call-to-action continua; nunca aprova com parâmetro inválido).
  SELECT value INTO v_txt FROM public.company_config WHERE key = 'reposicao_auto_aprovacao_ativa';
  v_auto_on := (v_txt = 'true');
  IF v_auto_on THEN
    SELECT value INTO v_txt FROM public.company_config WHERE key = 'reposicao_auto_aprovacao_delta_max';
    IF v_txt ~ '^[0-9]+(\.[0-9]+)?$' THEN v_delta_max := v_txt::numeric; END IF;
    SELECT value INTO v_txt FROM public.company_config WHERE key = 'reposicao_auto_aprovacao_cooldown_falha_horas';
    IF v_txt ~ '^[0-9]+(\.[0-9]+)?$' THEN v_cooldown := v_txt::numeric; END IF;
    -- Codex P1.5: CLAMP de faixa segura. delta_max fora de (0, 0.30] ou cooldown < 1 → braço
    -- OFF (um typo '30'=3000% ou '0' não liga a automação). v2: corte_utc NÃO é mais lido —
    -- sem janela de horário; a config fica órfã no banco, inócua.
    IF v_delta_max IS NULL OR v_delta_max <= 0 OR v_delta_max > 0.30
       OR v_cooldown IS NULL OR v_cooldown < 1 THEN
      v_auto_on := false;
    END IF;
  END IF;

  IF v_auto_on THEN
    -- Auto-suspensão: autonomia NÃO roda com o vigia acusando problema no domínio
    -- (spec §4.5). O tipo 'reposicao_pedido_minimo' (este próprio fluxo) NÃO suspende.
    v_suspenso := EXISTS (
      SELECT 1 FROM public.fin_alertas fa
      WHERE fa.dismissed_at IS NULL
        AND fa.tipo IN ('data_health_reposicao_disparo',
                        'data_health_reposicao_portal_pipeline',
                        'data_health_reposicao_portal_humano',
                        'data_health_reposicao_sugestoes')
    );
    -- v2: SEM janela de horário. Auto-aprova a qualquer hora que cruzar a régua; a compra
    -- dispara no próximo corte (a edge disparar-pedidos-aprovados pega o backlog de
    -- auto-aprovados de data_ciclo anterior — ver nota DISPARO no fim da migration).
  END IF;

  -- 1) NOVOS: pedido pendente ≥ régua do fornecedor configurado, sem alerta ativo → grava
  -- estado + enfileira e-mail (só na transição). Agrupo por (empresa, fornecedor, grupo)
  -- por defesa (a identidade pode ter 2 linhas transitórias: zumbi de ontem + hoje, pré-PR2).
  FOR r IN
    SELECT pcs.empresa, pcs.fornecedor_nome,
           COALESCE(pcs.grupo_codigo, '') AS grupo_codigo,
           MAX(pcs.valor_total) AS valor,
           SUM(COALESCE(pcs.num_skus, 0)) AS num_skus,
           MAX(pcs.id) AS pedido_id,
           COUNT(*) AS qtd_pendentes  -- [AUTO 2/4] >1 = estado anômalo (zumbi) → humano
    FROM public.pedido_compra_sugerido pcs
    WHERE pcs.status = 'pendente_aprovacao'
      AND pcs.fornecedor_nome ILIKE v_fornecedor
      AND pcs.valor_total >= v_threshold
    GROUP BY 1, 2, 3
  LOOP
    -- [AUTO 3/4] tenta a auto-aprovação ANTES de decidir qual e-mail sai. Claim
    -- condicional: corrida com aprovação humana → quem chegar primeiro vence; o
    -- perdedor não loga nem manda e-mail duplicado (FOUND = false).
    v_auto_ok := false;
    v_valor_auto := NULL;
    IF v_auto_on AND NOT v_suspenso AND r.qtd_pendentes = 1   -- v2: sem v_dentro_janela
       -- [POLÍTICA WP] (giro de corante, Fase 2, §8.7): pedido com QUALQUER item decidido pela política WP (âncora QT
       -- ou GL escolhido) nunca é auto-aprovado. O pedido INTEIRO fica para a aprovação humana, e o e-mail "pronto pra
       -- aprovar" segue saindo. Prova: db/test-tint-politica-wp-motor.sh (tick sobre pedido misto elegível no resto).
       AND NOT EXISTS (SELECT 1 FROM public.pedido_compra_item pci_wp
                        WHERE pci_wp.pedido_id = r.pedido_id AND pci_wp.politica_wp_id IS NOT NULL) THEN
      -- passa a régua (threshold) — a função valida a soma dos ITENS contra ela (P1.2).
      v_elig := public.reposicao_pedido_auto_aprovavel(r.pedido_id, v_threshold, v_delta_max, v_cooldown);
      IF COALESCE((v_elig->>'elegivel')::boolean, false) THEN
        UPDATE public.pedido_compra_sugerido
        SET aprovado_em = now(),
            aprovado_por = 'auto:sayerlack-v2',
            status = 'aprovado_aguardando_disparo'
        WHERE id = r.pedido_id
          AND status = 'pendente_aprovacao'
          AND aprovado_em IS NULL
          AND cancelado_em IS NULL;
        IF FOUND THEN
          v_auto_ok := true;
          -- valor REAL = soma dos itens (P1.2), não o cabeçalho r.valor que pode divergir.
          v_valor_auto := COALESCE((v_elig->>'valor_itens')::numeric, r.valor);
          INSERT INTO public.reposicao_auto_aprovacao_log
            (pedido_id, empresa, fornecedor_nome, grupo_codigo, valor_total,
             valor_anterior, delta_pct, regua)
          VALUES
            (r.pedido_id, r.empresa, r.fornecedor_nome, r.grupo_codigo, v_valor_auto,
             (v_elig->>'valor_anterior')::numeric, (v_elig->>'delta_pct')::numeric, v_threshold);
        END IF;
      END IF;
    END IF;

    INSERT INTO public.reposicao_alerta_pedido_minimo
      (empresa, fornecedor_nome, grupo_codigo, pedido_id, valor_alertado, valor_ultimo)
    VALUES (r.empresa, r.fornecedor_nome, r.grupo_codigo, r.pedido_id, r.valor, r.valor)
    ON CONFLICT (empresa, fornecedor_nome, grupo_codigo) WHERE resolvido_em IS NULL
    DO NOTHING;

    IF FOUND THEN
      -- [AUTO 4/4] transição: informativo (máquina aprovou) OU call-to-action (fluxo atual).
      IF v_auto_ok THEN
        INSERT INTO public.fornecedor_alerta (empresa, tipo, severidade, titulo, mensagem, status)
        VALUES (
          lower(r.empresa),
          'reposicao_pedido_minimo',
          'atencao',
          '[Compras] Auto-aprovado: pedido ' || r.fornecedor_nome || ' de R$ ' || round(COALESCE(v_valor_auto, r.valor))::text,
          'O pedido sugerido de ' || r.fornecedor_nome
            || CASE WHEN r.grupo_codigo <> '' THEN ' (grupo ' || r.grupo_codigo || ')' ELSE '' END
            || ' atingiu R$ ' || round(COALESCE(v_valor_auto, r.valor))::text
            || ' (' || r.num_skus::text || ' SKUs) e foi APROVADO AUTOMATICAMENTE — piloto: delta '
            || COALESCE((v_elig->>'delta_pct')::text, '?') || '% vs último disparo do grupo (R$ '
            || COALESCE(round((v_elig->>'valor_anterior')::numeric)::text, '?')
            || '), dentro do limite. Dispara no próximo corte automático. Para VETAR, cancele em '
            || 'Reposição → Pedidos (https://steu.lovable.app/admin/reposicao/pedidos) antes do corte. '
            || 'Fusível: company_config → reposicao_auto_aprovacao_ativa = false desliga o piloto.',
          'pendente_notificacao'
        );
      ELSE
        -- Transição: 1 e-mail. Link GENÉRICO pra tela (deep-link ?id= morreria na regeneração).
        INSERT INTO public.fornecedor_alerta (empresa, tipo, severidade, titulo, mensagem, status)
        VALUES (
          lower(r.empresa),
          'reposicao_pedido_minimo',
          'atencao',
          '[Compras] Pedido ' || r.fornecedor_nome || ' atingiu R$ ' || round(r.valor)::text
            || ' — pronto pra aprovar',
          'O pedido sugerido de ' || r.fornecedor_nome
            || CASE WHEN r.grupo_codigo <> '' THEN ' (grupo ' || r.grupo_codigo || ')' ELSE '' END
            || ' acumulou R$ ' || round(r.valor)::text
            || ' (' || r.num_skus::text || ' SKUs) — acima do mínimo de faturamento (R$ '
            || round(v_threshold)::text || '). Aprovar dispara na hora: '
            || 'Reposição → Pedidos (https://steu.lovable.app/admin/reposicao/pedidos). '
            || 'Quando você aprovar (ou o pedido sair da régua), este aviso re-arma sozinho.',
          'pendente_notificacao'
        );
      END IF;
    ELSE
      IF v_auto_ok THEN
        -- [AUTO 4/4] alerta call-to-action já estava ativo e a máquina aprovou AGORA
        -- (ex.: fusível ligado depois do alerta) → informativo é transição real.
        INSERT INTO public.fornecedor_alerta (empresa, tipo, severidade, titulo, mensagem, status)
        VALUES (
          lower(r.empresa),
          'reposicao_pedido_minimo',
          'atencao',
          '[Compras] Auto-aprovado: pedido ' || r.fornecedor_nome || ' de R$ ' || round(COALESCE(v_valor_auto, r.valor))::text,
          'O pedido sugerido de ' || r.fornecedor_nome
            || CASE WHEN r.grupo_codigo <> '' THEN ' (grupo ' || r.grupo_codigo || ')' ELSE '' END
            || ' (R$ ' || round(COALESCE(v_valor_auto, r.valor))::text || ', ' || r.num_skus::text
            || ' SKUs) foi APROVADO AUTOMATICAMENTE — piloto: delta '
            || COALESCE((v_elig->>'delta_pct')::text, '?') || '% vs último disparo do grupo (R$ '
            || COALESCE(round((v_elig->>'valor_anterior')::numeric)::text, '?')
            || '). Dispara no próximo corte automático. Para VETAR, cancele em '
            || 'Reposição → Pedidos (https://steu.lovable.app/admin/reposicao/pedidos) antes do corte. '
            || 'Fusível: company_config → reposicao_auto_aprovacao_ativa = false desliga o piloto.',
          'pendente_notificacao'
        );
      ELSE
        -- Alerta já ativo: só atualiza o último valor visto (3.2k→10k NÃO re-spamma; o valor
        -- vivo está no cockpit).
        UPDATE public.reposicao_alerta_pedido_minimo a
        SET valor_ultimo = r.valor, pedido_id = r.pedido_id
        WHERE a.empresa = r.empresa AND a.fornecedor_nome = r.fornecedor_nome
          AND a.grupo_codigo = r.grupo_codigo AND a.resolvido_em IS NULL;
      END IF;
    END IF;
  END LOOP;

  -- 2) RESOLVE (re-arma): alerta ativo sem pedido pendente ≥ régua correspondente — o founder
  -- aprovou/cancelou, o corte expirou, ou o valor caiu. O próximo pedido do grupo que cruzar a
  -- régua gera e-mail NOVO. (Sem filtro de fornecedor aqui de propósito: se o pattern da config
  -- mudar, alertas órfãos do pattern antigo resolvem sozinhos.)
  -- [AUTO] nota: pedido auto-aprovado sai de pendente NESTA execução → o estado da identidade
  -- resolve aqui embaixo no mesmo tick (vida curta, consistente; o informativo já saiu acima).
  UPDATE public.reposicao_alerta_pedido_minimo a
  SET resolvido_em = now()
  WHERE a.resolvido_em IS NULL
    AND NOT EXISTS (
      SELECT 1 FROM public.pedido_compra_sugerido pcs
      WHERE pcs.empresa = a.empresa
        AND pcs.fornecedor_nome = a.fornecedor_nome
        AND COALESCE(pcs.grupo_codigo, '') = a.grupo_codigo
        AND pcs.status = 'pendente_aprovacao'
        AND pcs.valor_total >= v_threshold
    );
END;
$function$;
-- ACL re-emitido nomeando as roles (= a PROD em 2026-12-05: só o dono e o service_role executam).
REVOKE ALL ON FUNCTION public.reposicao_alerta_pedido_minimo_tick() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.reposicao_alerta_pedido_minimo_tick() TO service_role;

-- ── Oportunidade: reserva por GRUPO WP, sentido normal → oportunidade (§8.4) ──────────────────────────────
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
  -- Remove pedidos oportunidade pendentes do mesmo ciclo (idempotente)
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
  oportunidades AS (
    SELECT *,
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
    FROM v_oportunidade_economica_hoje voeh
    WHERE voeh.empresa = p_empresa
      AND voeh.cenario = ANY(p_cenarios)
      AND voeh.economia_bruta_estimada > 0
      AND voeh.qtde_oportunidade > 0
      -- [SIMETRIA-NORMAL] não oferecer SKU que JÁ está em pedido NORMAL economicamente ativo
      -- (espelha o NOT EXISTS 4/4 da RPC normal, na direção inversa — anti compra dupla).
      AND NOT EXISTS (
            SELECT 1
            FROM pedido_compra_item pcin
            JOIN pedido_compra_sugerido pcsn ON pcsn.id = pcin.pedido_id
            WHERE pcsn.empresa = p_empresa
              AND COALESCE(pcsn.tipo_ciclo, 'normal') = 'normal'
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
              AND pcsn.data_ciclo >= (p_data_ciclo - INTERVAL '7 days')
              -- [POLÍTICA WP] para WP com piloto ligado a reserva é do GRUPO (QT+GL): a sugestão normal de QUALQUER
              -- embalagem do grupo atende a mesma necessidade. Desligado, wp_piloto é vazio = o predicado de antes.
              AND (pcin.sku_codigo_omie = voeh.sku_codigo_omie::text
                   OR pcin.sku_codigo_omie IN (SELECT wpp.sku_par FROM wp_piloto wpp WHERE wpp.sku = voeh.sku_codigo_omie::text))
          )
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
      SUM(o.qtde_oportunidade * o.preco_item_eoq),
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
    economia_estimada_valor
  )
  SELECT
    pc.id,
    o.sku_codigo_omie,
    o.sku_descricao,
    NULL, NULL, NULL,  -- não aplicável em oportunidade
    o.qtde_oportunidade,
    o.qtde_oportunidade,
    o.preco_item_eoq * (1 - o.desconto_total_perc / 100),
    o.qtde_oportunidade * o.preco_item_eoq * (1 - o.desconto_total_perc / 100),
    false,
    CASE
      WHEN o.cenario IN ('promo_flat') THEN 'flat'
      WHEN o.cenario IN ('promo_volume', 'promo_e_aumento') THEN 'forward_buying'
      ELSE NULL
    END,
    o.promo_item_id,
    o.preco_item_eoq,
    o.desconto_total_perc,
    o.economia_bruta_estimada
  FROM v_oportunidade_economica_hoje o
  JOIN pedidos_criados pc ON (
    pc.fornecedor_nome = o.fornecedor_nome
    AND pc.tipo_ciclo = CASE
      WHEN o.cenario IN ('promo_flat', 'promo_volume', 'promo_e_aumento')
        THEN 'oportunidade_promo'
      ELSE 'oportunidade_aumento'
    END
  )
  WHERE o.empresa = p_empresa
    AND o.cenario = ANY(p_cenarios)
    AND o.economia_bruta_estimada > 0
    AND o.qtde_oportunidade > 0
    -- [SIMETRIA-NORMAL] mesmo filtro do CTE — o INSERT de itens re-lê a view; sem o espelho,
    -- um SKU excluído do header entraria como item de pedido criado por outros SKUs.
    AND NOT EXISTS (
          SELECT 1
          FROM pedido_compra_item pcin
          JOIN pedido_compra_sugerido pcsn ON pcsn.id = pcin.pedido_id
          WHERE pcsn.empresa = p_empresa
            AND COALESCE(pcsn.tipo_ciclo, 'normal') = 'normal'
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
            AND pcsn.data_ciclo >= (p_data_ciclo - INTERVAL '7 days')
            -- [POLÍTICA WP] o mesmo predicado de grupo do CTE (o INSERT de itens re-lê a view).
            AND (pcin.sku_codigo_omie = o.sku_codigo_omie::text
                 OR pcin.sku_codigo_omie IN (SELECT wpp.sku_par FROM wp_piloto wpp WHERE wpp.sku = o.sku_codigo_omie::text))
        );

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
-- ACL re-emitido nomeando as roles que a chamam (cron/edge como service_role; a tela como authenticated).
GRANT EXECUTE ON FUNCTION public.gerar_pedidos_oportunidade_ciclo(text, date, text[]) TO authenticated, service_role;

-- PÓS do tick e da oportunidade: o corpo vivo é ESTE (a régua da PRE), atributos e ACL preservados.
DO $pos_tick_oport$
BEGIN
  IF (SELECT md5(p.prosrc) FROM pg_catalog.pg_proc p
       WHERE p.oid = to_regprocedure('public.reposicao_alerta_pedido_minimo_tick()')) IS DISTINCT FROM 'fbf2f58a2df761a5ddd90c011d940786' THEN
    RAISE EXCEPTION 'POS-T1 FALHOU: reposicao_alerta_pedido_minimo_tick não é o corpo com o veto WP';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_proc p
                  WHERE p.oid = to_regprocedure('public.reposicao_alerta_pedido_minimo_tick()')
                    AND p.prosecdef AND p.provolatile = 'v'
                    AND array_to_string(p.proconfig, ';') = 'search_path=public, pg_temp')
     OR has_function_privilege('anon', 'public.reposicao_alerta_pedido_minimo_tick()', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public.reposicao_alerta_pedido_minimo_tick()', 'EXECUTE')
     OR NOT has_function_privilege('service_role', 'public.reposicao_alerta_pedido_minimo_tick()', 'EXECUTE') THEN
    RAISE EXCEPTION 'POS-T2 FALHOU: atributos/ACL do tick mudaram (DEFINER, volátil, search_path; só service_role executa)';
  END IF;
  IF (SELECT md5(p.prosrc) FROM pg_catalog.pg_proc p
       WHERE p.oid = to_regprocedure('public.gerar_pedidos_oportunidade_ciclo(text, date, text[])')) IS DISTINCT FROM '8da9fd081a092868676bec761be45fb2' THEN
    RAISE EXCEPTION 'POS-O1 FALHOU: gerar_pedidos_oportunidade_ciclo não é o corpo com a reserva por grupo WP';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_proc p
                  WHERE p.oid = to_regprocedure('public.gerar_pedidos_oportunidade_ciclo(text, date, text[])')
                    AND NOT p.prosecdef AND p.provolatile = 'v'
                    AND array_to_string(p.proconfig, ';') = 'search_path=public, pg_temp') THEN
    RAISE EXCEPTION 'POS-O2 FALHOU: atributos da oportunidade mudaram (INVOKER, volátil, search_path)';
  END IF;
  -- As funções novas: DEFINER onde precisa, e fechadas nas DUAS pontas (PUBLIC e anon).
  IF has_function_privilege('anon', 'public.tint_politica_wp_decisao_em(text, timestamptz)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.tint_politica_wp_recalcular(timestamptz)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public.tint_politica_wp_recalcular(timestamptz)', 'EXECUTE')
     OR has_function_privilege('service_role', 'public.tint_politica_wp_recalcular(timestamptz)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.tint_politica_wp_ligar(bigint, text)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.tint_politica_wp_skus_piloto(text)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public.tint_politica_wp_serie_em(text, timestamptz, uuid)', 'EXECUTE')
     OR NOT has_function_privilege('service_role', 'public.tint_politica_wp_decisao_em(text, timestamptz)', 'EXECUTE')
     OR NOT has_function_privilege('authenticated', 'public.tint_politica_wp_decisao_em(text, timestamptz)', 'EXECUTE') THEN
    RAISE EXCEPTION 'POS-P1 FALHOU: ACL das funções da política WP';
  END IF;
  IF NOT (SELECT relrowsecurity FROM pg_catalog.pg_class WHERE oid = 'public.tint_politica_wp'::regclass)
     OR NOT (SELECT relrowsecurity FROM pg_catalog.pg_class WHERE oid = 'public.tint_politica_wp_config'::regclass)
     OR has_table_privilege('authenticated', 'public.tint_politica_wp', 'INSERT')
     OR has_table_privilege('authenticated', 'public.tint_politica_wp_config', 'UPDATE')
     OR has_table_privilege('anon', 'public.tint_politica_wp', 'SELECT') THEN
    RAISE EXCEPTION 'POS-P2 FALHOU: RLS/ACL das tabelas da política WP';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM cron.job WHERE jobname = 'tint-politica-wp-recalcular' AND schedule = '10 9 * * *'
                  AND command LIKE '%tint_politica_wp_recalcular(now())%') THEN
    RAISE EXCEPTION 'POS-P3 FALHOU: cron tint-politica-wp-recalcular ausente';
  END IF;
  IF EXISTS (SELECT 1 FROM public.tint_politica_wp_config WHERE ativo) THEN
    RAISE EXCEPTION 'POS-P4 FALHOU: há WP ligado — esta migration nasce DESLIGADA';
  END IF;
  RAISE NOTICE 'POLITICA-WP-TICK-OPORT-OK';
END
$pos_tick_oport$;

-- ── O motor por ÚLTIMO, seguido da cauda autocontida e da PÓS: db/embalagem-motor-rpc.sql é a cópia deste trecho até o FIM.

CREATE OR REPLACE FUNCTION public.gerar_pedidos_sugeridos_ciclo(p_empresa text DEFAULT 'OBEN'::text, p_data_ciclo date DEFAULT ((now() AT TIME ZONE 'America/Sao_Paulo'::text))::date)
 RETURNS TABLE(pedidos_gerados integer, skus_incluidos integer, valor_total_ciclo numeric, bloqueados integer)
 LANGUAGE plpgsql
 SET search_path TO 'public', 'pg_temp'
 SET statement_timeout TO '120s'
AS $function$
DECLARE
  v_pedidos INT := 0;
  v_skus INT := 0;
  v_valor NUMERIC := 0;
  v_bloqueados INT := 0;
  v_stale_dias INT := 45;  -- motor confia no preço-app por N dias (painel usa 24h; manual precisa folga). Config abaixo.
  v_run_id uuid := gen_random_uuid();  -- [GATE estoque-não-confirmado] carimba os suprimidos desta execução no log
  -- [TETO cobertura] NULL = classe sem teto (cap desligado). Flag por empresa nasce false; dias só valem com a flag.
  v_teto_ativo boolean := false;
  v_teto_b numeric := NULL;
  v_teto_c numeric := NULL;
  -- [COMPROMETIDO] janela de frescor da RELEITURA do pedido de venda no Omie. CONSTANTE de propósito: 7d seria
  -- outra análise (Codex 2026-10-10), não um ajuste de config. O que a config faz é só DESLIGAR (v_comp_ativo).
  v_comp_horas CONSTANT int := 36;
  v_comp_ativo boolean := false;
  -- [POLÍTICA WP] (giro de corante, Fase 2, §8) desligador global por empresa, fail-off (ausente/≠'true' = desligado), e a
  -- decisão por âncora QT lida UMA vez por execução, num passo PL/pgSQL separado: desligado, o motor nem planeja a chamada
  -- a tint_politica_wp_decisao_em, e todo SKU sai idêntico ao de antes (paridade por EXCEPT ALL em
  -- db/test-tint-politica-wp-motor.sh).
  v_wp_ativo boolean := false;
  v_wp jsonb := '[]'::jsonb;
BEGIN
  -- [INTRADAY 1/4] serializa execuções concorrentes (cron 2/2h × botão "Recalcular" × retry).
  PERFORM pg_advisory_xact_lock(hashtext('gerar_pedidos_sugeridos_ciclo:' || lower(p_empresa)));

  IF (SELECT count(*) FILTER (WHERE tipo_produto IS NOT NULL) FROM public.omie_products WHERE account = lower(p_empresa)) = 0 THEN
    RAISE EXCEPTION 'tipo_produto_unhealthy: sinal de classificação ausente em omie_products(account=%) — recusando gerar compras p/ não tratar Produto Acabado como comprável', lower(p_empresa);
  END IF;

  -- Janela de frescor do preço-app que o motor aceita p/ trocar a embalagem (decisão B da spec). Global.
  SELECT COALESCE((SELECT NULLIF(btrim(value), '')::int
                   FROM company_config WHERE key = 'embalagem_preco_motor_stale_dias' LIMIT 1), 45)
    INTO v_stale_dias;

  -- [TETO cobertura] Config POR EMPRESA, fail-off: flag ausente/≠true → cap desligado; dias com parse blindado
  -- (regex antes do cast — valor lixo NUNCA aborta o recálculo, só desliga o teto daquela classe). '0' → NULL.
  SELECT COALESCE((SELECT lower(btrim(value)) = 'true' FROM company_config
                   WHERE key = 'reposicao_teto_cobertura_' || lower(p_empresa) || '_ativa' LIMIT 1), false)
    INTO v_teto_ativo;
  IF v_teto_ativo THEN
    SELECT NULLIF((SELECT CASE WHEN btrim(value) ~ '^[0-9]+$' THEN btrim(value)::numeric END
                   FROM company_config
                   WHERE key = 'reposicao_teto_cobertura_' || lower(p_empresa) || '_dias_b' LIMIT 1), 0)
      INTO v_teto_b;
    SELECT NULLIF((SELECT CASE WHEN btrim(value) ~ '^[0-9]+$' THEN btrim(value)::numeric END
                   FROM company_config
                   WHERE key = 'reposicao_teto_cobertura_' || lower(p_empresa) || '_dias_c' LIMIT 1), 0)
      INTO v_teto_c;
  END IF;

  -- [COMPROMETIDO] Desligador POR EMPRESA: 'true' liga, qualquer outro valor desliga (= o motor de antes). Chave
  -- ausente (ou valor NULL) → ligado SÓ na oben, a única empresa onde a unidade e o Omie foram medidos.
  SELECT COALESCE((SELECT lower(btrim(value)) = 'true' FROM company_config
                   WHERE key = 'reposicao_comprometido_' || lower(p_empresa) || '_ativo' LIMIT 1),
                  lower(p_empresa) = 'oben')
    INTO v_comp_ativo;

  -- [POLÍTICA WP] chave company_config reposicao_politica_wp_<empresa>_ativo; os WP ligados ficam em tint_politica_wp_config.
  SELECT COALESCE((SELECT lower(btrim(value)) = 'true' FROM company_config
                   WHERE key = 'reposicao_politica_wp_' || lower(p_empresa) || '_ativo' LIMIT 1), false)
    INTO v_wp_ativo;
  IF v_wp_ativo THEN
    SELECT COALESCE(jsonb_agg(to_jsonb(d)), '[]'::jsonb) INTO v_wp
      FROM public.tint_politica_wp_decisao_em(p_empresa, now()) d;
  END IF;

  -- [INTRADAY 2/4] expira pendentes NORMAIS de ciclos anteriores (zumbis pós-corte).
  UPDATE pedido_compra_sugerido
  SET status = 'expirado_sem_aprovacao', atualizado_em = now()
  WHERE empresa = p_empresa
    AND data_ciclo < p_data_ciclo
    AND status = 'pendente_aprovacao'
    AND COALESCE(tipo_ciclo, 'normal') = 'normal';

  -- [INTRADAY 3/4] limpeza do dia: só ciclo NORMAL (preserva oportunidade/promoção pendentes) e
  -- INCLUI bloqueado_guardrail do dia (re-avaliado a cada rodada; anti compra dupla).
  DELETE FROM pedido_compra_sugerido
  WHERE empresa = p_empresa AND data_ciclo = p_data_ciclo
    AND status IN ('pendente_aprovacao', 'bloqueado_guardrail')
    AND COALESCE(tipo_ciclo, 'normal') = 'normal';

  WITH em_transito AS (
    SELECT pcs2.empresa, pci.sku_codigo_omie::text AS sku_codigo_omie, SUM(pci.qtde_final) AS qtde
    FROM pedido_compra_item pci
    JOIN pedido_compra_sugerido pcs2 ON pcs2.id = pci.pedido_id
    -- [RELÓGIO ÚNICO] o retrato que o motor lê (1 linha por SKU: pkey empresa+sku — o LEFT JOIN não duplica item).
    LEFT JOIN sku_estoque_atual sea_c ON sea_c.empresa = pcs2.empresa AND sea_c.sku_codigo_omie = pci.sku_codigo_omie::text
    WHERE pcs2.empresa = p_empresa
      AND (
        -- [SIMULADO] 'disparado_simulado' É pedido real: o dry_run da edge chama IncluirPedCompra no Omie.
        -- Fora desta lista ele sumia do "a caminho" (o 2º ramo exige nº Omie NULL) → compra dupla.
        -- [RELÓGIO ÚNICO] O corte dos pedidos do app é o do SYNC que publicou o pendente, não o do ciclo. O
        -- omie-sync-estoque tira do pendente os pedidos do app com data_ciclo >= (dia SP em que rodou) − 7 e grava
        -- ultima_sincronizacao na MESMA linha e no MESMO upsert do pendente; cortar aqui pelo dia do ciclo deixava o
        -- vão [S−7, D−8] fora dos dois lados quando o sync do dia falhava = contado 0× = COMPRA DUPLA (medido:
        -- 06/11 e 11/11/2026, 6 e 3 pedidos no vão). Dia do retrato com 1 h de folga (run que cruza a meia-noite
        -- grava depois de ler: erra para contar 2×, o lado recuperável) e nunca depois do corte de antes (LEAST:
        -- este conserto só ACRESCENTA a caminho). Retrato sem data (NULL): LEAST ignora NULL = o corte de antes. Por SKU: o
        -- upsert do sync é por linha (gravação parcial deixa linhas de retratos diferentes).
        -- Prova: db/test-acaminho-relogio-unico.sh.
        (pcs2.status IN ('aprovado_aguardando_disparo','disparado','disparado_simulado','concluido_recebido') AND pcs2.data_ciclo >= (LEAST(p_data_ciclo, ((sea_c.ultima_sincronizacao - INTERVAL '1 hour') AT TIME ZONE 'America/Sao_Paulo')::date) - 7)
         -- [FANTASMA] Erro TERMINAL do portal NÃO é estoque a caminho. 'erro_nao_retentavel' só é alcançado
         -- com efetivarAttempted=false — o resultado AMBÍGUO tem estado PRÓPRIO (aceito_portal_sem_protocolo
         -- / indeterminado_requer_conciliacao), então este status significa "nada foi colocado no fornecedor".
         -- Contá-lo inflava o estoque efetivo e SUPRIMIA a recompra por 7 dias (pedido #1276: 4 SKUs no ou
         -- abaixo do ponto de pedido ficaram 7 dias sem sugestão, 3 deles classe A).
         -- As 3 guardas são fail-CLOSED: basta UM sinal de que algo chegou (protocolo do portal ou nº do
         -- pedido no Omie) para seguir contando. Subcomprar é recuperável; comprar duas vezes queima caixa.
         -- IS NOT DISTINCT FROM, não "=": negação é NULL-blind. Com "=" e status_envio_portal NULL o
         -- predicado interno vira NULL, NOT(NULL) é NULL, e o pedido SAUDÁVEL some desta CTE — o motor
         -- recompraria TODO SKU em pedido aprovado ainda não disparado (compra dupla em escala, não só no
         -- caso fantasma). Com IS NOT DISTINCT FROM, NULL dá false → NOT(false) → segue contando.
         -- Pego pelo db/test-em-transito-erro-terminal.sh (S7 + falsificação F5).
         AND NOT (
           pcs2.status = 'aprovado_aguardando_disparo'
           AND pcs2.status_envio_portal IS NOT DISTINCT FROM 'erro_nao_retentavel'
           AND pcs2.portal_protocolo IS NULL
           AND pcs2.omie_pedido_compra_numero IS NULL
         ))
        OR (pcs2.status_envio_portal IN ('sucesso_portal','enviado_portal') AND pcs2.portal_protocolo IS NOT NULL AND pcs2.omie_pedido_compra_numero IS NULL AND pcs2.status NOT IN ('cancelado','expirado_sem_aprovacao'))
      )
    GROUP BY pcs2.empresa, pci.sku_codigo_omie
  ),
  -- [COMPROMETIDO] Estoque já VENDIDO em pedido de venda ABERTO no Omie. O Omie da Oben não reserva (disponível =
  -- físico em 500/500 SKUs, 2026-10-10) e só baixa o físico na NF: sem isto o motor via como livre o que já
  -- tem dono e não comprava. Abertos = os 3 status pré-NF (etapa 10 → importado, 20 → enviado, 50 → separacao).
  -- PRECISÃO > RECALL: subcontar é o motor de antes (seguro); supercontar fabrica compra. Por isso só conta:
  --   · a linha CANÔNICA importada do Omie (hash_payload 'omie_…'); o gêmeo push do app fica fora (dupla contagem);
  --   · pedido RELIDO pelo Omie nas últimas 36 h (omie_reconciliado_em). Há ~2.500 pedidos velhos parados em status
  --     aberto sem releitura — lixo que fabricaria compra. A releitura é a ListarPedidos por inclusão OU alteração
  --     (2/2h, janela 7d; 1×/dia, 30d): faturar/cancelar/editar é alteração e volta a ser lido. A janela é "visto
  --     há pouco", não prova de que segue aberto: NF emitida entre a releitura e o sync do físico conta 2× por até
  --     ~2h, e pedido EXCLUÍDO no Omie (não volta na listagem) conta até 36 h — o freio é a aprovação humana, que vê
  --     o desconto no item (estoque_comprometido);
  --   · pedido sem irmão de MESMO número (o faturamento parcial — ver [PARCIAL] abaixo);
  --   · quantidade numérica > 0 (ausente/texto/negativa = item ignorado, nunca 0 fabricado nem soma negativa).
  --     Limite conhecido do PRODUTOR: o sync grava `quantidade || 1` (0/ausente no Omie vira 1) — sem efeito medido.
  -- Unidade: a do Omie do SKU, a MESMA do estoque/ponto/máximo — por isso só o caminho SEM grupo de equivalência
  -- o desconta (sku_base): no concentrado WP a venda vem ora em litro, ora em embalagem (medido), e adivinhar é
  -- fabricar. RLS de sales_orders vale (função INVOKER): staff e o cron veem tudo; customer só o seu → subconta.
  comprometido AS (
    SELECT x.sku, SUM(x.q) AS qtde
    FROM (
      -- O cast só sob o CASE: a ordem de avaliação do WHERE não é garantida (o planner pode castar antes de filtrar).
      SELECT it->>'omie_codigo_produto' AS sku,
             CASE WHEN jsonb_typeof(it->'quantidade') = 'number' THEN (it->>'quantidade')::numeric END AS q
      FROM sales_orders so
      CROSS JOIN LATERAL jsonb_array_elements(CASE WHEN jsonb_typeof(so.items) = 'array' THEN so.items ELSE '[]'::jsonb END) it
      WHERE v_comp_ativo
        AND so.account = lower(p_empresa)
        AND so.deleted_at IS NULL
        AND so.hash_payload LIKE 'omie\_%'
        AND so.status IN ('importado', 'separacao', 'enviado')
        AND so.omie_reconciliado_em > now() - make_interval(hours => v_comp_horas)
        -- [PARCIAL] O faturamento parcial do Omie gera OUTRO pedido com o MESMO número, e a origem pode seguir aberta
        -- com a quantidade ORIGINAL (medido: nº 12580 — origem 'importado' e irmão 'faturado' com itens idênticos).
        -- Sem saldo por item não há como separar: número repetido entre os importados da conta → a origem não conta
        -- (1 em 2.323 pedidos em 180 dias). Sem número não dá para conferir → não conta.
        AND so.omie_numero_pedido IS NOT NULL
        AND NOT EXISTS (SELECT 1 FROM sales_orders s2
                         WHERE s2.account = so.account AND s2.omie_numero_pedido = so.omie_numero_pedido
                           AND s2.hash_payload LIKE 'omie\_%' AND s2.id <> so.id)
    ) x
    WHERE x.q > 0 AND x.q < 1e9   -- ausente/texto/zero/negativa = item ignorado (nunca 0 fabricado nem soma negativa)
    GROUP BY 1
  ),
  -- [DEDUP-NFE] 1 obs por (empresa, NFe, SKU); antes: 1 por LINHA de sku_leadtime_history, o que
  -- ponderava o AVG pela multiplicidade (NFe que fatura N pedidos regravava o item N×).
  -- [2 CONSUMIDORES] O filtro de preço saiu do WHERE e virou FILTER na agregação — de propósito.
  -- Esta CTE serve a DOIS consumidores, que fazem perguntas DIFERENTES:
  --   · preco_unitario → "quanto custou?"  ⇒ agrega só a obs precificável (FILTER). Sem nenhuma
  --     ⇒ NULL, e o COALESCE(cmc, …) decide. Ausente ≠ zero.
  --   · n (lido SÓ como `pm.n IS NULL` ⇒ primeira_compra) → "já foi comprado?" ⇒ conta TODA obs.
  --     COMPRAR ≠ SABER QUANTO CUSTOU. Com o filtro no WHERE, a obs cuja quantidade a view NULLa
  --     (cópias divergem) derrubaria o SKU INTEIRO da CTE ⇒ o badge mentiria "primeira compra"
  --     num SKU já comprado. Não é hipótese: medido ZERO no pré-flight e DOIS poucas horas
  --     depois, na MESMA sessão — o resíduo se move (o sync grava). Com o FILTER, o conjunto de
  --     primeira_compra fica IDÊNTICO ao de hoje (medido nos dois sentidos: nenhum SKU entra,
  --     nenhum sai), enquanto o preço passa a ser o deduplicado. É o único ponto em que esta
  --     migration se afasta do "trocar só o FROM" — e é o que a impede de trocar viés por mentira.
  preco_medio AS (
    SELECT slh.empresa::text AS empresa, slh.sku_codigo_omie::text AS sku_codigo_omie,
           AVG(slh.valor_total / NULLIF(slh.quantidade_recebida, 0))
             FILTER (WHERE slh.quantidade_recebida > 0 AND slh.valor_total > 0) AS preco_unitario,
           COUNT(*) AS n
    FROM v_sku_leadtime_efetivo slh
    GROUP BY slh.empresa, slh.sku_codigo_omie
  ),
  -- ── EMBALAGEM (novo) ─────────────────────────────────────────────────────────────────────
  -- Membros ativos dos grupos de equivalência (empresa = lower).
  -- [UNIDADES #2849] conv = unidades Omie (o que o estoque, o ponto e o máximo contam) por embalagem comprada
  -- (o que qtde_final, o em trânsito e o PO contam). Concentrado WP: estoque em L, QT = 0,81 L e GL = 3,24 L.
  -- Vale só com o grupo INTEIRO cadastrado e COERENTE com o fator (u/fator igual em todos os membros: a
  -- escolha QT↔GL compara custo por fator, a quantidade divide por conv — os dois têm de concordar). Senão o
  -- grupo todo volta ao fator relativo, que é a conta de antes (cadastro ausente ≠ 1 L por embalagem).
  equiv AS (
    SELECT q.grupo_id, q.sku, q.fator_para_base,
           CASE WHEN bool_and(q.u IS NOT NULL AND q.u > 0 AND q.u < 1e9) OVER (PARTITION BY q.grupo_id)
                 AND min(q.u / q.fator_para_base) OVER (PARTITION BY q.grupo_id)
                   = max(q.u / q.fator_para_base) OVER (PARTITION BY q.grupo_id)
                THEN q.u ELSE q.fator_para_base END AS conv
    FROM (SELECT grupo_id, sku_codigo_omie::text AS sku, fator_para_base, unidades_omie_por_embalagem AS u
          FROM sku_embalagem_equivalencia
          WHERE empresa = lower(p_empresa) AND ativo = TRUE AND fator_para_base > 0) q
  ),
  -- Só grupos com >= 2 membros têm decisão de embalagem.
  equiv_grupos AS (
    SELECT grupo_id FROM equiv GROUP BY grupo_id HAVING count(*) >= 2
  ),
  -- Preço-app mais recente por SKU (empresa = lower), líquido e > 0.
  preco_app AS (
    SELECT DISTINCT ON (sku_codigo_omie) sku_codigo_omie::text AS sku, preco, capturado_em
    FROM sku_preco_fornecedor_capturado
    WHERE empresa = lower(p_empresa) AND status = 'ok' AND preco > 0
    ORDER BY sku_codigo_omie, capturado_em DESC
  ),
  -- Portal-map ativo por SKU (empresa = upper). Sem map → não dá pra emitir ao portal → inelegível.
  portal_map AS (
    SELECT DISTINCT sku_omie::text AS sku
    FROM sku_fornecedor_externo
    WHERE empresa = p_empresa AND ativo = TRUE AND sku_portal IS NOT NULL AND btrim(sku_portal) <> ''
  ),
  -- [EMBALAGEM PORTAL] fator_conversao = unidades do PORTAL por unidade do OMIE (0,2 = litro → balde 5 L).
  -- Só fator ATIVO, finito e > 0, DIFERENTE de 1, chaveado por (empresa, fornecedor, sku) — a UNIQUE da tabela.
  -- O join adiante exige fornecedor_nome = o da linha (sp.fornecedor_nome): precisão > recall — de-para de
  -- OUTRO fornecedor nunca decide a embalagem desta compra. Fator ≤ 0/NaN/Infinity é ignorado aqui (status quo em L);
  -- a edge, que tem efeito externo, é quem lança (fail-closed na fronteira).
  portal_fator AS (
    SELECT sku_omie::text AS sku, fornecedor_nome, fator_conversao AS fator
    FROM sku_fornecedor_externo
    WHERE empresa = p_empresa AND ativo = TRUE
      AND fator_conversao IS NOT NULL AND fator_conversao > 0 AND fator_conversao <> 1
      AND fator_conversao < 1e9   -- UMA guarda de finitude: NaN e Infinity ordenam ACIMA de todo número em numeric (NaN > 0 é TRUE)
  ),
  -- [P0-a] Saldo físico do Omie por SKU (account-aware; 1 linha/SKU, a mais recente). As 2 fontes de estoque
  -- DIVERGEM: inventory_position tem alguns galões (WP87/WP04), sku_estoque_atual tem outros (WP01). GREATEST
  -- (adiante) pega o galão real de onde estiver.
  inv_saldo AS (
    SELECT DISTINCT ON (omie_codigo_produto) omie_codigo_produto::text AS sku, saldo
    FROM inventory_position
    WHERE account = ANY (CASE lower(p_empresa)
            WHEN 'oben' THEN ARRAY['vendas'::text,'oben'::text]
            WHEN 'colacor' THEN ARRAY['colacor_vendas'::text,'colacor'::text]
            WHEN 'colacor_sc' THEN ARRAY['servicos'::text,'colacor_sc'::text]
            ELSE ARRAY[lower(p_empresa)] END)
    ORDER BY omie_codigo_produto, synced_at DESC NULLS LAST
  ),
  -- [P1-f] Membro ELEGÍVEL p/ a decisão: preço-app FRESCO + portal-map + CATÁLOGO OK (ativo, tipo≠04, família
  -- comprável, ativo_no_omie) — os MESMOS filtros que protegem a âncora, agora também no SKU que pode ser escolhido.
  membro_elegivel AS (
    SELECT e.grupo_id, e.sku, e.fator_para_base, e.conv, pa.preco,
           (pa.preco / e.fator_para_base) AS custo_base
    FROM equiv e
    JOIN equiv_grupos eg ON eg.grupo_id = e.grupo_id
    JOIN preco_app pa ON pa.sku = e.sku AND pa.capturado_em >= now() - make_interval(days => v_stale_dias)
    JOIN portal_map pm ON pm.sku = e.sku
    JOIN omie_products opm ON opm.omie_codigo_produto::text = e.sku AND opm.account = lower(p_empresa)
    LEFT JOIN sku_status_omie ssom ON ssom.empresa = p_empresa AND ssom.sku_codigo_omie = e.sku
    LEFT JOIN familia_nao_comprada fncm ON fncm.empresa = p_empresa AND fncm.familia = opm.familia
    WHERE COALESCE(opm.ativo, TRUE) = TRUE
      AND COALESCE(ssom.ativo_no_omie, TRUE) = TRUE
      AND fncm.id IS NULL
      AND COALESCE(opm.tipo_produto, opm.metadata->>'tipo_produto', '') <> '04'
      AND COALESCE(opm.descricao, '') NOT ILIKE '%450ML'   -- [P1-f] os MESMOS filtros de catálogo da âncora
      AND COALESCE(opm.descricao, '') NOT ILIKE '%405ML'
  ),
  -- Melhor embalagem do grupo (menor custo_base; empate → embalagem maior).
  embalagem_escolhida AS (
    SELECT DISTINCT ON (grupo_id)
           grupo_id, sku AS sku_escolhido, fator_para_base AS fator_escolhido,
           preco AS preco_escolhido, custo_base AS custo_base_escolhido, conv AS conv_escolhido
    FROM membro_elegivel
    ORDER BY grupo_id, custo_base ASC, fator_para_base DESC
  ),
  -- [P0-a/P0-b] Estoque consolidado por grupo (escala unidades-âncora):
  --   físico = Σ GREATEST(inv.saldo, sea.estoque_fisico)   ← pega o galão real de onde estiver
  --   a caminho = Σ [pendente(sea) + em_transito × conv]   ← embalagem em voo conta em unidades Omie (2 GL = 6,48 L no WP; 8 sem cadastro)
  grupo_estoque AS (
    SELECT e.grupo_id,
           SUM(GREATEST(COALESCE(inv.saldo, 0), COALESCE(sea.estoque_fisico, 0)))                              AS fisico_grupo,
           SUM(COALESCE(sea.estoque_pendente_entrada, 0) + COALESCE(et.qtde, 0) * e.conv)           AS acaminho_grupo,
           SUM(GREATEST(COALESCE(inv.saldo, 0), COALESCE(sea.estoque_fisico, 0))
               + COALESCE(sea.estoque_pendente_entrada, 0) + COALESCE(et.qtde, 0) * e.conv)         AS estoque_grupo,
           -- [GATE estoque-não-confirmado] grupo NÃO-CONFIRMADO se QUALQUER membro ATIVO tem seed (cold_start_seed)
           -- sem inventory_position — pode ter saldo real que mudaria a decisão. NÃO conta "sem linha de sea" (galão
           -- legitimamente vive sem sea próprio; o estoque vem de outro membro — só a LINHA isolada gateia sea ausente).
           -- inv por PRESENÇA da linha (não saldo, que pode ser NULL — Codex P1, casa a LINHA); membro INATIVO no Omie
           -- NÃO vota — senão um galão descontinuado seed-only envenenaria o grupo ativo p/ sempre (Codex P1).
           bool_or(COALESCE(sea.fonte_sync, '') = 'cold_start_seed'
                   AND inv.sku IS NULL
                   AND COALESCE(ssg.ativo_no_omie, true) = true)                                               AS grupo_nao_confirmado
    FROM equiv e
    LEFT JOIN sku_estoque_atual sea ON sea.empresa = p_empresa AND sea.sku_codigo_omie = e.sku
    LEFT JOIN inv_saldo inv        ON inv.sku = e.sku
    LEFT JOIN em_transito et       ON et.sku_codigo_omie = e.sku
    LEFT JOIN sku_status_omie ssg  ON ssg.empresa = p_empresa AND ssg.sku_codigo_omie = e.sku  -- [GATE] inativo não vota
    GROUP BY e.grupo_id
  ),
  -- [POLÍTICA WP] §8.1: a decisão UMA vez por âncora QT: pp/máx da versão aplicada (L) e a decomposição físico + a caminho
  -- que o motor usa como posição (no provisório o físico é o do Omie, lido abaixo). Os pontos que leem ponto, máximo,
  -- estoque, físico ou a caminho da âncora leem COALESCE(<efetivo>, <legado>). Vazio quando desligado.
  decisao_wp AS (
    SELECT x.* FROM jsonb_to_recordset(v_wp) AS x(
      ancora_sku text, politica_wp_id bigint, pp_ef numeric, max_ef numeric, posicao_ef numeric,
      fisico_ef numeric, acaminho_ef numeric, estoque_fonte text, estimativa_estado text, estoque_wp_total_l numeric)
  ),
  -- [POLÍTICA WP] §7.3: o GL elegível do grupo (preço-app fresco + portal + catálogo ok), para comparar o DESEMBOLSO com
  -- o QT pela mesma fonte de preço. Lido só na linha com decisão WP.
  wp_gl AS (
    SELECT DISTINCT ON (me.grupo_id) me.grupo_id, me.sku, me.preco, me.conv
    FROM membro_elegivel me
    WHERE me.fator_para_base > 1
    ORDER BY me.grupo_id, me.fator_para_base DESC, me.sku
  ),
  -- ── BASE: 1 linha por ÂNCORA (SKU com sku_parametros, i.e. o quartinho) que dispara ──────────
  sku_base AS (
    SELECT sp.empresa, sp.sku_codigo_omie::text AS ancora_sku, sp.sku_descricao, sp.fornecedor_nome,
           sg.grupo_codigo,
           COALESCE(dw.pp_ef, sp.ponto_pedido) AS ponto_pedido,       -- [POLÍTICA WP] pp/máx da versão aplicada (L)
           COALESCE(dw.max_ef, sp.estoque_maximo) AS estoque_maximo,
           sp.minimo_forcado_manual,
           -- [TETO cobertura] demanda + teto da classe EFETIVA (forcada→abc; hoje forcada é 100% NULL em prod).
           -- teto NULL = linha sem cap (classe A, classe ausente, ou flag/config desligada).
           sp.demanda_media_diaria AS demanda_diaria_linha,
           substring(COALESCE(NULLIF(btrim(sp.classe_forcada), ''), sp.classe_abc::text) FROM 1 FOR 1) AS classe_abc_efetiva,
           CASE substring(COALESCE(NULLIF(btrim(sp.classe_forcada), ''), sp.classe_abc::text) FROM 1 FOR 1)
             WHEN 'B' THEN v_teto_b WHEN 'C' THEN v_teto_c ELSE NULL END AS teto_dias_linha,
           COALESCE(sea.estoque_fisico, 0) AS estoque_fisico_proprio,
           (COALESCE(sea.estoque_pendente_entrada, 0) + COALESCE(et.qtde, 0)) AS acaminho_proprio,
           ea.grupo_id AS equiv_grupo,
           -- [POLÍTICA WP] no grupo WP com decisão, físico e a caminho são os da decisão (o livro de entradas WP, nunca o
           -- pendente do Omie + em_transito crus); no provisório o físico segue o do Omie (fisico_grupo).
           COALESCE(wpx.fisico + wpx.acaminho, ge.estoque_grupo) AS estoque_grupo,
           COALESCE(wpx.fisico, ge.fisico_grupo) AS fisico_grupo,
           COALESCE(wpx.acaminho, ge.acaminho_grupo) AS acaminho_grupo,
           -- estoque efetivo: do GRUPO quando a âncora pertence a um grupo; senão o próprio (no-op p/ a maioria).
           -- [COMPROMETIDO] só na linha SEM grupo (cp casa só ea.grupo_id IS NULL): − o vendido em aberto. Pode ficar
           -- NEGATIVO (vendido > físico): a compra cobre o pedido E repõe o máximo.
           COALESCE(wpx.fisico + wpx.acaminho, ge.estoque_grupo,
                    COALESCE(sea.estoque_fisico, 0) + COALESCE(sea.estoque_pendente_entrada, 0) + COALESCE(et.qtde, 0)
                    - COALESCE(cp.qtde, 0)) AS estoque_efetivo,
           -- rastro: NULL = desconto não se aplica (SKU de grupo ou desligado); 0 = aplicado, nada em aberto.
           CASE WHEN ea.grupo_id IS NULL AND v_comp_ativo THEN COALESCE(cp.qtde, 0) END AS estoque_comprometido,
           ee.sku_escolhido, ee.fator_escolhido, ee.preco_escolhido, ee.custo_base_escolhido,
           ee.conv_escolhido, ea.conv AS conv_ancora,   -- [UNIDADES #2849] NULL p/ SKU sem grupo
           me_anc.custo_base AS ancora_custo_base,  -- NULL = âncora não-elegível → estrito (não troca)
           -- custo da linha p/ a ÂNCORA: cmc account-aware, senão preço médio histórico, senão NULL.
           -- [PRECO-AUSENTE] ausente≠zero — NÃO fabrica R$0 (o gate de auto-aprovação e o disparo já barram custo desconhecido).
           COALESCE(
             ( SELECT ipc.cmc FROM inventory_position ipc
               WHERE ipc.omie_codigo_produto::text = sp.sku_codigo_omie::text
                 AND ipc.account = ANY (CASE lower(p_empresa)
                       WHEN 'oben' THEN ARRAY['vendas'::text,'oben'::text]
                       WHEN 'colacor' THEN ARRAY['colacor_vendas'::text,'colacor'::text]
                       WHEN 'colacor_sc' THEN ARRAY['servicos'::text,'colacor_sc'::text]
                       ELSE ARRAY[lower(p_empresa)] END)
                 AND ipc.cmc > 0
               ORDER BY ipc.synced_at DESC NULLS LAST
               LIMIT 1 ),
             pm.preco_unitario) AS preco_unitario_ancora,   -- [PRECO-AUSENTE] sem fallback 0
           (pm.n IS NULL) AS primeira_compra,
           fh.horario_corte_pedido, fh.valor_maximo_mensal, fh.delta_max_perc,
           -- [GATE estoque-não-confirmado] confirmação por LINHA (SKU isolado): seed-only OU sem linha de estoque
           -- (Codex P1: sea AUSENTE é estoque desconhecido, não zero confirmado), sem inventory_position.
           -- inv via isl = inv_saldo (account-aware ['vendas','oben']), NÃO o ip órfão (account=lower(empresa) só):
           -- o estoque da OBEN vive em 'vendas'; PRESENÇA da linha de inv (isl.sku), p/ casar o gate de grupo.
           ((sea.sku_codigo_omie IS NULL OR COALESCE(sea.fonte_sync, '') = 'cold_start_seed') AND isl.sku IS NULL) AS linha_nao_confirmada,
           -- [POLÍTICA WP] §8.3: o gate de estoque não confirmado vale para o provisório (lê o físico do Omie); na
           -- estimativa o físico vem da contagem.
           CASE WHEN dw.estoque_fonte = 'estimado' THEN false ELSE ge.grupo_nao_confirmado END AS grupo_nao_confirmado,
           sea.fonte_sync AS linha_fonte_sync,
           pf.fator AS fator_portal,  -- [EMBALAGEM PORTAL] NULL = sem de-para com fator ≠ 1 p/ este fornecedor
           -- [POLÍTICA WP] rastro (§8.6) e os preços-app de QT e GL (mesma fonte, §7.3). Tudo NULL fora da decisão WP.
           dw.politica_wp_id, dw.estoque_fonte, dw.estimativa_estado, dw.estoque_wp_total_l,
           me_anc.preco AS wp_qt_preco, wg.sku AS wp_gl_sku, wg.preco AS wp_gl_preco, wg.conv AS wp_gl_conv
    FROM sku_parametros sp
    LEFT JOIN sku_grupo_producao sg ON sg.empresa = sp.empresa AND sg.sku_codigo_omie = sp.sku_codigo_omie::text
    LEFT JOIN sku_estoque_atual sea ON sea.empresa = sp.empresa AND sea.sku_codigo_omie = sp.sku_codigo_omie::text
    LEFT JOIN fornecedor_habilitado_reposicao fh ON fh.empresa = sp.empresa AND fh.fornecedor_nome = sp.fornecedor_nome
    LEFT JOIN omie_products op ON op.omie_codigo_produto::text = sp.sku_codigo_omie::text AND op.account = lower(p_empresa)
    LEFT JOIN familia_nao_comprada fnc ON fnc.empresa = sp.empresa AND fnc.familia = op.familia
    LEFT JOIN em_transito et ON et.empresa = sp.empresa AND et.sku_codigo_omie = sp.sku_codigo_omie::text
    LEFT JOIN preco_medio pm ON pm.empresa = sp.empresa AND pm.sku_codigo_omie = sp.sku_codigo_omie::text
    LEFT JOIN inventory_position ip ON ip.omie_codigo_produto::text = sp.sku_codigo_omie::text AND ip.account = lower(p_empresa)
    LEFT JOIN inv_saldo isl ON isl.sku = sp.sku_codigo_omie::text   -- [GATE] confirmação por inventory_position (account-aware)
    LEFT JOIN sku_status_omie sso ON sso.empresa = sp.empresa AND sso.sku_codigo_omie = sp.sku_codigo_omie::text
    -- equivalência da âncora + estoque consolidado + escolha de embalagem (NULL p/ SKU sem grupo).
    LEFT JOIN equiv ea ON ea.sku = sp.sku_codigo_omie::text
    LEFT JOIN grupo_estoque ge ON ge.grupo_id = ea.grupo_id
    LEFT JOIN embalagem_escolhida ee ON ee.grupo_id = ea.grupo_id
    LEFT JOIN membro_elegivel me_anc ON me_anc.grupo_id = ea.grupo_id AND me_anc.sku = sp.sku_codigo_omie::text
    LEFT JOIN portal_fator pf ON pf.sku = sp.sku_codigo_omie::text AND pf.fornecedor_nome = sp.fornecedor_nome
    LEFT JOIN comprometido cp ON cp.sku = sp.sku_codigo_omie::text AND ea.grupo_id IS NULL   -- [COMPROMETIDO] só sem grupo
    -- [POLÍTICA WP] a decisão só vale com o grupo de equivalência (sem ele ligariam o teto de SKU isolado e a conversão
    -- relativa). wpx = o físico e o a caminho que o motor usa nesta linha.
    LEFT JOIN decisao_wp dw ON dw.ancora_sku = sp.sku_codigo_omie::text AND ea.grupo_id IS NOT NULL
    LEFT JOIN LATERAL (
      SELECT CASE WHEN dw.estoque_fonte = 'provisorio' THEN ge.fisico_grupo ELSE dw.fisico_ef END AS fisico,
             dw.acaminho_ef AS acaminho
    ) wpx ON dw.ancora_sku IS NOT NULL
    LEFT JOIN wp_gl wg ON wg.grupo_id = ea.grupo_id AND dw.ancora_sku IS NOT NULL
    WHERE sp.empresa = p_empresa
      AND sp.habilitado_reposicao_automatica = TRUE
      AND COALESCE(sp.tipo_reposicao, 'automatica') = 'automatica'
      AND sp.fornecedor_nome IS NOT NULL
      AND btrim(sp.fornecedor_nome) <> ''
      AND fnc.id IS NULL
      AND COALESCE(op.ativo, true) = true
      AND COALESCE(sso.ativo_no_omie, true) = true
      AND COALESCE(op.descricao, '') NOT ILIKE '%450ML'
      AND COALESCE(op.descricao, '') NOT ILIKE '%405ML'
      AND COALESCE((
            SELECT COALESCE(op04.tipo_produto, op04.metadata->>'tipo_produto')
            FROM omie_products op04
            WHERE op04.omie_codigo_produto::text = sp.sku_codigo_omie::text
              AND op04.account = lower(p_empresa)
            LIMIT 1
          ), '') <> '04'
      -- [P1-c] A âncora NÃO pode ser um galão (membro fator>1 de um grupo): senão um GL com ponto/max viraria
      -- âncora E seria escolhido por outro membro → 2 linhas do mesmo GL (uma com custo CMC/0). A âncora é
      -- sempre a unidade-base (fator 1). (Hoje no-op: galões têm ponto/max NULL; isto blinda o futuro.)
      AND NOT EXISTS (
            SELECT 1 FROM equiv eg2
            WHERE eg2.sku = sp.sku_codigo_omie::text AND eg2.fator_para_base > 1
          )
      -- [INTRADAY 4/4] o anti-dup de oportunidade foi MOVIDO p/ depois da decisão (skus_necessitando), porque
      -- precisa olhar o SKU FINAL (âncora OU galão escolhido), não o candidato — senão bloquearia o quartinho
      -- mantido por causa de uma oportunidade do galão que nem vai ser comprado. [P1-d, refinado pós-re-Codex]
      -- [POLÍTICA WP] legado não nulo OU decisão WP presente (o WP69 QT tem ponto/máximo NULL e passa a poder disparar).
      AND ((sp.ponto_pedido IS NOT NULL AND sp.estoque_maximo IS NOT NULL) OR dw.ancora_sku IS NOT NULL)
      -- GATILHO consolidado: estoque do GRUPO (ou próprio, − comprometido) <= ponto_pedido da âncora.
      AND COALESCE(wpx.fisico + wpx.acaminho, ge.estoque_grupo,
                   COALESCE(sea.estoque_fisico, 0) + COALESCE(sea.estoque_pendente_entrada, 0) + COALESCE(et.qtde, 0)
                   - COALESCE(cp.qtde, 0)) <= COALESCE(dw.pp_ef, sp.ponto_pedido)
  ),
  -- ── DECISÃO: troca p/ galão só se ESTRITAMENTE mais barato/base e a âncora também é elegível ──
  -- [EMBALAGEM PORTAL] esta CTE decide em unidades-Omie (L) ou em embalagens do grupo; o múltiplo do portal
  -- entra na CTE seguinte (skus_necessitando), que é a que os INSERTs leem.
  skus_decididos AS (
    SELECT b.empresa,
           CASE WHEN trocou THEN b.sku_troca ELSE b.ancora_sku END AS sku_codigo_omie,
           b.ancora_sku, b.equiv_grupo,   -- [COMPRA SUSPENSA] a suspensão casa pelo SKU final OU pela âncora do grupo
           CASE WHEN trocou
                THEN COALESCE((SELECT op2.descricao FROM omie_products op2
                               WHERE op2.omie_codigo_produto::text = b.sku_troca
                                 AND op2.account = lower(p_empresa) LIMIT 1), b.sku_descricao)
                ELSE b.sku_descricao END AS sku_descricao,
           b.fornecedor_nome, b.grupo_codigo, b.ponto_pedido, b.estoque_maximo,
           COALESCE(b.fisico_grupo, b.estoque_fisico_proprio)  AS estoque_fisico,
           COALESCE(b.acaminho_grupo, b.acaminho_proprio)      AS estoque_a_caminho,
           b.estoque_efetivo, b.estoque_comprometido,
           ceil((b.estoque_maximo - b.estoque_efetivo) / COALESCE(b.conv_ancora, 1)) AS qtde_sugerida,  -- gate >0; EMBALAGENS da âncora [UNIDADES #2849]
           -- nº de embalagens do SKU escolhido: ceil(necessidade em unidades Omie / conv) [UNIDADES #2849];
           -- SKU sem grupo divide por 1 (idêntico ao de antes).
           -- [P1-e] minimo_forcado_manual (unidades-âncora) aplicado como piso ANTES de dividir pelo fator.
           -- [TETO cobertura] só o ramo ELSE recebe o cap (trocou ⇒ tem grupo ⇒ cap NULL; min_forcado ⇒ cap NULL).
           -- LEAST na necessidade-âncora ANTES do ceil; cap 0 zera a linha (sai do pedido via skus_inseriveis + log).
           CASE
             WHEN trocou THEN ceil(GREATEST(b.estoque_maximo - b.estoque_efetivo,
                                            COALESCE(b.minimo_forcado_manual, 0)) / b.conv_troca)
             WHEN b.minimo_forcado_manual IS NOT NULL AND b.minimo_forcado_manual > 0
                  THEN ceil(GREATEST(b.estoque_maximo - b.estoque_efetivo, b.minimo_forcado_manual) / COALESCE(b.conv_ancora, 1))
             ELSE ceil(LEAST(b.estoque_maximo - b.estoque_efetivo,
                             COALESCE(b.cap_teto_ancora, b.estoque_maximo - b.estoque_efetivo)) / COALESCE(b.conv_ancora, 1))
           END AS qtde_final,
           -- [TETO cobertura] o que a linha compraria SEM o cap (mesma unidade de qtde_final — embalagens no galão):
           -- rastro p/ item/log; capada ⇔ qtde_final < qtde_sem_teto (comparação nos consumidores).
           CASE
             WHEN trocou THEN ceil(GREATEST(b.estoque_maximo - b.estoque_efetivo,
                                            COALESCE(b.minimo_forcado_manual, 0)) / b.conv_troca)
             WHEN b.minimo_forcado_manual IS NOT NULL AND b.minimo_forcado_manual > 0
                  THEN ceil(GREATEST(b.estoque_maximo - b.estoque_efetivo, b.minimo_forcado_manual) / COALESCE(b.conv_ancora, 1))
             ELSE ceil((b.estoque_maximo - b.estoque_efetivo) / COALESCE(b.conv_ancora, 1))
           END AS qtde_sem_teto,
           b.cap_teto_ancora, b.teto_dias_linha, b.demanda_diaria_linha, b.classe_abc_efetiva,
           -- custo da linha: galão → preço-app (R$/embalagem, nunca 0); quartinho → cmc (R$/unidade Omie) × conv
           -- = R$/embalagem [UNIDADES #2849]; SKU sem grupo × 1.
           -- [POLÍTICA WP] §7.3: com os dois preços da mesma fonte, o item leva o preço-app da embalagem escolhida.
           CASE WHEN trocou THEN b.preco_troca
                WHEN b.wp_cmp THEN b.wp_qt_preco
                ELSE b.preco_unitario_ancora * COALESCE(b.conv_ancora, 1) END AS preco_unitario,
           b.primeira_compra, b.horario_corte_pedido, b.valor_maximo_mensal, b.delta_max_perc,
           -- [GATE estoque-não-confirmado] espelha estoque_efetivo=COALESCE(grupo,linha): decisão pelo grupo usa a
           -- confirmação do grupo; pela linha, a da linha. Suprime quando a fonte é só seed (ausente≠zero, precisão>recall).
           COALESCE(b.grupo_nao_confirmado, b.linha_nao_confirmada) AS suprimido,
           CASE WHEN b.grupo_nao_confirmado THEN 'grupo_membro_seed_only'
                WHEN b.linha_nao_confirmada THEN 'linha_seed_only'
                ELSE NULL END AS motivo,
           b.linha_fonte_sync,
           b.fator_embalagem,
           b.politica_wp_id, b.estoque_fonte, b.estimativa_estado, b.estoque_wp_total_l   -- [POLÍTICA WP] rastro
    FROM (
      SELECT b0.*,
             -- [EMBALAGEM PORTAL] só SKU SEM grupo de equivalência: no grupo, qtde_final já é nº de embalagens
             -- (QT↔GL) e o de-para dos concentrados tem fator 1 — aplicar aqui compraria N× a mais.
             CASE WHEN b0.equiv_grupo IS NULL THEN b0.fator_portal ELSE NULL END AS fator_embalagem,
             -- [POLÍTICA WP] §7.3: na linha com decisão WP e preço-app de QT e GL, a embalagem é a de MENOR DESEMBOLSO
             -- para a necessidade em L já com o piso (mínimo forçado): ⌈q/conv⌉ × preço de cada uma; empate → QT.
             -- Uma embalagem por linha (sem combinar GL + QT). Sem os dois preços → a regra de antes (custo por base).
             CASE WHEN b0.wp_cmp
                  THEN ceil(b0.wp_q / b0.wp_gl_conv) * b0.wp_gl_preco < ceil(b0.wp_q / b0.conv_ancora) * b0.wp_qt_preco
                  ELSE ( b0.sku_escolhido IS NOT NULL
                         AND b0.sku_escolhido <> b0.ancora_sku
                         AND b0.ancora_custo_base IS NOT NULL                 -- âncora elegível (comparável)
                         AND b0.custo_base_escolhido < b0.ancora_custo_base   -- galão estritamente mais barato/base
                       ) END AS trocou,
             CASE WHEN b0.wp_cmp THEN b0.wp_gl_sku ELSE b0.sku_escolhido END AS sku_troca,
             CASE WHEN b0.wp_cmp THEN b0.wp_gl_conv ELSE b0.conv_escolhido END AS conv_troca,
             CASE WHEN b0.wp_cmp THEN b0.wp_gl_preco ELSE b0.preco_escolhido END AS preco_troca,
             -- [TETO cobertura] cap em unidades-âncora; NULL = sem cap. Elegível só SEM grupo de embalagem
             -- (estoque consolidado QT+GL ÷ demanda só da âncora subcontaria → subcompra; Codex P1) e SEM
             -- minimo_forcado_manual (decisão humana vence). Piso de SERVIÇO ceil(pp − estoque): o cap corta o
             -- lote ACIMA do ponto de pedido, nunca a proteção — pp=1/estoque=1 compra 0 (mata o dente 1↔2),
             -- pp alto segue reposto até o pp (sem ruptura). Nunca negativo: no gatilho, estoque ≤ pp.
             CASE
               WHEN b0.teto_dias_linha IS NOT NULL
                AND b0.equiv_grupo IS NULL
                AND COALESCE(b0.minimo_forcado_manual, 0) <= 0
                AND COALESCE(b0.demanda_diaria_linha, 0) > 0
               THEN GREATEST(
                      floor(b0.teto_dias_linha * b0.demanda_diaria_linha - b0.estoque_efetivo),
                      GREATEST(0, ceil(b0.ponto_pedido - b0.estoque_efetivo))
                    )
               ELSE NULL
             END AS cap_teto_ancora
      FROM (
        SELECT sb.*,
               (sb.politica_wp_id IS NOT NULL AND sb.wp_qt_preco IS NOT NULL AND sb.wp_gl_preco IS NOT NULL
                AND sb.conv_ancora IS NOT NULL AND sb.wp_gl_conv IS NOT NULL) AS wp_cmp,
               GREATEST(sb.estoque_maximo - sb.estoque_efetivo, COALESCE(sb.minimo_forcado_manual, 0)) AS wp_q
        FROM sku_base sb
      ) b0
    ) b
    -- [P1-d] [INTRADAY 4/4] anti-dup de oportunidade sobre o SKU FINAL (o que SERÁ gravado: âncora ou galão).
    -- Aqui já se sabe "trocou", então não bloqueia o quartinho mantido por uma oportunidade do galão não-usado.
    WHERE NOT EXISTS (
      SELECT 1
      FROM pedido_compra_item pci9
      JOIN pedido_compra_sugerido pcs9 ON pcs9.id = pci9.pedido_id
      WHERE pcs9.empresa = b.empresa
        AND pcs9.status IN ('pendente_aprovacao', 'bloqueado_guardrail')
        AND COALESCE(pcs9.tipo_ciclo, 'normal') <> 'normal'
        AND (pci9.sku_codigo_omie = CASE WHEN b.trocou THEN b.sku_troca ELSE b.ancora_sku END
             -- [POLÍTICA WP] §8.4: na linha com decisão WP a reserva é do GRUPO (a oportunidade de GL pendente atende a
             -- mesma necessidade da sugestão de QT). Oportunidade expirada sai destes status e libera no ciclo seguinte.
             OR (b.politica_wp_id IS NOT NULL
                 AND pci9.sku_codigo_omie IN (SELECT eq9.sku FROM equiv eq9 WHERE eq9.grupo_id = b.equiv_grupo)))
    )
  ),
  -- ── [EMBALAGEM PORTAL] múltiplo da embalagem do fornecedor, ANTES da aprovação ──────────────────
  -- SKU em LITRO no Omie comprado em BALDE (fator 0,2): 36 L → ceil(7,2) = 8 BB → 40 L. É o número que a
  -- edge enviar-pedido-portal-sayerlack gravaria de qualquer forma no envio (qtdeFisicaOmie(qtdePortal()));
  -- antecipar faz o comprador aprovar o que será comprado. Fórmula espelho do helper qtde-portal.ts:
  --   trim_scale(round(GREATEST(1, ceil(round(q × fator, 6))) / fator, 6))   -- trim_scale: grava 40, não 40.000000
  -- GREATEST(1, …) = o max(1, …) de qtdePortal: necessidade > 0 nunca vira ZERO embalagens (fator minúsculo faria
  -- round(q×f,6)=0 → ceil 0 → a linha sumiria do pedido em silêncio — Codex P1-5). Domínio: 1/fator tem de ser
  -- inteiro em unidades Omie (0,2 → 5 L); com 1/3,6 o resultado 3,6 L seria integerizado depois e a edge leria
  -- 4 L como 2 galões (7,2 L) — só cadastre fator cujo inverso é inteiro.
  -- round6 ANTES do ceil: 36 × (1/3,6) em numeric = 10,000000000000000000008 → ceil 11 = um galão a mais,
  -- sem desfazer. round6 DEPOIS: 3 ÷ 0,3333333333333333 = 9,0000000000000009 → 9 (paridade com o TS).
  -- qtde_sem_teto recebe a MESMA conversão: capada ⇔ qtde_final < qtde_sem_teto compara na MESMA unidade
  -- (cap 27 L→30 L vs 36 L→40 L segue capada; cap 36→40 vs 38→40 deixa de sê-lo porque FISICAMENTE são os
  -- mesmos 8 baldes — o cap não mudou a compra). Linha capada a ZERO fica 0 (o CASE exige > 0).
  -- qtde_sugerida NÃO muda (rastro em embalagens da âncora; a tela mostra "36 → 40" com a causa certa via fator_embalagem_portal).
  -- [COMPRA SUSPENSA] decisão humana registrada em reposicao_compra_suspensa (spec 2026-10-31-reposicao-compra-suspensa):
  -- ATIVA = reativado_em IS NULL (não vence sozinha; revisar_em é data de REVISÃO, não de liberação — Codex P1).
  -- Lida UMA vez por run; a linha é segurada quando o SKU FINAL (âncora ou galão escolhido) OU a ÂNCORA do grupo
  -- está suspensa — COALESCE(âncora, final) dá UM id por linha (sem duplicar o log). Fica em skus_necessitando para
  -- que o log da compra evitada receba a MESMA qtde_final que iria ao pedido (pós-teto, pós-embalagem do portal).
  suspensas_ativas AS (
    SELECT cs.id, cs.sku_codigo_omie::text AS sku
    FROM public.reposicao_compra_suspensa cs
    WHERE cs.empresa = p_empresa AND cs.reativado_em IS NULL
  ),
  skus_necessitando AS (
    SELECT sd.empresa, sd.sku_codigo_omie, sd.sku_descricao, sd.fornecedor_nome, sd.grupo_codigo,
           sd.ponto_pedido, sd.estoque_maximo, sd.estoque_fisico, sd.estoque_a_caminho, sd.estoque_efetivo, sd.estoque_comprometido,
           sd.qtde_sugerida,
           CASE WHEN sd.fator_embalagem IS NOT NULL AND sd.qtde_final > 0
                THEN trim_scale(round(GREATEST(1, ceil(round(sd.qtde_final * sd.fator_embalagem, 6))) / sd.fator_embalagem, 6))
                ELSE sd.qtde_final END AS qtde_final,
           CASE WHEN sd.fator_embalagem IS NOT NULL AND sd.qtde_sem_teto > 0
                THEN trim_scale(round(GREATEST(1, ceil(round(sd.qtde_sem_teto * sd.fator_embalagem, 6))) / sd.fator_embalagem, 6))
                ELSE sd.qtde_sem_teto END AS qtde_sem_teto,
           sd.cap_teto_ancora, sd.teto_dias_linha, sd.demanda_diaria_linha, sd.classe_abc_efetiva,
           sd.preco_unitario, sd.primeira_compra, sd.horario_corte_pedido, sd.valor_maximo_mensal, sd.delta_max_perc,
           sd.suprimido, sd.motivo, sd.linha_fonte_sync,
           CASE WHEN sd.fator_embalagem IS NOT NULL AND sd.qtde_final > 0 THEN sd.fator_embalagem ELSE NULL END
             AS fator_embalagem_portal,
           sd.ancora_sku, sd.equiv_grupo,
           COALESCE(sa_anc.id, sa_fin.id) AS compra_suspensa_id,  -- [COMPRA SUSPENSA] NULL = linha livre
           sd.politica_wp_id, sd.estoque_fonte, sd.estimativa_estado, sd.estoque_wp_total_l   -- [POLÍTICA WP] rastro
    FROM skus_decididos sd
    LEFT JOIN suspensas_ativas sa_anc ON sa_anc.sku = sd.ancora_sku
    LEFT JOIN suspensas_ativas sa_fin ON sa_fin.sku = sd.sku_codigo_omie
  ),
  -- [GATE estoque-não-confirmado] LOG dos suprimidos ANTES de inserir o pedido — senão vira subcompra silenciosa.
  log_ins AS (
    INSERT INTO public.reposicao_estoque_nao_confirmado_log
      (run_id, empresa, sku_codigo_omie, sku_descricao, grupo_codigo, motivo, estoque_efetivo, ponto_pedido, fonte_sync)
    SELECT v_run_id, sn.empresa, sn.sku_codigo_omie, sn.sku_descricao, sn.grupo_codigo, sn.motivo,
           sn.estoque_efetivo, sn.ponto_pedido, sn.linha_fonte_sync
    FROM skus_necessitando sn
    WHERE sn.suprimido AND sn.qtde_sugerida > 0
    RETURNING 1
  ),
  -- [TETO cobertura] LOG de toda linha REDUZIDA pelo cap (parcial ou a zero) — capado_zero sai do pedido, e sem
  -- este rastro seria subcompra silenciosa (mesma lição do gate acima). Suprimido NÃO loga aqui (o gate de
  -- estoque já cobre; estoque declarado não-confiável não sustenta um 2º diagnóstico — Codex P2).
  log_teto_ins AS (
    INSERT INTO public.reposicao_teto_cobertura_log
      (run_id, empresa, sku_codigo_omie, sku_descricao, grupo_codigo, classe_abc, teto_dias, demanda_diaria,
       estoque_efetivo, ponto_pedido, estoque_maximo, cap_teto_ancora, qtde_sem_teto, qtde_final, motivo)
    SELECT v_run_id, sn.empresa, sn.sku_codigo_omie, sn.sku_descricao, sn.grupo_codigo, sn.classe_abc_efetiva,
           sn.teto_dias_linha, sn.demanda_diaria_linha, sn.estoque_efetivo, sn.ponto_pedido, sn.estoque_maximo,
           sn.cap_teto_ancora, sn.qtde_sem_teto, sn.qtde_final,
           CASE WHEN sn.qtde_final <= 0 THEN 'capado_zero' ELSE 'capado_parcial' END
    FROM skus_necessitando sn
    WHERE NOT sn.suprimido AND sn.qtde_sugerida > 0 AND sn.qtde_final < sn.qtde_sem_teto
    RETURNING 1
  ),
  -- [COMPRA SUSPENSA] LOG da compra EVITADA: só a linha que SERIA inserida (passou gate, teto>0, qtde>0) e está
  -- suspensa — bloqueio anterior (gate/teto zero) NÃO conta como evitado pela suspensão (Codex P1). valor NULL
  -- quando o preço é NULL (ausente ≠ zero). É R$ de SUGESTÃO suprimida POR RUN, não caixa economizado.
  log_suspensa_ins AS (
    INSERT INTO public.reposicao_compra_suspensa_log
      (run_id, empresa, suspensa_id, sku_codigo_omie, ancora_sku, grupo_id, sku_descricao, fornecedor_nome,
       qtde_final, preco_unitario, valor_evitado)
    SELECT v_run_id, sn.empresa, sn.compra_suspensa_id, sn.sku_codigo_omie, sn.ancora_sku, sn.equiv_grupo,
           sn.sku_descricao, sn.fornecedor_nome, sn.qtde_final, sn.preco_unitario,
           CASE WHEN sn.preco_unitario IS NOT NULL THEN sn.qtde_final * sn.preco_unitario END
    FROM skus_necessitando sn
    WHERE sn.qtde_sugerida > 0 AND sn.qtde_final > 0 AND NOT sn.suprimido AND sn.compra_suspensa_id IS NOT NULL
    RETURNING 1
  ),
  -- [TETO cobertura] Filtro ÚNICO dos dois INSERTs (Codex P0: divergência entre cabeçalho e item geraria pedido
  -- vazio ou item qtde 0). qtde_final>0 é novo: linha capada a zero fica só no log.
  -- [COMPRA SUSPENSA] compra_suspensa_id IS NULL: a linha suspensa fica só no log acima (mesmo filtro p/ cabeçalho e item).
  skus_inseriveis AS (
    SELECT * FROM skus_necessitando sn
    WHERE sn.qtde_sugerida > 0 AND sn.qtde_final > 0 AND NOT sn.suprimido AND sn.compra_suspensa_id IS NULL
  ),
  pedidos_por_fornecedor_grupo AS (
    INSERT INTO pedido_compra_sugerido (
      empresa, fornecedor_nome, grupo_codigo, data_ciclo, horario_corte_planejado,
      valor_total, num_skus, status, condicao_pagamento_codigo, condicao_pagamento_descricao,
      num_parcelas, dias_parcelas, condicao_origem
    )
    SELECT sn.empresa, sn.fornecedor_nome, sn.grupo_codigo, p_data_ciclo,
           ((p_data_ciclo + MAX(sn.horario_corte_pedido)) AT TIME ZONE 'America/Sao_Paulo'),
           COALESCE(SUM(sn.qtde_final * sn.preco_unitario), 0), COUNT(*),   -- [PRECO-AUSENTE] valor_total é NOT NULL; item.valor_linha segue NULL (honesto)
           'pendente_aprovacao', '000', 'À Vista', 1, NULL, 'default_a_vista'
    FROM skus_inseriveis sn
    GROUP BY sn.empresa, sn.fornecedor_nome, sn.grupo_codigo
    RETURNING id, fornecedor_nome, grupo_codigo
  )
  INSERT INTO pedido_compra_item (
    pedido_id, sku_codigo_omie, sku_descricao, estoque_atual, ponto_pedido, estoque_maximo,
    qtde_sugerida, qtde_final, preco_unitario, valor_linha, primeira_compra,
    estoque_fisico, estoque_a_caminho, qtde_sem_teto, teto_cobertura_aplicado, fator_embalagem_portal,
    estoque_comprometido, politica_wp_id, estoque_fonte, estimativa_estado, estoque_wp_total_l
  )
  SELECT pfg.id, sn.sku_codigo_omie, sn.sku_descricao, sn.estoque_efetivo, sn.ponto_pedido, sn.estoque_maximo,
         sn.qtde_sugerida, sn.qtde_final, sn.preco_unitario, sn.qtde_final * sn.preco_unitario, sn.primeira_compra,
         sn.estoque_fisico, sn.estoque_a_caminho, sn.qtde_sem_teto, (sn.qtde_final < sn.qtde_sem_teto),
         sn.fator_embalagem_portal, sn.estoque_comprometido,
         sn.politica_wp_id, sn.estoque_fonte, sn.estimativa_estado, sn.estoque_wp_total_l
  FROM skus_inseriveis sn
  JOIN pedidos_por_fornecedor_grupo pfg
    -- [GRUPO-NULL] a MESMA partição do GROUP BY acima (que separa NULL de ''). COALESCE(...,'') fundia os
    -- dois: com um SKU de grupo NULL e outro de grupo '' no mesmo fornecedor, cada item casava com os 2
    -- cabeçalhos (4 itens / 16 un em vez de 2 / 8).
    ON pfg.fornecedor_nome = sn.fornecedor_nome AND pfg.grupo_codigo IS NOT DISTINCT FROM sn.grupo_codigo;

  SELECT COUNT(*), COALESCE(SUM(num_skus),0), COALESCE(SUM(valor_total),0)
  INTO v_pedidos, v_skus, v_valor
  FROM pedido_compra_sugerido
  WHERE empresa = p_empresa AND data_ciclo = p_data_ciclo AND status = 'pendente_aprovacao';

  -- [FILA estoque-não-confirmado] carimba ESTE run (limpo OU com supressão) em reposicao_motor_run, p/ a fila da
  -- tela ancorar no ÚLTIMO recálculo — não no último recálculo QUE TEVE supressão. Um run limpo não grava no log de
  -- suprimidos → sem este marcador a mensagem "N fora da compra" grudava por até 24h após o sync já ter confirmado o
  -- estoque (Codex 2026-07-08: é bug de FONTE-DE-VERDADE, não de render). Aditivo, FORA dos CTEs de decisão; mesmo
  -- role/caminho do INSERT no log acima (authenticated já escreve lá, RLS INSERT WITH CHECK true) → NÃO aborta a compra.
  INSERT INTO public.reposicao_motor_run (run_id, empresa, data_ciclo, pedidos_gerados, skus_incluidos, suprimidos_n, capados_n,
                                          suspensas_compra_n)
  VALUES (v_run_id, p_empresa, p_data_ciclo, v_pedidos, v_skus,
          (SELECT count(*) FROM public.reposicao_estoque_nao_confirmado_log WHERE run_id = v_run_id),
          (SELECT count(*) FROM public.reposicao_teto_cobertura_log WHERE run_id = v_run_id),
          (SELECT count(*) FROM public.reposicao_compra_suspensa_log WHERE run_id = v_run_id));

  RETURN QUERY SELECT v_pedidos, v_skus, v_valor, v_bloqueados;
END;
$function$;

-- ── [COMPRA SUSPENSA] o que o motor acima LÊ e ESCREVE — na cauda (depois do CREATE) porque a fonte viva
-- db/embalagem-motor-rpc.sql copia esta migration do CREATE do motor até o FIM (guard embalagem-motor-paridade) e
-- as provas irmãs a carregam como fixture: a cauda tem de ser autocontida (IF NOT EXISTS, idempotente).
-- Spec: docs/superpowers/specs/2026-10-31-reposicao-compra-suspensa-design.md (§3). 1 writer: as RPCs
-- reposicao_compra_suspender/_reativar (SECURITY DEFINER, gate cap_compras_escrever) — a tabela NÃO tem policy de escrita.
CREATE TABLE IF NOT EXISTS public.reposicao_compra_suspensa (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  empresa text NOT NULL,
  sku_codigo_omie bigint NOT NULL,
  motivo text NOT NULL,
  origem text NOT NULL CHECK (origem IN ('ciclo_ui', 'lote_cobertura', 'envelope')),
  lote_id uuid,
  suspenso_por uuid,
  suspenso_por_texto text,
  suspenso_em timestamptz NOT NULL DEFAULT now(),
  revisar_em date NOT NULL,
  reativado_em timestamptz,
  reativado_por uuid,
  motivo_reativacao text,
  foto_saldo numeric,
  foto_cmc numeric,
  foto_valor numeric,
  foto_cobertura_dias numeric,
  foto_cobertura_90d_dias numeric,
  foto_no_motor boolean,
  foto_valor_vendido_90d numeric,
  criado_em timestamptz NOT NULL DEFAULT now()
);
COMMENT ON TABLE public.reposicao_compra_suspensa IS
  'Decisão humana "segurar compra" por SKU. ATIVA = reativado_em IS NULL (não vence sozinha; revisar_em é data de revisão). O motor (gerar_pedidos_sugeridos_ciclo) segura a linha e loga a compra evitada. Escrita só pelas RPCs reposicao_compra_suspender/_reativar.';
CREATE UNIQUE INDEX IF NOT EXISTS uq_reposicao_compra_suspensa_ativa
  ON public.reposicao_compra_suspensa (empresa, sku_codigo_omie) WHERE reativado_em IS NULL;
CREATE INDEX IF NOT EXISTS idx_reposicao_compra_suspensa_emp_lote ON public.reposicao_compra_suspensa (empresa, lote_id);
ALTER TABLE public.reposicao_compra_suspensa ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.reposicao_compra_suspensa FROM PUBLIC;
REVOKE ALL ON public.reposicao_compra_suspensa FROM anon;
REVOKE ALL ON public.reposicao_compra_suspensa FROM authenticated;
-- SELECT explícito: policy sem GRANT deixaria o motor INVOKER (botão "Recalcular" como staff) abortar em 42501 (Codex P1-8).
GRANT SELECT ON public.reposicao_compra_suspensa TO authenticated;
GRANT ALL ON public.reposicao_compra_suspensa TO service_role;
DROP POLICY IF EXISTS reposicao_compra_suspensa_sel ON public.reposicao_compra_suspensa;
CREATE POLICY reposicao_compra_suspensa_sel ON public.reposicao_compra_suspensa
  FOR SELECT TO authenticated
  USING ((SELECT private.cap_compras_ler((SELECT auth.uid()))));

-- Log da compra EVITADA por run (R$ de sugestão suprimida; NÃO é caixa economizado — a mesma necessidade reaparece a
-- cada run enquanto suspensa). Mesmo padrão de ACL do reposicao_teto_cobertura_log: SELECT e INSERT via cap_compras_ler
-- (quem completa a RPC já o tem; WITH CHECK true permitiria falsificar o audit).
CREATE TABLE IF NOT EXISTS public.reposicao_compra_suspensa_log (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  run_id uuid NOT NULL,
  criado_em timestamptz NOT NULL DEFAULT now(),
  empresa text NOT NULL,
  suspensa_id uuid NOT NULL,
  sku_codigo_omie text NOT NULL,
  ancora_sku text,
  grupo_id uuid,
  sku_descricao text,
  fornecedor_nome text,
  qtde_final numeric NOT NULL,
  preco_unitario numeric,
  valor_evitado numeric
);
COMMENT ON TABLE public.reposicao_compra_suspensa_log IS
  'Linha do ciclo normal que SERIA comprada (passou gate e teto) e foi segurada por reposicao_compra_suspensa. valor_evitado NULL = preço ausente. Soma entre runs mede R$·run de sugestão suprimida, não caixa.';
CREATE INDEX IF NOT EXISTS idx_compra_suspensa_log_run ON public.reposicao_compra_suspensa_log (run_id);
CREATE INDEX IF NOT EXISTS idx_compra_suspensa_log_emp_data ON public.reposicao_compra_suspensa_log (empresa, criado_em DESC);
ALTER TABLE public.reposicao_compra_suspensa_log ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.reposicao_compra_suspensa_log FROM PUBLIC;
REVOKE ALL ON public.reposicao_compra_suspensa_log FROM anon;
REVOKE ALL ON public.reposicao_compra_suspensa_log FROM authenticated;
GRANT SELECT, INSERT ON public.reposicao_compra_suspensa_log TO authenticated;
GRANT ALL ON public.reposicao_compra_suspensa_log TO service_role;
DROP POLICY IF EXISTS compra_suspensa_log_sel ON public.reposicao_compra_suspensa_log;
CREATE POLICY compra_suspensa_log_sel ON public.reposicao_compra_suspensa_log
  FOR SELECT TO authenticated
  USING ((SELECT private.cap_compras_ler((SELECT auth.uid()))));
DROP POLICY IF EXISTS compra_suspensa_log_ins ON public.reposicao_compra_suspensa_log;
CREATE POLICY compra_suspensa_log_ins ON public.reposicao_compra_suspensa_log
  FOR INSERT TO authenticated
  WITH CHECK ((SELECT private.cap_compras_ler((SELECT auth.uid()))));

-- O que o motor já exigia nas caudas anteriores e continua exigindo (20261010210000: rastro do desconto do vendido em
-- pedido aberto e a coluna de sales_orders que o INVOKER lê como staff). Idempotente; fica aqui porque a cauda é a
-- ÚNICA fonte das provas irmãs (sem isto, test-embalagem/gate/teto/em-transito quebram no INSERT do item).
ALTER TABLE public.pedido_compra_item ADD COLUMN IF NOT EXISTS estoque_comprometido numeric;
GRANT SELECT (omie_reconciliado_em) ON public.sales_orders TO authenticated;
ALTER TABLE public.reposicao_motor_run ADD COLUMN IF NOT EXISTS suspensas_compra_n integer NOT NULL DEFAULT 0;
COMMENT ON COLUMN public.reposicao_motor_run.suspensas_compra_n IS
  'Linhas do run seguradas por reposicao_compra_suspensa (= count em reposicao_compra_suspensa_log do run).';

-- PÓS, autocontida (vale na migration inteira e na fixture carregada pelas provas): o motor instalado é ESTE
-- (lê a suspensão e escreve o log), os atributos não mudaram, e o que ele lê/escreve existe com RLS.
DO $pos$
DECLARE
  v_oid oid := to_regprocedure('public.gerar_pedidos_sugeridos_ciclo(text, date)');
  v_src text;
BEGIN
  IF v_oid IS NULL THEN
    RAISE EXCEPTION 'POS-M1 FALHOU: gerar_pedidos_sugeridos_ciclo não existe — o motor e o Cockpit quebrariam';
  END IF;
  SELECT p.prosrc INTO v_src FROM pg_catalog.pg_proc p WHERE p.oid = v_oid;
  -- (o marker suspensas_compra_n NÃO entra aqui: a prova irmã do gate sabota o INSERT do marker e recarrega a fixture)
  IF position('compra_suspensa_id IS NULL' IN v_src) = 0
     OR position('reposicao_compra_suspensa_log' IN v_src) = 0 THEN
    RAISE EXCEPTION 'POS-CS1 FALHOU: o motor instalado não lê a suspensão de compra (corpo sem compra_suspensa_id / log)';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_proc p
                  WHERE p.oid = v_oid AND p.provolatile = 'v' AND NOT p.prosecdef
                    AND array_to_string(p.proconfig, ';') = 'search_path=public, pg_temp;statement_timeout=120s'
                    AND pg_catalog.pg_get_userbyid(p.proowner) = 'postgres') THEN
    RAISE EXCEPTION 'POS-M4 FALHOU: o motor mudou de atributo — esperado VOLATILE, INVOKER, config [search_path=public, pg_temp;statement_timeout=120s], dono postgres';
  END IF;
  IF NOT (SELECT c.relrowsecurity FROM pg_catalog.pg_class c WHERE c.oid = 'public.reposicao_compra_suspensa'::regclass)
     OR NOT (SELECT c.relrowsecurity FROM pg_catalog.pg_class c WHERE c.oid = 'public.reposicao_compra_suspensa_log'::regclass) THEN
    RAISE EXCEPTION 'POS-CS2 FALHOU: tabela da suspensão sem RLS';
  END IF;
  IF (SELECT count(*) FROM pg_catalog.pg_policy WHERE polrelid = 'public.reposicao_compra_suspensa'::regclass) IS DISTINCT FROM 1
     OR (SELECT count(*) FROM pg_catalog.pg_policy WHERE polrelid = 'public.reposicao_compra_suspensa_log'::regclass) IS DISTINCT FROM 2 THEN
    RAISE EXCEPTION 'POS-CS3 FALHOU: policies da suspensão divergem (esperado 1 SELECT na decisão; SELECT+INSERT no log)';
  END IF;
  IF has_table_privilege('authenticated', 'public.reposicao_compra_suspensa', 'INSERT')
     OR has_table_privilege('authenticated', 'public.reposicao_compra_suspensa', 'UPDATE')
     OR has_table_privilege('anon', 'public.reposicao_compra_suspensa', 'SELECT')
     OR NOT has_table_privilege('authenticated', 'public.reposicao_compra_suspensa', 'SELECT') THEN
    RAISE EXCEPTION 'POS-CS4 FALHOU: ACL da decisão (authenticated só SELECT; anon nada)';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_attribute a
                  WHERE a.attrelid = 'public.reposicao_motor_run'::regclass AND a.attname = 'suspensas_compra_n' AND NOT a.attisdropped) THEN
    RAISE EXCEPTION 'POS-CS5 FALHOU: reposicao_motor_run.suspensas_compra_n ausente';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_index i JOIN pg_catalog.pg_class c ON c.oid = i.indexrelid
                  WHERE c.relname = 'uq_reposicao_compra_suspensa_ativa' AND i.indisunique AND i.indpred IS NOT NULL) THEN
    RAISE EXCEPTION 'POS-CS6 FALHOU: índice único parcial da suspensão ativa ausente';
  END IF;
  -- [RELÓGIO ÚNICO] o corte do em_transito é o do retrato, no CÓDIGO (comentário limpo antes: o predicado certo só
  -- num comentário com o velho no código não passa — falsificado em db/test-acaminho-relogio-unico.sh).
  IF position($c$pcs2.data_ciclo >= (LEAST(p_data_ciclo, ((sea_c.ultima_sincronizacao - INTERVAL '1 hour') AT TIME ZONE 'America/Sao_Paulo')::date) - 7)$c$
              IN regexp_replace(v_src, '--[^\n]*', '', 'g')) = 0
     OR position($c$pcs2.data_ciclo >= (p_data_ciclo - INTERVAL '7 days')$c$ IN regexp_replace(v_src, '--[^\n]*', '', 'g')) > 0 THEN
    RAISE EXCEPTION 'POS-RU1 FALHOU: o em_transito do motor não corta pelo relógio do retrato (sea_c.ultima_sincronizacao) — dois relógios = compra dupla quando o sync falha';
  END IF;
  RAISE NOTICE 'COMPRA-SUSPENSA-MOTOR-OK';
END
$pos$;

-- ── [POLÍTICA WP] (giro de corante, Fase 2, §8.6) rastro da decisão no item — repetido aqui porque a cauda é a ÚNICA
-- fonte das provas irmãs (fixture db/embalagem-motor-rpc.sql): sem isto o INSERT do item quebra nelas. Anuláveis.
ALTER TABLE public.pedido_compra_item ADD COLUMN IF NOT EXISTS politica_wp_id bigint;
ALTER TABLE public.pedido_compra_item ADD COLUMN IF NOT EXISTS estoque_fonte text;
ALTER TABLE public.pedido_compra_item ADD COLUMN IF NOT EXISTS estimativa_estado text;
ALTER TABLE public.pedido_compra_item ADD COLUMN IF NOT EXISTS estoque_wp_total_l numeric;
-- ACL do motor re-emitido nomeando as roles que o chamam (a edge diária como service_role; o botão como authenticated).
GRANT EXECUTE ON FUNCTION public.gerar_pedidos_sugeridos_ciclo(text, date) TO authenticated, service_role;
COMMENT ON COLUMN public.pedido_compra_item.politica_wp_id IS
  'Versão de tint_politica_wp que decidiu a linha (giro de corante Fase 2). NULL = linha sem decisão WP. O tick de auto-aprovação recusa o pedido inteiro com qualquer item não nulo aqui.';

-- PÓS da política WP no motor, autocontida (vale na migration e na fixture): a decisão é lida num passo separado, sob
-- o desligador, e o rastro chega ao INSERT do item.
DO $pos_wp$
DECLARE
  v_src text := (SELECT p.prosrc FROM pg_catalog.pg_proc p
                  WHERE p.oid = to_regprocedure('public.gerar_pedidos_sugeridos_ciclo(text, date)'));
  v_cod text;
BEGIN
  v_cod := regexp_replace(COALESCE(v_src, ''), '--[^\n]*', '', 'g');
  IF position('IF v_wp_ativo THEN' IN v_cod) = 0
     OR position('tint_politica_wp_decisao_em(p_empresa, now())' IN v_cod) < position('IF v_wp_ativo THEN' IN v_cod)
     OR position($c$'reposicao_politica_wp_' || lower(p_empresa) || '_ativo'$c$ IN v_cod) = 0 THEN
    RAISE EXCEPTION 'POS-WP1 FALHOU: o motor não lê a decisão WP sob o desligador global (passo separado)';
  END IF;
  IF position('jsonb_to_recordset(v_wp)' IN v_cod) = 0
     OR position('COALESCE(dw.pp_ef, sp.ponto_pedido)' IN v_cod) = 0
     OR position('sn.politica_wp_id, sn.estoque_fonte, sn.estimativa_estado, sn.estoque_wp_total_l' IN v_cod) = 0 THEN
    RAISE EXCEPTION 'POS-WP2 FALHOU: decisao_wp não atravessa o motor até o INSERT do item';
  END IF;
  IF (SELECT count(*) FROM pg_catalog.pg_attribute a
       WHERE a.attrelid = 'public.pedido_compra_item'::regclass AND NOT a.attisdropped
         AND a.attname IN ('politica_wp_id', 'estoque_fonte', 'estimativa_estado', 'estoque_wp_total_l')) IS DISTINCT FROM 4 THEN
    RAISE EXCEPTION 'POS-WP3 FALHOU: colunas de rastro WP ausentes em pedido_compra_item';
  END IF;
  RAISE NOTICE 'POLITICA-WP-MOTOR-OK';
END
$pos_wp$;
