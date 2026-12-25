-- Trava de mês fechado do financeiro: no UPDATE confere a linha ANTIGA e a NOVA (issue #4806).
--
-- Antes: no UPDATE a função só olhava NEW. Mudar a data (ou a empresa) de uma linha tirava ela de um mês fechado sem a trava
-- disparar. Agora o UPDATE confere OLD e NEW, cada um contra o fechamento da sua empresa e com o seu próprio override:
-- o override do mês de origem não libera o mês de destino, e vice-versa. Zerar a data de uma linha de mês fechado também trava.
-- INSERT e DELETE não mudam. Bypass (fin.bypass_lock, service_role), mensagem e SQLSTATE (P0001, 'PERIOD_LOCKED: ...') não mudam.
--
-- Medido em prod (psql-ro, 2026-12-25): fin_fechamentos com 0 linhas, então nenhuma escrita passa a ser recusada hoje.
-- Prova: db/test-fin-period-lock-old-new.sh. Molde TRAVA → PRE anti-deriva → CREATE → PÓS; predecessor = md5 do corpo vivo na PROD.
-- Sem BEGIN/COMMIT: a transação é do executor (bun run db:aplicar).

DO $trava$
BEGIN
  IF to_regprocedure('public.fin_period_lock_trigger()') IS NOT NULL THEN
    ALTER FUNCTION public.fin_period_lock_trigger() SECURITY DEFINER;
  END IF;
END
$trava$;

DO $pre$
DECLARE v_vivo text := (SELECT md5(prosrc) FROM pg_proc WHERE oid = to_regprocedure('public.fin_period_lock_trigger()'));
BEGIN
  IF v_vivo IS NULL OR v_vivo NOT IN ('7f6c4514233587a46a324a58fae085ca', 'eabcff0d2add45c8a6157f00f81c8292') THEN
    RAISE EXCEPTION 'PRE: fin_period_lock_trigger viva nao e a revisada (md5 %)', COALESCE(v_vivo, 'ausente');
  END IF;
END
$pre$;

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

  IF TG_OP = 'INSERT' AND TG_TABLE_NAME IN (
    'fin_categoria_dre_mapping','fin_eventos_recorrentes','fin_eventos_eventuais','fin_estoque_valor'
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
END $function$;

DO $post$
DECLARE
  f regprocedure := to_regprocedure('public.fin_period_lock_trigger()');
  v_src text := (SELECT prosrc FROM pg_proc WHERE oid = f);
  v_trg int;
BEGIN
  IF f IS NULL THEN RAISE EXCEPTION 'POS: fin_period_lock_trigger nao existe'; END IF;
  IF position('ARRAY[to_jsonb(OLD), to_jsonb(NEW)]' IN v_src) = 0 THEN
    RAISE EXCEPTION 'POS: fin_period_lock_trigger nao confere OLD e NEW no UPDATE - a trava de mes fechado segue furada';
  END IF;
  IF position('CONTINUE WHEN v_has_override' IN v_src) = 0 THEN
    RAISE EXCEPTION 'POS: fin_period_lock_trigger sem override por versao da linha';
  END IF;
  IF NOT (SELECT prosecdef FROM pg_proc WHERE oid = f) THEN
    RAISE EXCEPTION 'POS: fin_period_lock_trigger deixou de ser SECURITY DEFINER - a leitura de fin_fechamentos passaria a depender da RLS de quem escreve';
  END IF;
  IF (SELECT proconfig FROM pg_proc WHERE oid = f) IS DISTINCT FROM ARRAY['search_path=public'] THEN
    RAISE EXCEPTION 'POS: fin_period_lock_trigger com search_path diferente do esperado';
  END IF;
  IF has_function_privilege('anon', f, 'EXECUTE') OR has_function_privilege('authenticated', f, 'EXECUTE') THEN
    RAISE EXCEPTION 'POS: anon/authenticated executam fin_period_lock_trigger diretamente';
  END IF;
  SELECT count(*) INTO v_trg FROM pg_trigger WHERE tgfoid = f AND NOT tgisinternal AND tgenabled <> 'D';
  IF v_trg IS DISTINCT FROM (SELECT count(*)::int FROM pg_trigger WHERE tgfoid = f AND NOT tgisinternal) OR v_trg = 0 THEN
    RAISE EXCEPTION 'POS: fin_period_lock_trigger sem trigger ativo ou com trigger desligado (% ativos)', v_trg;
  END IF;
END
$post$;
