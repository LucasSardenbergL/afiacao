-- ============================================================
-- v_ciclo_cliente_resumo — `nomes` passa a ser CTE MATERIALIZED (perf, semântica idêntica)
--
-- Incidente: alertas 789–791 (04/12/2026) "fetchAllPages(cobranca_fila …): página 0 perdida",
-- categoria timeout (57014, statement_timeout=8s do authenticated). PostHog: 84/35/46 timeouts
-- por dia em 02–04/12 no cobranca_fila (Visão do CEO dispara 1 chamada por empresa em paralelo).
--
-- Causa (EXPLAIN ANALYZE na prod): a CTE `nomes`, referenciada UMA vez, é inlinada; o planner
-- estima 1–10 linhas (são ~458 por empresa) e a põe no lado interno de um Nested Loop, então ela
-- é RECALCULADA por linha externa: loops=458 → 209.764 lookups LATERAL (account_map+profiles+
-- nao_vinculados). View sozinha: 2,7–6,1 s com o banco ocioso. Com MATERIALIZED ela roda 1x: 1,2 s.
--
-- Equivalência provada na prod (read-only): (novo EXCEPT atual) = 0 e (atual EXCEPT novo) = 0
-- sobre as 1.006 linhas, todas as colunas. O corpo abaixo é o pg_get_viewdef VIVO da prod
-- (md5 a91f1b08c7423850c01a3c059d6592b2) com a única troca `nomes AS (` → `nomes AS MATERIALIZED (`.
-- Colunas, ordem e security_invoker=on preservados (CREATE OR REPLACE mantém ACL/dono/comentário).
-- Consumidores beneficiados: cobranca_fila, cobranca_regua_hoje, cobranca_caso_registrar,
-- fin_ciclo_cliente_resumo, fin_ciclo_titulos_cliente, venda_prazo_aviso.
--
-- Caminho de apply: `bun run db:aplicar` (sem envelope — a transação é do executor).
-- ============================================================

-- TRAVA, antes de ler: ALTER sem efeito (valor VIVO) prende a view em ACCESS EXCLUSIVE até o COMMIT.
DO $trava$
BEGIN
  IF to_regclass('public.v_ciclo_cliente_resumo') IS NOT NULL THEN
    ALTER VIEW public.v_ciclo_cliente_resumo SET (security_invoker = on);
  END IF;
END
$trava$;

-- PRE anti-deriva: o corpo vivo é o predecessor revisado OU já é este (re-run idempotente).
-- "Este" = o predecessor com a troca única; conferido revertendo a troca e comparando o md5.
DO $pre$
DECLARE
  v_def text := pg_catalog.pg_get_viewdef(to_regclass('public.v_ciclo_cliente_resumo'), true);
BEGIN
  IF v_def IS NULL THEN
    RAISE EXCEPTION 'PRE FALHOU: public.v_ciclo_cliente_resumo ausente';
  END IF;
  IF md5(v_def) <> 'a91f1b08c7423850c01a3c059d6592b2'
     AND md5(replace(v_def, '), nomes AS MATERIALIZED (', '), nomes AS (')) <> 'a91f1b08c7423850c01a3c059d6592b2' THEN
    RAISE EXCEPTION 'PRE FALHOU: v_ciclo_cliente_resumo vivo (md5 %) não é o predecessor revisado nem este — outra mudança chegou; reler a prod antes de recriar', md5(v_def);
  END IF;
END
$pre$;

CREATE OR REPLACE VIEW public.v_ciclo_cliente_resumo
WITH (security_invoker = on) AS
 WITH t AS (
         SELECT v_ciclo_cr_titulos.company,
            v_ciclo_cr_titulos.omie_codigo_cliente,
            v_ciclo_cr_titulos.nome_cliente,
            v_ciclo_cr_titulos.omie_codigo_lancamento,
            v_ciclo_cr_titulos.numero_documento,
            v_ciclo_cr_titulos.data_emissao,
            v_ciclo_cr_titulos.data_vencimento,
            v_ciclo_cr_titulos.data_baixa,
            v_ciclo_cr_titulos.valor_documento,
            v_ciclo_cr_titulos.saldo,
            v_ciclo_cr_titulos.situacao,
            v_ciclo_cr_titulos.prazo_concedido_dias,
            v_ciclo_cr_titulos.prazo_real_dias,
            v_ciclo_cr_titulos.atraso_dias,
            v_ciclo_cr_titulos.dias_vencido
           FROM v_ciclo_cr_titulos
        ), hoje AS (
         SELECT (now() AT TIME ZONE 'America/Sao_Paulo'::text)::date AS h
        ), pagas AS (
         SELECT t.company,
            t.omie_codigo_cliente,
            count(*)::integer AS n_parcelas,
            count(DISTINCT COALESCE('d:'::text || t.numero_documento, 'l:'::text || t.omie_codigo_lancamento::text))::integer AS n_documentos,
            sum(t.valor_documento) AS valor_pago,
            sum(t.valor_documento * t.prazo_concedido_dias::numeric) / sum(t.valor_documento) AS prazo_concedido_pond,
            sum(t.valor_documento * t.prazo_real_dias) / sum(t.valor_documento) AS prazo_real_pond,
            sum(t.valor_documento * t.atraso_dias) / sum(t.valor_documento) AS atraso_pond,
            percentile_cont(0.5::double precision) WITHIN GROUP (ORDER BY (t.atraso_dias::double precision)) AS atraso_p50,
            percentile_cont(0.8::double precision) WITHIN GROUP (ORDER BY (t.atraso_dias::double precision)) AS atraso_p80,
            max(t.atraso_dias) AS atraso_max_observado,
            sum(t.valor_documento * GREATEST(t.atraso_dias - 3::numeric, 0::numeric)) / sum(t.valor_documento) AS excesso_carencia_pond,
            COALESCE(sum(t.valor_documento) FILTER (WHERE t.atraso_dias > 0::numeric), 0::numeric) / sum(t.valor_documento) AS pct_valor_atrasado,
            max(t.data_baixa) AS ultima_baixa
           FROM t
          WHERE t.situacao = 'paga'::text
          GROUP BY t.company, t.omie_codigo_cliente
        ), p80v AS (
         SELECT x.company,
            x.omie_codigo_cliente,
            min(x.atraso_dias) AS atraso_p80_valor
           FROM ( SELECT t.company,
                    t.omie_codigo_cliente,
                    t.atraso_dias,
                    sum(t.valor_documento) OVER (PARTITION BY t.company, t.omie_codigo_cliente ORDER BY t.atraso_dias, t.omie_codigo_lancamento) / sum(t.valor_documento) OVER (PARTITION BY t.company, t.omie_codigo_cliente) AS acum
                   FROM t
                  WHERE t.situacao = 'paga'::text) x
          WHERE x.acum >= 0.8
          GROUP BY x.company, x.omie_codigo_cliente
        ), sem_baixa AS (
         SELECT t.company,
            t.omie_codigo_cliente,
            sum(t.valor_documento) AS valor_pago_sem_baixa
           FROM t
          WHERE t.situacao = 'paga_sem_baixa'::text
          GROUP BY t.company, t.omie_codigo_cliente
        ), vencidas AS (
         SELECT t.company,
            t.omie_codigo_cliente,
            count(*)::integer AS n_vencidas,
            sum(t.saldo) AS saldo_vencido,
            COALESCE(sum(t.saldo) FILTER (WHERE t.dias_vencido > 90), 0::numeric) AS saldo_vencido_90,
            max(t.dias_vencido) AS dias_vencido_max
           FROM t
          WHERE t.situacao = 'vencida_aberta'::text
          GROUP BY t.company, t.omie_codigo_cliente
        ), ambiguos AS (
         SELECT t.company,
            t.omie_codigo_cliente,
            count(*)::integer AS n_status_ambiguo
           FROM t
          WHERE t.situacao = 'status_ambiguo'::text
          GROUP BY t.company, t.omie_codigo_cliente
        ), volume AS (
         SELECT r.company,
            r.omie_codigo_cliente,
            sum(r.valor_documento) AS volume_emitido_12m,
            min(r.data_emissao) AS primeira_emissao
           FROM fin_contas_receber r,
            hoje
          WHERE r.status_titulo IS DISTINCT FROM 'CANCELADO'::text AND r.valor_documento IS NOT NULL AND r.valor_documento <> 'NaN'::numeric AND r.valor_documento < 'Infinity'::numeric AND r.valor_documento > 0::numeric AND r.data_emissao IS NOT NULL AND r.data_vencimento IS NOT NULL AND r.data_vencimento >= r.data_emissao AND r.omie_codigo_cliente IS NOT NULL AND r.data_emissao >= (hoje.h - 365) AND r.data_emissao < hoje.h
          GROUP BY r.company, r.omie_codigo_cliente
        ), chaves AS (
         SELECT pagas.company,
            pagas.omie_codigo_cliente
           FROM pagas
        UNION
         SELECT vencidas.company,
            vencidas.omie_codigo_cliente
           FROM vencidas
        UNION
         SELECT sem_baixa.company,
            sem_baixa.omie_codigo_cliente
           FROM sem_baixa
        UNION
         SELECT ambiguos.company,
            ambiguos.omie_codigo_cliente
           FROM ambiguos
        ), nomes AS MATERIALIZED (
         SELECT k_1.company,
            k_1.omie_codigo_cliente,
            COALESCE(nt.nome, nm.nome, nv.nome) AS nome_cliente
           FROM chaves k_1
             LEFT JOIN ( SELECT t.company,
                    t.omie_codigo_cliente,
                    max(NULLIF(btrim(t.nome_cliente), ''::text)) AS nome
                   FROM t
                  GROUP BY t.company, t.omie_codigo_cliente) nt USING (company, omie_codigo_cliente)
             LEFT JOIN LATERAL ( SELECT max(NULLIF(btrim(p_1.name), ''::text)) AS nome
                   FROM omie_customer_account_map m
                     JOIN profiles p_1 ON p_1.user_id = m.user_id
                  WHERE m.account = k_1.company AND m.omie_codigo_cliente = k_1.omie_codigo_cliente) nm ON true
             LEFT JOIN LATERAL ( SELECT max(COALESCE(NULLIF(btrim(u.nome_fantasia), ''::text), NULLIF(btrim(u.razao_social), ''::text))) AS nome
                   FROM omie_clientes_nao_vinculados u
                  WHERE u.empresa = k_1.company AND u.omie_codigo_cliente = k_1.omie_codigo_cliente) nv ON true
        )
 SELECT k.company,
    k.omie_codigo_cliente,
    n.nome_cliente,
    p.n_parcelas,
    p.n_documentos,
    p.valor_pago,
    sb.valor_pago_sem_baixa,
    p.prazo_concedido_pond,
    p.prazo_real_pond,
    p.atraso_pond,
    p.atraso_p50,
    p.atraso_p80,
    pv.atraso_p80_valor,
    p.atraso_max_observado,
    p.excesso_carencia_pond,
    p.pct_valor_atrasado,
    p.ultima_baixa,
    v.n_vencidas,
    v.saldo_vencido,
    v.saldo_vencido_90,
    v.dias_vencido_max,
    vol.volume_emitido_12m,
    vol.primeira_emissao,
    a.n_status_ambiguo
   FROM chaves k
     LEFT JOIN nomes n USING (company, omie_codigo_cliente)
     LEFT JOIN pagas p USING (company, omie_codigo_cliente)
     LEFT JOIN p80v pv USING (company, omie_codigo_cliente)
     LEFT JOIN sem_baixa sb USING (company, omie_codigo_cliente)
     LEFT JOIN vencidas v USING (company, omie_codigo_cliente)
     LEFT JOIN ambiguos a USING (company, omie_codigo_cliente)
     LEFT JOIN volume vol USING (company, omie_codigo_cliente)
;

-- PÓS: corpo = predecessor + a troca única, CTE materializada presente, security_invoker=on.
DO $pos$
DECLARE
  v_oid oid := to_regclass('public.v_ciclo_cliente_resumo');
  v_def text := pg_catalog.pg_get_viewdef(v_oid, true);
BEGIN
  IF v_def IS NULL OR position('), nomes AS MATERIALIZED (' IN v_def) = 0 THEN
    RAISE EXCEPTION 'POS FALHOU: v_ciclo_cliente_resumo sem `nomes AS MATERIALIZED` — o loop de 458x volta (timeout do cobranca_fila)';
  END IF;
  IF md5(replace(v_def, '), nomes AS MATERIALIZED (', '), nomes AS (')) <> 'a91f1b08c7423850c01a3c059d6592b2' THEN
    RAISE EXCEPTION 'POS FALHOU: corpo de v_ciclo_cliente_resumo diverge do predecessor além da troca MATERIALIZED (md5 %)', md5(v_def);
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_class c
                  WHERE c.oid = v_oid AND 'security_invoker=on' = ANY (coalesce(c.reloptions, '{}'))) THEN
    RAISE EXCEPTION 'POS FALHOU: v_ciclo_cliente_resumo perdeu security_invoker=on — leria como OWNER e bypassaria RLS';
  END IF;
END
$pos$;
