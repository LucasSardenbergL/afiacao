-- ============================================================================================
-- Item 7 das pendências da DRE (docs/historico/dre-mapa-proprio-nao-resultado.md):
-- CONFERÊNCIA DE SALDO do mês fechado, em dois níveis.
--
--   N1 — Omie × espelho: variação do saldo que o Omie diz (ListarExtrato, mês FECHADO) contra a variação
--        do movimento REALIZADO que o nosso espelho (`fin_movimentacoes`) tem para a mesma conta e mês.
--   N2 — banco × Omie: saldo do BANCO no último dia do mês (extrato CONFERIDO ou saldo de referência
--        manual) contra o saldo do Omie no mesmo instante. Sem extrato conferido ⇒ "sem_extrato", nunca 0.
--
-- Sem BEGIN/COMMIT: a transação é do executor (`bun run db:aplicar`). ORDEM: este script ANTES da edge
-- omie-financeiro v1.21 (a ação `conferir_saldo_omie` grava em `fin_saldo_omie_leitura`).
--
-- 1. `fin_saldo_omie_leitura` — 1 linha por (empresa, conta Omie, dia D): o `nSaldoAnterior` do
--    ListarExtrato pedido com dPeriodoInicial = dPeriodoFinal = D (cExibirApenasSaldo=S) = saldo REALIZADO
--    ao fim de D−1 (o previsto tem campo próprio, `nSaldoAnteriorPrevisto` — sonda de 2026-11-28, request
--    5024). Guarda também os outros saldos da mesma resposta, crus, para medir a semântica sem novo deploy.
--    ESCRITOR ÚNICO: a edge (service_role). authenticated só LÊ (fin_user_can_access).
--    Ausente ≠ zero: resposta sem número ⇒ a edge NÃO grava; a coluna nunca tem DEFAULT.
-- 2. `fin_conferencia_saldo_tolerancia()` — R$ 0,01 (decisão do founder, 2026-11-28). Um só lugar.
-- 3. `fin_conferencia_saldo_mes(company, ano, mes)` — jsonb (contrato `conferencia-saldo-v1`), 1 item por
--    conta Omie da empresa (ativas e inativas).
--
-- Regra do espelho (N1, `espelho-v1`): a MESMA do movimento realizado da tela de extrato
-- (`banco_extrato_omie_dia`, regra v1) — ótica CONTA_CORRENTE_*, naturezas BAXR/APBR/TRAR/EXTR (entrada) e
-- BAXP/APEP/TRAP/EXTP (saída), valor > 0, versão vigente da baixa (última observada por nCodBaixa), sem
-- baixa cancelada, data = COALESCE(data_credito_omie, data_pagamento_omie). ÚNICA diferença: a
-- transferência entre duas contas Omie do mesmo banco ENTRA — muda o saldo de cada conta Omie (lá ela sai
-- porque o banco não a vê).
-- ============================================================================================

CREATE TABLE IF NOT EXISTS public.fin_saldo_omie_leitura (
  company text NOT NULL CHECK (company IN ('oben', 'colacor', 'colacor_sc')),
  omie_ncodcc bigint NOT NULL,
  data date NOT NULL,
  saldo_anterior numeric(16, 2) NOT NULL,
  saldo_anterior_previsto numeric(16, 2),
  saldo_atual numeric(16, 2),
  saldo_conciliado numeric(16, 2),
  lido_em timestamptz NOT NULL DEFAULT now(),
  versao_edge text NOT NULL,
  PRIMARY KEY (company, omie_ncodcc, data)
);
COMMENT ON TABLE public.fin_saldo_omie_leitura IS
  'Leitura do ListarExtrato (Omie) com dPeriodoInicial = dPeriodoFinal = data: saldo_anterior = nSaldoAnterior = saldo realizado ao fim de data-1. Escritor único: edge omie-financeiro (conferir_saldo_omie). Sem leitura = sem linha, nunca 0.';

ALTER TABLE public.fin_saldo_omie_leitura ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS fin_saldo_omie_leitura_select ON public.fin_saldo_omie_leitura;
CREATE POLICY fin_saldo_omie_leitura_select ON public.fin_saldo_omie_leitura
  FOR SELECT TO authenticated USING (public.fin_user_can_access(company));
-- 1 escritor: sem policy de escrita; a edge usa service_role (BYPASSRLS). Profundidade: tira o GRANT também.
REVOKE INSERT, UPDATE, DELETE, TRUNCATE ON public.fin_saldo_omie_leitura FROM PUBLIC, anon, authenticated;
REVOKE ALL ON public.fin_saldo_omie_leitura FROM anon;
GRANT SELECT ON public.fin_saldo_omie_leitura TO authenticated;
GRANT ALL ON public.fin_saldo_omie_leitura TO service_role;

CREATE OR REPLACE FUNCTION public.fin_conferencia_saldo_tolerancia()
RETURNS numeric
LANGUAGE sql
IMMUTABLE
SET search_path = public
AS $fn$ SELECT 0.01::numeric $fn$;
COMMENT ON FUNCTION public.fin_conferencia_saldo_tolerancia() IS
  'Tolerância da conferência de saldo (N1 e N2), em reais. Decisão do founder em 2026-11-28: R$ 0,01 (exato).';

CREATE OR REPLACE FUNCTION public.fin_conferencia_saldo_mes(p_company text, p_ano integer, p_mes integer)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY INVOKER
SET search_path = public, pg_temp
AS $fn$
#variable_conflict use_column
DECLARE
  v_ini date;
  v_fim date;           -- 1º dia do mês seguinte: a leitura dele dá o saldo ao fim do mês
  v_hoje date := (now() AT TIME ZONE 'America/Sao_Paulo')::date;
  v_tol numeric := public.fin_conferencia_saldo_tolerancia();
  v_contas jsonb;
BEGIN
  IF p_company IS NULL OR p_company NOT IN ('oben', 'colacor', 'colacor_sc') THEN
    RAISE EXCEPTION 'fin_conferencia_saldo_mes: empresa invalida (%)', p_company USING ERRCODE = '22023';
  END IF;
  IF p_ano IS NULL OR p_mes IS NULL OR p_mes NOT BETWEEN 1 AND 12 OR p_ano NOT BETWEEN 2000 AND 2100 THEN
    RAISE EXCEPTION 'fin_conferencia_saldo_mes: ano/mes invalidos (% / %)', p_ano, p_mes USING ERRCODE = '22023';
  END IF;
  v_ini := make_date(p_ano, p_mes, 1);
  v_fim := (v_ini + interval '1 month')::date;

  WITH contas AS (
    SELECT cc.company, cc.omie_ncodcc, cc.descricao, cc.ativo
      FROM public.fin_contas_correntes cc
     WHERE cc.company = p_company
  ),
  -- Leitura só vale se foi feita DEPOIS do fim do mês (em SP): antes disso o saldo do último dia não fechou.
  leit AS (
    SELECT l.omie_ncodcc, l.data, l.saldo_anterior, l.lido_em
      FROM public.fin_saldo_omie_leitura l
     WHERE l.company = p_company AND l.data IN (v_ini, v_fim)
       AND (l.lido_em AT TIME ZONE 'America/Sao_Paulo')::date >= l.data
  ),
  linhas AS (
    SELECT m.id, m.omie_ncodcc, m.natureza, m.valor, m.omie_codigo_lancamento, m.omie_ncodbaixa,
           m.updated_at, m.created_at, m.categoria_descricao AS grupo,
           COALESCE(m.data_credito_omie, m.data_pagamento_omie) AS data_efetiva
      FROM public.fin_movimentacoes m
     WHERE m.company = p_company
       AND m.categoria_descricao IN ('CONTA_CORRENTE_REC', 'CONTA_CORRENTE_PAG')
       AND m.natureza IN ('BAXR', 'APBR', 'TRAR', 'EXTR', 'BAXP', 'APEP', 'TRAP', 'EXTP')
       AND m.valor > 0
       -- SEM filtro de período aqui: o dedup precisa ver todas as versões da baixa (o período vai no agg)
  ),
  baixas AS (
    SELECT DISTINCT ON (l.omie_codigo_lancamento, l.omie_ncodbaixa) l.*
      FROM linhas l
     WHERE l.omie_ncodbaixa IS NOT NULL
     ORDER BY l.omie_codigo_lancamento, l.omie_ncodbaixa,
              l.updated_at DESC NULLS LAST, l.created_at DESC NULLS LAST, l.id DESC
  ),
  atuais AS (
    SELECT * FROM baixas
    UNION ALL
    SELECT * FROM linhas l WHERE l.omie_ncodbaixa IS NULL
  ),
  validas AS (
    SELECT a.*
      FROM atuais a
     WHERE NOT (a.natureza IN ('BAXR', 'APBR') AND EXISTS (
              SELECT 1 FROM public.fin_contas_receber r
               WHERE r.company = p_company AND r.omie_codigo_lancamento = a.omie_codigo_lancamento
                 AND r.status_titulo NOT IN ('RECEBIDO', 'PAGTO PARCIAL')))
       AND NOT (a.natureza = 'BAXP' AND EXISTS (
              SELECT 1 FROM public.fin_contas_pagar p
               WHERE p.company = p_company AND p.omie_codigo_lancamento = a.omie_codigo_lancamento
                 AND p.status_titulo NOT IN ('PAGO', 'PAGTO PARCIAL')))
  ),
  esp AS (
    SELECT v.omie_ncodcc,
           sum(v.valor) FILTER (WHERE v.grupo = 'CONTA_CORRENTE_REC') AS entradas,
           sum(v.valor) FILTER (WHERE v.grupo = 'CONTA_CORRENTE_PAG') AS saidas,
           count(*) AS linhas
      FROM validas v
     WHERE v.data_efetiva >= v_ini AND v.data_efetiva < v_fim
     GROUP BY v.omie_ncodcc
  ),
  n1 AS (
    SELECT c.*,
           li.saldo_anterior AS saldo_inicio, li.lido_em AS lido_inicio,
           lf.saldo_anterior AS saldo_fim, lf.lido_em AS lido_fim,
           -- espelho sem linha no mês = R$ 0 MEDIDO (o espelho não tem movimento): é o lado que está sendo
           -- conferido, e a divergência contra o Omie é exatamente o que mostra o buraco.
           coalesce(e.entradas, 0) AS entradas, coalesce(e.saidas, 0) AS saidas, coalesce(e.linhas, 0) AS linhas
      FROM contas c
      LEFT JOIN leit li ON li.omie_ncodcc = c.omie_ncodcc AND li.data = v_ini
      LEFT JOIN leit lf ON lf.omie_ncodcc = c.omie_ncodcc AND lf.data = v_fim
      LEFT JOIN esp e ON e.omie_ncodcc = c.omie_ncodcc
  ),
  -- N2: saldo do banco ao fim do último dia do mês. Fonte: extrato ACEITO e CONFERIDO que termina nesse dia
  -- (o mais recente conferido); senão o saldo de referência manual do dia. Nada disso ⇒ sem_extrato.
  banco AS (
    SELECT bo.omie_ncodcc, bo.banco_conta_id,
           coalesce(
             (SELECT a.saldo_final_centavos FROM public.banco_extrato_arquivo a
               WHERE a.banco_conta_id = bo.banco_conta_id AND a.status = 'aceito' AND a.conferido_em IS NOT NULL
                 AND a.periodo_fim = v_fim - 1 AND a.saldo_final_centavos IS NOT NULL
               ORDER BY a.conferido_em DESC LIMIT 1),
             (SELECT k.saldo_final_dia_centavos FROM public.banco_conta_ancora k
               WHERE k.banco_conta_id = bo.banco_conta_id AND k.data = v_fim - 1
               ORDER BY k.registrado_em DESC LIMIT 1)
           ) AS saldo_banco_centavos
      FROM public.banco_conta_omie bo
     WHERE bo.company = p_company
  ),
  -- Σ do saldo Omie ao fim do mês de TODAS as contas Omie ligadas ao mesmo banco (NULL se faltar uma).
  omie_por_banco AS (
    SELECT b2.banco_conta_id,
           CASE WHEN bool_and(n.saldo_fim IS NOT NULL) THEN sum(n.saldo_fim) END AS saldo_omie_fim
      FROM public.banco_conta_omie b2
      LEFT JOIN n1 n ON n.omie_ncodcc = b2.omie_ncodcc
     WHERE b2.company = p_company
     GROUP BY b2.banco_conta_id
  ),
  final AS (
    SELECT n.*,
           n.saldo_fim - n.saldo_inicio AS variacao_omie,
           n.entradas - n.saidas AS variacao_espelho,
           b.banco_conta_id,
           round(b.saldo_banco_centavos / 100.0, 2) AS saldo_banco_fim,
           ob.saldo_omie_fim AS saldo_omie_fim_banco
      FROM n1 n
      LEFT JOIN banco b ON b.omie_ncodcc = n.omie_ncodcc
      LEFT JOIN omie_por_banco ob ON ob.banco_conta_id = b.banco_conta_id
  )
  SELECT coalesce(jsonb_agg(jsonb_build_object(
           'omie_ncodcc', f.omie_ncodcc,
           'descricao', f.descricao,
           'ativo', f.ativo,
           'saldo_inicio', f.saldo_inicio,
           'saldo_fim', f.saldo_fim,
           'lido_em', least(f.lido_inicio, f.lido_fim),
           'variacao_omie', f.variacao_omie,
           'entradas_espelho', round(f.entradas, 2),
           'saidas_espelho', round(f.saidas, 2),
           'linhas_espelho', f.linhas,
           'variacao_espelho', round(f.variacao_espelho, 2),
           'n1_diferenca', CASE WHEN f.variacao_omie IS NOT NULL THEN round(f.variacao_omie - f.variacao_espelho, 2) END,
           'n1_estado', CASE
               WHEN v_fim > v_hoje THEN 'mes_aberto'
               WHEN f.saldo_inicio IS NULL OR f.saldo_fim IS NULL THEN 'sem_leitura'
               WHEN abs(f.variacao_omie - f.variacao_espelho) <= v_tol THEN 'confere'
               ELSE 'diverge' END,
           'banco_conta_id', f.banco_conta_id,
           'saldo_banco_fim', f.saldo_banco_fim,
           'saldo_omie_fim_banco', f.saldo_omie_fim_banco,
           'n2_diferenca', CASE WHEN f.saldo_banco_fim IS NOT NULL AND f.saldo_omie_fim_banco IS NOT NULL
                                THEN round(f.saldo_omie_fim_banco - f.saldo_banco_fim, 2) END,
           'n2_estado', CASE
               WHEN v_fim > v_hoje THEN 'mes_aberto'
               WHEN f.banco_conta_id IS NULL THEN 'sem_vinculo'
               WHEN f.saldo_banco_fim IS NULL THEN 'sem_extrato'
               WHEN f.saldo_omie_fim_banco IS NULL THEN 'sem_leitura'
               WHEN abs(f.saldo_omie_fim_banco - f.saldo_banco_fim) <= v_tol THEN 'confere'
               ELSE 'diverge' END
         ) ORDER BY f.ativo DESC, f.descricao, f.omie_ncodcc), '[]'::jsonb)
    INTO v_contas
    FROM final f;

  RETURN jsonb_build_object(
    'versao', 'conferencia-saldo-v1',
    'regra_espelho', 'espelho-v1',
    'company', p_company,
    'ano', p_ano,
    'mes', p_mes,
    'tolerancia', v_tol,
    'contas', v_contas
  );
END
$fn$;

REVOKE ALL ON FUNCTION public.fin_conferencia_saldo_mes(text, integer, integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.fin_conferencia_saldo_mes(text, integer, integer) TO authenticated, service_role;
REVOKE ALL ON FUNCTION public.fin_conferencia_saldo_tolerancia() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.fin_conferencia_saldo_tolerancia() TO authenticated, service_role;

DO $post$
DECLARE
  r jsonb;
  r_aberto jsonb;
  n_contas integer;
BEGIN
  IF to_regclass('public.fin_saldo_omie_leitura') IS NULL THEN
    RAISE EXCEPTION 'POS_FALHOU: fin_saldo_omie_leitura ausente — a edge v1.21 nao teria onde gravar';
  END IF;
  IF NOT (SELECT relrowsecurity FROM pg_class WHERE oid = 'public.fin_saldo_omie_leitura'::regclass) THEN
    RAISE EXCEPTION 'POS_FALHOU: fin_saldo_omie_leitura sem RLS';
  END IF;
  IF has_table_privilege('authenticated', 'public.fin_saldo_omie_leitura', 'INSERT')
     OR has_table_privilege('authenticated', 'public.fin_saldo_omie_leitura', 'UPDATE')
     OR has_table_privilege('anon', 'public.fin_saldo_omie_leitura', 'SELECT') THEN
    RAISE EXCEPTION 'POS_FALHOU: fin_saldo_omie_leitura com escrita para authenticated ou leitura para anon — o escritor e so a edge';
  END IF;
  IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public'
               AND table_name = 'fin_saldo_omie_leitura' AND column_name = 'saldo_anterior' AND column_default IS NOT NULL) THEN
    RAISE EXCEPTION 'POS_FALHOU: saldo_anterior com DEFAULT — leitura ausente viraria numero';
  END IF;
  IF public.fin_conferencia_saldo_tolerancia() IS DISTINCT FROM 0.01 THEN
    RAISE EXCEPTION 'POS_FALHOU: tolerancia diferente de R$ 0,01 (decisao do founder)';
  END IF;
  IF has_function_privilege('anon', 'public.fin_conferencia_saldo_mes(text,integer,integer)', 'EXECUTE') THEN
    RAISE EXCEPTION 'POS_FALHOU: anon executa fin_conferencia_saldo_mes';
  END IF;
  -- Por EXECUÇÃO: mês fechado sem leitura nenhuma ⇒ sem_leitura em todas as contas, nunca saldo 0.
  r := public.fin_conferencia_saldo_mes('oben', 2026, 10);
  n_contas := jsonb_array_length(r->'contas');
  IF r->>'versao' IS DISTINCT FROM 'conferencia-saldo-v1' OR n_contas = 0 THEN
    RAISE EXCEPTION 'POS_FALHOU: oben 2026-10 deveria listar as contas no contrato v1 — veio %', left(r::text, 300);
  END IF;
  IF EXISTS (SELECT 1 FROM jsonb_array_elements(r->'contas') x
              WHERE (x->>'saldo_inicio' IS NULL OR x->>'saldo_fim' IS NULL)
                AND x->>'n1_estado' IS DISTINCT FROM 'sem_leitura') THEN
    RAISE EXCEPTION 'POS_FALHOU: conta sem leitura do Omie fora do estado sem_leitura';
  END IF;
  IF EXISTS (SELECT 1 FROM jsonb_array_elements(r->'contas') x
              WHERE x->>'saldo_banco_fim' IS NULL AND x->>'n2_estado' IN ('confere', 'diverge')) THEN
    RAISE EXCEPTION 'POS_FALHOU: N2 comparou sem saldo do banco';
  END IF;
  r_aberto := public.fin_conferencia_saldo_mes('oben', 2099, 1);
  IF EXISTS (SELECT 1 FROM jsonb_array_elements(r_aberto->'contas') x WHERE x->>'n1_estado' <> 'mes_aberto') THEN
    RAISE EXCEPTION 'POS_FALHOU: mes futuro deveria sair mes_aberto';
  END IF;
  RAISE NOTICE 'CONFERENCIA_SALDO_OK oben 2026-10 contas=% n2=%', n_contas,
    (SELECT string_agg(DISTINCT x->>'n2_estado', ',') FROM jsonb_array_elements(r->'contas') x);
END
$post$;

NOTIFY pgrst, 'reload schema';
