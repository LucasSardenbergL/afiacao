-- Cancelamento de pedido de compra sugerido: fecha os dois P2 que a revisão da 20261226030100 deixou anotados.
--
-- 1. cancelamento_pos_disparo_{motivo,evidencia,por,em} e justificativa_cancelamento continuavam graváveis por UPDATE
--    direto de quem tem private.cap_compras_escrever. sayerlack__incidente_pelo_pedido prefere cancelamento_pos_disparo_por.
-- 2. Tirar um pedido de cancelad% e cancelar de novo trocava o carimbo original pelo de quem refez, sem evento.
--
-- Agora, em toda escrita de quem está LOGADO (o gatilho trg_carimba_cancelamento já existe; só o corpo da função muda):
--   • pedido cancelado não muda mais de status, nem para outro cancelad% (P0001, [CANCEL-SEM-VOLTA]). Isso inclui
--     cancelar_pedido_sugerido num 'cancelado' legado, que antes trocava o rótulo e o carimbo;
--   • justificativa_cancelamento só é gravada na entrada em cancelad%; depois fica como estava;
--   • os quatro campos pós-disparo só são gravados na entrada em cancelad% com a porta de
--     corrigir_cancelamento_pos_disparo aberta para ESTE pedido (GUC app.correcao_cancelamento_pos_disparo = id); nela,
--     autor e data são os do servidor, iguais aos do cancelamento. Fora dela ficam como estavam (no INSERT, nulos).
-- cancelado_por/cancelado_em seguem a regra da 20261226030100. Escrita sem usuário (service_role, cron) segue isenta.
--
-- Medido em prod (psql-ro, 2026-12-26): nenhuma RPC executável por authenticated, tela ou edge tira pedido de cancelad%;
-- 0 pedidos fora de cancelad% com cancelado_por, justificativa ou autor pós-disparo preenchidos.
-- Limites: apagar o pedido (policy staff_pedido_compra_sugerido_delete) não é tratado aqui; em
-- reposicao_cancelamento_pos_disparo_audit, executado_por ainda é o p_usuario do navegador, ao lado do uid real.
-- Prova: db/test-pedido-sugerido-cancelamento-sem-volta.sh.
-- Sem BEGIN/COMMIT: a transação é do executor (bun run db:aplicar).

SET LOCAL lock_timeout = '5s';

DO $pre$
DECLARE
  v_md5 text := (SELECT md5(prosrc) FROM pg_proc WHERE oid = to_regprocedure('private.pedido_sugerido_carimba_cancelamento()'));
BEGIN
  -- Corpo da 20261226030100 (o que está em prod) ou o desta migration (reaplicação). Outro corpo = alguém evoluiu a função.
  IF v_md5 IS NULL OR v_md5 NOT IN ('4b8c0eb166be1dbbe715fa2b2cbdeb69', 'f06975b99cf6f6a6a4bcc317e0bffc87') THEN
    RAISE EXCEPTION 'PRE: pedido_sugerido_carimba_cancelamento com corpo inesperado (md5 %)', COALESCE(v_md5, 'ausente');
  END IF;
END
$pre$;

CREATE OR REPLACE FUNCTION private.pedido_sugerido_carimba_cancelamento()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_uid uuid := auth.uid();
  v_era boolean := false;
  v_fica boolean := COALESCE(NEW.status LIKE 'cancelad%', false);
BEGIN
  -- Escrita do servidor (sem usuário) não é carimbada nem vetada.
  IF v_uid IS NULL THEN RETURN NEW; END IF;

  IF TG_OP = 'UPDATE' THEN
    v_era := COALESCE(OLD.status LIKE 'cancelad%', false);
  END IF;

  -- Cancelado é final: voltar e cancelar de novo apagaria quem cancelou primeiro, e trocar só o rótulo (o legado
  -- 'cancelado' por 'cancelado_humano') daria ok a um cancelamento cujo motivo não foi gravado.
  IF v_era AND NEW.status IS DISTINCT FROM OLD.status THEN
    RAISE EXCEPTION '[CANCEL-SEM-VOLTA] pedido % esta em "%" e nao volta para "%": cancelamento e final. Gere um pedido novo.',
      OLD.id, OLD.status, NEW.status USING ERRCODE = 'P0001';
  END IF;

  IF v_fica AND NOT v_era THEN
    -- Entra em cancelado: autor e data do servidor. A justificativa é a que veio nesta escrita.
    NEW.cancelado_por := COALESCE(
      (SELECT NULLIF(btrim(u.email), '') FROM auth.users u WHERE u.id = v_uid),
      v_uid::text);
    NEW.cancelado_em := now();
    IF TG_OP = 'UPDATE'
       AND NULLIF(current_setting('app.correcao_cancelamento_pos_disparo', true), '') IS NOT DISTINCT FROM NEW.id::text THEN
      -- Porta do master aberta para este pedido: motivo e evidência vêm da RPC, que os valida.
      NEW.cancelamento_pos_disparo_por := NEW.cancelado_por;
      NEW.cancelamento_pos_disparo_em := NEW.cancelado_em;
      RETURN NEW;
    END IF;
  ELSIF TG_OP = 'UPDATE' THEN
    NEW.cancelado_por := OLD.cancelado_por;
    NEW.cancelado_em := OLD.cancelado_em;
    NEW.justificativa_cancelamento := OLD.justificativa_cancelamento;
  ELSE
    NEW.cancelado_por := NULL;
    NEW.cancelado_em := NULL;
    NEW.justificativa_cancelamento := NULL;
  END IF;

  -- Fora da porta do master, os campos pós-disparo não mudam (no INSERT, nascem nulos).
  IF TG_OP = 'UPDATE' THEN
    NEW.cancelamento_pos_disparo_motivo := OLD.cancelamento_pos_disparo_motivo;
    NEW.cancelamento_pos_disparo_evidencia := OLD.cancelamento_pos_disparo_evidencia;
    NEW.cancelamento_pos_disparo_por := OLD.cancelamento_pos_disparo_por;
    NEW.cancelamento_pos_disparo_em := OLD.cancelamento_pos_disparo_em;
  ELSE
    NEW.cancelamento_pos_disparo_motivo := NULL;
    NEW.cancelamento_pos_disparo_evidencia := NULL;
    NEW.cancelamento_pos_disparo_por := NULL;
    NEW.cancelamento_pos_disparo_em := NULL;
  END IF;
  RETURN NEW;
END
$function$;

-- Função de gatilho: ninguém a chama direto. REPLACE preserva o ACL; repetido porque é idempotente.
REVOKE ALL ON FUNCTION private.pedido_sugerido_carimba_cancelamento() FROM PUBLIC, anon, authenticated, service_role;

DO $post$
DECLARE
  f regprocedure := to_regprocedure('private.pedido_sugerido_carimba_cancelamento()');
  v_src text := (SELECT prosrc FROM pg_proc WHERE oid = to_regprocedure('private.pedido_sugerido_carimba_cancelamento()'));
  r record;
BEGIN
  IF md5(v_src) IS DISTINCT FROM 'f06975b99cf6f6a6a4bcc317e0bffc87' THEN
    RAISE EXCEPTION 'POS: pedido_sugerido_carimba_cancelamento com corpo diferente do provado (md5 %)', md5(v_src);
  END IF;
  IF NOT (SELECT prosecdef FROM pg_proc WHERE oid = f)
     OR (SELECT proconfig FROM pg_proc WHERE oid = f) IS DISTINCT FROM ARRAY['search_path=""'] THEN
    RAISE EXCEPTION 'POS: pedido_sugerido_carimba_cancelamento sem SECURITY DEFINER ou com search_path diferente de vazio';
  END IF;
  IF has_function_privilege('anon', f, 'EXECUTE') OR has_function_privilege('authenticated', f, 'EXECUTE')
     OR has_function_privilege('public', f, 'EXECUTE') THEN
    RAISE EXCEPTION 'POS: anon/authenticated/PUBLIC executam pedido_sugerido_carimba_cancelamento diretamente';
  END IF;
  -- As colunas que a função toca existem com o tipo esperado (a função é late-bound).
  FOR r IN SELECT * FROM (VALUES ('status', 'text'), ('cancelado_por', 'text'), ('cancelado_em', 'timestamptz'),
                                 ('justificativa_cancelamento', 'text'), ('cancelamento_pos_disparo_motivo', 'text'),
                                 ('cancelamento_pos_disparo_evidencia', 'text'), ('cancelamento_pos_disparo_por', 'text'),
                                 ('cancelamento_pos_disparo_em', 'timestamptz')) v(c, t) LOOP
    IF NOT EXISTS (SELECT 1 FROM pg_attribute WHERE attrelid = to_regclass('public.pedido_compra_sugerido') AND attname = r.c
                     AND NOT attisdropped AND atttypid = r.t::regtype) THEN
      RAISE EXCEPTION 'POS: public.pedido_compra_sugerido sem a coluna % do tipo %', r.c, r.t;
    END IF;
  END LOOP;
  IF NOT EXISTS (SELECT 1 FROM pg_trigger WHERE tgrelid = to_regclass('public.pedido_compra_sugerido') AND tgfoid = f
                   AND tgname = 'trg_carimba_cancelamento' AND NOT tgisinternal AND tgenabled IN ('O', 'A')
                   AND (tgtype & 1) = 1 AND (tgtype & 2) = 2 AND (tgtype & 4) = 4 AND (tgtype & 16) = 16) THEN
    RAISE EXCEPTION 'POS: public.pedido_compra_sugerido sem o gatilho trg_carimba_cancelamento ativo antes do INSERT e do UPDATE';
  END IF;
END
$post$;
