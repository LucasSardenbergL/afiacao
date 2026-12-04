-- ============================================================
-- v_titulo_baixas (+ as 3 cópias com guarda de md5) — a foto VIGENTE do título vence o
-- DISTINCT ON, não a de MAIOR valor.
-- Diário: docs/historico/dre-mapa-proprio-nao-resultado.md (Item 7, "Achado preexistente").
-- ============================================================
-- O espelho `fin_movimentacoes` guarda várias FOTOS da ótica do título (CONTA_A_RECEBER /
-- CONTA_A_PAGAR) de um mesmo `omie_codigo_lancamento`: o hash legado da chave leva cStatus e
-- valores, e a foto sem nCodBaixa fica fora da eleição de ausência desde a v1.34. A view
-- colapsava essas fotos com `ORDER BY …, valor DESC, data_movimento DESC`: quando o Omie
-- corrige um título recebido para MENOS, a foto antiga (maior) seguia vencendo.
--
-- A régua nova é a da casa: `updated_at DESC NULLS LAST, created_at DESC NULLS LAST, id DESC`,
-- a mesma de `v_titulo_encargos_cr/cp` (cr_atual, baixa_com_id). `updated_at` é o instante em que
-- o sync VIU a linha: o upsert do incremental e o da refoto gravam `updated_at = agora` só nas
-- linhas que o Omie devolveu; a marca de ausência não o toca. Logo a foto vigente é a de
-- `updated_at` mais recente. Medido na PROD em 2026-12-04: nos 141 títulos com mais de uma
-- foto, os `updated_at` são todos distintos (nenhum empate) e nenhum tem 2 nCodBaixa na ótica
-- do título (a foto não é baixa parcial).
--
-- Ausente ≠ zero: o filtro `valor > 0` continua ANTES da eleição. Uma foto vigente com valor 0
-- (o sync grava `Math.abs(Number(valorBase) || 0)`, ou seja, ausente vira 0) não vira "título
-- corrigido para zero"; vence a foto mais recente com valor. Medido: 3 títulos estão nesse caso,
-- todos ATRASADO (pago 0, aberto = valor) e por isso fora da view, que só lê título quitado.
--
-- Impacto medido (PROD 2026-12-04, títulos que a view devolve): 8 títulos mudam, todos na
-- colacor e na colacor_sc; a oben tem 0. Valor: 3 títulos, R$ 555,47 a menos
-- (colacor CR R$ 478,50; colacor CP R$ 76,97). Data da baixa: 7 títulos. Nos 8, a foto vigente tem
-- data_movimento = data_pagamento_omie, resumo_liquidado = true e pago = valor (nenhuma data substituta).
--
-- As cópias: fin_titulo_baixas_cr_mapa, fin_titulo_baixas_cp_mapa e
-- fin_capital_giro_prazos_empresa carregam o corpo da view com filtro de empresa no CTE `mov` e
-- conferem md5(pg_get_viewdef) A CADA chamada (P0001 se a view mudar). Trocar a view sem
-- recopiá-las derrubaria o fin-cashflow-engine, o fin-valor-cockpit e a DRE de caixa. Por isso
-- as quatro trocam na MESMA transação, com o md5 novo nas guardas. As funções saem do
-- pg_get_functiondef da PROD com só três trocas: 3 colunas a mais em `mov` e em `base`, e a
-- ordem do DISTINCT ON. A saída da view não muda (mesmas colunas, mesma ordem).
--
-- Aplicar: `bun run db:aplicar supabase/migrations/20261204155654_v_titulo_baixas_foto_vigente.sql`
-- (a transação é do executor; o arquivo não leva BEGIN/COMMIT).
-- ============================================================

SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '180s';  -- pelo db:aplicar vale o teto do executor (300 s); este cobre o SQL Editor

DO $marco$ BEGIN RAISE NOTICE 'MARCO inicio % (tx desde %)', clock_timestamp(), now(); END $marco$;

-- TRAVA, antes de ler: ALTER sem efeito em cada objeto que a PRE guarda e que este arquivo recria.
-- (Não é LOCK na view: ele trava recursivamente fin_movimentacoes e pararia o sync.)
DO $trava$
BEGIN
  ALTER VIEW public.v_titulo_baixas SET (security_invoker = on);
  ALTER FUNCTION public.fin_titulo_baixas_cr_mapa(text) STABLE;
  ALTER FUNCTION public.fin_titulo_baixas_cp_mapa(text) STABLE;
  ALTER FUNCTION public.fin_capital_giro_prazos_empresa(text) STABLE;
END
$trava$;

-- PRE: md5 EXATO do vivo ∈ {predecessor revisado (PROD 2026-12-04), este}. Ausente aborta.
DO $pre$
DECLARE
  r record;
BEGIN
  FOR r IN
    SELECT x.alvo, x.vivo, x.predecessor, x.este
      FROM (VALUES
        ('v_titulo_baixas',
         (SELECT md5(pg_catalog.pg_get_viewdef(c.oid, true)) FROM pg_catalog.pg_class c
           WHERE c.oid = to_regclass('public.v_titulo_baixas')),
         '57e98392e33a254d924927f8e07dea5f', 'f2245803867082eada25395cd9deeb7b'),
        ('v_capital_giro_prazos',
         (SELECT md5(pg_catalog.pg_get_viewdef(c.oid, true)) FROM pg_catalog.pg_class c
           WHERE c.oid = to_regclass('public.v_capital_giro_prazos')),
         '795031892dfb09f69f166648affec5d7', '795031892dfb09f69f166648affec5d7'),
        ('fin_titulo_baixas_cr_mapa(text)',
         (SELECT md5(p.prosrc) FROM pg_catalog.pg_proc p
           WHERE p.oid = to_regprocedure('public.fin_titulo_baixas_cr_mapa(text)')),
         'c5ff122a6bca696c5bfbd53f697e7dc0', '8fe1828c988ff6a64ea39e93ff537486'),
        ('fin_titulo_baixas_cp_mapa(text)',
         (SELECT md5(p.prosrc) FROM pg_catalog.pg_proc p
           WHERE p.oid = to_regprocedure('public.fin_titulo_baixas_cp_mapa(text)')),
         'c938022763a321e2b1309f3930727067', 'bc08bb7b99dc5bfd5906d1c93febed1d'),
        ('fin_capital_giro_prazos_empresa(text)',
         (SELECT md5(p.prosrc) FROM pg_catalog.pg_proc p
           WHERE p.oid = to_regprocedure('public.fin_capital_giro_prazos_empresa(text)')),
         '42c8fb4e718af5302403516f16558b93', '2359506b69f95e6cd11be5a27a4d2c69')
      ) AS x(alvo, vivo, predecessor, este)
  LOOP
    IF r.vivo IS NULL OR r.vivo NOT IN (r.predecessor, r.este) THEN
      RAISE EXCEPTION 'PRE FALHOU: % vivo (md5 %) nao e o predecessor revisado nem este', r.alvo, r.vivo;
    END IF;
  END LOOP;
END
$pre$;

DO $marco$ BEGIN RAISE NOTICE 'MARCO pre_ok % (tx desde %)', clock_timestamp(), now(); END $marco$;

CREATE OR REPLACE VIEW public.v_titulo_baixas WITH (security_invoker = on) AS
WITH mov AS (
         SELECT fin_movimentacoes.company,
            fin_movimentacoes.omie_codigo_lancamento AS cod,
            fin_movimentacoes.tipo,
            fin_movimentacoes.data_movimento,
            fin_movimentacoes.valor,
            fin_movimentacoes.categoria_descricao AS grupo,
            fin_movimentacoes.id,
            fin_movimentacoes.updated_at,
            fin_movimentacoes.created_at
           FROM fin_movimentacoes
          WHERE fin_movimentacoes.omie_codigo_lancamento IS NOT NULL AND fin_movimentacoes.data_movimento IS NOT NULL AND (fin_movimentacoes.tipo = ANY (ARRAY['E'::text, 'S'::text])) AND fin_movimentacoes.valor > 0::numeric AND (fin_movimentacoes.categoria_descricao = ANY (ARRAY['CONTA_A_RECEBER'::text, 'CONTA_A_PAGAR'::text, 'CONTA_CORRENTE_REC'::text, 'CONTA_CORRENTE_PAG'::text]))
        ), canon AS (
         SELECT mov.company,
            mov.cod,
            mov.tipo,
            bool_or(mov.grupo = ANY (ARRAY['CONTA_A_RECEBER'::text, 'CONTA_A_PAGAR'::text])) AS tem_otica_titulo
           FROM mov
          GROUP BY mov.company, mov.cod, mov.tipo
        ), base AS (
         SELECT m.company,
            m.cod,
            m.tipo,
            m.data_movimento,
            m.valor,
            m.id,
            m.updated_at,
            m.created_at,
                CASE
                    WHEN c.tem_otica_titulo THEN 'titulo'::text
                    ELSE 'conta_corrente'::text
                END AS origem
           FROM mov m
             JOIN canon c ON c.company = m.company AND c.cod = m.cod AND c.tipo = m.tipo
          WHERE c.tem_otica_titulo AND (m.grupo = ANY (ARRAY['CONTA_A_RECEBER'::text, 'CONTA_A_PAGAR'::text])) OR NOT c.tem_otica_titulo
        ), mov_canon AS (
        ( SELECT DISTINCT ON (base.company, base.cod, base.tipo) base.company,
            base.cod,
            base.tipo,
            base.data_movimento,
            base.valor,
            base.origem
           FROM base
          WHERE base.origem = 'titulo'::text
          ORDER BY base.company, base.cod, base.tipo, base.updated_at DESC NULLS LAST, base.created_at DESC NULLS LAST, base.id DESC)
        UNION ALL
         SELECT base.company,
            base.cod,
            base.tipo,
            base.data_movimento,
            base.valor,
            base.origem
           FROM base
          WHERE base.origem = 'conta_corrente'::text
        )
 SELECT cr.company,
    cr.omie_codigo_lancamento,
    'CR'::text AS tipo,
    max(m.data_movimento) AS data_baixa_final,
    sum(m.valor) AS valor_baixado,
    count(*)::integer AS n_movimentos,
        CASE
            WHEN cr.data_emissao IS NOT NULL AND sum(m.valor) > 0::numeric THEN round(sum(m.valor * (m.data_movimento - cr.data_emissao)::numeric) / sum(m.valor))
            ELSE NULL::numeric
        END AS prazo_ponderado_dias,
    max(m.origem) AS origem_baixa
   FROM fin_contas_receber cr
     JOIN mov_canon m ON m.company = cr.company AND m.cod = cr.omie_codigo_lancamento AND m.tipo = 'E'::text
  WHERE cr.omie_codigo_lancamento IS NOT NULL AND (cr.status_titulo = ANY (ARRAY['RECEBIDO'::text, 'LIQUIDADO'::text]))
  GROUP BY cr.company, cr.omie_codigo_lancamento, cr.data_emissao
UNION ALL
 SELECT cp.company,
    cp.omie_codigo_lancamento,
    'CP'::text AS tipo,
    max(m.data_movimento) AS data_baixa_final,
    sum(m.valor) AS valor_baixado,
    count(*)::integer AS n_movimentos,
        CASE
            WHEN cp.data_emissao IS NOT NULL AND sum(m.valor) > 0::numeric THEN round(sum(m.valor * (m.data_movimento - cp.data_emissao)::numeric) / sum(m.valor))
            ELSE NULL::numeric
        END AS prazo_ponderado_dias,
    max(m.origem) AS origem_baixa
   FROM fin_contas_pagar cp
     JOIN mov_canon m ON m.company = cp.company AND m.cod = cp.omie_codigo_lancamento AND m.tipo = 'S'::text
  WHERE cp.omie_codigo_lancamento IS NOT NULL AND (cp.status_titulo = ANY (ARRAY['PAGO'::text, 'LIQUIDADO'::text]))
  GROUP BY cp.company, cp.omie_codigo_lancamento, cp.data_emissao;

CREATE OR REPLACE FUNCTION public.fin_titulo_baixas_cr_mapa(p_company text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
BEGIN
  -- Guarda de deriva em RUNTIME: o corpo abaixo é cópia do ramo CR DESTA definição da view.
  -- Se a view mudar, a função falha EXPLÍCITA (o engine fecha em 500 com P0001) em vez de
  -- divergir em silêncio — refaça a cópia (e o md5) numa migration nova.
  IF md5(pg_get_viewdef('public.v_titulo_baixas'::regclass, true)) IS DISTINCT FROM 'f2245803867082eada25395cd9deeb7b' THEN
    RAISE EXCEPTION 'fin_titulo_baixas_cr_mapa: v_titulo_baixas mudou desde a copia (migration 20261204155654) — refaca a copia do ramo CR'
      USING ERRCODE = 'P0001';
  END IF;
  RETURN (
  WITH vb AS (
    WITH mov AS (
             SELECT fin_movimentacoes.company,
                fin_movimentacoes.omie_codigo_lancamento AS cod,
                fin_movimentacoes.tipo,
                fin_movimentacoes.data_movimento,
                fin_movimentacoes.valor,
                fin_movimentacoes.categoria_descricao AS grupo,
                fin_movimentacoes.id,
                fin_movimentacoes.updated_at,
                fin_movimentacoes.created_at
               FROM fin_movimentacoes
              WHERE fin_movimentacoes.company = p_company AND fin_movimentacoes.omie_codigo_lancamento IS NOT NULL AND fin_movimentacoes.data_movimento IS NOT NULL AND (fin_movimentacoes.tipo = ANY (ARRAY['E'::text, 'S'::text])) AND fin_movimentacoes.valor > 0::numeric AND (fin_movimentacoes.categoria_descricao = ANY (ARRAY['CONTA_A_RECEBER'::text, 'CONTA_A_PAGAR'::text, 'CONTA_CORRENTE_REC'::text, 'CONTA_CORRENTE_PAG'::text]))
            ), canon AS (
             SELECT mov.company,
                mov.cod,
                mov.tipo,
                bool_or(mov.grupo = ANY (ARRAY['CONTA_A_RECEBER'::text, 'CONTA_A_PAGAR'::text])) AS tem_otica_titulo
               FROM mov
              GROUP BY mov.company, mov.cod, mov.tipo
            ), base AS (
             SELECT m.company,
                m.cod,
                m.tipo,
                m.data_movimento,
                m.valor,
                m.id,
                m.updated_at,
                m.created_at,
                    CASE
                        WHEN c.tem_otica_titulo THEN 'titulo'::text
                        ELSE 'conta_corrente'::text
                    END AS origem
               FROM mov m
                 JOIN canon c ON c.company = m.company AND c.cod = m.cod AND c.tipo = m.tipo
              WHERE c.tem_otica_titulo AND (m.grupo = ANY (ARRAY['CONTA_A_RECEBER'::text, 'CONTA_A_PAGAR'::text])) OR NOT c.tem_otica_titulo
            ), mov_canon AS (
            ( SELECT DISTINCT ON (base.company, base.cod, base.tipo) base.company,
                base.cod,
                base.tipo,
                base.data_movimento,
                base.valor,
                base.origem
               FROM base
              WHERE base.origem = 'titulo'::text
              ORDER BY base.company, base.cod, base.tipo, base.updated_at DESC NULLS LAST, base.created_at DESC NULLS LAST, base.id DESC)
            UNION ALL
             SELECT base.company,
                base.cod,
                base.tipo,
                base.data_movimento,
                base.valor,
                base.origem
               FROM base
              WHERE base.origem = 'conta_corrente'::text
            )
     SELECT cr.company,
        cr.omie_codigo_lancamento,
        'CR'::text AS tipo,
        max(m.data_movimento) AS data_baixa_final,
        sum(m.valor) AS valor_baixado,
        count(*)::integer AS n_movimentos,
            CASE
                WHEN cr.data_emissao IS NOT NULL AND sum(m.valor) > 0::numeric THEN round(sum(m.valor * (m.data_movimento - cr.data_emissao)::numeric) / sum(m.valor))
                ELSE NULL::numeric
            END AS prazo_ponderado_dias,
        max(m.origem) AS origem_baixa
       FROM fin_contas_receber cr
         JOIN mov_canon m ON m.company = cr.company AND m.cod = cr.omie_codigo_lancamento AND m.tipo = 'E'::text
      WHERE cr.company = p_company AND cr.omie_codigo_lancamento IS NOT NULL AND (cr.status_titulo = ANY (ARRAY['RECEBIDO'::text, 'LIQUIDADO'::text]))
      GROUP BY cr.company, cr.omie_codigo_lancamento, cr.data_emissao
  )
  SELECT jsonb_build_object(
           'total', count(*),
           'pares', COALESCE(
                      jsonb_agg(jsonb_build_array(vb.omie_codigo_lancamento, vb.data_baixa_final)
                                ORDER BY vb.omie_codigo_lancamento),
                      '[]'::jsonb))
    FROM vb
   WHERE vb.omie_codigo_lancamento IS NOT NULL
     AND vb.data_baixa_final IS NOT NULL
  );
END
$function$;

CREATE OR REPLACE FUNCTION public.fin_titulo_baixas_cp_mapa(p_company text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
BEGIN
  -- Guarda de deriva em RUNTIME: o corpo abaixo é cópia do ramo CP DESTA definição da view.
  -- Se a view mudar, a função falha EXPLÍCITA (a omie-financeiro fecha em erro com P0001) em vez de
  -- divergir em silêncio — refaça a cópia (e o md5) numa migration nova.
  IF md5(pg_get_viewdef('public.v_titulo_baixas'::regclass, true)) IS DISTINCT FROM 'f2245803867082eada25395cd9deeb7b' THEN
    RAISE EXCEPTION 'fin_titulo_baixas_cp_mapa: v_titulo_baixas mudou desde a copia (migration 20261204155654) — refaca a copia do ramo CP'
      USING ERRCODE = 'P0001';
  END IF;
  RETURN (
  WITH vb AS (
    WITH mov AS (
             SELECT fin_movimentacoes.company,
                fin_movimentacoes.omie_codigo_lancamento AS cod,
                fin_movimentacoes.tipo,
                fin_movimentacoes.data_movimento,
                fin_movimentacoes.valor,
                fin_movimentacoes.categoria_descricao AS grupo,
                fin_movimentacoes.id,
                fin_movimentacoes.updated_at,
                fin_movimentacoes.created_at
               FROM fin_movimentacoes
              WHERE fin_movimentacoes.company = p_company AND fin_movimentacoes.omie_codigo_lancamento IS NOT NULL AND fin_movimentacoes.data_movimento IS NOT NULL AND (fin_movimentacoes.tipo = ANY (ARRAY['E'::text, 'S'::text])) AND fin_movimentacoes.valor > 0::numeric AND (fin_movimentacoes.categoria_descricao = ANY (ARRAY['CONTA_A_RECEBER'::text, 'CONTA_A_PAGAR'::text, 'CONTA_CORRENTE_REC'::text, 'CONTA_CORRENTE_PAG'::text]))
            ), canon AS (
             SELECT mov.company,
                mov.cod,
                mov.tipo,
                bool_or(mov.grupo = ANY (ARRAY['CONTA_A_RECEBER'::text, 'CONTA_A_PAGAR'::text])) AS tem_otica_titulo
               FROM mov
              GROUP BY mov.company, mov.cod, mov.tipo
            ), base AS (
             SELECT m.company,
                m.cod,
                m.tipo,
                m.data_movimento,
                m.valor,
                m.id,
                m.updated_at,
                m.created_at,
                    CASE
                        WHEN c.tem_otica_titulo THEN 'titulo'::text
                        ELSE 'conta_corrente'::text
                    END AS origem
               FROM mov m
                 JOIN canon c ON c.company = m.company AND c.cod = m.cod AND c.tipo = m.tipo
              WHERE c.tem_otica_titulo AND (m.grupo = ANY (ARRAY['CONTA_A_RECEBER'::text, 'CONTA_A_PAGAR'::text])) OR NOT c.tem_otica_titulo
            ), mov_canon AS (
            ( SELECT DISTINCT ON (base.company, base.cod, base.tipo) base.company,
                base.cod,
                base.tipo,
                base.data_movimento,
                base.valor,
                base.origem
               FROM base
              WHERE base.origem = 'titulo'::text
              ORDER BY base.company, base.cod, base.tipo, base.updated_at DESC NULLS LAST, base.created_at DESC NULLS LAST, base.id DESC)
            UNION ALL
             SELECT base.company,
                base.cod,
                base.tipo,
                base.data_movimento,
                base.valor,
                base.origem
               FROM base
              WHERE base.origem = 'conta_corrente'::text
            )
     SELECT cp.company,
        cp.omie_codigo_lancamento,
        'CP'::text AS tipo,
        max(m.data_movimento) AS data_baixa_final,
        sum(m.valor) AS valor_baixado,
        count(*)::integer AS n_movimentos,
            CASE
                WHEN cp.data_emissao IS NOT NULL AND sum(m.valor) > 0::numeric THEN round(sum(m.valor * (m.data_movimento - cp.data_emissao)::numeric) / sum(m.valor))
                ELSE NULL::numeric
            END AS prazo_ponderado_dias,
        max(m.origem) AS origem_baixa
       FROM fin_contas_pagar cp
         JOIN mov_canon m ON m.company = cp.company AND m.cod = cp.omie_codigo_lancamento AND m.tipo = 'S'::text
      WHERE cp.company = p_company AND cp.omie_codigo_lancamento IS NOT NULL AND (cp.status_titulo = ANY (ARRAY['PAGO'::text, 'LIQUIDADO'::text]))
      GROUP BY cp.company, cp.omie_codigo_lancamento, cp.data_emissao
  )
  SELECT jsonb_build_object(
           'total', count(*),
           'pares', COALESCE(
                      jsonb_agg(jsonb_build_array(vb.omie_codigo_lancamento, vb.data_baixa_final)
                                ORDER BY vb.omie_codigo_lancamento),
                      '[]'::jsonb))
    FROM vb
   WHERE vb.omie_codigo_lancamento IS NOT NULL
     AND vb.data_baixa_final IS NOT NULL
  );
END
$function$;

CREATE OR REPLACE FUNCTION public.fin_capital_giro_prazos_empresa(p_company text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
BEGIN
  -- Empresa nula não é "empresa sem linha": é chamada errada (a view não tem linha de company NULL
  -- que se possa pedir). Falha alta, nunca envelope existe=false (Codex challenge).
  IF p_company IS NULL THEN
    RAISE EXCEPTION 'fin_capital_giro_prazos_empresa: p_company nulo' USING ERRCODE = '22004';
  END IF;
  -- Guarda de deriva em RUNTIME: se qualquer das duas views mudar, a função falha EXPLÍCITA em
  -- vez de divergir em silêncio — refaça a cópia (e os md5) numa migration nova.
  IF md5(pg_get_viewdef('public.v_titulo_baixas'::regclass, true)) IS DISTINCT FROM 'f2245803867082eada25395cd9deeb7b'
     OR md5(pg_get_viewdef('public.v_capital_giro_prazos'::regclass, true)) IS DISTINCT FROM '795031892dfb09f69f166648affec5d7' THEN
    RAISE EXCEPTION 'fin_capital_giro_prazos_empresa: v_titulo_baixas ou v_capital_giro_prazos mudou desde a copia (migration 20261204155654) — refaca a copia'
      USING ERRCODE = 'P0001';
  END IF;
  -- Mais de uma linha (impossível: companies é UNION) faria o RETURN falhar alto, não escolher uma.
  RETURN (
  WITH prazos AS (
    WITH vb AS (
       WITH mov AS (
               SELECT fin_movimentacoes.company,
                  fin_movimentacoes.omie_codigo_lancamento AS cod,
                  fin_movimentacoes.tipo,
                  fin_movimentacoes.data_movimento,
                  fin_movimentacoes.valor,
                  fin_movimentacoes.categoria_descricao AS grupo,
                  fin_movimentacoes.id,
                  fin_movimentacoes.updated_at,
                  fin_movimentacoes.created_at
                 FROM fin_movimentacoes
                WHERE fin_movimentacoes.company = p_company AND fin_movimentacoes.omie_codigo_lancamento IS NOT NULL AND fin_movimentacoes.data_movimento IS NOT NULL AND (fin_movimentacoes.tipo = ANY (ARRAY['E'::text, 'S'::text])) AND fin_movimentacoes.valor > 0::numeric AND (fin_movimentacoes.categoria_descricao = ANY (ARRAY['CONTA_A_RECEBER'::text, 'CONTA_A_PAGAR'::text, 'CONTA_CORRENTE_REC'::text, 'CONTA_CORRENTE_PAG'::text]))
              ), canon AS (
               SELECT mov.company,
                  mov.cod,
                  mov.tipo,
                  bool_or(mov.grupo = ANY (ARRAY['CONTA_A_RECEBER'::text, 'CONTA_A_PAGAR'::text])) AS tem_otica_titulo
                 FROM mov
                GROUP BY mov.company, mov.cod, mov.tipo
              ), base AS (
               SELECT m.company,
                  m.cod,
                  m.tipo,
                  m.data_movimento,
                  m.valor,
                  m.id,
                  m.updated_at,
                  m.created_at,
                      CASE
                          WHEN c.tem_otica_titulo THEN 'titulo'::text
                          ELSE 'conta_corrente'::text
                      END AS origem
                 FROM mov m
                   JOIN canon c ON c.company = m.company AND c.cod = m.cod AND c.tipo = m.tipo
                WHERE c.tem_otica_titulo AND (m.grupo = ANY (ARRAY['CONTA_A_RECEBER'::text, 'CONTA_A_PAGAR'::text])) OR NOT c.tem_otica_titulo
              ), mov_canon AS (
              ( SELECT DISTINCT ON (base.company, base.cod, base.tipo) base.company,
                  base.cod,
                  base.tipo,
                  base.data_movimento,
                  base.valor,
                  base.origem
                 FROM base
                WHERE base.origem = 'titulo'::text
                ORDER BY base.company, base.cod, base.tipo, base.updated_at DESC NULLS LAST, base.created_at DESC NULLS LAST, base.id DESC)
              UNION ALL
               SELECT base.company,
                  base.cod,
                  base.tipo,
                  base.data_movimento,
                  base.valor,
                  base.origem
                 FROM base
                WHERE base.origem = 'conta_corrente'::text
              )
       SELECT cr.company,
          cr.omie_codigo_lancamento,
          'CR'::text AS tipo,
          max(m.data_movimento) AS data_baixa_final,
          sum(m.valor) AS valor_baixado,
          count(*)::integer AS n_movimentos,
              CASE
                  WHEN cr.data_emissao IS NOT NULL AND sum(m.valor) > 0::numeric THEN round(sum(m.valor * (m.data_movimento - cr.data_emissao)::numeric) / sum(m.valor))
                  ELSE NULL::numeric
              END AS prazo_ponderado_dias,
          max(m.origem) AS origem_baixa
         FROM fin_contas_receber cr
           JOIN mov_canon m ON m.company = cr.company AND m.cod = cr.omie_codigo_lancamento AND m.tipo = 'E'::text
        WHERE cr.company = p_company AND cr.omie_codigo_lancamento IS NOT NULL AND (cr.status_titulo = ANY (ARRAY['RECEBIDO'::text, 'LIQUIDADO'::text]))
        GROUP BY cr.company, cr.omie_codigo_lancamento, cr.data_emissao
      UNION ALL
       SELECT cp.company,
          cp.omie_codigo_lancamento,
          'CP'::text AS tipo,
          max(m.data_movimento) AS data_baixa_final,
          sum(m.valor) AS valor_baixado,
          count(*)::integer AS n_movimentos,
              CASE
                  WHEN cp.data_emissao IS NOT NULL AND sum(m.valor) > 0::numeric THEN round(sum(m.valor * (m.data_movimento - cp.data_emissao)::numeric) / sum(m.valor))
                  ELSE NULL::numeric
              END AS prazo_ponderado_dias,
          max(m.origem) AS origem_baixa
         FROM fin_contas_pagar cp
           JOIN mov_canon m ON m.company = cp.company AND m.cod = cp.omie_codigo_lancamento AND m.tipo = 'S'::text
        WHERE cp.company = p_company AND cp.omie_codigo_lancamento IS NOT NULL AND (cp.status_titulo = ANY (ARRAY['PAGO'::text, 'LIQUIDADO'::text]))
        GROUP BY cp.company, cp.omie_codigo_lancamento, cp.data_emissao
    ), companies AS (
             SELECT DISTINCT fin_contas_receber.company
               FROM fin_contas_receber
              WHERE fin_contas_receber.company = p_company
            UNION
             SELECT DISTINCT fin_contas_pagar.company
               FROM fin_contas_pagar
              WHERE fin_contas_pagar.company = p_company
            ), cr_baixa AS (
             SELECT v_titulo_baixas.company,
                round(sum(v_titulo_baixas.prazo_ponderado_dias * v_titulo_baixas.valor_baixado) / NULLIF(sum(v_titulo_baixas.valor_baixado), 0::numeric)) AS pmr,
                count(*) AS n
               FROM vb v_titulo_baixas
              WHERE v_titulo_baixas.tipo = 'CR'::text AND v_titulo_baixas.prazo_ponderado_dias IS NOT NULL
              GROUP BY v_titulo_baixas.company
            ), cp_baixa AS (
             SELECT v_titulo_baixas.company,
                round(sum(v_titulo_baixas.prazo_ponderado_dias * v_titulo_baixas.valor_baixado) / NULLIF(sum(v_titulo_baixas.valor_baixado), 0::numeric)) AS pmp,
                count(*) AS n
               FROM vb v_titulo_baixas
              WHERE v_titulo_baixas.tipo = 'CP'::text AND v_titulo_baixas.prazo_ponderado_dias IS NOT NULL
              GROUP BY v_titulo_baixas.company
            ), cr_set AS (
             SELECT fin_contas_receber.company,
                count(*) AS n
               FROM fin_contas_receber
              WHERE fin_contas_receber.company = p_company AND fin_contas_receber.status_titulo = ANY (ARRAY['RECEBIDO'::text, 'LIQUIDADO'::text])
              GROUP BY fin_contas_receber.company
            ), cp_set AS (
             SELECT fin_contas_pagar.company,
                count(*) AS n
               FROM fin_contas_pagar
              WHERE fin_contas_pagar.company = p_company AND fin_contas_pagar.status_titulo = ANY (ARRAY['PAGO'::text, 'LIQUIDADO'::text])
              GROUP BY fin_contas_pagar.company
            )
     SELECT c.company,
        crb.pmr,
        cpb.pmp,
        round(COALESCE(crb.n, 0::bigint)::numeric / NULLIF(crs.n, 0)::numeric, 3) AS pmr_cobertura,
        round(COALESCE(cpb.n, 0::bigint)::numeric / NULLIF(cps.n, 0)::numeric, 3) AS pmp_cobertura
       FROM companies c
         LEFT JOIN cr_baixa crb ON crb.company = c.company
         LEFT JOIN cp_baixa cpb ON cpb.company = c.company
         LEFT JOIN cr_set crs ON crs.company = c.company
         LEFT JOIN cp_set cps ON cps.company = c.company
  )
  SELECT jsonb_build_object(
           'existe', p.company IS NOT NULL,
           'pmr', p.pmr,
           'pmp', p.pmp,
           'pmr_cobertura', p.pmr_cobertura,
           'pmp_cobertura', p.pmp_cobertura)
    FROM (SELECT 1) um
    LEFT JOIN prazos p ON true
  );
END
$function$;

-- ACL: o REPLACE preserva, e ainda assim fica nomeado (PUBLIC e anon, as duas pontas).
REVOKE ALL ON FUNCTION public.fin_titulo_baixas_cr_mapa(text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.fin_titulo_baixas_cp_mapa(text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.fin_capital_giro_prazos_empresa(text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.fin_titulo_baixas_cr_mapa(text) TO service_role;
GRANT EXECUTE ON FUNCTION public.fin_titulo_baixas_cp_mapa(text) TO service_role;
GRANT EXECUTE ON FUNCTION public.fin_capital_giro_prazos_empresa(text) TO service_role;

DO $marco$ BEGIN RAISE NOTICE 'MARCO create_ok % (tx desde %)', clock_timestamp(), now(); END $marco$;

DO $post$
DECLARE
  r record;
  j jsonb;
  n_faltando bigint;
BEGIN
  -- P1: a view segue lendo como quem chama (omitir o WITH resetaria a opção e bypassaria RLS).
  IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_class c
                  WHERE c.oid = 'public.v_titulo_baixas'::regclass
                    AND 'security_invoker=on' = ANY (c.reloptions)) THEN
    RAISE EXCEPTION 'P1 FALHOU: v_titulo_baixas sem security_invoker=on — leria como OWNER, fora do RLS';
  END IF;
  -- P2: o corpo vivo da view é ESTE, com a régua da foto vigente e sem a de maior valor.
  IF md5(pg_get_viewdef('public.v_titulo_baixas'::regclass, true)) IS DISTINCT FROM 'f2245803867082eada25395cd9deeb7b' THEN
    RAISE EXCEPTION 'P2 FALHOU: v_titulo_baixas viva nao e a desta migration';
  END IF;
  IF pg_get_viewdef('public.v_titulo_baixas'::regclass, true) LIKE '%valor DESC%'
     OR pg_get_viewdef('public.v_titulo_baixas'::regclass, true) NOT LIKE '%base.updated_at DESC NULLS LAST%' THEN
    RAISE EXCEPTION 'P2 FALHOU: v_titulo_baixas ainda elege a foto por valor';
  END IF;
  IF md5(pg_get_viewdef('public.v_capital_giro_prazos'::regclass, true)) IS DISTINCT FROM '795031892dfb09f69f166648affec5d7' THEN
    RAISE EXCEPTION 'P2 FALHOU: v_capital_giro_prazos mudou — a guarda de fin_capital_giro_prazos_empresa quebraria';
  END IF;
  -- P6: a regra, medida por fora da view: todo título de ótica TÍTULO devolve a foto vigente
  -- (a de updated_at mais recente entre as que têm valor), com 1 movimento.
  IF EXISTS (
    WITH foto AS (
      SELECT DISTINCT ON (m.company, m.omie_codigo_lancamento, m.tipo)
             m.company, m.omie_codigo_lancamento AS cod, m.tipo, m.valor, m.data_movimento
        FROM public.fin_movimentacoes m
       WHERE m.omie_codigo_lancamento IS NOT NULL AND m.data_movimento IS NOT NULL
         AND m.tipo IN ('E', 'S') AND m.valor > 0
         AND m.categoria_descricao IN ('CONTA_A_RECEBER', 'CONTA_A_PAGAR')
       ORDER BY m.company, m.omie_codigo_lancamento, m.tipo,
                m.updated_at DESC NULLS LAST, m.created_at DESC NULLS LAST, m.id DESC)
    SELECT 1
      FROM public.v_titulo_baixas v
      LEFT JOIN foto f ON f.company = v.company AND f.cod = v.omie_codigo_lancamento
                      AND f.tipo = CASE v.tipo WHEN 'CR' THEN 'E' ELSE 'S' END
     WHERE v.origem_baixa = 'titulo'
       AND (f.cod IS NULL
            OR (v.valor_baixado, v.data_baixa_final, v.n_movimentos)
               IS DISTINCT FROM (f.valor, f.data_movimento, 1))
  ) THEN
    RAISE EXCEPTION 'P6 FALHOU: v_titulo_baixas devolve foto que nao e a vigente';
  END IF;
  RAISE NOTICE 'MARCO antes P6, %', clock_timestamp();
  -- P6, a outra direção (completude): todo CR recebido/liquidado e todo CP pago/liquidado que tem
  -- foto elegível de ótica título aparece na view com origem 'titulo' (não some nem troca de origem).
  -- count(*) INTO, e não IF EXISTS: o EXISTS é planejado para a 1ª linha e virava nested loop que
  -- reavaliava a view por linha (ensaio em PROD de 04/12: 4 min 45 s com a view presa em
  -- AccessExclusive). Com a contagem, a view entra uma vez (MATERIALIZED) num anti-join: 1,7 s.
  SELECT count(*) INTO n_faltando FROM (
    WITH foto AS (
      SELECT DISTINCT m.company, m.omie_codigo_lancamento AS cod, m.tipo
        FROM public.fin_movimentacoes m
       WHERE m.omie_codigo_lancamento IS NOT NULL AND m.data_movimento IS NOT NULL
         AND m.tipo IN ('E', 'S') AND m.valor > 0
         AND m.categoria_descricao IN ('CONTA_A_RECEBER', 'CONTA_A_PAGAR')),
    vista AS MATERIALIZED (
      SELECT v.company, v.omie_codigo_lancamento AS cod, CASE v.tipo WHEN 'CR' THEN 'E' ELSE 'S' END AS tipo
        FROM public.v_titulo_baixas v
       WHERE v.origem_baixa = 'titulo')
    SELECT 1
      FROM foto f
     WHERE ((f.tipo = 'E' AND EXISTS (
               SELECT 1 FROM public.fin_contas_receber cr
                WHERE cr.company = f.company AND cr.omie_codigo_lancamento = f.cod
                  AND cr.status_titulo IN ('RECEBIDO', 'LIQUIDADO')))
         OR (f.tipo = 'S' AND EXISTS (
               SELECT 1 FROM public.fin_contas_pagar cp
                WHERE cp.company = f.company AND cp.omie_codigo_lancamento = f.cod
                  AND cp.status_titulo IN ('PAGO', 'LIQUIDADO'))))
       AND NOT EXISTS (SELECT 1 FROM vista v WHERE v.company = f.company AND v.cod = f.cod AND v.tipo = f.tipo)
  ) faltando;
  IF n_faltando > 0 THEN
    RAISE EXCEPTION 'P6 FALHOU: titulo quitado com foto elegivel sumiu da view ou mudou de origem (% titulos)', n_faltando;
  END IF;
  RAISE NOTICE 'MARCO antes P3: %', clock_timestamp();
  -- P3: as três cópias são ESTAS, invoker, e só service_role executa.
  FOR r IN
    SELECT x.alvo, to_regprocedure('public.' || x.alvo) AS f, x.este
      FROM (VALUES ('fin_titulo_baixas_cr_mapa(text)', '8fe1828c988ff6a64ea39e93ff537486'),
                   ('fin_titulo_baixas_cp_mapa(text)', 'bc08bb7b99dc5bfd5906d1c93febed1d'),
                   ('fin_capital_giro_prazos_empresa(text)', '2359506b69f95e6cd11be5a27a4d2c69')) AS x(alvo, este)
  LOOP
    IF r.f IS NULL OR (SELECT md5(p.prosrc) FROM pg_catalog.pg_proc p WHERE p.oid = r.f) IS DISTINCT FROM r.este THEN
      RAISE EXCEPTION 'P3 FALHOU: % viva nao e a desta migration', r.alvo;
    END IF;
    IF (SELECT p.prosecdef FROM pg_catalog.pg_proc p WHERE p.oid = r.f) THEN
      RAISE EXCEPTION 'P3 FALHOU: % virou SECURITY DEFINER', r.alvo;
    END IF;
    IF has_function_privilege('anon', r.f, 'EXECUTE') OR has_function_privilege('authenticated', r.f, 'EXECUTE') THEN
      RAISE EXCEPTION 'P3 FALHOU: anon/authenticated executam %', r.alvo;
    END IF;
    IF NOT has_function_privilege('service_role', r.f, 'EXECUTE') THEN
      RAISE EXCEPTION 'P3 FALHOU: service_role sem EXECUTE em %', r.alvo;
    END IF;
  END LOOP;
  RAISE NOTICE 'MARCO antes P4: %', clock_timestamp();
  -- P4: por EXECUÇÃO (late-bound): a guarda de md5 de cada cópia aceita a view nova.
  j := public.fin_titulo_baixas_cr_mapa('oben');
  IF jsonb_typeof(j->'pares') IS DISTINCT FROM 'array' OR (j->>'total')::bigint IS DISTINCT FROM jsonb_array_length(j->'pares') THEN
    RAISE EXCEPTION 'P4 FALHOU: fin_titulo_baixas_cr_mapa(''oben'') sem {total, pares} coerente';
  END IF;
  j := public.fin_titulo_baixas_cp_mapa('oben');
  IF jsonb_typeof(j->'pares') IS DISTINCT FROM 'array' OR (j->>'total')::bigint IS DISTINCT FROM jsonb_array_length(j->'pares') THEN
    RAISE EXCEPTION 'P4 FALHOU: fin_titulo_baixas_cp_mapa(''oben'') sem {total, pares} coerente';
  END IF;
  j := public.fin_capital_giro_prazos_empresa('oben');
  IF jsonb_typeof(j) IS DISTINCT FROM 'object' THEN
    RAISE EXCEPTION 'P4 FALHOU: fin_capital_giro_prazos_empresa(''oben'') nao devolveu objeto';
  END IF;
  RAISE NOTICE 'MARCO antes P5: %', clock_timestamp();
  -- P5: igualdade linha a linha das cópias com as views, em TODA empresa das tabelas-base.
  IF EXISTS (
    WITH emp AS (SELECT company FROM public.fin_movimentacoes WHERE company IS NOT NULL
                 UNION SELECT company FROM public.fin_contas_receber WHERE company IS NOT NULL
                 UNION SELECT company FROM public.fin_contas_pagar WHERE company IS NOT NULL),
    novo AS (
      SELECT e.company, 'CR'::text AS tipo, (p->>0)::bigint AS cod, (p->>1)::date AS d
        FROM emp e, jsonb_array_elements(public.fin_titulo_baixas_cr_mapa(e.company)->'pares') p
      UNION ALL
      SELECT e.company, 'CP'::text, (p->>0)::bigint, (p->>1)::date
        FROM emp e, jsonb_array_elements(public.fin_titulo_baixas_cp_mapa(e.company)->'pares') p),
    velho AS (
      SELECT company, tipo, omie_codigo_lancamento, data_baixa_final
        FROM public.v_titulo_baixas
       WHERE omie_codigo_lancamento IS NOT NULL AND data_baixa_final IS NOT NULL)
    (SELECT * FROM novo EXCEPT ALL SELECT * FROM velho)
    UNION ALL
    (SELECT * FROM velho EXCEPT ALL SELECT * FROM novo)
  ) THEN
    RAISE EXCEPTION 'P5 FALHOU: fin_titulo_baixas_cr_mapa/cp_mapa divergem de v_titulo_baixas';
  END IF;
  IF EXISTS (
    WITH emp AS (SELECT company FROM public.fin_movimentacoes WHERE company IS NOT NULL
                 UNION SELECT company FROM public.fin_contas_receber WHERE company IS NOT NULL
                 UNION SELECT company FROM public.fin_contas_pagar WHERE company IS NOT NULL),
    novo AS (
      SELECT e.company, (j2->>'existe')::boolean AS existe, (j2->>'pmr')::numeric AS pmr,
             (j2->>'pmp')::numeric AS pmp, (j2->>'pmr_cobertura')::numeric AS pmr_cob,
             (j2->>'pmp_cobertura')::numeric AS pmp_cob
        FROM emp e, LATERAL public.fin_capital_giro_prazos_empresa(e.company) j2),
    velho AS (
      SELECT e.company, v.company IS NOT NULL, v.pmr, v.pmp, v.pmr_cobertura, v.pmp_cobertura
        FROM emp e LEFT JOIN public.v_capital_giro_prazos v ON v.company = e.company)
    (SELECT * FROM novo EXCEPT ALL SELECT * FROM velho)
    UNION ALL
    (SELECT * FROM velho EXCEPT ALL SELECT * FROM novo)
  ) THEN
    RAISE EXCEPTION 'P5 FALHOU: fin_capital_giro_prazos_empresa diverge de v_capital_giro_prazos';
  END IF;
  RAISE NOTICE 'POSCONDICAO_OK v_titulo_baixas elege a foto vigente; 3 copias recopiadas e iguais as views';
END
$post$;

DO $marco$ BEGIN RAISE NOTICE 'MARCO fim % (tx desde %)', clock_timestamp(), now(); END $marco$;
