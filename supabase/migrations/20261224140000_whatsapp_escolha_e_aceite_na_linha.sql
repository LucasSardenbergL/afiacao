-- Canal WhatsApp — a escolha do cliente e o aceite OFERTAS valem para a LINHA: o mesmo celular com ou sem o 9.
-- (achados P2-2/P2-3 da revisão do Fable no #4801; regra do 9 aprovada pelo founder em 2026-12-24)
--
-- A Meta pode entregar o celular brasileiro sem o 9 mesmo com o 9 no cadastro (e o contrário). A escolha e o aceite eram
-- conferidos pela chave EXATA: guardados num formato, não valiam no outro, e o motor nunca enviava.
--
-- 1. private.whatsapp_linha_provada: as chaves que são COM CERTEZA a mesma linha (8 dígitos começando em 7, 8 ou 9). Na
--    série 6 o curto pode ser o fixo de outra pessoa: só a chave exata (decisão que não se reabre).
-- 2. Aceite 'ofertas' vigente em qualquer chave da linha provada. 'status_pedido' segue exato (1 destino por cliente).
--    Revogar já alcançava todas as variantes, e continua.
-- 3. A escolha da equipe vale na linha; a conversa nova da linha nasce com o cliente escolhido (inbound e
--    send-template usam a mesma RPC; nenhuma edge muda), e a conversa irmã acompanha a escolha e a correção.
-- 4. OFERTAS que chega depois da escolha é do cliente escolhido; o que chegou antes, sem dono, passa a ser dele esteja
--    na chave que estiver.
-- Prova: db/test-whatsapp-escolha-na-linha.sh (PG17, C e pt_BR, com falsificação).

DO $pre$
DECLARE r record; v_md5 text;
BEGIN
  FOR r IN SELECT * FROM (VALUES
      ('public.whatsapp_vinculo_confirmado(text,uuid,uuid[])', '569ca2133ddf6061734550a957765b1f', '4502a9dde9ec003379eb1a7a47a78844'),
      ('public.whatsapp_consentimento_vigente(text,text,uuid)', 'b4c17a3827ca845eb9ca8c7542f37107', 'e4decf310f433318d24cca1b775a71a2'),
      ('public.whatsapp_cliente_do_telefone(text)', '12970a46a4c33b29d4f18bf48107c8a0', 'a04f269291bdba54f18e9980d9db1b43'),
      ('public.whatsapp_conversa_vincular(uuid,uuid,uuid,uuid[])', 'ef8b1281f31797604bc1de6cf5cbca1d', '31b1a70dbda790968aa8625fbebf23d3'),
      ('public.whatsapp_inbound_registrar(text,text,text,text,text,timestamptz,text,boolean)', '8eb69a01b17fabf4550aaaea25ab18c6', 'dc9420e3a78b72a2281f0b46359c26ec')) AS t(f, antes, depois) LOOP
    SELECT md5(p.prosrc) INTO v_md5 FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure(r.f);
    IF v_md5 IS NULL OR v_md5 NOT IN (r.antes, r.depois) THEN
      RAISE EXCEPTION 'PRE FALHOU: corpo alheio ou ausente em % (md5 %) — conciliar antes', r.f, v_md5;
    END IF;
  END LOOP;
END
$pre$;

CREATE OR REPLACE FUNCTION private.whatsapp_linha_provada(p_chave text)
RETURNS text[]
LANGUAGE sql IMMUTABLE SET search_path = ''
AS $fn$
  SELECT CASE WHEN p_chave IS NULL THEN ARRAY[]::text[]
              WHEN p_chave ~ '^[0-9]{10,11}$' AND left(right(p_chave, 8), 1) IN ('7', '8', '9')
              THEN private.whatsapp_consentimento_variantes(p_chave)
              ELSE ARRAY[p_chave] END
$fn$;
REVOKE ALL ON FUNCTION private.whatsapp_linha_provada(text) FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION public.whatsapp_vinculo_confirmado(p_chave text, p_cliente uuid, p_largos uuid[])
RETURNS boolean
LANGUAGE sql STABLE SET search_path = public, pg_temp
AS $fn$
  SELECT EXISTS (
    SELECT 1 FROM public.whatsapp_conversations c
     CROSS JOIN LATERAL (SELECT v.para, v.candidatos FROM public.whatsapp_conversa_vinculos v
                          WHERE v.conversation_id = c.id ORDER BY v.id DESC LIMIT 1) AS u
     WHERE c.phone_key = ANY (private.whatsapp_linha_provada(p_chave)) AND c.customer_user_id = p_cliente
       AND u.para = p_cliente AND p_largos <@ u.candidatos)
$fn$;

CREATE OR REPLACE FUNCTION public.whatsapp_consentimento_vigente(p_telefone text, p_finalidade text, p_customer_user_id uuid DEFAULT NULL::uuid)
RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = ''
AS $fn$
  SELECT EXISTS (
    SELECT 1 FROM public.whatsapp_consentimentos c
     -- 'ofertas' vale para a LINHA (founder 2026-12-24): a Meta entrega o mesmo celular com ou sem o 9
     WHERE c.phone_key = ANY (CASE WHEN p_finalidade = 'ofertas'
                                   THEN private.whatsapp_linha_provada(private.whatsapp_consentimento_chave_e164(p_telefone))
                                   ELSE ARRAY[private.whatsapp_consentimento_chave_e164(p_telefone)] END)
       AND c.finalidade = p_finalidade
       AND c.revogado_em IS NULL
       AND c.aceito_em <= now()
       AND (p_customer_user_id IS NULL OR c.customer_user_id = p_customer_user_id)
       AND NOT private.whatsapp_consentimento_revogado(
             c.finalidade, c.phone_key, COALESCE(p_customer_user_id, c.customer_user_id), c.aceito_em)
  );
$fn$;

CREATE OR REPLACE FUNCTION public.whatsapp_cliente_do_telefone(p_chave text)
RETURNS uuid
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp
AS $fn$
  WITH v AS (
    SELECT private.whatsapp_consentimento_variantes(p_chave) AS var
     WHERE p_chave ~ '^[0-9]{10,11}$'
       AND private.whatsapp_consentimento_chave(p_chave) = p_chave
  ), titular AS (
    SELECT DISTINCT pr.user_id AS u
      FROM v CROSS JOIN public.profiles pr
     WHERE pr.phone IS NOT NULL
       -- a chave exata sempre prova; a variante do 9 só prova quando os 8 dígitos começam em 7-9. Em 6 o número
       -- curto pode ser um FIXO de outra pessoa: (37) 6123-4567 não prova o celular (37) 96123-4567, nem o inverso
       AND private.whatsapp_consentimento_chave(pr.phone) = ANY (v.var)
       AND (private.whatsapp_consentimento_chave(pr.phone) = p_chave OR left(right(p_chave, 8), 1) <> '6')
  ), largo AS (
    SELECT k.u
      FROM v CROSS JOIN LATERAL unnest(public.whatsapp_vinculos_largos(p_chave)
                                       || private.whatsapp_consentimento_clientes_do_telefone(p_chave)) AS k(u)
     WHERE k.u IS NOT NULL
  )
  SELECT CASE
           WHEN (SELECT count(*) FROM titular) = 1
                AND NOT EXISTS (SELECT 1 FROM largo l WHERE l.u <> (SELECT t.u FROM titular t))
           THEN (SELECT t.u FROM titular t)
           -- sem titular único: o cliente que a equipe ESCOLHEU para a linha, enquanto a escolha valer
           ELSE (SELECT CASE WHEN count(DISTINCT c.customer_user_id) = 1
                              AND bool_or(public.whatsapp_vinculo_confirmado(p_chave, c.customer_user_id,
                                                                             public.whatsapp_vinculos_largos(p_chave)))
                             THEN (array_agg(c.customer_user_id))[1] END
                   FROM public.whatsapp_conversations c
                  WHERE c.phone_key = ANY (private.whatsapp_linha_provada(p_chave)) AND c.customer_user_id IS NOT NULL)
         END;
$fn$;

CREATE OR REPLACE FUNCTION public.whatsapp_conversa_vincular(p_conversa uuid, p_cliente uuid, p_cliente_esperado uuid,
  p_candidatos_vistos uuid[])
RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp
AS $fn$
DECLARE
  v_uid uuid := auth.uid();
  v_conv public.whatsapp_conversations%ROWTYPE;
  v_chave text;
  v_br boolean;
  v_cands uuid[];
  v_operador uuid;
  v_irma record;
  v_k text;
  v_aceite public.whatsapp_consentimentos%ROWTYPE;
  v_aceite_novo uuid;
BEGIN
  IF v_uid IS NULL
     OR NOT (COALESCE(public.has_role(v_uid, 'employee'::public.app_role), false)
             OR COALESCE(public.has_role(v_uid, 'master'::public.app_role), false)) THEN
    RAISE EXCEPTION 'escolher o cliente da conversa exige staff' USING ERRCODE = '42501';
  END IF;
  IF p_conversa IS NULL OR p_cliente IS NULL THEN
    RAISE EXCEPTION 'conversa e cliente obrigatórios' USING ERRCODE = '22023';
  END IF;
  -- phone_key é imutável (guarda_opt_in): lê a chave, trava a LINHA e só então relê a conversa
  SELECT c.phone_key INTO v_chave FROM public.whatsapp_conversations c WHERE c.id = p_conversa;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'conversa não encontrada' USING ERRCODE = 'P0002';
  END IF;
  v_br := v_chave ~ '^[0-9]{10,11}$';
  -- As MESMAS travas e a MESMA ordem do inbound e do consentimento: linha → telefone → cliente. Um PARAR em voo
  -- termina antes (e aí a conversa relida está em opt_out) ou espera esta escolha.
  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('whatsapp_inbound:' || (
    SELECT min(k) FROM unnest(CASE WHEN v_br THEN private.whatsapp_consentimento_variantes(v_chave)
                                   ELSE ARRAY[v_chave] END) AS k), 0));
  -- telefone (as chaves da linha, em ordem) antes do cliente: o aceite pode estar na outra chave
  FOR v_k IN SELECT u.k FROM unnest(private.whatsapp_linha_provada(v_chave)) AS u(k) ORDER BY u.k LOOP
    PERFORM private.whatsapp_consentimento_travar('ofertas', v_k, NULL);
  END LOOP;
  PERFORM private.whatsapp_consentimento_travar('ofertas', NULL, p_cliente);
  SELECT c.* INTO v_conv FROM public.whatsapp_conversations c WHERE c.id = p_conversa FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'conversa não encontrada' USING ERRCODE = 'P0002';
  END IF;
  IF v_conv.customer_user_id IS DISTINCT FROM p_cliente_esperado THEN
    RAISE EXCEPTION 'o cliente da conversa mudou enquanto a tela estava aberta' USING ERRCODE = 'WV001';
  END IF;
  -- a conversa em opt_out SUSTENTA o veto opt_out_cliente: trocar o cliente dela liberaria o de antes
  IF v_conv.opt_in_status = 'opt_out' THEN
    RAISE EXCEPTION 'conversa em opt_out não troca de cliente' USING ERRCODE = 'WV002';
  END IF;
  -- carteira: do escolhido E do atual (tirar a conversa de um cliente alheio é decisão da gestão)
  IF private.whatsapp_consentimento_pode_operar(v_uid, p_cliente) IS NOT TRUE THEN
    RAISE EXCEPTION 'cliente fora da sua carteira' USING ERRCODE = '42501';
  END IF;
  IF v_conv.customer_user_id IS NOT NULL
     AND private.whatsapp_consentimento_pode_operar(v_uid, v_conv.customer_user_id) IS NOT TRUE THEN
    RAISE EXCEPTION 'a conversa é de um cliente de outra carteira' USING ERRCODE = 'WV005';
  END IF;
  v_cands := public.whatsapp_vinculos_largos(v_chave);
  IF (p_cliente = ANY (v_cands)) IS NOT TRUE THEN
    RAISE EXCEPTION 'este número não está no cadastro do cliente escolhido' USING ERRCODE = 'WV003';
  END IF;
  -- cadastro que entrou no número com a tela aberta: a pessoa não o viu, e a trilha não pode dizer que viu
  IF (v_cands <@ p_candidatos_vistos) IS NOT TRUE THEN
    RAISE EXCEPTION 'entrou cadastro novo neste número enquanto a tela estava aberta' USING ERRCODE = 'WV004';
  END IF;

  -- a escolha é da LINHA: a outra conversa do mesmo celular (com ou sem o 9) que estava sem cliente ou com o cliente de
  -- antes acompanha, com a própria trilha. Em opt_out ela fica: sustenta o veto de quem pediu PARAR.
  SELECT ca.owner_user_id INTO v_operador FROM public.carteira_assignments ca
   WHERE ca.customer_user_id = p_cliente LIMIT 1;
  FOR v_irma IN
    SELECT c.id, c.customer_user_id FROM public.whatsapp_conversations c
     WHERE c.id <> p_conversa AND c.phone_key = ANY (private.whatsapp_linha_provada(v_chave))
       AND c.opt_in_status IS DISTINCT FROM 'opt_out'
       AND (c.customer_user_id IS NULL OR c.customer_user_id = v_conv.customer_user_id)
       AND c.customer_user_id IS DISTINCT FROM p_cliente
     ORDER BY c.phone_key FOR UPDATE LOOP
    UPDATE public.whatsapp_conversations AS c
       SET customer_user_id = p_cliente, assigned_operator_id = COALESCE(v_operador, c.assigned_operator_id)
     WHERE c.id = v_irma.id;
    INSERT INTO public.whatsapp_conversa_vinculos (conversation_id, de, para, candidatos, escolhido_por)
    VALUES (v_irma.id, v_irma.customer_user_id, p_cliente, v_cands, v_uid);
  END LOOP;
  IF v_conv.customer_user_id IS DISTINCT FROM p_cliente THEN
    UPDATE public.whatsapp_conversations AS c
       SET customer_user_id = p_cliente, assigned_operator_id = COALESCE(v_operador, c.assigned_operator_id)
     WHERE c.id = p_conversa;
  END IF;

  -- O "OFERTAS" que chegou quando a conversa não tinha cliente passa a ser do escolhido, com a data do aceite real
  -- (a regra que whatsapp_consentimento_registrar já tem). Aceite que já é de OUTRO cliente não é herdado; e um PARAR
  -- que alcance o escolhido, posterior ao aceite, continua valendo.
  IF v_br THEN
    FOR v_aceite IN
      SELECT k.* FROM public.whatsapp_consentimentos k
       WHERE k.phone_key = ANY (private.whatsapp_linha_provada(v_chave)) AND k.finalidade = 'ofertas'
         AND k.revogado_em IS NULL AND k.customer_user_id IS NULL AND k.origem = 'inbound_palavra'
       ORDER BY k.phone_key LOOP
      IF NOT private.whatsapp_consentimento_revogado('ofertas', v_aceite.phone_key, p_cliente, v_aceite.aceito_em) THEN
        v_aceite_novo := public.whatsapp_consentimento_registrar(p_cliente, 'ofertas', '+55' || v_aceite.phone_key,
          'Aceite recebido no WhatsApp (mensagem ' || COALESCE(v_aceite.wa_message_id, 'sem id')
            || '), ligado ao cliente pela equipe', v_aceite.aceito_em);
      END IF;
    END LOOP;
  END IF;

  INSERT INTO public.whatsapp_conversa_vinculos (conversation_id, de, para, candidatos, escolhido_por, consentimento_id)
  VALUES (p_conversa, v_conv.customer_user_id, p_cliente, v_cands, v_uid, v_aceite_novo);
  RETURN CASE WHEN v_aceite_novo IS NOT NULL THEN 'vinculado_com_aceite' ELSE 'vinculado' END;
END
$fn$;

CREATE OR REPLACE FUNCTION public.whatsapp_inbound_registrar(p_wa_message_id text, p_from text, p_tipo text, p_body text,
  p_media_id text, p_wa_timestamp timestamptz, p_contact_name text, p_admitir boolean)
RETURNS TABLE(resultado text, conversation_id uuid, opt_in_status text, marketing boolean)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp
AS $fn$
#variable_conflict use_column
DECLARE
  c_delta    CONSTANT interval := interval '5 seconds';  -- H1: adiantamento máximo do carimbo do provedor
  v_digitos  text := regexp_replace(COALESCE(p_from, ''), '\D', '', 'g');
  v_chave    text;
  v_br       boolean;
  v_conv     public.whatsapp_conversations%ROWTYPE;
  v_cliente  uuid;
  v_operador uuid;
  v_palavra  text;
  v_parar    boolean;
  v_aceite   boolean := false;
  v_status   text;
  v_donos    uuid[];
  v_dono     uuid;
  v_evento   timestamptz;
  v_aceito   timestamptz;
  v_dup      boolean := false;
  v_conflito boolean := false;
  v_agora    timestamptz;
  v_rec      timestamptz := now();  -- 1ª recepção (= whatsapp_messages.created_at desta mensagem)
  v_variantes text[];
  v_convs    uuid[];
  v_cli_parar uuid;
  v_alcance  uuid[];
  v_largos   uuid[];
  v_fato     public.whatsapp_consentimento_revogacoes%ROWTYPE;
  v_voltou   boolean := false;
  v_tent     integer;
  v_cand     uuid;
  v_corte    timestamptz;  -- S: o corte de parada da LINHA
  v_reaberta timestamptz;  -- R: a última reabertura APLICADA na linha
  v_ts_ok    boolean;
  v_congelado uuid[];   -- D4: o alcance CONGELADO no bruto desta ocorrência (vínculos largos no instante da chegada)
BEGIN
  IF p_wa_message_id IS NULL OR btrim(p_wa_message_id) = '' OR length(p_wa_message_id) > 200
     OR p_admitir IS NULL
     OR p_tipo IS NULL OR p_tipo NOT IN ('text', 'audio', 'image', 'system')
     -- Codex r7 P1-7: o remetente INTEIRO em formato internacional (só dígitos, '+' opcional) — nada é
     -- descartado antes de validar (um ramal colado viraria OUTRA chave válida)
     OR COALESCE(p_from, '') !~ '^[+]?[1-9][0-9]{7,14}$' THEN
    RAISE EXCEPTION 'whatsapp_inbound_registrar: parâmetro inválido' USING ERRCODE = '22023';
  END IF;
  v_chave := public.whatsapp_chave_telefone('+' || v_digitos);
  IF v_chave IS NULL THEN
    RAISE EXCEPTION 'whatsapp_inbound_registrar: telefone ilegível' USING ERRCODE = '22023';
  END IF;
  v_br := v_chave ~ '^[0-9]{10,11}$';

  -- Codex r7 P0-2: serializa pela LINHA — o par simétrico de variantes (com e sem o 9) — ANTES de qualquer
  -- leitura: a Meta pode entregar PARAR por uma variante e OFERTAS/VOLTAR pela outra.
  v_variantes := CASE WHEN v_br THEN private.whatsapp_consentimento_variantes(v_chave) ELSE ARRAY[v_chave] END;
  PERFORM pg_advisory_xact_lock(hashtextextended(
    'whatsapp_inbound:' || (SELECT min(k) FROM unnest(v_variantes) AS k), 0));
  v_agora := clock_timestamp();  -- a DECISÃO: depois da trava da linha (R e o corte dependem disto)

  v_parar := public.wa_is_stop_keyword(p_body);

  -- Codex D4-r2 #7: a ocorrência PRIMÁRIA deste id é de OUTRA linha ⇒ esta chamada é a da ocorrência 'conflito:' (aberta,
  -- só resolução manual). Não toca a linha original (nem a conversa achada pelo id, nem os fatos únicos do id): só a
  -- PRÓPRIA linha vai a opt_out, com a conversa canônica garantida. Antes de qualquer outra leitura da duplicata.
  IF v_parar AND EXISTS (SELECT 1 FROM public.whatsapp_inbound_paradas p
                          WHERE p.ocorrencia = p_wa_message_id
                            AND public.whatsapp_inbound_mesma_linha(p.chave, v_chave) IS NOT TRUE) THEN
    -- Codex D4-r3 #6: IS NOT TRUE (a primária de chave NULL, P14, também é OUTRA linha). #5: a canônica nasce/fica em
    -- opt_out pelo próprio UPSERT (trava a linha; a exclusão concorrente não a leva entre o INSERT e o UPDATE)
    INSERT INTO public.whatsapp_conversations AS c (phone_key, phone_e164, contact_name, status, opt_in_status)
    VALUES (v_chave, '+' || v_digitos, p_contact_name, 'aberta', 'opt_out')
    ON CONFLICT (phone_key) DO UPDATE SET opt_in_status = 'opt_out'
    RETURNING c.* INTO v_conv;
    UPDATE public.whatsapp_conversations AS c SET opt_in_status = 'opt_out'
     WHERE c.phone_key = ANY (v_variantes) AND c.id <> v_conv.id;
    RETURN QUERY SELECT 'duplicata'::text, v_conv.id, v_conv.opt_in_status, false;
    RETURN;
  END IF;

  -- dedupe: mensagem já registrada não re-transiciona. EXCEÇÃO (Codex r6 P0-6 / r9 P1-2): um PARAR reentregue
  -- completa os fatos que faltarem (decisão pelo PAYLOAD de agora; fatos idempotentes) — já completo ⇒ duplicata
  -- sem tocar a conversa.
  SELECT c.* INTO v_conv
    FROM public.whatsapp_messages m JOIN public.whatsapp_conversations c ON c.id = m.conversation_id
   WHERE m.wa_message_id = p_wa_message_id;
  IF FOUND THEN
    -- Codex D4 #2: coberta só pelos fatos DESTA linha (o mesmo id em outra linha é outra parada). Codex D4 #4: o
    -- estrangeiro só é "já processado" pela ocorrência JÁ RESOLVIDA na chave canônica de agora — o corpo legado (ou
    -- expurgado) não prova que a conversa canônica foi a opt_out; aberta ⇒ reaplica abaixo (v_dup) e só então resolve.
    IF NOT v_parar
       OR (v_br AND (SELECT count(DISTINCT r.finalidade) FROM public.whatsapp_consentimento_revogacoes r
                      WHERE r.wa_message_id = p_wa_message_id AND r.origem = 'inbound_parar'
                        AND r.phone_key = ANY (v_variantes)) = 2)
       OR (NOT v_br AND EXISTS (SELECT 1 FROM public.whatsapp_inbound_paradas p
                                 WHERE p.ocorrencia = p_wa_message_id AND p.chave = v_chave
                                   AND p.resolvida_em IS NOT NULL)) THEN
      IF v_br AND v_parar THEN  -- D4 §9.3: a parada DESTA ocorrência já está coberta — a aberta (se houver) se resolve
        UPDATE public.whatsapp_inbound_paradas AS p SET resolvida_em = clock_timestamp()
         WHERE p.ocorrencia = p_wa_message_id AND p.chave = ANY (v_variantes) AND p.resolvida_em IS NULL
           AND p.ocorrencia !~ '^conflito:';
      END IF;
      RETURN QUERY SELECT 'duplicata'::text, v_conv.id, v_conv.opt_in_status,
        v_br AND public.whatsapp_consentimento_vigente('+55' || v_chave, 'ofertas', NULL);
      RETURN;
    END IF;
    v_dup := true;
    SELECT c.* INTO v_conv FROM public.whatsapp_conversations c WHERE c.id = v_conv.id FOR UPDATE;
  END IF;

  IF v_dup THEN
    NULL;  -- conversa e mensagem já existem; só o PARAR (sempre vale) é reaplicado abaixo
  ELSE
  SELECT c.* INTO v_conv FROM public.whatsapp_conversations c WHERE c.phone_key = v_chave FOR UPDATE;
  IF NOT FOUND THEN
    IF v_br THEN
      -- vínculo só com titular ÚNICO e provado pela chave estrita (whatsapp_cliente_do_telefone)
      v_cliente := public.whatsapp_cliente_do_telefone(v_chave);
      IF v_cliente IS NOT NULL THEN
        SELECT ca.owner_user_id INTO v_operador FROM public.carteira_assignments ca
         WHERE ca.customer_user_id = v_cliente LIMIT 1;
      END IF;
    END IF;
    INSERT INTO public.whatsapp_conversations
      (phone_key, phone_e164, contact_name, customer_user_id, assigned_operator_id, status)
    VALUES (v_chave, '+' || v_digitos, p_contact_name, v_cliente, v_operador, 'aberta')
    ON CONFLICT (phone_key) DO NOTHING;
    SELECT c.* INTO v_conv FROM public.whatsapp_conversations c WHERE c.phone_key = v_chave FOR UPDATE;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'whatsapp_inbound_registrar: conversa sumiu no meio da chamada' USING ERRCODE = '40001';
    END IF;
  END IF;

  -- st: o bloqueio é da LINHA (Codex r8 P1-3) — opt_out se QUALQUER conversa da linha está; senão o da própria
  -- (conversa nova nasce 'unknown' e herda só o veto).
  v_status  := CASE WHEN EXISTS (SELECT 1 FROM public.whatsapp_conversations c
                                  WHERE c.phone_key = ANY (v_variantes) AND c.opt_in_status = 'opt_out')
                    THEN 'opt_out' ELSE v_conv.opt_in_status END;
  v_convs := ARRAY(SELECT c.id FROM public.whatsapp_conversations c
                    WHERE c.phone_key = ANY (v_variantes) ORDER BY c.id);
  v_palavra := upper(translate(regexp_replace(COALESCE(p_body, ''), '^\s+|\s+$', '', 'g'),
                 'àáâãäåèéêëìíîïòóôõöùúûüçñÀÁÂÃÄÅÈÉÊËÌÍÎÏÒÓÔÕÖÙÚÛÜÇÑ',
                 'aaaaaaeeeeiiiiooooouuuucnAAAAAAEEEEIIIIOOOOOUUUUCN'));
  -- Codex D4-r4 #3: S, R e o conflito aberto numa ÚNICA leitura (a resolução manual concorrente não os separa)
  SELECT public.whatsapp_inbound_corte(v_variantes, v_convs),
         (SELECT max(m.reabertura_em) FROM public.whatsapp_messages m WHERE m.conversation_id = ANY (v_convs)),
         EXISTS (SELECT 1 FROM public.whatsapp_inbound_paradas p
                  WHERE p.chave = ANY (v_variantes) AND p.resolvida_em IS NULL AND p.ocorrencia ~ '^conflito:')
    INTO v_corte, v_reaberta, v_conflito;
  -- a manifestação tem horário e é ATÉ a 1ª recepção (adiantamento observável do provedor não transiciona)
  v_ts_ok := p_wa_timestamp IS NOT NULL AND p_wa_timestamp <= v_rec;
  -- Codex D4-r3 #4: a parada CONFLITANTE desta linha (P16) não tem fato nem corte — enquanto aberta (v_conflito, lido
  -- acima com S e R), nada reabre nem aceita

  IF v_parar THEN
    v_status := 'opt_out';
  ELSIF NOT p_admitir THEN
    NULL;  -- lote recusado (422): registrada SEM transição; a reentrega é duplicata e não ganha validade
  ELSIF p_tipo = 'text' AND v_palavra = 'VOLTAR' AND v_ts_ok AND NOT v_conflito
        AND (v_corte IS NULL OR p_wa_timestamp - c_delta > v_corte) THEN
    v_voltou := true;  -- grava R na própria mensagem
    IF v_status IS DISTINCT FROM 'opt_out' THEN
      v_status := 'opt_in';  -- texto real: a promoção genérica
    ELSIF (NOT v_br OR v_conv.customer_user_id IS NULL
         OR NOT EXISTS (SELECT 1 FROM public.whatsapp_consentimento_revogacoes r0
                         WHERE r0.origem = 'inbound_parar' AND r0.finalidade = 'ofertas'
                           AND r0.phone_key = ANY (v_variantes))
         OR EXISTS (SELECT 1 FROM public.whatsapp_consentimento_revogacoes r
                     WHERE r.origem = 'inbound_parar' AND r.finalidade = 'ofertas'
                       AND r.phone_key = ANY (v_variantes)
                       AND r.evento_em = (SELECT max(r2.evento_em) FROM public.whatsapp_consentimento_revogacoes r2
                                           WHERE r2.origem = 'inbound_parar' AND r2.finalidade = 'ofertas'
                                             AND r2.phone_key = ANY (v_variantes))
                       AND (r.customer_user_id = v_conv.customer_user_id OR v_conv.customer_user_id = ANY (r.clientes_alcancados)))) THEN
      -- Codex r10 P0-1 (founder: opção B): cliente que o último PARAR durável da linha NÃO cobriu segue vetado
      v_status := 'opt_in';
    END IF;
  ELSIF v_status IS DISTINCT FROM 'opt_out' THEN
    IF p_tipo IN ('text', 'audio', 'image') THEN
      v_status := 'opt_in';
    END IF;
    -- OFERTAS exige manifestação NOVA: sem PARAR na linha, ou depois de uma reabertura aplicada após o último
    -- PARAR (R > S) e posterior a ela (horário − δ > R). S ≥ a decisão do PARAR: nenhum relógio à parte.
    v_aceite := v_br AND v_status = 'opt_in' AND p_tipo = 'text' AND v_palavra = 'OFERTAS' AND v_ts_ok AND NOT v_conflito
                AND (v_corte IS NULL OR COALESCE(v_reaberta > v_corte AND p_wa_timestamp - c_delta > v_reaberta, false));
  END IF;

  UPDATE public.whatsapp_conversations AS c
     SET status = 'aberta',
         -- reação/evento técnico ('system' sem corpo nem mídia) não abre a janela; mensagem humana abre (vídeo e
         -- documento chegam como 'system' com mídia/legenda). Âncora = a recepção (declarado no PR).
         last_inbound_at = CASE WHEN p_tipo = 'system' AND p_body IS NULL AND p_media_id IS NULL
                                THEN c.last_inbound_at ELSE v_agora END,
         last_message_at = v_agora, opt_in_status = v_status
   WHERE c.id = v_conv.id;
  -- Codex r7 P0-1: PARAR e VOLTAR são da LINHA — a conversa da outra variante acompanha.
  IF v_parar THEN
    UPDATE public.whatsapp_conversations AS c SET opt_in_status = 'opt_out'
     WHERE c.id = ANY (v_convs) AND c.id <> v_conv.id;
  ELSIF v_voltou THEN  -- só REABRE (opt_out → opt_in) as conversas cujo cliente o último PARAR cobriu
    UPDATE public.whatsapp_conversations AS c SET opt_in_status = 'opt_in'
     WHERE c.id = ANY (v_convs) AND c.id <> v_conv.id AND c.opt_in_status = 'opt_out'
       AND (NOT v_br OR c.customer_user_id IS NULL
         OR NOT EXISTS (SELECT 1 FROM public.whatsapp_consentimento_revogacoes r0
                         WHERE r0.origem = 'inbound_parar' AND r0.finalidade = 'ofertas'
                           AND r0.phone_key = ANY (v_variantes))
         OR EXISTS (SELECT 1 FROM public.whatsapp_consentimento_revogacoes r
                     WHERE r.origem = 'inbound_parar' AND r.finalidade = 'ofertas'
                       AND r.phone_key = ANY (v_variantes)
                       AND r.evento_em = (SELECT max(r2.evento_em) FROM public.whatsapp_consentimento_revogacoes r2
                                           WHERE r2.origem = 'inbound_parar' AND r2.finalidade = 'ofertas'
                                             AND r2.phone_key = ANY (v_variantes))
                       AND (r.customer_user_id = c.customer_user_id OR c.customer_user_id = ANY (r.clientes_alcancados))));
  END IF;

  INSERT INTO public.whatsapp_messages
    (conversation_id, wa_message_id, direction, type, body, media_id, wa_timestamp, reabertura_em)
  VALUES (v_conv.id, p_wa_message_id, 'in', p_tipo, p_body, p_media_id, p_wa_timestamp,
          CASE WHEN v_voltou THEN clock_timestamp() END);
  END IF;  -- v_dup

  IF v_dup THEN
    -- Codex D3 P1-9: a mensagem pode morar numa conversa de chave ANTIGA (a edge antiga lia '33987654321' onde a nova lê
    -- '+33987654321'): a conversa CANÔNICA da chave de agora existe e vai a opt_out junto (o corte S dela vem da
    -- ocorrência resolvida abaixo — §9.8)
    INSERT INTO public.whatsapp_conversations AS c (phone_key, phone_e164, contact_name, status, opt_in_status)
    VALUES (v_chave, '+' || v_digitos, p_contact_name, 'aberta', 'opt_out')
    ON CONFLICT (phone_key) DO UPDATE SET opt_in_status = 'opt_out';
    -- Codex D4-r3 #7: o id achado numa conversa de OUTRA linha BR válida (a mensagem original não era parada) não é a
    -- chave legada do reparo: a conversa da mensagem não entra; a desta linha (canônica) assume
    -- Codex D4-r4 #4: ... independentemente de v_br — só entra a MESMA linha ou a chave legada reconhecida (os dígitos
    -- sem '+', a leitura da edge antiga)
    IF public.whatsapp_inbound_mesma_linha(v_conv.phone_key, v_chave) IS NOT TRUE
       AND (v_conv.phone_key IS DISTINCT FROM v_digitos  -- Codex D4-r5 #3: o E.164 gravado não pode desmentir o legado
            OR regexp_replace(COALESCE(NULLIF(btrim(v_conv.phone_e164), ''), '+' || v_digitos), '\D', '', 'g') IS DISTINCT FROM v_digitos) THEN
      SELECT c.* INTO v_conv FROM public.whatsapp_conversations c WHERE c.phone_key = v_chave FOR UPDATE;
    END IF;
    v_convs := ARRAY(SELECT c.id FROM public.whatsapp_conversations c
                      WHERE c.phone_key = ANY (v_variantes) OR c.id = v_conv.id ORDER BY c.id);
    UPDATE public.whatsapp_conversations AS c SET opt_in_status = 'opt_out' WHERE c.id = ANY (v_convs);
  END IF;

  -- Codex r9 P0-1 / r6 P1-7 / r8 P1-1: as travas de telefone da LINHA (2 finalidades × variantes) por TENTATIVA,
  -- em subtransação, ANTES de qualquer leitura de consentimento — ocupada ⇒ solta, espera e refaz; o trigger
  -- as retoma (reentrantes) sem esperar. Mesma chave do contrato.
  IF v_br AND (v_parar OR v_aceite) THEN
  FOR v_tent IN 1..60 LOOP
    BEGIN
      IF EXISTS (SELECT 1 FROM unnest(ARRAY['ofertas', 'status_pedido']) AS f(fin), unnest(v_variantes) AS k(chave)
                  WHERE NOT pg_try_advisory_xact_lock(
                          hashtextextended('wa_consentimento:tel:' || f.fin || ':' || k.chave, 0))) THEN
        RAISE EXCEPTION 'linha ocupada' USING ERRCODE = 'WT440';
      END IF;
      EXIT;
    EXCEPTION WHEN SQLSTATE 'WT440' THEN
      IF v_tent = 60 THEN
        RAISE EXCEPTION 'whatsapp_inbound_registrar: linha ocupada — reentregue' USING ERRCODE = '40001';
      END IF;
      PERFORM pg_sleep(0.01 * v_tent);
    END;
  END LOOP;
  PERFORM private.whatsapp_consentimento_travar(f.fin, v_chave, NULL)
     FROM unnest(ARRAY['ofertas', 'status_pedido']) AS f(fin) ORDER BY f.fin;
  END IF;

  IF v_parar AND v_br THEN
    -- decisão B: o fato vale do MAIOR entre o horário do provedor (inclusive futuro) e a DECISÃO (relógio do
    -- banco, sob as travas) — nas DUAS finalidades. Aceite posterior legítimo derrubado = perda P4 declarada.
    v_evento := GREATEST(p_wa_timestamp, clock_timestamp());
    -- Codex r6 P0-2 / r7 P0-1 / r8 P0-1 / r11 P0-3: a coluna customer_user_id do fato de 'ofertas' é UMA — vai
    -- para um cliente ligado à linha que o trigger NÃO alcança sozinho (o contrato congela clientes_do_telefone):
    -- primeiro o sem conversa (não tem veto da opção B que o segure), depois o da conversa, depois o desta conversa.
    v_alcance := private.whatsapp_consentimento_clientes_do_telefone(v_chave);
    -- Codex D3 P0-3: o cliente ligado à linha NA CHEGADA do bruto conta mesmo se o vínculo foi desfeito durante o 503
    v_congelado := COALESCE((SELECT p.alcance FROM public.whatsapp_inbound_paradas p
                              WHERE p.ocorrencia = p_wa_message_id AND p.chave = ANY (v_variantes)),  -- Codex D4 #2
                            '{}'::uuid[]);
    v_largos := ARRAY(SELECT DISTINCT u FROM unnest(public.whatsapp_vinculos_largos(v_chave) || v_congelado) AS u
                       WHERE u IS NOT NULL ORDER BY u);
    v_cli_parar := COALESCE(
      (SELECT u FROM unnest(v_largos) AS u
        WHERE NOT (u = ANY (v_alcance))
          AND NOT EXISTS (SELECT 1 FROM public.whatsapp_conversations c2
                           WHERE c2.id = ANY (v_convs) AND c2.customer_user_id = u)
        ORDER BY u LIMIT 1),
      (SELECT c.customer_user_id FROM public.whatsapp_conversations c
        WHERE c.id = ANY (v_convs) AND c.customer_user_id IS NOT NULL
          AND NOT (c.customer_user_id = ANY (v_alcance))
        ORDER BY (c.id = v_conv.id) DESC, c.last_inbound_at DESC NULLS LAST, c.customer_user_id LIMIT 1),
      v_conv.customer_user_id,
      (SELECT c.customer_user_id FROM public.whatsapp_conversations c
        WHERE c.id = ANY (v_convs) AND c.customer_user_id IS NOT NULL
        ORDER BY c.last_inbound_at DESC NULLS LAST, c.customer_user_id LIMIT 1));
    -- Codex D3 P1-8: RETURNING diz se ESTA execução inseriu o fato de 'ofertas' (igualdade de horário não prova autoria)
    WITH ins AS (
      INSERT INTO public.whatsapp_consentimento_revogacoes
        (finalidade, phone_key, customer_user_id, evento_em, origem, wa_message_id)
      SELECT f.fin, v_chave, CASE WHEN f.fin = 'ofertas' THEN v_cli_parar END, v_evento, 'inbound_parar', p_wa_message_id
        FROM unnest(ARRAY['ofertas', 'status_pedido']) AS f(fin)
       ORDER BY f.fin
      ON CONFLICT (wa_message_id, finalidade) WHERE wa_message_id IS NOT NULL DO NOTHING
      RETURNING *)
    SELECT ins.* INTO v_fato FROM ins WHERE ins.finalidade = 'ofertas';
    -- Codex D1 P0-6 / D2 P0-6: a leitura do contrato (congelada pelo trigger) pode ter mudado entre o cálculo acima
    -- e o INSERT (vínculo editado em paralelo). Conferida a cobertura CONGELADA: N = clientes da linha SEM conversa
    -- e fora de clientes_alcancados; N ≠ ∅ ⇒ a coluna tem de ser de N. N = ∅ ⇒ a coluna não pode ficar
    -- desperdiçada (vazia ou num já alcançado) enquanto houver descoberto. Senão aborta e a Meta reentrega.
    -- Só para o fato gravado AGORA (um fato antigo reencontrado é imutável: não vira 40001 permanente).
    IF FOUND THEN
      v_largos := ARRAY(SELECT u FROM unnest(public.whatsapp_vinculos_largos(v_chave) || v_congelado) AS u
                         WHERE NOT (u = ANY (COALESCE(v_fato.clientes_alcancados, '{}'::uuid[]))));
      IF (EXISTS (SELECT 1 FROM unnest(v_largos) AS u
                   WHERE NOT EXISTS (SELECT 1 FROM public.whatsapp_conversations c2
                                      WHERE c2.id = ANY (v_convs) AND c2.customer_user_id = u))
          AND NOT EXISTS (SELECT 1 FROM unnest(v_largos) AS u
                           WHERE u = v_fato.customer_user_id
                             AND NOT EXISTS (SELECT 1 FROM public.whatsapp_conversations c2
                                              WHERE c2.id = ANY (v_convs) AND c2.customer_user_id = u)))
         OR ((v_fato.customer_user_id IS NULL OR v_fato.customer_user_id = ANY (COALESCE(v_fato.clientes_alcancados, '{}'::uuid[])))
             AND EXISTS (SELECT 1 FROM unnest(v_largos) AS u WHERE u IS DISTINCT FROM v_fato.customer_user_id)) THEN
        RAISE EXCEPTION 'whatsapp_inbound_registrar: cliente da linha descoberto pelo fato — reentregue'
          USING ERRCODE = '40001';
      END IF;
    END IF;
  END IF;

  -- OFERTAS ⇒ aceite 'inbound_palavra' na tabela única (cliente só quando inequívoco).
  IF v_aceite THEN
    -- Codex r6 P0-5 / r8 P0-2 / r9 P0-1 / r11 P1-5 / r12 P1-5: a leitura LARGA só torna ambíguo; o titular é o
    -- único dono, no conjunto do CONTRATO, com vínculo na chave EXATA. Lido (telefone travado), trava do
    -- CLIENTE, e RELIDO — mudou na espera ⇒ sem titular.
    FOR v_tent IN 1..2 LOOP
      v_donos := ARRAY(SELECT DISTINCT u FROM unnest(private.whatsapp_consentimento_clientes_do_telefone(v_chave)
                         || public.whatsapp_vinculos_largos(v_chave)) AS u WHERE u IS NOT NULL ORDER BY u);
      v_cand := NULL;
      IF cardinality(v_donos) = 1
         AND v_donos[1] = ANY (private.whatsapp_consentimento_clientes_do_telefone(v_chave))
         AND (v_conv.customer_user_id IS NULL OR v_conv.customer_user_id = v_donos[1])
         AND (EXISTS (SELECT 1 FROM public.profiles pr
                       WHERE pr.user_id = v_donos[1] AND private.whatsapp_consentimento_chave(pr.phone) = ANY (private.whatsapp_linha_provada(v_chave)))
              OR EXISTS (SELECT 1 FROM public.customer_contacts cc
                          WHERE cc.customer_user_id = v_donos[1] AND private.whatsapp_consentimento_chave(cc.phone) = ANY (private.whatsapp_linha_provada(v_chave)))
              OR EXISTS (SELECT 1 FROM public.whatsapp_consentimentos k
                          WHERE k.customer_user_id = v_donos[1] AND k.phone_key = ANY (private.whatsapp_linha_provada(v_chave)) AND k.revogado_em IS NULL)) THEN
        v_cand := v_donos[1];
      -- número em mais de um cadastro: o aceite é do cliente que a equipe escolheu para esta conversa, enquanto a
      -- escolha valer (cadastro novo no número ⇒ volta a ficar sem dono)
      ELSIF v_conv.customer_user_id IS NOT NULL
            AND public.whatsapp_vinculo_confirmado(v_chave, v_conv.customer_user_id, public.whatsapp_vinculos_largos(v_chave)) THEN
        v_cand := v_conv.customer_user_id;
      END IF;
      IF v_tent = 1 THEN
        v_dono := v_cand;
        PERFORM private.whatsapp_consentimento_travar('ofertas', v_chave, v_dono);
      ELSIF v_cand IS DISTINCT FROM v_dono THEN
        v_dono := NULL;
      END IF;
    END LOOP;
    -- H1: a manifestação vale como horário − δ (nunca futuro: v_aceite já exige horário <= 1ª recepção)
    v_aceito := p_wa_timestamp - c_delta;
    IF NOT EXISTS (SELECT 1 FROM public.whatsapp_consentimentos c
                    WHERE c.phone_key = v_chave AND c.finalidade = 'ofertas' AND c.revogado_em IS NULL)
       AND NOT private.whatsapp_consentimento_revogado('ofertas', v_chave, v_dono, v_aceito) THEN
      INSERT INTO public.whatsapp_consentimentos
        (customer_user_id, finalidade, telefone, evidencia, aceito_em, origem, wa_message_id)
      VALUES (v_dono, 'ofertas', '+55' || v_chave,
              'palavra OFERTAS recebida no WhatsApp (mensagem ' || p_wa_message_id || ')',
              v_aceito, 'inbound_palavra', p_wa_message_id);
    END IF;
  END IF;

  -- D4 §9.3: resolve SÓ a ocorrência desta chamada, e só coberta — BR: os 2 fatos com ESTE wa_message_id; estrangeiro:
  -- a linha acabou de ir a opt_out. Fatos de OUTRA ocorrência nunca resolvem esta (Codex D3 P0-2).
  -- Codex D4 #2: e só na MESMA linha — fatos e ocorrência (o mesmo id em outra linha nunca resolve esta).
  IF v_parar
     AND (NOT v_br OR (SELECT count(DISTINCT r.finalidade) FROM public.whatsapp_consentimento_revogacoes r
                        WHERE r.wa_message_id = p_wa_message_id AND r.origem = 'inbound_parar'
                          AND r.phone_key = ANY (v_variantes)) = 2) THEN
    UPDATE public.whatsapp_inbound_paradas AS p SET resolvida_em = clock_timestamp()
     WHERE p.ocorrencia = p_wa_message_id AND p.chave = ANY (v_variantes) AND p.resolvida_em IS NULL
       AND p.ocorrencia !~ '^conflito:';  -- Codex D4-r2 #5: o conflito é SÓ manual
  END IF;

  SELECT c.* INTO v_conv FROM public.whatsapp_conversations c WHERE c.id = v_conv.id;
  RETURN QUERY SELECT CASE WHEN v_dup THEN 'duplicata' ELSE 'registrada' END::text, v_conv.id, v_conv.opt_in_status,
    v_br AND public.whatsapp_consentimento_vigente('+55' || v_chave, 'ofertas', NULL);
END
$fn$;

DO $pos$
DECLARE r record;
BEGIN
  FOR r IN SELECT * FROM (VALUES
      ('private.whatsapp_linha_provada(text)', '5e25323cb42f634f58e20b8e11319c49', false, false, false, false),
      ('public.whatsapp_vinculo_confirmado(text,uuid,uuid[])', '4502a9dde9ec003379eb1a7a47a78844', false, false, false, false),
      ('public.whatsapp_consentimento_vigente(text,text,uuid)', 'e4decf310f433318d24cca1b775a71a2', true, false, false, true),
      ('public.whatsapp_cliente_do_telefone(text)', 'a04f269291bdba54f18e9980d9db1b43', true, false, false, true),
      ('public.whatsapp_conversa_vincular(uuid,uuid,uuid,uuid[])', '31b1a70dbda790968aa8625fbebf23d3', true, false, true, false),
      ('public.whatsapp_inbound_registrar(text,text,text,text,text,timestamptz,text,boolean)', 'dc9420e3a78b72a2281f0b46359c26ec', true, false, false, true)) AS t(f, corpo, definer, anon, app, servico) LOOP
    IF (SELECT md5(p.prosrc) || p.prosecdef::text FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure(r.f))
       IS DISTINCT FROM r.corpo || r.definer::text THEN
      RAISE EXCEPTION 'PÓS FALHOU: corpo/SECURITY de %', r.f;
    END IF;
    IF has_function_privilege('anon', to_regprocedure(r.f), 'EXECUTE') IS DISTINCT FROM r.anon
       OR has_function_privilege('authenticated', to_regprocedure(r.f), 'EXECUTE') IS DISTINCT FROM r.app
       OR has_function_privilege('service_role', to_regprocedure(r.f), 'EXECUTE') IS DISTINCT FROM r.servico THEN
      RAISE EXCEPTION 'PÓS FALHOU: ACL de %', r.f;
    END IF;
  END LOOP;
END
$pos$;
