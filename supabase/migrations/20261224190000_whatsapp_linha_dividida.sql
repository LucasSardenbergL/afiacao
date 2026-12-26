-- Dois ajustes no canal WhatsApp (achados do Fable na revisão do #4811). Nada aqui liga envio.
--
-- 1. Conversas do mesmo celular (com e sem o 9) com clientes diferentes: o motor barra as duas
--    (telefone_sem_dono_inequivoco) e ninguém ficava sabendo. get_whatsapp_conversa_linha diz à tela que a outra
--    existe e quem resolve, pelo MESMO predicado do motor. Não devolve nome nem documento de cliente.
-- 2. Parada registrada pela equipe travava a chave exata e, no gatilho, a outra variante: contra a escolha do cliente
--    (que trava as duas em ordem) ou contra outra parada, o Postgres podia matar uma das duas (40P01). Agora as duas
--    funções travam as variantes em ordem crescente desde o início. O que elas gravam não muda.
-- Prova: db/test-whatsapp-linha-dividida.sh (PG17, C e pt_BR, com falsificação).

DO $pre$
DECLARE r record; v_md5 text;
BEGIN
  FOR r IN SELECT * FROM (VALUES
      ('public.whatsapp_consentimento_revogar(uuid,text)', 'eead931d06e62376c80d7a4f791dc0ff', 'a9c9fc6b328a49dec30cbcc3eb76de6f'),
      ('public.whatsapp_consentimento_registrar_parada(uuid,text,text,text)', '99d6cce5962464cc9a0f946eb8ae438a', 'd0fec82e5862dba0075ae26a5457fca4')) AS t(f, antes, depois) LOOP
    SELECT md5(p.prosrc) INTO v_md5 FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure(r.f);
    IF v_md5 IS NULL OR v_md5 NOT IN (r.antes, r.depois) THEN
      RAISE EXCEPTION 'PRE FALHOU: corpo alheio ou ausente em % (md5 %) — conciliar antes', r.f, v_md5;
    END IF;
  END LOOP;
  SELECT md5(p.prosrc) INTO v_md5 FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure('public.get_whatsapp_conversa_linha(uuid)');
  IF v_md5 IS NOT NULL AND v_md5 <> 'caa5335dde1755cd85095c1f1008c153' THEN
    RAISE EXCEPTION 'PRE FALHOU: já existe outra get_whatsapp_conversa_linha (md5 %)', v_md5;
  END IF;
END
$pre$;

CREATE OR REPLACE FUNCTION public.whatsapp_consentimento_revogar(p_consentimento_id uuid, p_motivo text)
 RETURNS boolean
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_uid uuid := auth.uid();
  v_alvo public.whatsapp_consentimentos%ROWTYPE;
  v_calou boolean;
BEGIN
  IF v_uid IS NULL
     OR NOT (COALESCE(public.has_role(v_uid, 'employee'::public.app_role), false)
             OR COALESCE(public.has_role(v_uid, 'master'::public.app_role), false)) THEN
    RAISE EXCEPTION 'revogar consentimento exige staff' USING ERRCODE = '42501';
  END IF;
  IF length(btrim(COALESCE(p_motivo, ''))) < 5 THEN
    RAISE EXCEPTION 'motivo obrigatório (mínimo 5 caracteres)' USING ERRCODE = '22023';
  END IF;

  SELECT * INTO v_alvo FROM public.whatsapp_consentimentos c WHERE c.id = p_consentimento_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'consentimento não encontrado' USING ERRCODE = 'P0002';
  END IF;
  IF NOT private.whatsapp_consentimento_pode_operar(v_uid, v_alvo.customer_user_id) THEN
    RAISE EXCEPTION 'consentimento fora da sua carteira' USING ERRCODE = '42501';
  END IF;
  -- Trava ANTES do lock de linha (mesma ordem do registrar e do inbound) e relê.
  -- As duas chaves da linha, em ordem crescente: a mesma ordem do gatilho da revogação e da escolha do cliente.
  PERFORM private.whatsapp_consentimento_travar(v_alvo.finalidade, v, NULL)
     FROM unnest(private.whatsapp_consentimento_variantes(v_alvo.phone_key)) AS v ORDER BY v;
  SELECT * INTO v_alvo FROM public.whatsapp_consentimentos c WHERE c.id = p_consentimento_id FOR UPDATE;
  -- Todo pedido de parada é um FATO novo, mesmo sobre uma linha já revogada (Codex r4 P0): o pedido
  -- das 12h vale contra um aceite das 11h que chegue atrasado, e alcança a linha renovada/corrigida
  -- para a variante do 9 que a tela não viu. Repetir é inócuo (só reforça a revogação).
  -- Devolve se havia algo vigente que este pedido calou (a tela diz o que de fato aconteceu).
  v_calou := EXISTS (SELECT 1 FROM public.whatsapp_consentimentos c
                      WHERE c.revogado_em IS NULL AND c.finalidade = v_alvo.finalidade
                        AND c.phone_key = ANY (private.whatsapp_consentimento_variantes(v_alvo.phone_key))
                        AND private.whatsapp_consentimento_pode_operar(v_uid, c.customer_user_id));
  -- Revogação durável do TELEFONE nesta finalidade (não do cliente: outro comprador segue com o dele).
  INSERT INTO public.whatsapp_consentimento_revogacoes
    (finalidade, phone_key, evento_em, origem, registrado_por, motivo, cliente_origem)
  VALUES
    (v_alvo.finalidade, v_alvo.phone_key, now(), 'staff', v_uid, btrim(p_motivo), v_alvo.customer_user_id);
  RETURN v_calou;
END;
$function$;

CREATE OR REPLACE FUNCTION public.whatsapp_consentimento_registrar_parada(p_customer_user_id uuid, p_finalidade text, p_telefone text, p_motivo text)
 RETURNS boolean
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_uid uuid := auth.uid();
  v_chave text := private.whatsapp_consentimento_chave(p_telefone);
  v_calou boolean;
BEGIN
  IF v_uid IS NULL
     OR NOT (COALESCE(public.has_role(v_uid, 'employee'::public.app_role), false)
             OR COALESCE(public.has_role(v_uid, 'master'::public.app_role), false)) THEN
    RAISE EXCEPTION 'registrar pedido de parada exige staff' USING ERRCODE = '42501';
  END IF;
  IF p_finalidade IS NULL OR p_finalidade NOT IN ('status_pedido', 'ofertas') THEN
    RAISE EXCEPTION 'finalidade inválida' USING ERRCODE = '22023';
  END IF;
  IF p_customer_user_id IS NULL
     OR NOT EXISTS (SELECT 1 FROM public.profiles p WHERE p.user_id = p_customer_user_id) THEN
    RAISE EXCEPTION 'cliente não encontrado' USING ERRCODE = 'P0002';
  END IF;
  IF NOT COALESCE(private.whatsapp_consentimento_pode_operar(v_uid, p_customer_user_id), false) THEN
    RAISE EXCEPTION 'pedido de parada: cliente fora da sua carteira' USING ERRCODE = '42501';
  END IF;
  IF v_chave IS NULL THEN
    RAISE EXCEPTION 'telefone inválido (use DDD + número brasileiro)' USING ERRCODE = '22023';
  END IF;
  IF length(btrim(COALESCE(p_motivo, ''))) < 5 THEN
    RAISE EXCEPTION 'motivo obrigatório (mínimo 5 caracteres)' USING ERRCODE = '22023';
  END IF;
  -- As duas chaves da linha, em ordem crescente: a mesma ordem do gatilho da revogação e da escolha do cliente.
  PERFORM private.whatsapp_consentimento_travar(p_finalidade, v, NULL)
     FROM unnest(private.whatsapp_consentimento_variantes(v_chave)) AS v ORDER BY v;
  v_calou := EXISTS (SELECT 1 FROM public.whatsapp_consentimentos c
                      WHERE c.revogado_em IS NULL AND c.finalidade = p_finalidade
                        AND c.phone_key = ANY (private.whatsapp_consentimento_variantes(v_chave))
                        -- Só o que o staff enxerga (Codex r8 P1): o retorno não revela consentimento alheio.
                        AND private.whatsapp_consentimento_pode_operar(v_uid, c.customer_user_id));
  -- Fato do TELEFONE (como o revogar): não cala outro comprador do mesmo cliente.
  INSERT INTO public.whatsapp_consentimento_revogacoes
    (finalidade, phone_key, evento_em, origem, registrado_por, motivo, cliente_origem)
  VALUES
    (p_finalidade, v_chave, now(), 'staff', v_uid, btrim(p_motivo), p_customer_user_id);
  RETURN v_calou;
END;
$function$;

CREATE OR REPLACE FUNCTION public.get_whatsapp_conversa_linha(p_conversa uuid)
 RETURNS TABLE(conversa_id uuid, situacao text)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_uid uuid := auth.uid();
  v_chave text;
  v_cliente uuid;
  v_parou boolean;
BEGIN
  IF v_uid IS NULL
     OR NOT (COALESCE(public.has_role(v_uid, 'employee'::public.app_role), false)
             OR COALESCE(public.has_role(v_uid, 'master'::public.app_role), false)) THEN
    RAISE EXCEPTION 'ver as conversas do mesmo número exige staff' USING ERRCODE = '42501';
  END IF;
  SELECT c.phone_key, c.customer_user_id, COALESCE(c.opt_in_status = 'opt_out', false) INTO v_chave, v_cliente, v_parou
    FROM public.whatsapp_conversations c WHERE c.id = p_conversa;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'conversa não encontrada' USING ERRCODE = 'P0002';
  END IF;
  -- conversa sem cliente já tem o próprio aviso na tela; e em opt_out alinhar não destrava nada (nem é permitido)
  IF v_cliente IS NULL OR v_parou THEN
    RETURN;
  END IF;
  -- O MESMO predicado com que o motor barra (telefone_sem_dono_inequivoco): conversa irmã SEM cliente e a série 6
  -- também barram, embora a escolha não alinhe a série 6 sozinha.
  RETURN QUERY
  SELECT c.id,
         CASE
           WHEN c.opt_in_status = 'opt_out' THEN 'parou'
           -- quem pode escolher ESTE cliente na outra conversa (as duas exigências de carteira de vincular)
           WHEN private.whatsapp_consentimento_pode_operar(v_uid, v_cliente) IS TRUE
                AND (c.customer_user_id IS NULL
                     OR private.whatsapp_consentimento_pode_operar(v_uid, c.customer_user_id) IS TRUE) THEN 'corrigir'
           ELSE 'gestao'
         END
    FROM public.whatsapp_conversations c
   WHERE c.id <> p_conversa
     AND c.phone_key = ANY (public.whatsapp_phone_candidates(v_chave))
     AND c.customer_user_id IS DISTINCT FROM v_cliente
   ORDER BY c.phone_key;
END
$function$;
REVOKE ALL ON FUNCTION public.get_whatsapp_conversa_linha(uuid) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.get_whatsapp_conversa_linha(uuid) TO authenticated;

DO $pos$
DECLARE r record;
BEGIN
  FOR r IN SELECT * FROM (VALUES
      ('public.whatsapp_consentimento_revogar(uuid,text)', 'a9c9fc6b328a49dec30cbcc3eb76de6f'),
      ('public.whatsapp_consentimento_registrar_parada(uuid,text,text,text)', 'd0fec82e5862dba0075ae26a5457fca4'),
      ('public.get_whatsapp_conversa_linha(uuid)', 'caa5335dde1755cd85095c1f1008c153')) AS t(f, corpo) LOOP
    IF (SELECT md5(p.prosrc) || p.prosecdef::text FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure(r.f))
       IS DISTINCT FROM r.corpo || 'true' THEN
      RAISE EXCEPTION 'PÓS FALHOU: corpo/SECURITY de %', r.f;
    END IF;
    IF has_function_privilege('anon', to_regprocedure(r.f), 'EXECUTE')
       OR NOT has_function_privilege('authenticated', to_regprocedure(r.f), 'EXECUTE') THEN
      RAISE EXCEPTION 'PÓS FALHOU: ACL de %', r.f;
    END IF;
  END LOOP;
  IF has_function_privilege('service_role', 'public.get_whatsapp_conversa_linha(uuid)', 'EXECUTE') THEN
    RAISE EXCEPTION 'PÓS FALHOU: service_role executa get_whatsapp_conversa_linha';
  END IF;
END
$pos$;
