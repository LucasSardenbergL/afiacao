-- Autor e data do cancelamento de pedido de compra sugerido passam a ser do servidor (P2-B da revisão retroativa
-- das correções de 25/12; fecha o limite "a" anotado na 20261225131000).
--
-- Antes: quem tem private.cap_compras_escrever podia, por UPDATE direto em pedido_compra_sugerido (policy
-- staff_pedido_compra_sugerido_update), trocar cancelado_por e cancelado_em de um pedido já cancelado, ou cancelar com o
-- autor e a data que quisesse. As RPCs cancelar_pedido_sugerido e remover_itens_pedido_sugerido também gravavam como
-- autor o texto que o navegador mandava em p_usuario.
--
-- Agora, um gatilho na tabela decide as duas colunas em toda escrita de quem está LOGADO:
--   • só são gravadas na escrita que LEVA o pedido a um status cancelad% vindo de um status não cancelado;
--   • nessa escrita o autor é o e-mail de quem está logado (auth.users; sem e-mail, o id) e a data é now();
--   • em qualquer outra escrita logada as duas ficam como estavam (inclusive cancelado → cancelado_humano);
--   • no INSERT logado valem a mesma regra: nasce cancelado → autor e data do servidor; senão, as duas ficam nulas.
-- Escrita sem usuário (service_role, cron, SQL Editor) continua como estava: é por ela que o sistema grava
-- 'sistema:recusa_portal', 'sistema:regrupo_portal' e as conciliações do founder.
--
-- Nenhuma RPC é recriada. cancelar_pedido_sugerido, remover_itens_pedido_sugerido e corrigir_cancelamento_pos_disparo
-- (esta sai de disparado/concluido, então é sempre uma entrada em cancelado) seguem funcionando; o que muda é que o
-- autor gravado deixa de ser o p_usuario do navegador. A tela já manda o e-mail do usuário, então o valor é o mesmo.
-- Limite: justificativa_cancelamento não é congelada aqui.
--
-- Medido em prod (psql-ro, 2026-12-26): 88 pedidos com cancelado_por; nenhuma tela ou edge escreve as duas colunas
-- direto; o dono da função (postgres) lê auth.users. Prova: db/test-pedido-sugerido-carimbo-cancelamento.sh.
-- Sem BEGIN/COMMIT: a transação é do executor (bun run db:aplicar).

SET LOCAL lock_timeout = '5s';

CREATE OR REPLACE FUNCTION private.pedido_sugerido_carimba_cancelamento()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_uid uuid := auth.uid();
  v_entra boolean;
BEGIN
  -- Escrita do servidor (sem usuário) não é carimbada.
  IF v_uid IS NULL THEN RETURN NEW; END IF;

  -- Entra em cancelado: o status novo é cancelad% e o anterior não era (no INSERT não há anterior).
  v_entra := COALESCE(NEW.status LIKE 'cancelad%', false)
             AND (TG_OP = 'INSERT' OR NOT COALESCE(OLD.status LIKE 'cancelad%', false));

  IF v_entra THEN
    NEW.cancelado_por := COALESCE(
      (SELECT NULLIF(btrim(u.email), '') FROM auth.users u WHERE u.id = v_uid),
      v_uid::text);
    NEW.cancelado_em := now();
  ELSIF TG_OP = 'INSERT' THEN
    NEW.cancelado_por := NULL;
    NEW.cancelado_em := NULL;
  ELSE
    NEW.cancelado_por := OLD.cancelado_por;
    NEW.cancelado_em := OLD.cancelado_em;
  END IF;
  RETURN NEW;
END
$function$;

-- Função de gatilho: ninguém a chama direto. O default do Supabase daria EXECUTE a anon/authenticated/service_role.
REVOKE ALL ON FUNCTION private.pedido_sugerido_carimba_cancelamento() FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE TRIGGER trg_carimba_cancelamento BEFORE INSERT OR UPDATE ON public.pedido_compra_sugerido
  FOR EACH ROW EXECUTE FUNCTION private.pedido_sugerido_carimba_cancelamento();

DO $post$
DECLARE
  f regprocedure := to_regprocedure('private.pedido_sugerido_carimba_cancelamento()');
  v_src text;
  r record;
BEGIN
  IF f IS NULL THEN RAISE EXCEPTION 'POS: pedido_sugerido_carimba_cancelamento nao existe'; END IF;
  v_src := (SELECT prosrc FROM pg_proc WHERE oid = f);
  IF md5(v_src) <> '4b8c0eb166be1dbbe715fa2b2cbdeb69' THEN
    RAISE EXCEPTION 'POS: pedido_sugerido_carimba_cancelamento com corpo diferente do provado (md5 %)', md5(v_src);
  END IF;
  IF NOT (SELECT prosecdef FROM pg_proc WHERE oid = f) THEN
    RAISE EXCEPTION 'POS: pedido_sugerido_carimba_cancelamento deixou de ser SECURITY DEFINER - nao leria auth.users';
  END IF;
  IF (SELECT proconfig FROM pg_proc WHERE oid = f) IS DISTINCT FROM ARRAY['search_path=""'] THEN
    RAISE EXCEPTION 'POS: pedido_sugerido_carimba_cancelamento com search_path diferente de vazio';
  END IF;
  IF has_function_privilege('anon', f, 'EXECUTE') OR has_function_privilege('authenticated', f, 'EXECUTE')
     OR has_function_privilege('public', f, 'EXECUTE') THEN
    RAISE EXCEPTION 'POS: anon/authenticated/PUBLIC executam pedido_sugerido_carimba_cancelamento diretamente';
  END IF;
  -- O dono precisa ler o e-mail em auth.users, senão toda escrita logada de cancelamento quebraria.
  -- Por JOIN no catálogo, não por cast de regclass: assim o predicado roda também de quem não tem USAGE em auth.
  IF NOT EXISTS (
       SELECT 1 FROM pg_proc p
         JOIN pg_namespace n ON n.nspname = 'auth'
         JOIN pg_class c ON c.relnamespace = n.oid AND c.relname = 'users'
        WHERE p.oid = f
          AND has_schema_privilege(p.proowner, n.oid, 'USAGE')
          AND has_column_privilege(p.proowner, c.oid, 'id', 'SELECT')
          AND has_column_privilege(p.proowner, c.oid, 'email', 'SELECT')) THEN
    RAISE EXCEPTION 'POS: o dono de pedido_sugerido_carimba_cancelamento nao le auth.users (id, email)';
  END IF;
  -- As colunas que a função toca existem com o tipo esperado (a função é late-bound).
  FOR r IN SELECT * FROM (VALUES ('status', 'text'), ('cancelado_por', 'text'), ('cancelado_em', 'timestamptz')) v(c, t) LOOP
    IF NOT EXISTS (SELECT 1 FROM pg_attribute WHERE attrelid = to_regclass('public.pedido_compra_sugerido') AND attname = r.c
                     AND NOT attisdropped AND atttypid = r.t::regtype) THEN
      RAISE EXCEPTION 'POS: public.pedido_compra_sugerido sem a coluna % do tipo %', r.c, r.t;
    END IF;
  END LOOP;
  -- Gatilho ativo, por linha, antes, no INSERT e no UPDATE.
  IF NOT EXISTS (SELECT 1 FROM pg_trigger WHERE tgrelid = to_regclass('public.pedido_compra_sugerido') AND tgfoid = f
                   AND tgname = 'trg_carimba_cancelamento' AND NOT tgisinternal AND tgenabled IN ('O', 'A')
                   AND (tgtype & 1) = 1 AND (tgtype & 2) = 2 AND (tgtype & 4) = 4 AND (tgtype & 16) = 16) THEN
    RAISE EXCEPTION 'POS: public.pedido_compra_sugerido sem o gatilho trg_carimba_cancelamento ativo antes do INSERT e do UPDATE';
  END IF;
END
$post$;
