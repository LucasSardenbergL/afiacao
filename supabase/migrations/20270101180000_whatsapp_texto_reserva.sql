-- Canal WhatsApp — reserva do texto livre (whatsapp-send): uma intenção de envio, no máximo um POST (2027-01-01).
--
-- A edge postava sem reserva: aceite + queda de conexão + reenvio, ou duas chamadas juntas, geravam duas mensagens.
-- whatsapp_texto_envios guarda a intenção ANTES do POST. A chave vem da tela e só serve uma vez: todo status que não
-- é em_voo é final, inclusive recusado (tentar de novo depois de uma recusa é outra intenção, com outra chave).
-- Dúvida não vence com o tempo: enquanto houver em_voo, incerto ou enviado_sem_historico, o MESMO texto não sai de
-- novo na MESMA conversa, nem com outra chave (índice único parcial). em_voo abandonado nunca é reaberto: vira incerto,
-- gravado, e um desfecho atrasado não o desfaz.
-- A decisão inteira roda sob duas travas (a chave, depois conversa+texto); os índices únicos são a segunda barreira.
-- A chave que esbarra num texto em dúvida não se perde: vira 'vinculado' e responde para sempre pelo desfecho do envio que a
-- barrou. Sem isso, a resposta perdida da 2ª aba viraria um reenvio permitido assim que o 1º envio terminasse.
-- O texto não é guardado, só o sha256. Sem ON DELETE: apagar a conversa não pode apagar a memória do envio.
-- whatsapp_texto_veto: o veto do PARAR (whatsapp_envio_veto) amarrado ao telefone que vai no POST, no mesmo snapshot.
-- Não recria nenhuma função existente. Ordem: esta migration ANTES da edge (sem ela, a edge não envia nada).
-- Prova: db/test-whatsapp-texto-reserva.sh (PG17, C e pt_BR, com falsificação).

DO $pre$
DECLARE r record; v_md5 text;
BEGIN
  IF to_regprocedure('public.whatsapp_envio_veto(uuid,uuid)') IS NULL THEN
    RAISE EXCEPTION 'PRE FALHOU: public.whatsapp_envio_veto ausente (20261231220000)';
  END IF;
  FOR r IN SELECT * FROM (VALUES
    ('public.whatsapp_texto_reservar(uuid,uuid,text,uuid)', '2a12c552a155e3f8a92ea2872abbd0c2'),
    ('public.whatsapp_texto_finalizar(uuid,text,text,text)', '7e0ae245044de2ac7758149cdc99ed64'),
    ('public.whatsapp_texto_veto(uuid,text)', '583d7d0fcd9371a08142ad0c0fef3249')) AS t(f, m) LOOP
    SELECT md5(p.prosrc) INTO v_md5 FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure(r.f);
    IF v_md5 IS NOT NULL AND v_md5 <> r.m THEN
      RAISE EXCEPTION 'PRE FALHOU: corpo alheio em % (md5 %) — conciliar antes', r.f, v_md5;
    END IF;
  END LOOP;
END
$pre$;

CREATE TABLE IF NOT EXISTS public.whatsapp_texto_envios (
  id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  chave           uuid NOT NULL,
  conversation_id uuid NOT NULL REFERENCES public.whatsapp_conversations(id),
  texto_sha256    text NOT NULL,
  status          text NOT NULL DEFAULT 'em_voo',
  wa_message_id   text,
  erro            text,
  vinculado_a     uuid REFERENCES public.whatsapp_texto_envios(id),
  solicitado_por  uuid,
  criado_em       timestamptz NOT NULL DEFAULT clock_timestamp(),
  finalizado_em   timestamptz,
  CONSTRAINT whatsapp_texto_envios_chave_key UNIQUE (chave),
  CONSTRAINT whatsapp_texto_envios_status_chk
    CHECK (status IN ('em_voo', 'enviado', 'enviado_sem_historico', 'recusado', 'incerto', 'vinculado')),
  CONSTRAINT whatsapp_texto_envios_vinculo_chk CHECK ((status = 'vinculado') = (vinculado_a IS NOT NULL)),
  -- só o aceite com id prova o envio; e quem tem id não pode estar como recusado nem em dúvida
  CONSTRAINT whatsapp_texto_envios_prova_chk
    CHECK ((status IN ('enviado', 'enviado_sem_historico')) = (NULLIF(btrim(wa_message_id), '') IS NOT NULL))
);
CREATE UNIQUE INDEX IF NOT EXISTS whatsapp_texto_envios_duvida_uidx
  ON public.whatsapp_texto_envios (conversation_id, texto_sha256)
  WHERE status IN ('em_voo', 'incerto', 'enviado_sem_historico');
ALTER TABLE public.whatsapp_texto_envios ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.whatsapp_texto_envios FROM PUBLIC, anon, authenticated, service_role;
COMMENT ON TABLE public.whatsapp_texto_envios IS
  'Intenções de envio de texto livre (whatsapp-send). Só as RPCs whatsapp_texto_* leem e gravam.';

CREATE OR REPLACE FUNCTION public.whatsapp_texto_reservar(p_chave uuid, p_conversa uuid, p_texto text, p_usuario uuid DEFAULT NULL)
RETURNS TABLE (resultado text, envio_id uuid, status_existente text, wa_message_id text)
LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path = public, pg_temp
AS $fn$
DECLARE
  v_hash text;
  v_id   uuid;
  v_barra uuid;
  v_ja   public.whatsapp_texto_envios%ROWTYPE;
BEGIN
  IF p_chave IS NULL OR p_conversa IS NULL OR COALESCE(pg_catalog.btrim(p_texto), '') = '' THEN
    RAISE EXCEPTION 'whatsapp_texto_reservar: chave, conversa e texto são obrigatórios' USING ERRCODE = '22023';
  END IF;
  v_hash := pg_catalog.encode(pg_catalog.sha256(pg_catalog.convert_to(p_texto, 'UTF8')), 'hex');

  -- uma chamada por chave de cada vez: sem isto, a 2ª poderia ouvir "conversa inexistente" com a 1ª ainda gravando
  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('whatsapp_texto:chave:' || p_chave::text, 0));
  SELECT e.* INTO v_ja FROM public.whatsapp_texto_envios e WHERE e.chave = p_chave;

  IF v_ja.id IS NULL THEN
    IF NOT EXISTS (SELECT 1 FROM public.whatsapp_conversations c WHERE c.id = p_conversa) THEN
      RETURN QUERY SELECT 'conversa_inexistente'::text, NULL::uuid, NULL::text, NULL::text;
      RETURN;
    END IF;
    -- uma decisão por conversa+texto de cada vez: quem barra é lido e vinculado sem outra reserva no meio
    PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('whatsapp_texto:texto:' || p_conversa::text || ':' || v_hash, 0));
    SELECT b.id INTO v_barra FROM public.whatsapp_texto_envios b
     WHERE b.conversation_id = p_conversa AND b.texto_sha256 = v_hash
       AND b.status IN ('em_voo', 'incerto', 'enviado_sem_historico');
    IF v_barra IS NULL THEN
      INSERT INTO public.whatsapp_texto_envios AS e (chave, conversation_id, texto_sha256, solicitado_por)
      VALUES (p_chave, p_conversa, v_hash, p_usuario)
      RETURNING e.id INTO v_id;
      RETURN QUERY SELECT 'reservado'::text, v_id, NULL::text, NULL::text;
      RETURN;
    END IF;
    -- barrada: consome esta chave, presa exatamente ao envio que a barrou
    INSERT INTO public.whatsapp_texto_envios AS e (chave, conversation_id, texto_sha256, solicitado_por, status, vinculado_a)
    VALUES (p_chave, p_conversa, v_hash, p_usuario, 'vinculado', v_barra)
    RETURNING e.* INTO v_ja;
  END IF;

  IF v_ja.conversation_id <> p_conversa OR v_ja.texto_sha256 <> v_hash THEN
    RETURN QUERY SELECT 'conflito_payload'::text, NULL::uuid, NULL::text, NULL::text;
    RETURN;
  END IF;

  v_id := COALESCE(v_ja.vinculado_a, v_ja.id);
  -- em_voo velho é edge que morreu no meio. Grava a dúvida ANTES de responder: a tela deixa dispensar o incerto, e um
  -- desfecho atrasado que o trocasse por 'enviado' liberaria o mesmo texto. Se o desfecho chegar primeiro, ele vale.
  UPDATE public.whatsapp_texto_envios e
     SET status = 'incerto', erro = 'abandonado', finalizado_em = pg_catalog.clock_timestamp()
   WHERE e.id = v_id AND e.status = 'em_voo' AND e.criado_em < pg_catalog.clock_timestamp() - interval '2 minutes';
  RETURN QUERY SELECT 'duplicado'::text, e.id, e.status, e.wa_message_id FROM public.whatsapp_texto_envios e WHERE e.id = v_id;
END
$fn$;

CREATE OR REPLACE FUNCTION public.whatsapp_texto_finalizar(p_envio uuid, p_status text, p_wa_id text DEFAULT NULL, p_erro text DEFAULT NULL)
RETURNS boolean
LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path = public, pg_temp
AS $fn$
BEGIN
  IF p_status IS NULL OR p_status NOT IN ('enviado', 'enviado_sem_historico', 'recusado', 'incerto') THEN
    RAISE EXCEPTION 'whatsapp_texto_finalizar: status inválido' USING ERRCODE = '22023';
  END IF;
  -- só sai de em_voo: desfecho gravado é final
  UPDATE public.whatsapp_texto_envios e
     SET status = p_status, wa_message_id = p_wa_id, erro = pg_catalog.left(p_erro, 200),
         finalizado_em = pg_catalog.clock_timestamp()
   WHERE e.id = p_envio AND e.status = 'em_voo';
  RETURN FOUND;
END
$fn$;

CREATE OR REPLACE FUNCTION public.whatsapp_texto_veto(p_envio uuid, p_chave_telefone text)
RETURNS text
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, pg_temp
AS $fn$
DECLARE
  v_conversa uuid;
  v_status   text;
  v_chave    text;
BEGIN
  SELECT e.conversation_id, e.status, c.phone_key INTO v_conversa, v_status, v_chave
    FROM public.whatsapp_texto_envios e
    JOIN public.whatsapp_conversations c ON c.id = e.conversation_id
   WHERE e.id = p_envio;
  IF NOT FOUND THEN RETURN 'envio_inexistente'; END IF;
  IF v_status <> 'em_voo' THEN RETURN 'envio_encerrado'; END IF;
  -- o PARAR conferido tem de ser o do telefone do POST, não o de um telefone trocado depois da leitura da edge
  IF v_chave IS DISTINCT FROM p_chave_telefone THEN RETURN 'telefone_mudou'; END IF;
  RETURN public.whatsapp_envio_veto(v_conversa);
END
$fn$;

REVOKE ALL ON FUNCTION public.whatsapp_texto_reservar(uuid,uuid,text,uuid) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.whatsapp_texto_finalizar(uuid,text,text,text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.whatsapp_texto_veto(uuid,text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_texto_reservar(uuid,uuid,text,uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.whatsapp_texto_finalizar(uuid,text,text,text) TO service_role;
GRANT EXECUTE ON FUNCTION public.whatsapp_texto_veto(uuid,text) TO service_role;

DO $pos$
DECLARE r record; v oid; t regclass := to_regclass('public.whatsapp_texto_envios'); p text;
BEGIN
  FOR r IN SELECT * FROM (VALUES
    ('public.whatsapp_texto_reservar(uuid,uuid,text,uuid)', '2a12c552a155e3f8a92ea2872abbd0c2|true|v'),
    ('public.whatsapp_texto_finalizar(uuid,text,text,text)', '7e0ae245044de2ac7758149cdc99ed64|true|v'),
    ('public.whatsapp_texto_veto(uuid,text)', '583d7d0fcd9371a08142ad0c0fef3249|true|s')) AS x(f, m) LOOP
    v := to_regprocedure(r.f);
    IF (SELECT md5(q.prosrc) || '|' || q.prosecdef::text || '|' || q.provolatile::text FROM pg_catalog.pg_proc q WHERE q.oid = v)
       IS DISTINCT FROM r.m THEN
      RAISE EXCEPTION 'PÓS FALHOU: corpo/SECURITY/volatilidade de %', r.f;
    END IF;
    IF has_function_privilege('anon', v, 'EXECUTE') OR has_function_privilege('authenticated', v, 'EXECUTE')
       OR NOT has_function_privilege('service_role', v, 'EXECUTE') THEN
      RAISE EXCEPTION 'PÓS FALHOU: ACL de %', r.f;
    END IF;
  END LOOP;
  IF t IS NULL OR NOT (SELECT c.relrowsecurity FROM pg_catalog.pg_class c WHERE c.oid = t) THEN
    RAISE EXCEPTION 'PÓS FALHOU: tabela ausente ou sem RLS';
  END IF;
  FOREACH p IN ARRAY ARRAY['anon', 'authenticated', 'service_role'] LOOP
    IF has_table_privilege(p, t, 'SELECT,INSERT,UPDATE,DELETE') THEN
      RAISE EXCEPTION 'PÓS FALHOU: % alcança a tabela direto', p;
    END IF;
  END LOOP;
  IF (SELECT count(*) FROM pg_catalog.pg_index i WHERE i.indrelid = t AND i.indisunique AND i.indisvalid
        AND i.indexrelid IN (to_regclass('public.whatsapp_texto_envios_chave_key'),
                             to_regclass('public.whatsapp_texto_envios_duvida_uidx'))) <> 2 THEN
    RAISE EXCEPTION 'PÓS FALHOU: índices únicos da reserva';
  END IF;
  -- os corpos resolvem em runtime: executa um ramo de cada leitura
  IF public.whatsapp_texto_veto('00000000-0000-0000-0000-000000000000', 'x') IS DISTINCT FROM 'envio_inexistente'
     OR (SELECT x.resultado FROM public.whatsapp_texto_reservar('00000000-0000-0000-0000-000000000000',
           '00000000-0000-0000-0000-000000000000', 'x') x) IS DISTINCT FROM 'conversa_inexistente'
     OR public.whatsapp_texto_finalizar('00000000-0000-0000-0000-000000000000', 'incerto') THEN
    RAISE EXCEPTION 'PÓS FALHOU: as RPCs não responderam';
  END IF;
END
$pos$;
