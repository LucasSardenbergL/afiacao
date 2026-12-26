-- Corpo VIVO em produção (pg_get_functiondef por psql-ro, 2026-12-26) antes da 20261226200000: ponto de partida de
-- db/test-fin-mes-fechado-resultado.sh. fin_period_lock_trigger aqui é o da 20261226030000 (md5 do prosrc e456f6e2…).
CREATE OR REPLACE FUNCTION public.fin_period_lock_trigger()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_recs jsonb[];
  v_rec jsonb;
  v_target_date date;
  v_target_company text;
  v_last_closed_year int;
  v_last_closed_month int;
  v_last_closed_date date;
  v_has_override boolean;
  v_bypass text := current_setting('fin.bypass_lock', true);
BEGIN
  IF v_bypass = 'true' THEN RETURN COALESCE(NEW, OLD); END IF;
  IF auth.role() = 'service_role' THEN RETURN COALESCE(NEW, OLD); END IF;

  -- INSERT livre só onde a data da linha NÃO é competência: mapeamento (data alvo = hoje) e evento recorrente
  -- (`inicio` = começo da vigência). Evento eventual e valor de estoque caem num mês e são conferidos como os demais.
  IF TG_OP = 'INSERT' AND TG_TABLE_NAME IN (
    'fin_categoria_dre_mapping','fin_eventos_recorrentes'
  ) THEN RETURN NEW; END IF;

  -- UPDATE confere as DUAS versões da linha: a antiga (de onde ela sai) e a nova (para onde ela vai).
  IF TG_OP = 'INSERT' THEN
    v_recs := ARRAY[to_jsonb(NEW)];
  ELSIF TG_OP = 'DELETE' THEN
    v_recs := ARRAY[to_jsonb(OLD)];
  ELSE
    v_recs := ARRAY[to_jsonb(OLD), to_jsonb(NEW)];
  END IF;

  FOREACH v_rec IN ARRAY v_recs LOOP
    v_target_company := v_rec->>'company';

    v_target_date := CASE TG_TABLE_NAME
      WHEN 'fin_contas_receber'        THEN (v_rec->>'data_emissao')::date
      WHEN 'fin_contas_pagar'          THEN (v_rec->>'data_emissao')::date
      WHEN 'fin_movimentacoes'         THEN (v_rec->>'data_movimento')::date
      WHEN 'fin_categoria_dre_mapping' THEN (now() AT TIME ZONE 'America/Sao_Paulo')::date
      WHEN 'fin_orcamento'             THEN make_date((v_rec->>'ano')::int, (v_rec->>'mes')::int, 1)
      WHEN 'fin_eventos_recorrentes'   THEN (v_rec->>'inicio')::date
      WHEN 'fin_eventos_eventuais'     THEN (v_rec->>'data_prevista')::date
      WHEN 'fin_estoque_valor'         THEN (v_rec->>'data_ref')::date
    END;

    -- Versão sem data ou sem empresa não cai em mês nenhum: nada a conferir NESTA versão (a outra ainda é conferida).
    CONTINUE WHEN v_target_date IS NULL OR v_target_company IS NULL;

    v_last_closed_year := NULL;
    v_last_closed_month := NULL;
    SELECT ano, mes
      INTO v_last_closed_year, v_last_closed_month
      FROM fin_fechamentos
     WHERE company = v_target_company AND status = 'fechado' AND aprovado_em IS NOT NULL
     ORDER BY ano DESC, mes DESC
     LIMIT 1;

    CONTINUE WHEN v_last_closed_year IS NULL;

    v_last_closed_date := (make_date(v_last_closed_year, v_last_closed_month, 1)
                           + interval '1 month - 1 day')::date;

    CONTINUE WHEN v_target_date > v_last_closed_date;

    -- Override é do mês e da empresa DESTA versão. Não use RETURN aqui: liberaria a outra versão sem conferir.
    SELECT EXISTS(
      SELECT 1 FROM fin_period_overrides
       WHERE company = v_target_company
         AND ano = EXTRACT(YEAR FROM v_target_date)::int
         AND mes = EXTRACT(MONTH FROM v_target_date)::int
         AND expires_at > now()
         AND closed_at IS NULL
         AND opened_by = auth.uid()
    ) INTO v_has_override;

    CONTINUE WHEN v_has_override;

    RAISE EXCEPTION 'PERIOD_LOCKED: Período %/% da empresa % está fechado em %. Use override de emergência.',
      LPAD(EXTRACT(MONTH FROM v_target_date)::text, 2, '0'),
      EXTRACT(YEAR FROM v_target_date),
      v_target_company,
      v_last_closed_date
      USING ERRCODE = 'P0001';
  END LOOP;

  RETURN COALESCE(NEW, OLD);
END $function$
;
CREATE OR REPLACE FUNCTION public.fin_check_mapping_complete_trigger()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_pendentes jsonb;
  v_target_date date;
BEGIN
  IF (NEW.status <> 'fechado' OR NEW.aprovado_em IS NULL)
     OR (OLD.status = 'fechado' AND OLD.aprovado_em IS NOT NULL) THEN
    RETURN NEW;
  END IF;

  v_target_date := make_date(NEW.ano, NEW.mes, 1);

  WITH categorias_periodo AS (
    SELECT DISTINCT categoria_codigo AS omie_codigo, categoria_descricao AS nome
      FROM fin_contas_receber
     WHERE company = NEW.company
       AND data_emissao >= v_target_date
       AND data_emissao < (v_target_date + interval '1 month')
       AND COALESCE(valor_documento, 0) > 0
       AND categoria_codigo IS NOT NULL
    UNION
    SELECT DISTINCT categoria_codigo, categoria_descricao
      FROM fin_contas_pagar
     WHERE company = NEW.company
       AND data_emissao >= v_target_date
       AND data_emissao < (v_target_date + interval '1 month')
       AND COALESCE(valor_documento, 0) > 0
       AND categoria_codigo IS NOT NULL
  ),
  pendentes AS (
    SELECT cp.omie_codigo, cp.nome
      FROM categorias_periodo cp
      LEFT JOIN fin_categoria_dre_mapping m
        ON (m.company = NEW.company OR m.company = '_default')
       AND m.omie_codigo = cp.omie_codigo
     WHERE m.id IS NULL
  )
  SELECT jsonb_agg(jsonb_build_object('id', omie_codigo, 'nome', nome))
    INTO v_pendentes FROM pendentes;

  IF v_pendentes IS NOT NULL AND jsonb_array_length(v_pendentes) > 0 THEN
    RAISE EXCEPTION 'MAPPING_INCOMPLETE: % categorias sem mapeamento DRE: %',
      jsonb_array_length(v_pendentes), v_pendentes::text
      USING ERRCODE = 'P0002';
  END IF;

  RETURN NEW;
END $function$
;
