-- Financeiro: depois de fechado, o resultado do mês só muda se alguém reabrir o mês (decisão do founder, 2026-12-26).
--
-- 1. fin_mes_travado_por(empresa, ano, mes): a ÚNICA definição de "mês fechado". Usam: a trava geral, a do DRE, a do
--    recorrente e a edge omie-financeiro. Devolve o mês fechado que trava (NULL = aberto):
--      a) o próprio mês, se tem fechamento 'fechado' E aprovado;
--      b) senão, NULL se o próprio mês foi reaberto e ainda não foi aprovado de novo — vale mesmo com mês posterior
--         fechado (antes, reabrir um mês do meio não destravava nada, porque a trava só olhava o último fechado);
--      c) senão, o último mês fechado e aprovado depois dele (tudo até o último fechado segue travado, como antes).
-- 2. fin_dre_snapshots ganha trava, inclusive para o servidor (é a edge, como service_role, que grava o DRE). Sem bypass
--    e sem override: o caminho é reabrir. Uma trava consultiva por empresa serializa aprovar × recalcular.
-- 3. fin_fechamentos: aprovar exige o DRE calculado nos dois regimes (depois de travado, o que faltar não entra mais, e
--    ausente não é zero) e amarra os ids; fechar de novo um mês reaberto não herda a aprovação antiga.
--    Fechado e aprovado só deixa de ser assim reabrindo, com a data (nem outro status, nem outro mês, nem linha apagada).
-- 4. fin_categoria_dre_mapping deixa de ter trava de mês: mudar categoria é livre e vale para os meses abertos.
-- 5. fin_eventos_recorrentes: em vez de olhar só `inicio`, compara as OCORRÊNCIAS antes × depois e recusa quando alguma de
--    mês fechado aparece, some ou muda. Passa a valer no INSERT; gravar `fim` depois da última fechada é permitido.
--    Como no DRE, sem override, bypass nem isenção do servidor.
--
-- Medido em prod (psql-ro, 2026-12-26): fin_fechamentos, fin_eventos_recorrentes e fin_period_overrides com 0 linhas — nada
-- passa a ser recusado hoje. Prova: db/test-fin-mes-fechado-resultado.sh. Molde TRAVA → PRE → CREATE → PÓS; predecessor =
-- md5 do corpo vivo (o da 20261226030000). Sem BEGIN/COMMIT: a transação é do executor (bun run db:aplicar).
-- Ordem de deploy: esta migration ANTES da edge omie-financeiro (a edge chama fin_mes_travado_por).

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
  IF v_vivo IS NULL OR v_vivo NOT IN ('e456f6e20345b5e7193e69a7b5c5b546', '43e97c5baaf10110888c9afcffa75a86') THEN
    RAISE EXCEPTION 'PRE: fin_period_lock_trigger viva nao e a revisada (md5 %)', COALESCE(v_vivo, 'ausente');
  END IF;
END
$pre$;

-- ── 1. A definição única ──
CREATE OR REPLACE FUNCTION public.fin_mes_travado_por(p_company text, p_ano int, p_mes int)
 RETURNS date
 LANGUAGE sql
 STABLE
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  WITH f AS (
    SELECT make_date(ano, mes, 1) AS m,
           (status = 'fechado' AND aprovado_em IS NOT NULL) AS travado,
           (status = 'reaberto' OR reaberto_em IS NOT NULL) AS reaberto
      FROM fin_fechamentos
     WHERE company = p_company AND make_date(ano, mes, 1) >= make_date(p_ano, p_mes, 1)
  )
  SELECT CASE
    WHEN EXISTS (SELECT 1 FROM f WHERE m = make_date(p_ano, p_mes, 1) AND travado)  THEN make_date(p_ano, p_mes, 1)
    WHEN EXISTS (SELECT 1 FROM f WHERE m = make_date(p_ano, p_mes, 1) AND reaberto) THEN NULL
    ELSE (SELECT max(m) FROM f WHERE travado)
  END
$function$;

-- ── A trava geral: mesma função de antes, agora lendo a definição única; saem o mapeamento e o recorrente ──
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

    v_travado_por := fin_mes_travado_por(v_target_company, EXTRACT(YEAR FROM v_target_date)::int,
                                         EXTRACT(MONTH FROM v_target_date)::int);
    CONTINUE WHEN v_travado_por IS NULL;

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
      (v_travado_por + interval '1 month - 1 day')::date
      USING ERRCODE = 'P0001';
  END LOOP;

  RETURN COALESCE(NEW, OLD);
END $function$;

-- ── 2. O DRE de mês fechado não é regravado por ninguém ──
CREATE OR REPLACE FUNCTION public.fin_dre_snapshot_trava_mes_fechado()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_recs jsonb[] := CASE TG_OP WHEN 'INSERT' THEN ARRAY[to_jsonb(NEW)]
                               WHEN 'DELETE' THEN ARRAY[to_jsonb(OLD)]
                               ELSE ARRAY[to_jsonb(OLD), to_jsonb(NEW)] END;
  v_rec jsonb;
  v_travado_por date;
BEGIN
  FOREACH v_rec IN ARRAY v_recs LOOP
    -- Compartilhada aqui, exclusiva em quem fecha: o recálculo espera a aprovação em curso terminar. A leitura vem
    -- DEPOIS, em outro comando, para enxergar o que ela gravou.
    PERFORM pg_advisory_xact_lock_shared(hashtext('fin_fechamentos'), hashtext(v_rec->>'company'));
    v_travado_por := fin_mes_travado_por(v_rec->>'company', (v_rec->>'ano')::int, (v_rec->>'mes')::int);
    IF v_travado_por IS NOT NULL THEN
      RAISE EXCEPTION 'DRE_MES_FECHADO: o resultado de %/% da empresa % está travado pelo fechamento de %. Reabra o mês para recalcular.',
        LPAD(v_rec->>'mes', 2, '0'), v_rec->>'ano', v_rec->>'company', to_char(v_travado_por, 'YYYY-MM')
        USING ERRCODE = 'P0001';
    END IF;
  END LOOP;
  RETURN COALESCE(NEW, OLD);
END $function$;

CREATE OR REPLACE TRIGGER trg_dre_trava_mes_fechado BEFORE INSERT OR DELETE OR UPDATE ON public.fin_dre_snapshots
  FOR EACH ROW EXECUTE FUNCTION public.fin_dre_snapshot_trava_mes_fechado();

-- ── 3. Fechamento: serializa com o recálculo, exige o DRE e não herda aprovação antiga ──
-- O nome do gatilho ordena ANTES de trg_mapping_gate: o gate do mapeamento já vê a aprovação antiga descartada.
CREATE OR REPLACE FUNCTION public.fin_fechamento_congela_dre()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_caixa uuid;
  v_competencia uuid;
  v_travado_por date;
  v_fora text;
BEGIN
  PERFORM pg_advisory_xact_lock(hashtext('fin_fechamentos'), hashtext(COALESCE(NEW.company, OLD.company)));

  -- Fechado e aprovado só deixa de ser assim REABRINDO, com a data da reabertura: nem outro status, nem outro mês, nem
  -- aprovação apagada, nem linha apagada (tudo isso destravaria o mês sem ninguém ter reaberto).
  IF TG_OP <> 'INSERT' AND OLD.status = 'fechado' AND OLD.aprovado_em IS NOT NULL THEN
    IF TG_OP = 'DELETE'
       OR (OLD.company, OLD.ano, OLD.mes) IS DISTINCT FROM (NEW.company, NEW.ano, NEW.mes)
       OR (OLD.snapshot_dre_caixa_id, OLD.snapshot_dre_competencia_id) IS DISTINCT FROM (NEW.snapshot_dre_caixa_id, NEW.snapshot_dre_competencia_id)
       OR ((NEW.status = 'fechado' AND NEW.aprovado_em IS NOT NULL) IS NOT TRUE
           AND (NEW.status = 'reaberto' AND NEW.reaberto_em IS NOT NULL
                AND NEW.reaberto_em IS DISTINCT FROM OLD.reaberto_em) IS NOT TRUE) THEN
      RAISE EXCEPTION 'FECHAMENTO_SO_REABRINDO: %/% da empresa % está fechado e aprovado. Para mudar, reabra o mês.',
        LPAD(OLD.mes::text, 2, '0'), OLD.ano, OLD.company
        USING ERRCODE = 'P0001';
    END IF;
  END IF;
  IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;

  -- A marca de reabertura destrava o mês, então só entra reabrindo; e fechamento não nasce pronto nem muda de mês.
  v_fora := CASE
    WHEN TG_OP = 'INSERT' THEN
      CASE WHEN (NEW.status = 'fechado' AND NEW.aprovado_em IS NOT NULL) OR NEW.status = 'reaberto' OR NEW.reaberto_em IS NOT NULL
           THEN 'não pode nascer aprovado nem reaberto' END
    WHEN (OLD.company, OLD.ano, OLD.mes) IS DISTINCT FROM (NEW.company, NEW.ano, NEW.mes) THEN 'não pode mudar de mês nem de empresa'
    WHEN NEW.reaberto_em IS DISTINCT FROM OLD.reaberto_em AND NEW.status IS DISTINCT FROM 'reaberto' THEN 'só recebe data de reabertura ao ser reaberto'
    WHEN NEW.status = 'reaberto' AND OLD.status IS DISTINCT FROM 'reaberto'
         AND (NEW.reaberto_em IS NULL OR NEW.reaberto_em IS NOT DISTINCT FROM OLD.reaberto_em) THEN 'só é reaberto com a data da reabertura'
    -- Aprovação que chega atrasada, depois de outra pessoa reabrir, congelaria o mês sem revisão nova.
    WHEN NEW.status = 'fechado' AND NEW.aprovado_em IS NOT NULL AND NEW.aprovado_em IS DISTINCT FROM OLD.aprovado_em
         AND OLD.status IS DISTINCT FROM 'fechado' THEN 'não está fechado aguardando aprovação; atualize a tela'
  END;
  IF v_fora IS NOT NULL THEN
    RAISE EXCEPTION 'FECHAMENTO_FORA_DE_ORDEM: o fechamento de %/% da empresa % %.',
      LPAD(COALESCE(OLD.mes, NEW.mes)::text, 2, '0'), COALESCE(OLD.ano, NEW.ano), COALESCE(OLD.company, NEW.company), v_fora
      USING ERRCODE = 'P0001';
  END IF;

  IF TG_OP = 'UPDATE' THEN
    -- Reaberto e fechado de novo: a aprovação da rodada anterior não vale para esta.
    IF NEW.status = 'fechado' AND OLD.status IS DISTINCT FROM 'fechado' AND NEW.aprovado_em IS NOT DISTINCT FROM OLD.aprovado_em THEN
      NEW.aprovado_em := NULL;
      NEW.aprovado_por := NULL;
    END IF;
    -- Já estava fechado e aprovado neste mesmo mês: nada novo a congelar.
    IF OLD.status = 'fechado' AND OLD.aprovado_em IS NOT NULL THEN
      RETURN NEW;
    END IF;
  END IF;

  IF NEW.status = 'fechado' AND NEW.aprovado_em IS NOT NULL THEN
    -- Uma aprovação por mês: com duas, reabrir a que a tela mostra não destravaria nada.
    IF EXISTS (SELECT 1 FROM fin_fechamentos f WHERE f.company = NEW.company AND f.ano = NEW.ano AND f.mes = NEW.mes
                  AND f.id <> NEW.id AND f.status = 'fechado' AND f.aprovado_em IS NOT NULL) THEN
      RAISE EXCEPTION 'FECHAMENTO_FORA_DE_ORDEM: o fechamento de %/% da empresa % já tem outra versão aprovada. Reabra a outra antes.',
        LPAD(NEW.mes::text, 2, '0'), NEW.ano, NEW.company USING ERRCODE = 'P0001';
    END IF;
    SELECT id INTO v_caixa FROM fin_dre_snapshots
     WHERE company = NEW.company AND ano = NEW.ano AND mes = NEW.mes AND regime = 'caixa' AND resultado_liquido IS NOT NULL;
    SELECT id INTO v_competencia FROM fin_dre_snapshots
     WHERE company = NEW.company AND ano = NEW.ano AND mes = NEW.mes AND regime = 'competencia' AND resultado_liquido IS NOT NULL;
    IF v_caixa IS NULL OR v_competencia IS NULL THEN
      -- Mês anterior a um já fechado: calcular também é recusado, então o caminho é reabrir o que trava.
      v_travado_por := fin_mes_travado_por(NEW.company, NEW.ano, NEW.mes);
      IF v_travado_por IS NOT NULL THEN
        RAISE EXCEPTION 'FECHAMENTO_SEM_DRE: o DRE de %/% da empresa % não foi calculado nos dois regimes (caixa e competência) e está travado pelo fechamento de %. Reabra esse mês, calcule o DRE e aprove de novo.',
          LPAD(NEW.mes::text, 2, '0'), NEW.ano, NEW.company, to_char(v_travado_por, 'MM/YYYY')
          USING ERRCODE = 'P0001';
      END IF;
      RAISE EXCEPTION 'FECHAMENTO_SEM_DRE: o DRE de %/% da empresa % ainda não foi calculado nos dois regimes (caixa e competência). Calcule antes de aprovar: depois de fechado ele não entra mais.',
        LPAD(NEW.mes::text, 2, '0'), NEW.ano, NEW.company
        USING ERRCODE = 'P0001';
    END IF;
    NEW.snapshot_dre_caixa_id := v_caixa;
    NEW.snapshot_dre_competencia_id := v_competencia;
  END IF;

  RETURN NEW;
END $function$;

CREATE OR REPLACE TRIGGER trg_fechamento_congela_dre BEFORE INSERT OR DELETE OR UPDATE ON public.fin_fechamentos
  FOR EACH ROW EXECUTE FUNCTION public.fin_fechamento_congela_dre();

-- ── 4. Mapeamento de categoria: livre (quem protege o passado é a trava do DRE) ──
DROP TRIGGER IF EXISTS trg_period_lock ON public.fin_categoria_dre_mapping;

-- ── 5. Evento recorrente: conta o que muda em mês fechado, não a data de início ──
-- Ocorrências até p_ate, com a MESMA regra do motor de caixa (fin-cashflow-engine/recorrente.ts): dia do mês com clamp no
-- último dia, dentro de [inicio, fim]; inativo não ocorre. As demais colunas são as que mudam o valor da ocorrência.
CREATE OR REPLACE FUNCTION public.fin_recorrente_ocorrencias(p public.fin_eventos_recorrentes, p_ate date)
 RETURNS TABLE (company text, data date, valor numeric, tipo text, categoria_dre text, is_folha boolean)
 LANGUAGE sql
 STABLE
 SET search_path TO 'public'
AS $function$
  SELECT (p).company, o.data, (p).valor, (p).tipo, (p).categoria_dre, (p).is_folha
    FROM generate_series(date_trunc('month', (p).inicio::timestamp), p_ate::timestamp, interval '1 month') AS g(m)
   CROSS JOIN LATERAL (
     SELECT g.m::date + LEAST((p).dia_do_mes, EXTRACT(DAY FROM g.m + interval '1 month - 1 day')::int) - 1 AS data
   ) o
   WHERE (p).ativo AND o.data >= (p).inicio AND ((p).fim IS NULL OR o.data <= (p).fim)
$function$;

CREATE OR REPLACE FUNCTION public.fin_recorrente_trava_mes_fechado()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_antes public.fin_eventos_recorrentes;
  v_depois public.fin_eventos_recorrentes;
  v_empresas text[];
  v_empresa text;
  v_ate date;
  v_barrada record;
BEGIN
  -- Sem bypass, override nem isenção do servidor, como no DRE: o caminho é reabrir.
  IF TG_OP <> 'INSERT' THEN v_antes := OLD; END IF;
  IF TG_OP <> 'DELETE' THEN v_depois := NEW; END IF;
  v_empresas := ARRAY[v_antes.company, v_depois.company];

  FOREACH v_empresa IN ARRAY v_empresas LOOP
    CONTINUE WHEN v_empresa IS NULL;
    PERFORM pg_advisory_xact_lock_shared(hashtext('fin_fechamentos'), hashtext(v_empresa));
  END LOOP;

  SELECT (max(make_date(ano, mes, 1)) + interval '1 month - 1 day')::date INTO v_ate
    FROM fin_fechamentos WHERE company = ANY (v_empresas) AND status = 'fechado' AND aprovado_em IS NOT NULL;
  IF v_ate IS NULL THEN RETURN COALESCE(NEW, OLD); END IF;

  SELECT x.company, x.data INTO v_barrada
    FROM (
      (SELECT * FROM fin_recorrente_ocorrencias(v_antes, v_ate) EXCEPT SELECT * FROM fin_recorrente_ocorrencias(v_depois, v_ate))
      UNION ALL
      (SELECT * FROM fin_recorrente_ocorrencias(v_depois, v_ate) EXCEPT SELECT * FROM fin_recorrente_ocorrencias(v_antes, v_ate))
    ) x
   WHERE fin_mes_travado_por(x.company, EXTRACT(YEAR FROM x.data)::int, EXTRACT(MONTH FROM x.data)::int) IS NOT NULL
   ORDER BY x.data DESC
   LIMIT 1;

  IF FOUND THEN
    -- A data do fim é a do ÚLTIMO mês fechado da empresa: é onde se encerra o evento atual; o novo começa no dia seguinte.
    RAISE EXCEPTION 'PERIOD_LOCKED: Período %/% da empresa % está fechado em %. O evento recorrente mudaria um mês fechado: encerre o atual até essa data e crie outro a partir do dia seguinte.',
      to_char(v_barrada.data, 'MM'), to_char(v_barrada.data, 'YYYY'), v_barrada.company,
      (SELECT (max(make_date(ano, mes, 1)) + interval '1 month - 1 day')::date FROM fin_fechamentos
        WHERE company = v_barrada.company AND status = 'fechado' AND aprovado_em IS NOT NULL)
      USING ERRCODE = 'P0001';
  END IF;

  RETURN COALESCE(NEW, OLD);
END $function$;

CREATE OR REPLACE TRIGGER trg_period_lock BEFORE INSERT OR DELETE OR UPDATE ON public.fin_eventos_recorrentes
  FOR EACH ROW EXECUTE FUNCTION public.fin_recorrente_trava_mes_fechado();

-- ── ACL: funções internas; só o servidor chama a definição (a edge) ──
REVOKE ALL ON FUNCTION public.fin_mes_travado_por(text, int, int) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.fin_dre_snapshot_trava_mes_fechado() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.fin_fechamento_congela_dre() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.fin_recorrente_ocorrencias(public.fin_eventos_recorrentes, date) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.fin_recorrente_trava_mes_fechado() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.fin_mes_travado_por(text, int, int) TO service_role;

DO $post$
DECLARE
  r record;
  v_faltam text;
BEGIN
  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = to_regprocedure('public.fin_period_lock_trigger()')) IS DISTINCT FROM '43e97c5baaf10110888c9afcffa75a86' THEN
    RAISE EXCEPTION 'POS: fin_period_lock_trigger com corpo diferente do provado';
  END IF;

  FOR r IN SELECT * FROM (VALUES
      ('public.fin_period_lock_trigger()', true), ('public.fin_mes_travado_por(text,int,int)', true),
      ('public.fin_dre_snapshot_trava_mes_fechado()', true), ('public.fin_fechamento_congela_dre()', true),
      ('public.fin_recorrente_trava_mes_fechado()', true),
      ('public.fin_recorrente_ocorrencias(public.fin_eventos_recorrentes,date)', false)) v(f, definer) LOOP
    IF NOT EXISTS (SELECT 1 FROM pg_proc WHERE oid = to_regprocedure(r.f) AND prosecdef = r.definer
                     AND proconfig = ARRAY['search_path=public']) THEN
      RAISE EXCEPTION 'POS: % ausente, com SECURITY DEFINER ou search_path diferente do esperado', r.f;
    END IF;
    IF has_function_privilege('anon', r.f, 'EXECUTE') OR has_function_privilege('authenticated', r.f, 'EXECUTE') THEN
      RAISE EXCEPTION 'POS: anon/authenticated executam %', r.f;
    END IF;
  END LOOP;
  IF NOT has_function_privilege('service_role', 'public.fin_mes_travado_por(text,int,int)', 'EXECUTE') THEN
    RAISE EXCEPTION 'POS: service_role nao executa fin_mes_travado_por - a edge omie-financeiro pararia de calcular o DRE';
  END IF;

  -- Cada tabela com o SEU gatilho, por linha, antes, ligado e nas operações certas (tgtype: 1 linha, 2 antes, 4 insert, 8 delete, 16 update).
  SELECT string_agg(v.t, ', ') INTO v_faltam
    FROM (VALUES
      ('fin_dre_snapshots',       'fin_dre_snapshot_trava_mes_fechado', 31), ('fin_fechamentos',       'fin_fechamento_congela_dre', 31),
      ('fin_eventos_recorrentes', 'fin_recorrente_trava_mes_fechado',   31), ('fin_eventos_eventuais', 'fin_period_lock_trigger',    31),
      ('fin_estoque_valor',       'fin_period_lock_trigger',            31), ('fin_orcamento',         'fin_period_lock_trigger',    31),
      ('fin_contas_receber',      'fin_period_lock_trigger',            31), ('fin_contas_pagar',      'fin_period_lock_trigger',    31),
      ('fin_movimentacoes',       'fin_period_lock_trigger',            31)) v(t, f, tipo)
   WHERE NOT EXISTS (SELECT 1 FROM pg_trigger g WHERE g.tgrelid = to_regclass('public.' || v.t)
                       AND g.tgfoid = to_regproc('public.' || v.f) AND NOT g.tgisinternal
                       AND g.tgenabled IN ('O', 'A') AND g.tgtype = v.tipo);
  IF v_faltam IS NOT NULL THEN
    RAISE EXCEPTION 'POS: sem a trava de mes fechado esperada em: %', v_faltam;
  END IF;
  IF EXISTS (SELECT 1 FROM pg_trigger WHERE tgrelid = 'public.fin_categoria_dre_mapping'::regclass AND tgname = 'trg_period_lock') THEN
    RAISE EXCEPTION 'POS: fin_categoria_dre_mapping ainda com trava de mes';
  END IF;
END
$post$;
