-- Trava de mês fechado do financeiro: passa a valer também na CRIAÇÃO de evento eventual e de valor de estoque
-- (P2-A da revisão retroativa das correções de 25/12).
--
-- Antes: em fin_eventos_eventuais e fin_estoque_valor a trava só rodava no UPDATE e no DELETE. Quem não podia alterar
-- nem apagar uma linha de mês fechado podia criar outra no mesmo mês: um evento de sinal contrário, ou um inventário
-- mais novo que o motor de caixa passa a ler no lugar do antigo. Agora o INSERT nas duas confere a data da linha nova
-- (data_prevista / data_ref) contra o fechamento da empresa, com o mesmo override e o mesmo bypass das outras tabelas.
--
-- Continua livre no INSERT, de propósito:
--   fin_eventos_recorrentes   — `inicio` é o começo da vigência, não competência. Cadastrar hoje "aluguel desde 2024"
--                               é o uso normal; travar pelo `inicio` barraria todo cadastro retroativo.
--   fin_categoria_dre_mapping — a data alvo é "hoje"; remapear categoria frente a mês fechado é decisão de desenho pendente.
-- UPDATE, DELETE, bypass (fin.bypass_lock, service_role), override, mensagem e SQLSTATE não mudam.
--
-- Medido em prod (psql-ro, 2026-12-26): fin_eventos_eventuais, fin_estoque_valor e fin_fechamentos com 0 linhas; nenhuma
-- função ou view do banco lê as duas tabelas (só o motor de caixa, que projeta do dia para frente). Nada passa a ser
-- recusado hoje. Prova: db/test-fin-period-lock-insert-eventual-estoque.sh. Molde TRAVA → PRE anti-deriva → CREATE → PÓS;
-- predecessor = md5 do corpo vivo na PROD. Sem BEGIN/COMMIT: a transação é do executor (bun run db:aplicar).

SET LOCAL lock_timeout = '5s';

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
  IF v_vivo IS NULL OR v_vivo NOT IN ('eabcff0d2add45c8a6157f00f81c8292', 'e456f6e20345b5e7193e69a7b5c5b546') THEN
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
END $function$;

-- O gatilho das duas tabelas passa a rodar também no INSERT (era BEFORE DELETE OR UPDATE).
CREATE OR REPLACE TRIGGER trg_period_lock BEFORE INSERT OR DELETE OR UPDATE ON public.fin_eventos_eventuais
  FOR EACH ROW EXECUTE FUNCTION public.fin_period_lock_trigger();
CREATE OR REPLACE TRIGGER trg_period_lock BEFORE INSERT OR DELETE OR UPDATE ON public.fin_estoque_valor
  FOR EACH ROW EXECUTE FUNCTION public.fin_period_lock_trigger();

DO $post$
DECLARE
  f regprocedure := to_regprocedure('public.fin_period_lock_trigger()');
  v_src text := (SELECT prosrc FROM pg_proc WHERE oid = f);
  v_trg int;
  r record;
BEGIN
  IF f IS NULL THEN RAISE EXCEPTION 'POS: fin_period_lock_trigger nao existe'; END IF;
  IF md5(v_src) <> 'e456f6e20345b5e7193e69a7b5c5b546' THEN
    RAISE EXCEPTION 'POS: fin_period_lock_trigger com corpo diferente do provado (md5 %)', md5(v_src);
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
  SELECT count(*) INTO v_trg FROM pg_trigger WHERE tgfoid = f AND NOT tgisinternal AND tgenabled IN ('O', 'A');
  IF v_trg IS DISTINCT FROM (SELECT count(*)::int FROM pg_trigger WHERE tgfoid = f AND NOT tgisinternal) OR v_trg = 0 THEN
    RAISE EXCEPTION 'POS: fin_period_lock_trigger sem trigger ativo ou com trigger desligado (% ativos)', v_trg;
  END IF;
  -- As duas tabelas: a coluna de data existe (a função é late-bound) e o gatilho roda por linha, antes, em INSERT, UPDATE e DELETE.
  FOR r IN SELECT * FROM (VALUES ('fin_eventos_eventuais', 'data_prevista'), ('fin_estoque_valor', 'data_ref')) v(t, c) LOOP
    IF NOT EXISTS (SELECT 1 FROM pg_attribute WHERE attrelid = to_regclass('public.' || r.t) AND attname = r.c
                     AND NOT attisdropped AND atttypid = 'date'::regtype) THEN
      RAISE EXCEPTION 'POS: public.% sem a coluna % do tipo date', r.t, r.c;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_trigger WHERE tgrelid = to_regclass('public.' || r.t) AND tgfoid = f AND NOT tgisinternal
                     AND tgenabled IN ('O', 'A') AND (tgtype & 1) = 1 AND (tgtype & 2) = 2
                     AND (tgtype & 4) = 4 AND (tgtype & 8) = 8 AND (tgtype & 16) = 16) THEN
      RAISE EXCEPTION 'POS: public.% sem a trava de mes fechado no INSERT, UPDATE e DELETE', r.t;
    END IF;
  END LOOP;
END
$post$;
