-- Dois ajustes no canal WhatsApp (achados do Fable na revisão do #4811). Nada aqui liga envio.
--
-- 1. Conversas do mesmo celular (com e sem o 9) com clientes diferentes: o motor barra as duas
--    (telefone_sem_dono_inequivoco) e ninguém ficava sabendo. get_whatsapp_conversa_linha diz à tela que a outra
--    existe e quem resolve, pelo MESMO predicado do motor. Não devolve nome nem documento de cliente.
-- 2. Parada registrada pela equipe travava a chave exata e, no gatilho, a outra variante: contra a escolha do cliente
--    (que trava as duas em ordem) ou contra outra parada, o Postgres podia matar uma das duas (40P01). Agora as duas
--    funções travam as variantes em ordem crescente desde o início; registrar também, na troca de telefone do status (as do
--    telefone novo e as do antigo).
-- 3. A parada que esperava a trava valia da hora em que COMEÇOU: um aceite gravado nessa espera sobrevivia a ela, com
--    a tela dizendo que parou. Agora vale da hora em que ganhou a vez (Codex, P1; o inbound já fazia assim).
-- Prova: db/test-whatsapp-linha-dividida.sh (PG17, C e pt_BR, com falsificação).

DO $pre$
DECLARE r record; v_md5 text;
BEGIN
  FOR r IN SELECT * FROM (VALUES
      ('public.whatsapp_consentimento_revogar(uuid,text)', 'eead931d06e62376c80d7a4f791dc0ff', '387fa34b36eae0b0917c04b564370afe'),
      ('public.whatsapp_consentimento_registrar_parada(uuid,text,text,text)', '99d6cce5962464cc9a0f946eb8ae438a', 'e19b8c9984782b3bd1b66047c481923b'),
      ('public.whatsapp_consentimento_registrar(uuid,text,text,text,timestamptz)', '4e198c01cd3f4a28772b1c4683ffa23e', '2e6ff1908dc15b7561c371d7fced1de9'),
      ('private.whatsapp_consentimento_revogacao_aplicar()', 'a43eb6ad5ac0ff883953cbf778f9bd96', '1b98cc29b9993017c881bf003db8b82c')) AS t(f, antes, depois) LOOP
    SELECT md5(p.prosrc) INTO v_md5 FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure(r.f);
    IF v_md5 IS NULL OR v_md5 NOT IN (r.antes, r.depois) THEN
      RAISE EXCEPTION 'PRE FALHOU: corpo alheio ou ausente em % (md5 %) — conciliar antes', r.f, v_md5;
    END IF;
  END LOOP;
  SELECT md5(p.prosrc) INTO v_md5 FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure('public.get_whatsapp_conversa_linha(uuid)');
  IF v_md5 IS NOT NULL AND v_md5 <> '4855591e151f3ba98c470d8efab57bf1' THEN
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
  -- clock_timestamp(), não now(): a parada pode ter esperado a trava, e um aceite gravado nessa espera é anterior a ela.
  INSERT INTO public.whatsapp_consentimento_revogacoes
    (finalidade, phone_key, evento_em, origem, registrado_por, motivo, cliente_origem)
  VALUES
    (v_alvo.finalidade, v_alvo.phone_key, clock_timestamp(), 'staff', v_uid, btrim(p_motivo), v_alvo.customer_user_id);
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
  -- clock_timestamp(), não now(): a parada pode ter esperado a trava, e um aceite gravado nessa espera é anterior a ela.
  INSERT INTO public.whatsapp_consentimento_revogacoes
    (finalidade, phone_key, evento_em, origem, registrado_por, motivo, cliente_origem)
  VALUES
    (p_finalidade, v_chave, clock_timestamp(), 'staff', v_uid, btrim(p_motivo), p_customer_user_id);
  RETURN v_calou;
END;
$function$;

CREATE OR REPLACE FUNCTION public.whatsapp_consentimento_registrar(p_customer_user_id uuid, p_finalidade text, p_telefone text, p_evidencia text, p_aceito_em timestamp with time zone)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_uid uuid := auth.uid();
  v_chave text := private.whatsapp_consentimento_chave(p_telefone);
  v_id uuid;
  v_atual public.whatsapp_consentimentos%ROWTYPE;
  v_travadas text[];
BEGIN
  -- Fail-closed: sem sessão ou sem papel de staff, nega.
  IF v_uid IS NULL
     OR NOT (COALESCE(public.has_role(v_uid, 'employee'::public.app_role), false)
             OR COALESCE(public.has_role(v_uid, 'master'::public.app_role), false)) THEN
    RAISE EXCEPTION 'registrar consentimento exige staff' USING ERRCODE = '42501';
  END IF;
  IF p_finalidade IS NULL OR p_finalidade NOT IN ('status_pedido', 'ofertas') THEN
    RAISE EXCEPTION 'finalidade inválida' USING ERRCODE = '22023';
  END IF;
  IF p_customer_user_id IS NULL
     OR NOT EXISTS (SELECT 1 FROM public.profiles p WHERE p.user_id = p_customer_user_id) THEN
    RAISE EXCEPTION 'cliente não encontrado' USING ERRCODE = 'P0002';
  END IF;
  IF NOT private.whatsapp_consentimento_pode_operar(v_uid, p_customer_user_id) THEN
    RAISE EXCEPTION 'cliente fora da sua carteira' USING ERRCODE = '42501';
  END IF;
  IF v_chave IS NULL THEN
    RAISE EXCEPTION 'telefone inválido (use DDD + número brasileiro)' USING ERRCODE = '22023';
  END IF;
  IF length(btrim(COALESCE(p_evidencia, ''))) < 10 THEN
    RAISE EXCEPTION 'evidência obrigatória (mínimo 10 caracteres)' USING ERRCODE = '22023';
  END IF;
  IF p_aceito_em IS NULL OR p_aceito_em > now() THEN
    RAISE EXCEPTION 'data do aceite obrigatória e não pode estar no futuro' USING ERRCODE = '22023';
  END IF;

  -- Protocolo de locks (o MESMO do inbound): 1º telefone, 2º cliente — ordem fixa, sem deadlock;
  -- tudo é relido DEPOIS dos locks. Chaves: 'wa_consentimento:tel:<finalidade>:<phone_key>' e
  -- 'wa_consentimento:cli:<finalidade>:<customer_user_id>', via hashtextextended(…, 0).
  -- status_pedido: trocar o destino grava a retirada do telefone antigo, e o gatilho trava as chaves dele. As do novo
  -- e as do antigo entram já aqui, em ordem crescente e antes do cliente. Em 'ofertas' não há troca de destino (e a
  -- escolha do cliente chama esta função já com a trava do cliente: pegar outro telefone ali inverteria a ordem).
  IF p_finalidade = 'status_pedido' THEN
    SELECT array_agg(DISTINCT u.k) INTO v_travadas FROM (
      SELECT unnest(private.whatsapp_consentimento_variantes(v_chave)) AS k
      UNION ALL
      SELECT unnest(private.whatsapp_consentimento_variantes(c.phone_key)) FROM public.whatsapp_consentimentos c
       WHERE c.customer_user_id = p_customer_user_id AND c.finalidade = 'status_pedido' AND c.revogado_em IS NULL) AS u;
    PERFORM private.whatsapp_consentimento_travar(p_finalidade, v, NULL)
       FROM unnest(v_travadas) AS v ORDER BY v;
  END IF;
  PERFORM private.whatsapp_consentimento_travar(p_finalidade, v_chave, p_customer_user_id);

  -- Mesmo (cliente, finalidade, telefone) já vigente: a MESMA evidência (aceite igual ou mais
  -- antigo) devolve o registro existente; um aceite POSTERIOR comprovado é renovação — vira linha
  -- nova (senão um PARAR atrasado, entre os dois aceites, derrubaria o último evento real).
  SELECT * INTO v_atual
    FROM public.whatsapp_consentimentos c
   WHERE c.customer_user_id = p_customer_user_id AND c.finalidade = p_finalidade
     AND c.phone_key = v_chave AND c.revogado_em IS NULL;
  IF FOUND THEN
    IF p_aceito_em <= v_atual.aceito_em THEN
      RETURN v_atual.id;
    END IF;
    UPDATE public.whatsapp_consentimentos c
       SET revogado_em = now(), revogado_por = v_uid, revogacao_origem = 'substituicao',
           revogacao_motivo = 'renovado por aceite posterior'
     WHERE c.id = v_atual.id;
  ELSE
    -- O telefone já autorizou esta finalidade em OUTRO registro.
    SELECT * INTO v_atual
      FROM public.whatsapp_consentimentos c
     WHERE c.phone_key = v_chave AND c.finalidade = p_finalidade AND c.revogado_em IS NULL;
    IF FOUND THEN
      IF v_atual.customer_user_id IS NULL AND v_atual.origem = 'inbound_palavra' THEN
        -- Vínculo verificado pelo staff: o aceite do WhatsApp sem cliente passa a ser deste cliente.
        UPDATE public.whatsapp_consentimentos c
           SET revogado_em = now(), revogado_por = v_uid, revogacao_origem = 'substituicao',
               revogacao_motivo = 'vinculado ao cliente pela equipe'
         WHERE c.id = v_atual.id;
      ELSE
        -- Codex r9 P1: não confirmar consentimento de cliente fora da carteira.
        IF NOT COALESCE(private.whatsapp_consentimento_pode_operar(v_uid, v_atual.customer_user_id), false) THEN
          RAISE EXCEPTION 'não foi possível registrar este telefone para esta finalidade — peça à gestão' USING ERRCODE = '42501';
        END IF;
        RAISE EXCEPTION 'este telefone já tem consentimento vigente para esta finalidade em outro registro — revogue-o antes'
          USING ERRCODE = '23505';
      END IF;
    END IF;
  END IF;

  -- status_pedido: 1 destino por cliente. Telefone novo substitui o anterior e deixa um FATO durável
  -- para o telefone retirado (reapresentar o aceite antigo dele não restaura o destino). Se o novo é
  -- a variante do 9 do MESMO número, é correção de cadastro: carimba sem fato.
  IF p_finalidade = 'status_pedido' THEN
    SELECT * INTO v_atual
      FROM public.whatsapp_consentimentos c
     WHERE c.customer_user_id = p_customer_user_id AND c.finalidade = 'status_pedido'
       AND c.revogado_em IS NULL;
    IF FOUND THEN
      -- outra pessoa trocou o destino antes de esta ganhar a vez: a chave dele não está travada na ordem certa
      IF (v_atual.phone_key = ANY (v_travadas)) IS NOT TRUE THEN
        RAISE EXCEPTION 'o telefone deste cliente mudou agora há pouco — confira a ficha e tente de novo' USING ERRCODE = '40001';
      END IF;
      -- Só um aceite POSTERIOR ao do destino vigente troca o destino (ficha antiga não reverte a troca).
      IF p_aceito_em <= v_atual.aceito_em THEN
        RAISE EXCEPTION 'aceite anterior ao do destino vigente — só um aceite posterior troca o telefone'
          USING ERRCODE = '23514';
      END IF;
      -- Fato durável do telefone retirado. Na correção para a variante do 9 do MESMO número o fato vale
      -- até um instante antes do novo aceite (as variantes se alcançam: com now() ele barraria o novo).
      INSERT INTO public.whatsapp_consentimento_revogacoes
        (finalidade, phone_key, evento_em, origem, registrado_por, motivo, cliente_origem)
      VALUES
        ('status_pedido', v_atual.phone_key,
         CASE WHEN v_chave = ANY (private.whatsapp_consentimento_variantes(v_atual.phone_key))
              THEN p_aceito_em - interval '1 microsecond' ELSE now() END,
         'substituicao', v_uid, 'substituído por novo telefone', p_customer_user_id);
    END IF;
  END IF;

  INSERT INTO public.whatsapp_consentimentos
    (customer_user_id, finalidade, telefone, evidencia, aceito_em, registrado_por, origem)
  VALUES
    (p_customer_user_id, p_finalidade, '+55' || v_chave, btrim(p_evidencia), p_aceito_em, v_uid, 'staff')
  RETURNING id INTO v_id;
  RETURN v_id;
END;
$function$;

CREATE OR REPLACE FUNCTION private.whatsapp_consentimento_revogacao_aplicar()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
BEGIN
  UPDATE public.whatsapp_consentimentos c
     -- a hora em que a revogação valeu: now() seria a de entrada na fila, anterior a um aceite gravado na espera
     SET revogado_em = clock_timestamp(),
         revogacao_origem = NEW.origem,
         revogado_por = NEW.registrado_por,
         -- Codex r10 P1 / r11 P1: o texto livre do motivo não atravessa o cadastro. O integral fica só
         -- na(s) linha(s) do cliente de ORIGEM do pedido (e no fato, …_revogacoes, só gestão); toda outra
         -- linha alcançada (variante do 9, sem cliente) recebe o neutro — seja quem for que revogou: a
         -- gestão opera tudo, então a regra não pode depender de permissão. Inbound (sem staff) mantém.
         -- A origem vem de cliente_origem (o fato de staff é do TELEFONE: customer_user_id fica NULL
         -- para não virar escopo de cliente), com customer_user_id de reserva.
         revogacao_motivo = CASE WHEN NEW.registrado_por IS NOT NULL AND c.customer_user_id IS DISTINCT FROM COALESCE(NEW.cliente_origem, NEW.customer_user_id)
           THEN 'revogado por pedido registrado em outro cadastro' ELSE NEW.motivo END,
         revogacao_wa_message_id = NEW.wa_message_id
   WHERE c.revogado_em IS NULL
     AND c.finalidade = NEW.finalidade
     AND c.aceito_em <= NEW.evento_em
     AND (c.phone_key = ANY (private.whatsapp_consentimento_variantes(NEW.phone_key))
          OR (NEW.customer_user_id IS NOT NULL AND c.customer_user_id = NEW.customer_user_id)
          OR c.customer_user_id = ANY (NEW.clientes_alcancados));
  RETURN NULL;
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
           -- Fora da série 7 a 9, com e sem o 9 podem ser DOIS telefones (celular e fixo). O motor barra por cautela,
           -- mas igualar os clientes juntaria pessoas diferentes: quem confere o cadastro é a gestão.
           WHEN (c.phone_key = ANY (private.whatsapp_linha_provada(v_chave))) IS NOT TRUE THEN 'outro_numero'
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
      ('public.whatsapp_consentimento_revogar(uuid,text)', '387fa34b36eae0b0917c04b564370afe'),
      ('public.whatsapp_consentimento_registrar_parada(uuid,text,text,text)', 'e19b8c9984782b3bd1b66047c481923b'),
      ('public.whatsapp_consentimento_registrar(uuid,text,text,text,timestamptz)', '2e6ff1908dc15b7561c371d7fced1de9'),
      ('public.get_whatsapp_conversa_linha(uuid)', '4855591e151f3ba98c470d8efab57bf1')) AS t(f, corpo) LOOP
    IF (SELECT md5(p.prosrc) || p.prosecdef::text FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure(r.f))
       IS DISTINCT FROM r.corpo || 'true' THEN
      RAISE EXCEPTION 'PÓS FALHOU: corpo/SECURITY de %', r.f;
    END IF;
    IF has_function_privilege('anon', to_regprocedure(r.f), 'EXECUTE')
       OR NOT has_function_privilege('authenticated', to_regprocedure(r.f), 'EXECUTE') THEN
      RAISE EXCEPTION 'PÓS FALHOU: ACL de %', r.f;
    END IF;
  END LOOP;
  IF (SELECT md5(p.prosrc) FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure('private.whatsapp_consentimento_revogacao_aplicar()')) IS DISTINCT FROM '1b98cc29b9993017c881bf003db8b82c' THEN
    RAISE EXCEPTION 'PÓS FALHOU: corpo do gatilho que aplica a revogação';
  END IF;
  IF has_function_privilege('service_role', 'public.get_whatsapp_conversa_linha(uuid)', 'EXECUTE') THEN
    RAISE EXCEPTION 'PÓS FALHOU: service_role executa get_whatsapp_conversa_linha';
  END IF;
END
$pos$;
