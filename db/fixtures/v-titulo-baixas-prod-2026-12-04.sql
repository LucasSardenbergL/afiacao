-- Fixture VERBATIM da PROD (psql-ro, pg_get_viewdef/pg_get_functiondef, 2026-12-04) — o estado
-- ANTES de 20261204155654_v_titulo_baixas_foto_vigente. md5 conferidos pela prova:
--   v_titulo_baixas 57e98392e33a254d924927f8e07dea5f · v_capital_giro_prazos 795031892dfb09f69f166648affec5d7
--   prosrc: cr_mapa c5ff122a6bca696c5bfbd53f697e7dc0 · cp_mapa c938022763a321e2b1309f3930727067
--           capital_giro_prazos_empresa 42c8fb4e718af5302403516f16558b93
CREATE VIEW public.v_titulo_baixas WITH (security_invoker = on) AS
 WITH mov AS (
         SELECT fin_movimentacoes.company,
            fin_movimentacoes.omie_codigo_lancamento AS cod,
            fin_movimentacoes.tipo,
            fin_movimentacoes.data_movimento,
            fin_movimentacoes.valor,
            fin_movimentacoes.categoria_descricao AS grupo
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
          ORDER BY base.company, base.cod, base.tipo, base.valor DESC, base.data_movimento DESC)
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

CREATE VIEW public.v_capital_giro_prazos WITH (security_invoker = on) AS
 WITH companies AS (
         SELECT DISTINCT fin_contas_receber.company
           FROM fin_contas_receber
        UNION
         SELECT DISTINCT fin_contas_pagar.company
           FROM fin_contas_pagar
        ), cr_baixa AS (
         SELECT v_titulo_baixas.company,
            round(sum(v_titulo_baixas.prazo_ponderado_dias * v_titulo_baixas.valor_baixado) / NULLIF(sum(v_titulo_baixas.valor_baixado), 0::numeric)) AS pmr,
            count(*) AS n
           FROM v_titulo_baixas
          WHERE v_titulo_baixas.tipo = 'CR'::text AND v_titulo_baixas.prazo_ponderado_dias IS NOT NULL
          GROUP BY v_titulo_baixas.company
        ), cp_baixa AS (
         SELECT v_titulo_baixas.company,
            round(sum(v_titulo_baixas.prazo_ponderado_dias * v_titulo_baixas.valor_baixado) / NULLIF(sum(v_titulo_baixas.valor_baixado), 0::numeric)) AS pmp,
            count(*) AS n
           FROM v_titulo_baixas
          WHERE v_titulo_baixas.tipo = 'CP'::text AND v_titulo_baixas.prazo_ponderado_dias IS NOT NULL
          GROUP BY v_titulo_baixas.company
        ), cr_set AS (
         SELECT fin_contas_receber.company,
            count(*) AS n
           FROM fin_contas_receber
          WHERE fin_contas_receber.status_titulo = ANY (ARRAY['RECEBIDO'::text, 'LIQUIDADO'::text])
          GROUP BY fin_contas_receber.company
        ), cp_set AS (
         SELECT fin_contas_pagar.company,
            count(*) AS n
           FROM fin_contas_pagar
          WHERE fin_contas_pagar.status_titulo = ANY (ARRAY['PAGO'::text, 'LIQUIDADO'::text])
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
     LEFT JOIN cp_set cps ON cps.company = c.company;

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
  IF md5(pg_get_viewdef('public.v_titulo_baixas'::regclass, true)) IS DISTINCT FROM '57e98392e33a254d924927f8e07dea5f' THEN
    RAISE EXCEPTION 'fin_titulo_baixas_cr_mapa: v_titulo_baixas mudou desde a copia (migration 20261019110100) — refaca a copia do ramo CR'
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
                fin_movimentacoes.categoria_descricao AS grupo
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
              ORDER BY base.company, base.cod, base.tipo, base.valor DESC, base.data_movimento DESC)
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
$function$

;
REVOKE ALL ON FUNCTION public.fin_titulo_baixas_cr_mapa(text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.fin_titulo_baixas_cr_mapa(text) TO service_role;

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
  IF md5(pg_get_viewdef('public.v_titulo_baixas'::regclass, true)) IS DISTINCT FROM '57e98392e33a254d924927f8e07dea5f' THEN
    RAISE EXCEPTION 'fin_titulo_baixas_cp_mapa: v_titulo_baixas mudou desde a copia (migration 20261026220000) — refaca a copia do ramo CP'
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
                fin_movimentacoes.categoria_descricao AS grupo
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
              ORDER BY base.company, base.cod, base.tipo, base.valor DESC, base.data_movimento DESC)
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
$function$

;
REVOKE ALL ON FUNCTION public.fin_titulo_baixas_cp_mapa(text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.fin_titulo_baixas_cp_mapa(text) TO service_role;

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
  IF md5(pg_get_viewdef('public.v_titulo_baixas'::regclass, true)) IS DISTINCT FROM '57e98392e33a254d924927f8e07dea5f'
     OR md5(pg_get_viewdef('public.v_capital_giro_prazos'::regclass, true)) IS DISTINCT FROM '795031892dfb09f69f166648affec5d7' THEN
    RAISE EXCEPTION 'fin_capital_giro_prazos_empresa: v_titulo_baixas ou v_capital_giro_prazos mudou desde a copia (migration 20261020150000) — refaca a copia'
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
                  fin_movimentacoes.categoria_descricao AS grupo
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
                ORDER BY base.company, base.cod, base.tipo, base.valor DESC, base.data_movimento DESC)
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
$function$

;
REVOKE ALL ON FUNCTION public.fin_capital_giro_prazos_empresa(text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.fin_capital_giro_prazos_empresa(text) TO service_role;
