-- Sobra da correção de data forjável (aviso do scanner ea4ada55237374db_6718a205, scan de 2026-12-25 21:20Z).
--
-- A 20261225131000 prendeu created_at em private.carimba_autoria, mas quem cria logado um grupo de clientes ou um pedido
-- programado ainda mandava o updated_at que quisesse: os gatilhos de updated_at dessas tabelas (trg_cliente_grupos_updated_at
-- e upd_pp) só rodam no UPDATE. Agora, nas duas tabelas presas que têm a coluna (cliente_grupos e pedidos_programados),
-- toda escrita logada recebe updated_at = now(). No UPDATE isso repete o que os gatilhos antigos já fazem; fica de segunda
-- camada. Escrita sem usuário (service_role, cron) continua como estava.
-- cliente_grupo_membros, carteira_coverage e acoes_execucoes não têm updated_at e não mudam.
--
-- Medido em prod (psql-ro, 2026-12-25): updated_at só existe nessas 2 das 5 tabelas com o trigger; nenhuma tela escreve a coluna.
-- Prova: db/test-seg-updated-at-forjavel-na-criacao.sh. Molde TRAVA → PRE anti-deriva → CREATE → PÓS; predecessor = md5 do
-- corpo vivo na PROD. Sem BEGIN/COMMIT: a transação é do executor (bun run db:aplicar).

SET LOCAL lock_timeout = '5s';

DO $trava$
BEGIN
  IF to_regprocedure('private.carimba_autoria()') IS NOT NULL THEN
    ALTER FUNCTION private.carimba_autoria() SECURITY DEFINER;
  END IF;
END
$trava$;

DO $pre$
DECLARE
  v_car text := (SELECT md5(prosrc) FROM pg_proc WHERE oid = to_regprocedure('private.carimba_autoria()'));
BEGIN
  IF v_car IS NULL OR v_car NOT IN ('54330e8483cc284998678de072b66ee1', 'caf9ff019bdd0466111e2c6900237e61') THEN
    RAISE EXCEPTION 'PRE: carimba_autoria viva nao e a revisada (md5 %)', COALESCE(v_car, 'ausente');
  END IF;
END
$pre$;

CREATE OR REPLACE FUNCTION private.carimba_autoria()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_uid uuid := auth.uid();
BEGIN
  IF v_uid IS NULL THEN RETURN NEW; END IF;
  -- Data de criação é do servidor: quem escreve logado não escolhe no INSERT nem troca no UPDATE.
  IF TG_TABLE_NAME IN ('cliente_grupos', 'cliente_grupo_membros', 'pedidos_programados', 'carteira_coverage') THEN
    NEW.created_at := CASE TG_OP WHEN 'INSERT' THEN now() ELSE OLD.created_at END;
  END IF;
  -- Data de atualização também é do servidor. Só as tabelas que TÊM a coluna entram aqui: a função é late-bound.
  IF TG_TABLE_NAME IN ('cliente_grupos', 'pedidos_programados') THEN
    NEW.updated_at := now();
  END IF;
  IF TG_TABLE_NAME IN ('cliente_grupos', 'pedidos_programados', 'carteira_coverage') THEN
    NEW.created_by := CASE TG_OP WHEN 'INSERT' THEN v_uid ELSE OLD.created_by END;
  ELSIF TG_TABLE_NAME = 'cliente_grupo_membros' THEN
    -- Mudou o vínculo, quem mudou confirma; o resto (observação, vigência) não troca quem confirmou.
    IF TG_OP = 'INSERT' OR (NEW.grupo_id, NEW.documento, NEW.relation_type)
         IS DISTINCT FROM (OLD.grupo_id, OLD.documento, OLD.relation_type) THEN
      NEW.confirmed_by := v_uid;
      NEW.confirmed_at := now();
    ELSE
      NEW.confirmed_by := OLD.confirmed_by;
      NEW.confirmed_at := OLD.confirmed_at;
    END IF;
  ELSIF TG_TABLE_NAME = 'acoes_execucoes' THEN
    IF TG_OP = 'INSERT' THEN
      NEW.executado_por_nome := (SELECT p.name FROM public.profiles p WHERE p.user_id = NEW.executado_por LIMIT 1);
    ELSE
      NEW.acao := OLD.acao;
      NEW.origem := OLD.origem;
      NEW.executado_por := OLD.executado_por;
      NEW.executado_por_nome := OLD.executado_por_nome;
      NEW.iniciado_em := OLD.iniciado_em;
    END IF;
  END IF;
  RETURN NEW;
END
$function$;

DO $post$
DECLARE
  f_car regprocedure := to_regprocedure('private.carimba_autoria()');
  v_src text;
  r record;
BEGIN
  IF f_car IS NULL THEN RAISE EXCEPTION 'POS: funcao ausente'; END IF;
  v_src := (SELECT prosrc FROM pg_proc WHERE oid = f_car);
  IF position('IF TG_TABLE_NAME IN (''cliente_grupos'', ''pedidos_programados'') THEN' || chr(10) || '    NEW.updated_at := now();' IN v_src) = 0 THEN
    RAISE EXCEPTION 'POS: carimba_autoria nao prende updated_at - a data de atualizacao segue forjavel na criacao';
  END IF;
  IF position('NEW.created_at := CASE TG_OP WHEN ''INSERT'' THEN now() ELSE OLD.created_at END' IN v_src) = 0 THEN
    RAISE EXCEPTION 'POS: carimba_autoria deixou de prender created_at';
  END IF;
  IF NOT (SELECT prosecdef FROM pg_proc WHERE oid = f_car) THEN RAISE EXCEPTION 'POS: carimba_autoria deixou de ser SECURITY DEFINER'; END IF;
  IF (SELECT proconfig FROM pg_proc WHERE oid = f_car) IS DISTINCT FROM ARRAY['search_path=""'] THEN
    RAISE EXCEPTION 'POS: carimba_autoria com search_path diferente de vazio';
  END IF;
  IF has_function_privilege('anon', f_car, 'EXECUTE') OR has_function_privilege('authenticated', f_car, 'EXECUTE') THEN
    RAISE EXCEPTION 'POS: anon/authenticated executam carimba_autoria diretamente';
  END IF;
  -- As 2 tabelas precisam TER a coluna (sem ela toda escrita logada nelas quebraria) e o trigger ligado no INSERT e no UPDATE.
  FOR r IN SELECT t FROM unnest(ARRAY['cliente_grupos', 'pedidos_programados']) t LOOP
    IF NOT EXISTS (SELECT 1 FROM pg_attribute WHERE attrelid = to_regclass('public.' || r.t) AND attname = 'updated_at'
                     AND NOT attisdropped AND atttypid = 'timestamptz'::regtype) THEN
      RAISE EXCEPTION 'POS: public.% sem updated_at timestamptz - carimba_autoria quebraria a escrita nela', r.t;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_trigger WHERE tgrelid = to_regclass('public.' || r.t) AND tgfoid = f_car
                     AND NOT tgisinternal AND tgenabled <> 'D' AND (tgtype & 4) = 4 AND (tgtype & 16) = 16 AND (tgtype & 2) = 2) THEN
      RAISE EXCEPTION 'POS: public.% sem o trigger carimba_autoria ativo antes do INSERT e do UPDATE', r.t;
    END IF;
  END LOOP;
END
$post$;
