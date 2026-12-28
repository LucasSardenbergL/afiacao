-- Mês fechado: a trava geral dos lançamentos passa a esperar o fechamento em andamento (issue #4902).
--
-- O gatilho lia fin_fechamentos sem trava nenhuma. Se alguém gravasse um lançamento enquanto a aprovação do mês ainda não tinha
-- commitado, as duas passavam: o lançamento entrava num mês já fechado. O DRE e os eventos recorrentes já usam a trava
-- consultiva por empresa desde a 20261226200000; faltava a trava geral, que serve contas a pagar e a receber, movimentações,
-- orçamento, eventos eventuais e estoque. O DRE aprovado nunca mudou por isso: ele tem trava própria.
--
-- O servidor (service_role) e o bypass continuam saindo antes: o sync do Omie não pega a trava nem espera por ela.
-- Aceito de propósito: duas transações que cruzam empresas em ordem oposta podem dar deadlock (40P01, uma aborta e nada fica
-- gravado); e o sync pode esperar uma aprovação se disputar a MESMA linha que um lançamento manual já segurou.
-- Vale em READ COMMITTED, o isolamento do PostgREST.
-- Muda só o corpo de fin_period_lock_trigger. Gatilhos, assinatura e permissões ficam como estão (REPLACE preserva o ACL).
-- Prova: db/test-fin-period-lock-corrida.sh (duas conexões com commit, falsificada).

SET LOCAL lock_timeout = '5s';

-- TRAVA: segura a linha da função antes de conferir, para outra sessão não trocá-la no meio.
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
  IF v_vivo IS NULL OR v_vivo NOT IN ('43e97c5baaf10110888c9afcffa75a86', '23adcab9e64889e691e8f5e4d2c2c6c3') THEN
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
  v_travado_por date;
  v_has_override boolean;
  v_bypass text := current_setting('fin.bypass_lock', true);
BEGIN
  IF v_bypass = 'true' THEN RETURN COALESCE(NEW, OLD); END IF;
  IF auth.role() = 'service_role' THEN RETURN COALESCE(NEW, OLD); END IF;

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
      WHEN 'fin_orcamento'             THEN make_date((v_rec->>'ano')::int, (v_rec->>'mes')::int, 1)
      WHEN 'fin_eventos_eventuais'     THEN (v_rec->>'data_prevista')::date
      WHEN 'fin_estoque_valor'         THEN (v_rec->>'data_ref')::date
    END;

    -- Versão sem data ou sem empresa não cai em mês nenhum: nada a conferir NESTA versão (a outra ainda é conferida).
    CONTINUE WHEN v_target_date IS NULL OR v_target_company IS NULL;

    -- Espera a aprovação em voo desta empresa terminar, e faz a aprovação esperar esta escrita. Mesma chave do
    -- fin_fechamento_congela_dre (lá exclusiva, aqui compartilhada): sem ela, a leitura abaixo não vê o fechamento não commitado.
    PERFORM pg_advisory_xact_lock_shared(hashtext('fin_fechamentos'), hashtext(v_target_company));

    v_travado_por := fin_mes_travado_por(v_target_company, EXTRACT(YEAR FROM v_target_date)::int,
                                         EXTRACT(MONTH FROM v_target_date)::int);
    CONTINUE WHEN v_travado_por IS NULL;

    -- Override é do mês e da empresa DESTA versão. Não use RETURN aqui: liberaria a outra versão sem conferir.
    SELECT EXISTS(
      SELECT 1 FROM fin_period_overrides
       WHERE company = v_target_company
         AND ano = EXTRACT(YEAR FROM v_target_date)::int
         AND mes = EXTRACT(MONTH FROM v_target_date)::int
         AND expires_at > clock_timestamp()  -- now() é o início da transação, anterior à espera: aceitaria um override já vencido
         AND closed_at IS NULL
         AND opened_by = auth.uid()
    ) INTO v_has_override;

    CONTINUE WHEN v_has_override;

    RAISE EXCEPTION 'PERIOD_LOCKED: Período %/% da empresa % está fechado em %. Use override de emergência.',
      LPAD(EXTRACT(MONTH FROM v_target_date)::text, 2, '0'),
      EXTRACT(YEAR FROM v_target_date),
      v_target_company,
      (v_travado_por + interval '1 month - 1 day')::date
      USING ERRCODE = 'P0001';
  END LOOP;

  RETURN COALESCE(NEW, OLD);
END $function$;

DO $post$
DECLARE v_ruim text;
BEGIN
  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = 'public.fin_period_lock_trigger()'::regprocedure) <> '23adcab9e64889e691e8f5e4d2c2c6c3' THEN
    RAISE EXCEPTION 'POS: corpo de fin_period_lock_trigger nao e o desta migration';
  END IF;
  -- A outra ponta: quem pega a trava exclusiva e quem diz se o mês está fechado têm de ser os corpos revisados.
  SELECT string_agg(e.f, ', ' ORDER BY e.f) INTO v_ruim
    FROM (VALUES ('public.fin_fechamento_congela_dre()', 'a5685fa6036585b057cc2335a54c2c4e'),
                 ('public.fin_mes_travado_por(text,int,int)', '79dfe95b6817da14a4df29e235235995')) e(f, corpo)
   WHERE NOT EXISTS (SELECT 1 FROM pg_proc WHERE oid = to_regprocedure(e.f) AND md5(prosrc) = e.corpo AND prosecdef);
  IF v_ruim IS NOT NULL THEN RAISE EXCEPTION 'POS: corpo nao revisado em: %', v_ruim; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_trigger WHERE tgrelid = 'public.fin_fechamentos'::regclass AND tgname = 'trg_fechamento_congela_dre'
                  AND tgfoid = 'public.fin_fechamento_congela_dre()'::regprocedure AND tgenabled = 'O' AND tgtype = 31
                  AND tgqual IS NULL AND cardinality(tgattr::int2[]) = 0) THEN
    RAISE EXCEPTION 'POS: fin_fechamentos sem o gatilho que congela o DRE';
  END IF;
  SELECT string_agg(t.nome, ', ' ORDER BY t.nome) INTO v_ruim
    FROM (VALUES ('fin_contas_receber'), ('fin_contas_pagar'), ('fin_movimentacoes'), ('fin_orcamento'), ('fin_eventos_eventuais'),
                 ('fin_estoque_valor')) t(nome)
   WHERE NOT EXISTS (SELECT 1 FROM pg_trigger g WHERE g.tgrelid = to_regclass('public.' || t.nome) AND g.tgname = 'trg_period_lock'
                      AND g.tgfoid = 'public.fin_period_lock_trigger()'::regprocedure AND g.tgenabled = 'O' AND g.tgtype = 31
                      AND g.tgqual IS NULL AND cardinality(g.tgattr::int2[]) = 0);
  IF v_ruim IS NOT NULL THEN RAISE EXCEPTION 'POS: sem a trava de mes fechado em: %', v_ruim; END IF;
  IF has_function_privilege('anon', 'public.fin_period_lock_trigger()', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public.fin_period_lock_trigger()', 'EXECUTE') THEN
    RAISE EXCEPTION 'POS: anon/authenticated executam fin_period_lock_trigger';
  END IF;
END
$post$;
