-- Canal WhatsApp: VOLTAR reabre só o próprio telefone, e PARAR cobre todos os clientes congelados (revisão retroativa do
-- Codex, 2026-12-31, itens 3 e 4). Nada aqui liga envio. Recria whatsapp_inbound_registrar a partir do corpo de PRODUÇÃO.
--
-- 3. Fora da série 7 a 9, o número com e sem o 9 podem ser dois telefones (private.whatsapp_linha_provada). O VOLTAR de um
--    reabria o outro, e a hora dessa reabertura liberava OFERTAS nele. Agora os dois olham só a linha provada. O PARAR, o
--    corte e a herança do opt_out continuam na leitura larga: um telefone parado segue vetando o par.
-- 4. O fato de 'ofertas' tem UMA coluna de cliente. Com dois ou mais congelados na chegada e o vínculo desfeito durante o
--    503, só um era coberto e a parada constava como resolvida. Agora cada um que sobra ganha o próprio fato (id
--    '<mensagem>:cliente:<uuid>', hora da parada original), e a parada só se resolve com todos cobertos; senão fica aberta, e aberta ela veta.
-- Prova: db/test-whatsapp-voltar-parar.sh (PG17, C e pt_BR, com falsificação).

DO $trava$
BEGIN
  IF to_regprocedure('public.whatsapp_inbound_registrar(text,text,text,text,text,timestamptz,text,boolean)') IS NOT NULL THEN
    ALTER FUNCTION public.whatsapp_inbound_registrar(text,text,text,text,text,timestamptz,text,boolean) VOLATILE;
  END IF;
  IF to_regprocedure('private.whatsapp_parada_descobertos(text,text[],uuid[])') IS NOT NULL THEN
    ALTER FUNCTION private.whatsapp_parada_descobertos(text,text[],uuid[]) STABLE;
  END IF;
  IF to_regprocedure('private.whatsapp_parada_cobrir(text,text,uuid[])') IS NOT NULL THEN
    ALTER FUNCTION private.whatsapp_parada_cobrir(text,text,uuid[]) VOLATILE;
  END IF;
END
$trava$;

DO $pre$
DECLARE v_md5 text;
BEGIN
  SELECT md5(p.prosrc) INTO v_md5 FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure('public.whatsapp_inbound_registrar(text,text,text,text,text,timestamptz,text,boolean)');
  IF v_md5 IS NULL OR v_md5 NOT IN ('dc9420e3a78b72a2281f0b46359c26ec', 'f19f77a344ca006c5c881b026f029fa6') THEN
    RAISE EXCEPTION 'PRE FALHOU: corpo alheio ou ausente em whatsapp_inbound_registrar (md5 %) — conciliar antes', v_md5;
  END IF;
  SELECT md5(p.prosrc) INTO v_md5 FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure('private.whatsapp_parada_descobertos(text,text[],uuid[])');
  IF v_md5 IS NOT NULL AND v_md5 <> '08934152005ab12b8ad6ea9b18c29ce7' THEN
    RAISE EXCEPTION 'PRE FALHOU: já existe outra whatsapp_parada_descobertos (md5 %)', v_md5;
  END IF;
  SELECT md5(p.prosrc) INTO v_md5 FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure('private.whatsapp_parada_cobrir(text,text,uuid[])');
  IF v_md5 IS NOT NULL AND v_md5 <> '3831868a00f844c3bb25f93cc9de495f' THEN
    RAISE EXCEPTION 'PRE FALHOU: já existe outra whatsapp_parada_cobrir (md5 %)', v_md5;
  END IF;
  -- a linha provada decide o que o VOLTAR reabre: outra regra ali muda o sentido desta migration
  SELECT md5(p.prosrc) INTO v_md5 FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure('private.whatsapp_linha_provada(text)');
  IF v_md5 IS DISTINCT FROM '5e25323cb42f634f58e20b8e11319c49' THEN
    RAISE EXCEPTION 'PRE FALHOU: corpo alheio ou ausente em whatsapp_linha_provada (md5 %)', v_md5;
  END IF;
END
$pre$;

-- Dos clientes dados, os que o PARAR desta mensagem ainda não cobre.
CREATE OR REPLACE FUNCTION private.whatsapp_parada_descobertos(p_wa_message_id text, p_variantes text[], p_clientes uuid[])
 RETURNS uuid[]
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  SELECT COALESCE(array_agg(DISTINCT u ORDER BY u), ARRAY[]::uuid[])
    FROM unnest(p_clientes) AS u
   WHERE u IS NOT NULL
     -- o fato desta mensagem o alcança, ou ele tem o próprio fato dela
     AND NOT EXISTS (SELECT 1 FROM public.whatsapp_consentimento_revogacoes r
                      WHERE r.origem = 'inbound_parar' AND r.finalidade = 'ofertas' AND r.phone_key = ANY (p_variantes)
                        AND r.wa_message_id IN (p_wa_message_id, p_wa_message_id || ':cliente:' || u::text)
                        AND (r.customer_user_id = u OR u = ANY (r.clientes_alcancados))
                        -- e da hora dela: um fato mais antigo que o principal é de outra parada
                        AND r.evento_em >= (SELECT b.evento_em FROM public.whatsapp_consentimento_revogacoes b
                                             WHERE b.wa_message_id = p_wa_message_id AND b.finalidade = 'ofertas'))
$function$;
REVOKE ALL ON FUNCTION private.whatsapp_parada_descobertos(text,text[],uuid[]) FROM PUBLIC, anon, authenticated, service_role;

-- Dá a cada um desses clientes o próprio fato de revogação, com a hora do PARAR original. Exige o fato principal gravado.
CREATE OR REPLACE FUNCTION private.whatsapp_parada_cobrir(p_wa_message_id text, p_chave text, p_clientes uuid[])
 RETURNS void
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
DECLARE
  v_variantes text[] := private.whatsapp_consentimento_variantes(p_chave);
  v_faltam    uuid[] := private.whatsapp_parada_descobertos(p_wa_message_id, v_variantes, p_clientes);
BEGIN
  IF cardinality(v_faltam) = 0 THEN RETURN; END IF;
  -- telefones em ordem crescente, depois clientes: o gatilho do fato retoma as mesmas travas
  PERFORM private.whatsapp_consentimento_travar('ofertas', v, NULL) FROM unnest(v_variantes) AS v ORDER BY v;
  -- (o gatilho trava também os clientes atuais do telefone: entram aqui, na mesma ordem)
  PERFORM private.whatsapp_consentimento_travar('ofertas', NULL, s.k)
     FROM (SELECT DISTINCT u AS k FROM unnest(v_faltam || private.whatsapp_consentimento_clientes_do_telefone(p_chave)) AS u ORDER BY 1) AS s;
  INSERT INTO public.whatsapp_consentimento_revogacoes
    (finalidade, phone_key, customer_user_id, evento_em, origem, wa_message_id)
  SELECT 'ofertas', p_chave, u, b.evento_em, 'inbound_parar', p_wa_message_id || ':cliente:' || u::text
    FROM unnest(v_faltam) AS u
    JOIN public.whatsapp_consentimento_revogacoes b ON b.wa_message_id = p_wa_message_id AND b.finalidade = 'ofertas'
   ORDER BY u
  ON CONFLICT (wa_message_id, finalidade) WHERE wa_message_id IS NOT NULL DO NOTHING;
END
$function$;
REVOKE ALL ON FUNCTION private.whatsapp_parada_cobrir(text,text,uuid[]) FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION public.whatsapp_inbound_registrar(p_wa_message_id text, p_from text, p_tipo text, p_body text, p_media_id text, p_wa_timestamp timestamp with time zone, p_contact_name text, p_admitir boolean)
 RETURNS TABLE(resultado text, conversation_id uuid, opt_in_status text, marketing boolean)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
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
  v_convs_provadas uuid[];  -- só estas o VOLTAR reabre (o veto é de v_convs)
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
        -- bruto congelado DEPOIS do registro: cobre quem falta com a hora da parada original, sem tocar a conversa (um
        -- VOLTAR legítimo nesse meio-tempo fica de pé)
        PERFORM private.whatsapp_parada_cobrir(p_wa_message_id, v_chave, p.alcance)
           FROM public.whatsapp_inbound_paradas p
          WHERE p.ocorrencia = p_wa_message_id AND p.chave = ANY (v_variantes) AND p.resolvida_em IS NULL;
        -- resolvida na hora do PARAR original, não na da reentrega: o corte não pode passar por cima daquele VOLTAR
        UPDATE public.whatsapp_inbound_paradas AS p
           SET resolvida_em = LEAST(clock_timestamp(), (SELECT max(r.evento_em) FROM public.whatsapp_consentimento_revogacoes r
                                                         WHERE r.wa_message_id = p_wa_message_id))
         WHERE p.ocorrencia = p_wa_message_id AND p.chave = ANY (v_variantes) AND p.resolvida_em IS NULL
           AND p.ocorrencia !~ '^conflito:'
           AND cardinality(private.whatsapp_parada_descobertos(p_wa_message_id, v_variantes, p.alcance)) = 0;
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
  -- o VOLTAR só reabre onde está provado que é o mesmo aparelho: fora da série 7 a 9, com e sem o 9 podem ser dois
  -- telefones. O veto (v_status, v_convs, o corte) continua na leitura larga.
  v_convs_provadas := ARRAY(SELECT c.id FROM public.whatsapp_conversations c
                             WHERE c.phone_key = ANY (private.whatsapp_linha_provada(v_chave)) ORDER BY c.id);
  v_palavra := upper(translate(regexp_replace(COALESCE(p_body, ''), '^\s+|\s+$', '', 'g'),
                 'àáâãäåèéêëìíîïòóôõöùúûüçñÀÁÂÃÄÅÈÉÊËÌÍÎÏÒÓÔÕÖÙÚÛÜÇÑ',
                 'aaaaaaeeeeiiiiooooouuuucnAAAAAAEEEEIIIIOOOOOUUUUCN'));
  -- Codex D4-r4 #3: S, R e o conflito aberto numa ÚNICA leitura (a resolução manual concorrente não os separa)
  SELECT public.whatsapp_inbound_corte(v_variantes, v_convs),
         (SELECT max(m.reabertura_em) FROM public.whatsapp_messages m WHERE m.conversation_id = ANY (v_convs_provadas)),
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
                     WHERE r.origem = 'inbound_parar' AND r.finalidade = 'ofertas' AND r.wa_message_id !~ ':cliente:'
                       AND r.phone_key = ANY (v_variantes)
                       AND r.evento_em = (SELECT max(r2.evento_em) FROM public.whatsapp_consentimento_revogacoes r2
                                           WHERE r2.origem = 'inbound_parar' AND r2.finalidade = 'ofertas' AND r2.wa_message_id !~ ':cliente:'
                                             AND r2.phone_key = ANY (v_variantes))
                       AND (r.customer_user_id = v_conv.customer_user_id OR v_conv.customer_user_id = ANY (r.clientes_alcancados)))) THEN
      -- Codex r10 P0-1 (founder: opção B): cliente que o último PARAR durável da linha NÃO cobriu segue vetado. Só o fato
      -- principal conta: o extra (':cliente:') revoga o aceite dele, não autoriza o VOLTAR a reabri-lo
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
     WHERE c.id = ANY (v_convs_provadas) AND c.id <> v_conv.id AND c.opt_in_status = 'opt_out'
       AND (NOT v_br OR c.customer_user_id IS NULL
         OR NOT EXISTS (SELECT 1 FROM public.whatsapp_consentimento_revogacoes r0
                         WHERE r0.origem = 'inbound_parar' AND r0.finalidade = 'ofertas'
                           AND r0.phone_key = ANY (v_variantes))
         OR EXISTS (SELECT 1 FROM public.whatsapp_consentimento_revogacoes r
                     WHERE r.origem = 'inbound_parar' AND r.finalidade = 'ofertas' AND r.wa_message_id !~ ':cliente:'
                       AND r.phone_key = ANY (v_variantes)
                       AND r.evento_em = (SELECT max(r2.evento_em) FROM public.whatsapp_consentimento_revogacoes r2
                                           WHERE r2.origem = 'inbound_parar' AND r2.finalidade = 'ofertas' AND r2.wa_message_id !~ ':cliente:'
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
    -- todos os clientes que esta parada pode alcançar, travados de uma vez e em ordem (depois dos telefones): o fato
    -- extra abaixo travaria o dele fora de ordem.
    PERFORM private.whatsapp_consentimento_travar('ofertas', NULL, s.k)
       FROM (SELECT DISTINCT u AS k FROM unnest(v_alcance || v_largos || v_cli_parar) AS u WHERE u IS NOT NULL ORDER BY 1) AS s;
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
    -- A coluna do fato é de UM cliente: cada outro que ficou descoberto ganha o próprio
    PERFORM private.whatsapp_parada_cobrir(p_wa_message_id, v_chave, public.whatsapp_vinculos_largos(v_chave) || v_congelado);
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
       AND p.ocorrencia !~ '^conflito:'  -- Codex D4-r2 #5: o conflito é SÓ manual
       -- e todo cliente congelado coberto, lido AQUI (o bruto pode ter confirmado depois de v_congelado); senão fica
       -- aberta, e aberta ela veta
       AND (NOT v_br OR cardinality(private.whatsapp_parada_descobertos(p_wa_message_id, v_variantes, p.alcance)) = 0);
  END IF;

  SELECT c.* INTO v_conv FROM public.whatsapp_conversations c WHERE c.id = v_conv.id;
  RETURN QUERY SELECT CASE WHEN v_dup THEN 'duplicata' ELSE 'registrada' END::text, v_conv.id, v_conv.opt_in_status,
    v_br AND public.whatsapp_consentimento_vigente('+55' || v_chave, 'ofertas', NULL);
END
$function$;

DO $pos$
DECLARE v oid := to_regprocedure('public.whatsapp_inbound_registrar(text,text,text,text,text,timestamptz,text,boolean)'); a oid := to_regprocedure('private.whatsapp_parada_descobertos(text,text[],uuid[])'); c oid := to_regprocedure('private.whatsapp_parada_cobrir(text,text,uuid[])');
BEGIN
  IF (SELECT md5(p.prosrc) || '|' || p.prosecdef::text || '|' || p.provolatile::text FROM pg_catalog.pg_proc p WHERE p.oid = v)
     IS DISTINCT FROM 'f19f77a344ca006c5c881b026f029fa6|true|v' THEN
    RAISE EXCEPTION 'PÓS FALHOU: corpo/SECURITY/volatilidade de whatsapp_inbound_registrar';
  END IF;
  IF (SELECT md5(p.prosrc) || '|' || p.prosecdef::text || '|' || p.provolatile::text FROM pg_catalog.pg_proc p WHERE p.oid = a)
     IS DISTINCT FROM '08934152005ab12b8ad6ea9b18c29ce7|false|s' THEN
    RAISE EXCEPTION 'PÓS FALHOU: corpo/SECURITY/volatilidade de whatsapp_parada_descobertos';
  END IF;
  IF (SELECT md5(p.prosrc) || '|' || p.prosecdef::text || '|' || p.provolatile::text FROM pg_catalog.pg_proc p WHERE p.oid = c)
     IS DISTINCT FROM '3831868a00f844c3bb25f93cc9de495f|false|v' THEN
    RAISE EXCEPTION 'PÓS FALHOU: corpo/SECURITY/volatilidade de whatsapp_parada_cobrir';
  END IF;
  IF has_function_privilege('anon', v, 'EXECUTE') OR has_function_privilege('authenticated', v, 'EXECUTE')
     OR NOT has_function_privilege('service_role', v, 'EXECUTE') THEN
    RAISE EXCEPTION 'PÓS FALHOU: ACL de whatsapp_inbound_registrar';
  END IF;
  IF has_function_privilege('anon', a, 'EXECUTE') OR has_function_privilege('authenticated', a, 'EXECUTE')
     OR has_function_privilege('service_role', a, 'EXECUTE') OR has_function_privilege('anon', c, 'EXECUTE')
     OR has_function_privilege('authenticated', c, 'EXECUTE') OR has_function_privilege('service_role', c, 'EXECUTE') THEN
    RAISE EXCEPTION 'PÓS FALHOU: ACL de whatsapp_parada_descobertos ou whatsapp_parada_cobrir';
  END IF;
  -- os corpos resolvem em runtime: executa de verdade, sem gravar
  IF private.whatsapp_parada_descobertos('pos', ARRAY['x'], ARRAY['00000000-0000-0000-0000-000000000000']::uuid[])
     IS DISTINCT FROM ARRAY['00000000-0000-0000-0000-000000000000']::uuid[] THEN
    RAISE EXCEPTION 'PÓS FALHOU: whatsapp_parada_descobertos não respondeu';
  END IF;
END
$pos$;
