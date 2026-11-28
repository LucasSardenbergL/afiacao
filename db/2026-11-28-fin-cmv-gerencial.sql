-- ============================================================================================
-- Item 6 das pendências da DRE (docs/historico/dre-mapa-proprio-nao-resultado.md):
-- CMV GERENCIAL = Σ quantidade faturada × CMC do mês.
--
-- Sem BEGIN/COMMIT: a transação é do executor (`bun run db:aplicar`). ORDEM: este script ANTES da
-- edge omie-financeiro v1.19 (ela chama a função em toda DRE e LANÇA se faltar) e antes da
-- cmc-snapshot-backfill que grava `saldo`.
--
-- 1. `cmc_snapshot.saldo` — nSaldo do ListarPosEstoque na MESMA dDataPosicao do CMC. NULL = linha
--    anterior a esta leva ou Omie sem nSaldo. Ausente ≠ zero: sem DEFAULT.
-- 2. `fin_cmv_gerencial_mes(company, ano, mes)` — a apuração. Leitor único: a edge (service_role), que a
--    guarda em fin_dre_snapshots.detalhamento.cmv_gerencial. A coluna `cmv` (por compras) NÃO muda.
--
-- Regras (money-path, precisão > recall):
--  · conta de CMC: oben → 'vendas', colacor → 'colacor_vendas'; colacor_sc NÃO se aplica (serviços).
--  · itens = order_items de sales_orders `faturado`, não excluídos, por `order_date_kpi` no mês (data
--    do pedido — aproximação da data da nota, documentada no diário).
--  · CMC = cmc_snapshot do dia 15 do mês (âncora do modo grade). Mês sem snapshot ⇒ valor NULL.
--  · baldes, nesta ordem: sem_quantidade (qtd NULL/≤0) · fora_giro (`_fin_estoque_classe`, a regra única
--    de imobilizado/uso e consumo) · fora_teto (qtd×preço ou qtd×CMC > R$ 200 mil na linha — item-lixo de
--    R$ 615 mi em fev/26) · sem_cmc · incluido.
--  · cobertura = venda dos incluídos ÷ venda elegível (incluídos + sem_cmc), arredondada a 4 casas antes
--    do gate. `valor` só sai com cobertura ≥ 95%; abaixo disso NULL e o parcial fica em `incluido.cmv`.
--    Venda elegível 0 (itens todos a preço 0) ⇒ `sem_venda_valorada`, NULL.
--  · `margem_itens` = 1 − CMV ÷ venda dos incluídos (mesmo universo); a receita da DRE não entra.
--  · `saldo` do backfill só existe para produto com CMC > 0 (é a linha que a edge grava): não some
--    estoque histórico por essa coluna sem tratar o catálogo sem CMC.
-- ============================================================================================

ALTER TABLE public.cmc_snapshot ADD COLUMN IF NOT EXISTS saldo numeric;
COMMENT ON COLUMN public.cmc_snapshot.saldo IS
  'nSaldo do Omie ListarPosEstoque na data_posicao (mesma chamada do CMC). NULL = não gravado (linha anterior a 2026-11-28) ou Omie sem nSaldo. Nunca 0 fabricado.';

CREATE OR REPLACE FUNCTION public.fin_cmv_gerencial_mes(p_company text, p_ano integer, p_mes integer)
RETURNS jsonb
LANGUAGE sql
STABLE
SECURITY INVOKER
SET search_path = public
AS $fn$
WITH par AS (
  SELECT
    p_company AS company,
    CASE p_company WHEN 'oben' THEN 'vendas' WHEN 'colacor' THEN 'colacor_vendas' END AS conta,
    make_date(p_ano, p_mes, 1) AS ini,
    (make_date(p_ano, p_mes, 1) + interval '1 month')::date AS fim,
    make_date(p_ano, p_mes, 15) AS data_cmc,
    200000::numeric AS teto_linha,
    0.95::numeric AS cobertura_minima
),
snap AS (
  SELECT count(*) AS linhas
  FROM public.cmc_snapshot c, par
  WHERE c.account = par.conta AND c.data_posicao = par.data_cmc
),
itens AS (
  SELECT
    oi.quantity AS q,
    coalesce(oi.quantity, 0) * coalesce(oi.unit_price, 0) AS venda,
    c.cmc,
    public._fin_estoque_classe(p.tipo_produto, p.familia) AS classe,
    par.teto_linha
  FROM par
  JOIN public.sales_orders so
    ON so.account = par.company
   AND so.status = 'faturado'
   AND so.deleted_at IS NULL
   AND so.order_date_kpi >= par.ini
   AND so.order_date_kpi < par.fim
  JOIN public.order_items oi ON oi.sales_order_id = so.id
  LEFT JOIN public.omie_products p
    ON p.account = par.company AND p.omie_codigo_produto = oi.omie_codigo_produto
  LEFT JOIN public.cmc_snapshot c
    ON c.account = par.conta AND c.omie_codigo_produto = oi.omie_codigo_produto AND c.data_posicao = par.data_cmc
  WHERE par.conta IS NOT NULL
),
baldes AS (
  SELECT *,
    CASE
      WHEN q IS NULL OR q <= 0 THEN 'sem_quantidade'
      WHEN classe = 'fora_giro' THEN 'fora_giro'
      WHEN venda > teto_linha OR coalesce(q * cmc, 0) > teto_linha THEN 'fora_teto'
      WHEN cmc IS NULL OR cmc <= 0 THEN 'sem_cmc'
      ELSE 'incluido'
    END AS balde
  FROM itens
),
agg AS (
  SELECT
    count(*) AS itens,
    count(*) FILTER (WHERE balde = 'incluido') AS n_inc,
    coalesce(sum(venda) FILTER (WHERE balde = 'incluido'), 0) AS v_inc,
    coalesce(sum(q * cmc) FILTER (WHERE balde = 'incluido'), 0) AS cmv_inc,
    count(*) FILTER (WHERE balde = 'sem_cmc') AS n_sem_cmc,
    coalesce(sum(venda) FILTER (WHERE balde = 'sem_cmc'), 0) AS v_sem_cmc,
    count(*) FILTER (WHERE balde = 'fora_teto') AS n_teto,
    coalesce(sum(venda) FILTER (WHERE balde = 'fora_teto'), 0) AS v_teto,
    count(*) FILTER (WHERE balde = 'fora_giro') AS n_giro,
    coalesce(sum(venda) FILTER (WHERE balde = 'fora_giro'), 0) AS v_giro,
    count(*) FILTER (WHERE balde = 'sem_quantidade') AS n_sem_q
  FROM baldes
),
calc AS (
  SELECT par.*, snap.linhas AS snapshot_linhas, agg.*,
    -- Arredondada ANTES do gate: o número que a tela mostra é o que decide (0,94996 não passa como "95,0%").
    CASE WHEN agg.v_inc + agg.v_sem_cmc > 0 THEN round(agg.v_inc / (agg.v_inc + agg.v_sem_cmc), 4) END AS cobertura
  FROM par, snap, agg
)
SELECT CASE
  WHEN calc.conta IS NULL THEN jsonb_build_object(
    'versao', 'cmv-gerencial-v1', 'aplica', false, 'valor', NULL,
    'motivo', CASE WHEN calc.company = 'colacor_sc' THEN 'nao_se_aplica' ELSE 'empresa_desconhecida' END)
  ELSE jsonb_build_object(
    'versao', 'cmv-gerencial-v1',
    'aplica', true,
    'conta_cmc', calc.conta,
    'data_cmc', calc.data_cmc,
    'snapshot_linhas', calc.snapshot_linhas,
    'teto_linha', calc.teto_linha,
    'cobertura_minima', calc.cobertura_minima,
    'itens', calc.itens,
    'incluido', jsonb_build_object('itens', calc.n_inc, 'venda', round(calc.v_inc, 2), 'cmv', round(calc.cmv_inc, 2)),
    'sem_cmc', jsonb_build_object('itens', calc.n_sem_cmc, 'venda', round(calc.v_sem_cmc, 2)),
    'fora_teto', jsonb_build_object('itens', calc.n_teto, 'venda', round(calc.v_teto, 2)),
    'fora_giro', jsonb_build_object('itens', calc.n_giro, 'venda', round(calc.v_giro, 2)),
    'sem_quantidade', jsonb_build_object('itens', calc.n_sem_q),
    'cobertura', calc.cobertura,
    'valor', CASE
      WHEN calc.snapshot_linhas = 0 OR calc.n_inc = 0 OR calc.cobertura IS NULL THEN NULL
      WHEN calc.cobertura >= calc.cobertura_minima THEN round(calc.cmv_inc, 2)
    END,
    -- Margem gerencial no MESMO universo do CMV (venda dos itens incluídos), nunca sobre a receita da
    -- DRE: essa tem serviço, itens sem CMC/fora do giro e, no regime caixa, outra data.
    'margem_itens', CASE
      WHEN calc.snapshot_linhas > 0 AND calc.n_inc > 0 AND calc.cobertura >= calc.cobertura_minima AND calc.v_inc > 0
        THEN round(1 - calc.cmv_inc / calc.v_inc, 4)
    END,
    'motivo', CASE
      WHEN calc.snapshot_linhas = 0 THEN 'sem_snapshot_cmc'
      WHEN calc.n_inc = 0 THEN 'sem_itens_faturados'
      WHEN calc.cobertura IS NULL THEN 'sem_venda_valorada'
      WHEN calc.cobertura < calc.cobertura_minima THEN 'cobertura_insuficiente'
    END)
END
FROM calc;
$fn$;

COMMENT ON FUNCTION public.fin_cmv_gerencial_mes(text, integer, integer) IS
  'CMV gerencial do mês = Σ qtd faturada × CMC do dia 15 (cmc_snapshot). Contrato cmv-gerencial-v1. Leitor único: edge omie-financeiro (service_role). valor NULL = sem snapshot, sem itens ou cobertura < 95%.';

REVOKE ALL ON FUNCTION public.fin_cmv_gerencial_mes(text, integer, integer) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.fin_cmv_gerencial_mes(text, integer, integer) TO service_role;

DO $post$
DECLARE
  r_sc jsonb;
  r_vazio jsonb;
  r_set jsonb;
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema = 'public' AND table_name = 'cmc_snapshot' AND column_name = 'saldo'
      AND data_type = 'numeric' AND column_default IS NULL
  ) THEN
    RAISE EXCEPTION 'POS_FALHOU: cmc_snapshot.saldo ausente ou com DEFAULT — saldo ausente viraria 0';
  END IF;
  IF to_regprocedure('public.fin_cmv_gerencial_mes(text,integer,integer)') IS NULL THEN
    RAISE EXCEPTION 'POS_FALHOU: fin_cmv_gerencial_mes ausente — a edge v1.19 falharia toda DRE';
  END IF;
  IF has_function_privilege('anon', 'public.fin_cmv_gerencial_mes(text,integer,integer)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public.fin_cmv_gerencial_mes(text,integer,integer)', 'EXECUTE') THEN
    RAISE EXCEPTION 'POS_FALHOU: anon/authenticated executam fin_cmv_gerencial_mes — o leitor é só a edge';
  END IF;
  IF NOT has_function_privilege('service_role', 'public.fin_cmv_gerencial_mes(text,integer,integer)', 'EXECUTE') THEN
    RAISE EXCEPTION 'POS_FALHOU: service_role não executa fin_cmv_gerencial_mes — a edge v1.19 falharia';
  END IF;
  -- Contrato por EXECUÇÃO: colacor_sc não se aplica; mês sem snapshot NÃO vira zero; mês medido sai com valor.
  r_sc := public.fin_cmv_gerencial_mes('colacor_sc', 2026, 9);
  IF r_sc->>'versao' IS DISTINCT FROM 'cmv-gerencial-v1' OR r_sc->'aplica' IS DISTINCT FROM 'false'::jsonb
     OR r_sc->'valor' IS DISTINCT FROM 'null'::jsonb OR r_sc->>'motivo' IS DISTINCT FROM 'nao_se_aplica' THEN
    RAISE EXCEPTION 'POS_FALHOU: colacor_sc deveria sair aplica=false/nao_se_aplica — veio %', r_sc;
  END IF;
  r_vazio := public.fin_cmv_gerencial_mes('oben', 2019, 1);
  IF r_vazio->'valor' IS DISTINCT FROM 'null'::jsonb OR r_vazio->>'motivo' IS DISTINCT FROM 'sem_snapshot_cmc' THEN
    RAISE EXCEPTION 'POS_FALHOU: mês sem snapshot deveria sair valor NULL/sem_snapshot_cmc — veio %', r_vazio;
  END IF;
  -- oben 2026-09: medido no pré-voo (psql-ro 2026-11-28) — 754 itens, cobertura 100%, ~R$ 184 mil.
  r_set := public.fin_cmv_gerencial_mes('oben', 2026, 9);
  IF jsonb_typeof(r_set->'valor') IS DISTINCT FROM 'number' OR (r_set->>'valor')::numeric <= 0
     OR (r_set->>'cobertura')::numeric < 0.95 THEN
    RAISE EXCEPTION 'POS_FALHOU: oben 2026-09 deveria ter CMV gerencial medido — veio %', r_set;
  END IF;
  RAISE NOTICE 'CMV_GERENCIAL_OK oben 2026-09 valor=% cobertura=%', r_set->>'valor', r_set->>'cobertura';
END
$post$;

-- Recarrega o schema cache do PostgREST (entregue no COMMIT do executor): sem isto a RPC nova e a
-- coluna `saldo` podem dar PGRST202/PGRST204 nas edges recém-publicadas.
NOTIFY pgrst, 'reload schema';
