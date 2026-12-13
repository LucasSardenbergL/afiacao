-- Prime PR-6 — margem bruta no painel do piloto (decisão do founder 2026-12-12: "margem só com CMC real, piso de 80%").
-- Acrescenta 4 colunas NO FIM do retorno de prime_painel_piloto(): receita de itens, receita de itens com CMC real,
-- margem sobre esses itens e a média por cliente. O piso de 80% de cobertura (receita_itens_cmc / receita_itens) é aplicado
-- na leitura (src/lib/prime/painel-piloto.ts): abaixo dele, o delta de margem do braço é SUPRIMIDO, nunca extrapolado.
-- Margem/custo mascarados (NULL) sem private.cap_custo_ler — receita segue visível a todo o staff.
-- A leitura também exige receita_itens conciliada com receita_pedidos (pedido sem itens, preço nulo, desconto não apurado).
-- Mudar o tipo de retorno exige DROP + CREATE — e DROP reseta o ACL: o REVOKE/GRANT abaixo é reemitido nomeando as roles.
-- Idempotente: DROP IF EXISTS + CREATE; pós-condição aborta a transação se algo não pegou.

DROP FUNCTION IF EXISTS public.prime_painel_piloto();

-- `date_trunc` sobre `date` promove a timestamptz no fuso da SESSÃO: cast explícito a `timestamp` (gate fuso-da-sessao).
CREATE FUNCTION public.prime_painel_piloto()
RETURNS TABLE (
  braco text,
  mes_relativo integer,
  clientes integer,
  clientes_com_compra integer,
  receita_pedidos numeric,
  receita_servicos_sc numeric,
  media_pedidos_por_cliente numeric,
  media_servicos_sc_por_cliente numeric,
  membros integer,
  aderiram integer,
  registrados_apos_convite integer,
  sc_sem_cliente_valor numeric,
  membros_no_comparativo integer,
  horizonte integer,
  colisoes_identidade integer,
  receita_itens numeric,
  receita_itens_cmc numeric,
  margem_cmc numeric,
  media_margem_cmc_por_cliente numeric
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $fn$
DECLARE
  -- Margem e custo só para quem lê custo (master, ou employee estratégico/super_admin) — mesmo padrão de
  -- get_carteira_margem_faixa: o staff sem a capacidade vê a receita, e as 3 colunas de custo saem NULL.
  v_custo boolean := private.cap_custo_ler(auth.uid());
BEGIN
  -- SECURITY DEFINER lê sales_orders/fin_contas_receber de todos: o gate é AQUI, na fronteira.
  IF NOT (public.has_role(auth.uid(), 'employee'::app_role) OR public.has_role(auth.uid(), 'master'::app_role)) THEN
    RAISE EXCEPTION 'prime_painel_piloto: so staff' USING ERRCODE = '42501';
  END IF;

  RETURN QUERY
  WITH corrente AS (
    SELECT date_trunc('month', (now() AT TIME ZONE 'America/Sao_Paulo'))::date AS m
  ), canon AS (
    SELECT ca.alias_user_id, ca.canonical_user_id
    FROM public.customer_canonical_alias ca
    WHERE ca.status = 'active'
  ), membros AS (
    SELECT coalesce(c.canonical_user_id, pc.customer_user_id) AS u, pc.braco AS b,
           date_trunc('month', pc.data_convite::timestamp)::date AS m0,
           (pc.created_at AT TIME ZONE 'America/Sao_Paulo')::date > pc.data_convite AS tardio
    FROM public.prime_piloto_coorte pc
    LEFT JOIN canon c ON c.alias_user_id = pc.customer_user_id
  ), colisoes AS (
    SELECT mb.u FROM membros mb GROUP BY mb.u HAVING count(*) > 1
  ), elegiveis AS (
    -- Sem colisão de identidade e com o mês +1 já fechado; rel_max = último mês fechado relativo ao convite.
    SELECT mb.u, mb.b, mb.m0,
           ((extract(year FROM cr.m) - extract(year FROM mb.m0)) * 12
             + extract(month FROM cr.m) - extract(month FROM mb.m0))::integer - 1 AS rel_max
    FROM membros mb
    CROSS JOIN corrente cr
    WHERE NOT EXISTS (SELECT 1 FROM colisoes co WHERE co.u = mb.u)
      AND mb.m0 + interval '2 months' <= cr.m
  ), horizonte AS (
    SELECT min(e.rel_max) AS h FROM elegiveis e
  ), assinantes AS (
    SELECT DISTINCT coalesce(c.canonical_user_id, pa.customer_user_id) AS u
    FROM public.prime_assinaturas pa
    LEFT JOIN canon c ON c.alias_user_id = pa.customer_user_id
  ), membro_mes AS (
    -- Do mês −6 até +H (o mesmo horizonte para todos; nunca passa do último mês fechado).
    SELECT e.u, e.b, gs.m::date AS m,
           ((extract(year FROM gs.m) - extract(year FROM e.m0)) * 12
             + extract(month FROM gs.m) - extract(month FROM e.m0))::integer AS rel
    FROM elegiveis e
    CROSS JOIN horizonte hz
    CROSS JOIN LATERAL generate_series(e.m0 - interval '6 months', e.m0 + make_interval(months => hz.h), interval '1 month') gs(m)
  ), limites AS (
    SELECT min(mm.m) AS de, max(mm.m) AS ate FROM membro_mes mm
  ), receita_pedidos AS (
    SELECT coalesce(c.canonical_user_id, so.customer_user_id) AS u,
           date_trunc('month', so.order_date_kpi::timestamp)::date AS m,
           sum(so.total) AS v
    FROM public.sales_orders so
    CROSS JOIN limites l
    LEFT JOIN canon c ON c.alias_user_id = so.customer_user_id
    WHERE so.status NOT IN ('cancelado', 'rascunho', 'pendente', 'orcamento')
      AND so.deleted_at IS NULL
      AND so.account IN ('oben', 'colacor')
      AND so.order_date_kpi IS NOT NULL
      AND so.order_date_kpi >= l.de
      AND so.order_date_kpi < (l.ate + interval '1 month')
      AND so.customer_user_id IS NOT NULL
    GROUP BY 1, 2
  ), itens AS (
    -- Margem bruta SÓ sobre item com CMC REAL (decisão do founder 2026-12-12): `cmc` > 0 com origem CMC ou
    -- CMC_MARGEM_ATIPICA (custo real fora da banda de margem — real, não proxy). Proxy por família/default e
    -- CMC_UNIDADE_SUSPEITA ficam DE FORA: entram na receita de itens (denominador da cobertura), nunca na margem.
    -- Custo = CMC ATUAL do produto (não há CMC histórico por data de venda) — limitação dita na tela.
    -- Preço NULL = receita DESCONHECIDA (não zero): o item fica fora da receita E da margem (senão vira prejuízo
    -- fabricado de −qtd×CMC). A lacuna aparece na leitura como receita_itens ≠ receita_pedidos (sum(so.total)) —
    -- a mesma conciliação pega pedido sem itens e desconto não apurado; o front suprime o período não conciliado.
    SELECT coalesce(c.canonical_user_id, so.customer_user_id) AS u,
           date_trunc('month', so.order_date_kpi::timestamp)::date AS m,
           oi.quantity * oi.unit_price - coalesce(oi.desconto_valor, 0) AS v,
           CASE WHEN pco.cost_source IN ('CMC', 'CMC_MARGEM_ATIPICA') AND pco.cmc > 0
                     AND oi.quantity IS NOT NULL AND oi.unit_price IS NOT NULL
                THEN oi.quantity * pco.cmc END AS custo
    FROM public.sales_orders so
    JOIN public.order_items oi ON oi.sales_order_id = so.id
    CROSS JOIN limites l
    LEFT JOIN canon c ON c.alias_user_id = so.customer_user_id
    LEFT JOIN public.product_costs pco ON pco.product_id = oi.product_id
    WHERE so.status NOT IN ('cancelado', 'rascunho', 'pendente', 'orcamento')
      AND so.deleted_at IS NULL
      AND so.account IN ('oben', 'colacor')
      AND so.order_date_kpi IS NOT NULL
      AND so.order_date_kpi >= l.de
      AND so.order_date_kpi < (l.ate + interval '1 month')
      AND so.customer_user_id IS NOT NULL
  ), margem AS (
    SELECT it.u, it.m,
           coalesce(sum(it.v), 0) AS vi,
           coalesce(sum(it.v) FILTER (WHERE it.custo IS NOT NULL), 0) AS vic,
           coalesce(sum(it.v - it.custo) FILTER (WHERE it.custo IS NOT NULL), 0) AS mg
    FROM itens it
    GROUP BY 1, 2
  ), titulos_sc AS (
    SELECT map.user_id AS mapeado,
           date_trunc('month', r.data_emissao::timestamp)::date AS m,
           r.valor_documento AS v
    FROM public.fin_contas_receber r
    CROSS JOIN limites l
    LEFT JOIN public.omie_customer_account_map map
      ON map.account = 'colacor_sc' AND map.omie_codigo_cliente = r.omie_codigo_cliente
    WHERE r.company = 'colacor_sc'
      AND r.status_titulo IS DISTINCT FROM 'CANCELADO'
      AND r.ausente_omie_desde IS NULL
      AND r.data_emissao >= l.de
      AND r.data_emissao < (l.ate + interval '1 month')
  ), receita_sc AS (
    SELECT coalesce(c.canonical_user_id, t.mapeado) AS u, t.m, sum(t.v) AS v
    FROM titulos_sc t
    LEFT JOIN canon c ON c.alias_user_id = t.mapeado
    WHERE t.mapeado IS NOT NULL
    GROUP BY 1, 2
  ), por_cliente_mes AS (
    SELECT mm.b, mm.rel, mm.u,
           coalesce(rp.v, 0) AS vp,
           coalesce(rs.v, 0) AS vs,
           coalesce(mgm.vi, 0) AS vi,
           coalesce(mgm.vic, 0) AS vic,
           coalesce(mgm.mg, 0) AS mg
    FROM membro_mes mm
    LEFT JOIN receita_pedidos rp ON rp.u = mm.u AND rp.m = mm.m
    LEFT JOIN receita_sc rs ON rs.u = mm.u AND rs.m = mm.m
    LEFT JOIN margem mgm ON mgm.u = mm.u AND mgm.m = mm.m
  )
  SELECT pcm.b,
         pcm.rel,
         count(*)::integer,
         (count(*) FILTER (WHERE pcm.vp + pcm.vs > 0))::integer,
         sum(pcm.vp),
         sum(pcm.vs),
         round(sum(pcm.vp) / count(*), 2),
         round(sum(pcm.vs) / count(*), 2),
         (SELECT count(*)::integer FROM membros m2 WHERE m2.b = pcm.b),
         (SELECT count(*)::integer FROM membros m3 JOIN assinantes s ON s.u = m3.u WHERE m3.b = pcm.b),
         (SELECT count(*)::integer FROM membros m4 WHERE m4.b = pcm.b AND m4.tardio),
         (SELECT coalesce(sum(t2.v), 0) FROM titulos_sc t2 WHERE t2.mapeado IS NULL),
         (SELECT count(*)::integer FROM elegiveis e2 WHERE e2.b = pcm.b),
         (SELECT hz2.h FROM horizonte hz2),
         (SELECT count(*)::integer FROM colisoes),
         sum(pcm.vi),
         CASE WHEN v_custo THEN sum(pcm.vic) END,
         CASE WHEN v_custo THEN sum(pcm.mg) END,
         CASE WHEN v_custo THEN round(sum(pcm.mg) / count(*), 2) END
  FROM por_cliente_mes pcm
  GROUP BY pcm.b, pcm.rel
  ORDER BY pcm.b, pcm.rel;
END;
$fn$;

REVOKE ALL ON FUNCTION public.prime_painel_piloto() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.prime_painel_piloto() FROM anon;
GRANT EXECUTE ON FUNCTION public.prime_painel_piloto() TO authenticated;

-- ── Pós-condição ──
DO $pos$
BEGIN
  IF to_regprocedure('public.prime_painel_piloto()') IS NULL
     OR NOT (SELECT p.prosecdef FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure('public.prime_painel_piloto()')) THEN
    RAISE EXCEPTION 'POS FALHOU: prime_painel_piloto() ausente ou não SECURITY DEFINER';
  END IF;
  IF pg_catalog.pg_get_function_result('public.prime_painel_piloto()'::regprocedure)
       NOT LIKE '%colisoes_identidade integer, receita_itens numeric, receita_itens_cmc numeric, margem_cmc numeric, media_margem_cmc_por_cliente numeric)' THEN
    RAISE EXCEPTION 'POS FALHOU: retorno de prime_painel_piloto() sem as colunas de margem no fim';
  END IF;
  IF has_function_privilege('anon', 'public.prime_painel_piloto()', 'EXECUTE') THEN
    RAISE EXCEPTION 'POS FALHOU: prime_painel_piloto() executável por anon (DROP resetou o ACL?)';
  END IF;
  IF NOT has_function_privilege('authenticated', 'public.prime_painel_piloto()', 'EXECUTE') THEN
    RAISE EXCEPTION 'POS FALHOU: prime_painel_piloto() sem EXECUTE para authenticated (a tela do staff quebraria)';
  END IF;
END
$pos$;
