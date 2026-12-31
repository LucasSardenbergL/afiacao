-- ============================================================
-- Agente de pedido por WhatsApp: triagem das mensagens em SQL, agendada no banco (a cada minuto)
-- Fatia F1.2 do plano docs/superpowers/plans/2026-12-25-agente-pedido-whatsapp-f0-f1.md, "Tabela de transições"
-- (spec §6.1 e §6.8). Depende da F1.1 (*_agente_pedido_fundacao.sql).
--
-- DORMENTE: mensagem que chegou com o agente desligado nunca recebe destino. Desligado, o job só destina o que ainda
-- faltava do período ligado e encerra o que ficou aberto. Não chama edge, modelo nem Omie.
--
-- Duas comparações de telefone, de propósito: eco e interno pelas variantes do 9 (larga: na dúvida, não vira pedido de
-- alguém da equipe); a entrada pela linha PROVADA, que na série 6 não junta o celular de um com o fixo de outro.
--
-- Ordem das travas, para quem escrever junto (F1.6): configuração primeiro, entrada depois.
--
-- Caminho de apply: `bun run db:aplicar` (a transação é do executor; este arquivo não traz BEGIN/COMMIT).
-- Prova executada: db/test-agente-pedido-triagem.sh.
-- ============================================================

DO $pre$
BEGIN
  IF to_regclass('public.agente_pedido_mensagem_destino') IS NULL
     OR to_regprocedure('private.whatsapp_cliente_do_telefone_com_origem(text)') IS NULL
     OR to_regprocedure('private.whatsapp_consentimento_variantes(text)') IS NULL
     OR to_regprocedure('private.whatsapp_linha_provada(text)') IS NULL
     -- a F1.1 final: a data da escolha da equipe e o evento que aponta a mensagem
     OR (SELECT count(*) FROM pg_catalog.pg_attribute a WHERE NOT a.attisdropped
            AND (a.attrelid, a.attname) IN ((to_regclass('public.agente_pedido_entrada'), 'cliente_escolhido_em'),
                                            (to_regclass('public.agente_pedido_evento'), 'message_id'),
                                            (to_regclass('public.agente_pedido_config_historico'), 'em'))) <> 3 THEN
    RAISE EXCEPTION 'PRE_AGENTE_TRIAGEM_FALHOU: falta a F1.1 (agente_pedido_fundacao); aplique-a antes';
  END IF;
END
$pre$;

-- ── 1) Dia útil seguinte: segunda a sexta. Feriado fica de fora de propósito (o rascunho só expira antes) ──
CREATE OR REPLACE FUNCTION private.agente_pedido_dia_util_seguinte(p_dia date)
RETURNS date
LANGUAGE sql IMMUTABLE SET search_path = ''
AS $fn$
  SELECT p_dia + CASE extract(isodow FROM p_dia)::int WHEN 5 THEN 3 WHEN 6 THEN 2 ELSE 1 END
$fn$;

-- ── 1b) Mensagem que falta destinar: chegou com o agente LIGADO e ainda não tem destino ────────────────
-- Pelo histórico, não por config.ligado_em: religar troca essa data e apagaria a mensagem que o desligamento pegou no
-- meio do minuto (ou fora do lote). Quem grava uma leitura (F1.6) consulta isto também: mensagens_seq só conta a já triada.
CREATE OR REPLACE VIEW private.agente_pedido_mensagem_pendente WITH (security_invoker = on) AS
  SELECT m.id, m.conversation_id, m.wa_timestamp, m.created_at, c.phone_key, c.contact_name
    FROM public.whatsapp_messages m
    JOIN public.whatsapp_conversations c ON c.id = m.conversation_id
   WHERE m.direction = 'in'
     AND (SELECT h.ativo FROM public.agente_pedido_config_historico h WHERE h.em <= m.created_at ORDER BY h.em DESC, h.id DESC LIMIT 1)
     AND NOT EXISTS (SELECT 1 FROM public.agente_pedido_mensagem_destino d WHERE d.message_id = m.id);
REVOKE ALL ON private.agente_pedido_mensagem_pendente FROM PUBLIC, anon, authenticated, service_role;

-- ── 2) Desistir de ler uma entrada ─────────────────────────────────────────────────────────────────
-- Nunca lida → 'nao_lida' com o motivo. Já lida (versao >= 1) → resultado, linhas e rascunhos da última leitura boa
-- ficam; entram só o motivo e o evento 'releitura_falhou'. Quem chama já travou a entrada.
CREATE OR REPLACE FUNCTION private.agente_pedido_desistir(p_entrada uuid, p_motivo text, p_para text, p_agora timestamptz)
RETURNS void
LANGUAGE plpgsql SET search_path = ''
AS $fn$
DECLARE
  v_antes public.agente_pedido_entrada%ROWTYPE;
BEGIN
  SELECT * INTO STRICT v_antes FROM public.agente_pedido_entrada WHERE id = p_entrada FOR UPDATE;
  UPDATE public.agente_pedido_entrada
     SET estado        = p_para,
         resultado     = CASE WHEN v_antes.versao >= 1 THEN v_antes.resultado ELSE 'nao_lida' END,
         motivo        = p_motivo,
         run_id        = NULL,
         lease_ate     = NULL,
         rodada_desde  = NULL,  -- a próxima mensagem começa outra rodada; com a data velha, venceria de novo na hora
         processada_em = CASE WHEN p_para = 'processada' THEN p_agora ELSE v_antes.processada_em END,
         fechada_em    = CASE WHEN p_para = 'fechada' THEN p_agora END
   WHERE id = p_entrada;
  INSERT INTO public.agente_pedido_evento (entrada_id, tipo, de, para, ator, detalhe)
  VALUES (p_entrada, CASE WHEN v_antes.versao >= 1 THEN 'releitura_falhou' ELSE 'nao_lida' END,
          v_antes.estado, p_para, 'triagem', jsonb_build_object('motivo', p_motivo));
END
$fn$;

-- ── 3) A triagem ───────────────────────────────────────────────────────────────────────────────────
CREATE OR REPLACE FUNCTION private.agente_pedido_triar()
RETURNS jsonb
LANGUAGE plpgsql SET search_path = ''
AS $fn$
DECLARE
  -- por rodada: a transação segura as conversas que toca (chave estrangeira) e o webhook espera por elas
  c_lote           constant integer  := 1000;
  c_adiantado      constant interval := interval '5 minutes';
  c_max_tentativas constant integer  := 3;
  v_cfg        public.agente_pedido_config%ROWTYPE;
  v_agora      timestamptz;
  v_fechamento interval;
  v_conta      text[];
  v_chave      text;
  v_antiga     boolean;
  v_fora       text;
  v_estado     text;
  v_entrada    uuid;
  v_destinadas integer := 0;
  v_abertas    integer := 0;
  v_fechadas   integer := 0;
  v_expirados  integer := 0;
  v_leases     integer := 0;
  r record;
BEGIN
  -- duas execuções nunca se cruzam: a segunda espera aqui e, depois, enxerga o que a primeira gravou
  SELECT * INTO v_cfg FROM public.agente_pedido_config WHERE id FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('destinadas', 0, 'entradas_abertas', 0, 'fechadas', 0, 'expirados', 0, 'leases_devolvidos', 0);
  END IF;
  v_agora := clock_timestamp();  -- depois da trava
  v_fechamento := make_interval(mins => v_cfg.silencio_fechamento_min);

  IF v_cfg.ativo THEN
    -- a) lease vencido volta à fila. Antes das mensagens: a que espera nesta rodada zera as tentativas
    FOR r IN SELECT e.id, e.tentativas + 1 AS tentativas FROM public.agente_pedido_entrada e
              WHERE e.estado = 'processando' AND e.lease_ate <= v_agora ORDER BY e.id FOR UPDATE LOOP
      UPDATE public.agente_pedido_entrada
         SET estado = 'coletando', tentativas = r.tentativas, run_id = NULL, lease_ate = NULL WHERE id = r.id;
      INSERT INTO public.agente_pedido_evento (entrada_id, tipo, de, para, ator, detalhe)
      VALUES (r.id, 'lease_vencido', 'processando', 'coletando', 'triagem', jsonb_build_object('tentativas', r.tentativas));
      v_leases := v_leases + 1;
    END LOOP;
    FOR r IN SELECT e.id FROM public.agente_pedido_entrada e
              WHERE e.estado = 'coletando' AND e.tentativas >= c_max_tentativas ORDER BY e.id FOR UPDATE LOOP
      PERFORM private.agente_pedido_desistir(r.id, 'tentativas_esgotadas', 'processada', v_agora);
    END LOOP;
  END IF;

  -- b) destino de cada mensagem ainda sem destino, na ordem de chegada. Também desligado: a pendente é do período ligado
  v_conta := private.whatsapp_consentimento_variantes(v_cfg.telefone_da_conta);
  FOR r IN SELECT p.* FROM private.agente_pedido_mensagem_pendente p ORDER BY p.created_at, p.id LIMIT c_lote LOOP
    v_fora := CASE
      WHEN r.phone_key = ANY (v_conta) THEN 'eco'
      WHEN EXISTS (SELECT 1 FROM public.agente_pedido_telefone_interno i
                    WHERE i.telefone_chave = ANY (private.whatsapp_consentimento_variantes(r.phone_key))) THEN 'interno' END;
    IF v_fora IS NOT NULL THEN
      INSERT INTO public.agente_pedido_mensagem_destino (message_id, destino) VALUES (r.id, v_fora);
      INSERT INTO public.agente_pedido_evento (message_id, tipo, para, ator) VALUES (r.id, 'mensagem_' || v_fora, v_fora, 'triagem');
      v_destinadas := v_destinadas + 1;
      CONTINUE;
    END IF;

    v_chave := (SELECT min(k) FROM unnest(private.whatsapp_linha_provada(r.phone_key)) AS k);
    v_antiga := r.wa_timestamp IS NULL
             OR r.wa_timestamp - r.created_at > c_adiantado
             OR r.created_at - r.wa_timestamp > make_interval(mins => v_cfg.idade_maxima_mensagem_min);
    IF v_antiga THEN
      -- uma por telefone e dia de chegada (São Paulo): o histórico da ativação não vira milhares de entradas
      SELECT e.id, e.estado INTO v_entrada, v_estado FROM public.agente_pedido_entrada e
       WHERE e.telefone_chave = v_chave AND e.resultado = 'antiga'
         AND (e.primeira_mensagem_em AT TIME ZONE 'America/Sao_Paulo')::date = (r.created_at AT TIME ZONE 'America/Sao_Paulo')::date
       ORDER BY e.id LIMIT 1 FOR UPDATE;
    ELSE
      SELECT e.id, e.estado INTO v_entrada, v_estado FROM public.agente_pedido_entrada e
       WHERE e.telefone_chave = v_chave AND e.estado <> 'fechada' FOR UPDATE;
    END IF;

    IF v_entrada IS NULL THEN
      -- a chave estrangeira trava a conversa. Ocupada (webhook, ou a equipe escolhendo o cliente), a mensagem fica para o
      -- próximo minuto: esperar com outras conversas travadas daria deadlock, e o cliente lido antes seria o velho
      PERFORM 1 FROM public.whatsapp_conversations c WHERE c.id = r.conversation_id FOR KEY SHARE SKIP LOCKED;
      IF NOT FOUND THEN CONTINUE; END IF;
      INSERT INTO public.agente_pedido_entrada (telefone_chave, conversation_id, cliente_user_id, cliente_origem,
             cliente_escolhido_em, contato_nome, estado, resultado, mensagens_seq, primeira_mensagem_em, ultima_mensagem_em, rodada_desde, fechada_em, criada_em)
      SELECT v_chave, r.conversation_id, o.cliente, o.origem,
             o.escolhido_em, r.contact_name, CASE WHEN v_antiga THEN 'fechada' ELSE 'coletando' END, CASE WHEN v_antiga THEN 'antiga' END,
             1, r.created_at, r.created_at, CASE WHEN NOT v_antiga THEN r.created_at END, CASE WHEN v_antiga THEN v_agora END, v_agora
        FROM (SELECT 1) AS sempre  -- telefone sem cliente devolve zero linhas, e a entrada nasce assim mesmo
        LEFT JOIN private.whatsapp_cliente_do_telefone_com_origem(r.phone_key) AS o ON true
      RETURNING id, estado INTO v_entrada, v_estado;
      INSERT INTO public.agente_pedido_evento (entrada_id, tipo, para, ator)
      VALUES (v_entrada, CASE WHEN v_antiga THEN 'entrada_antiga' ELSE 'entrada_aberta' END, v_estado, 'triagem');
      v_abertas := v_abertas + (NOT v_antiga)::int;
    ELSE
      -- resultado e motivo ficam: só uma leitura nova os troca
      UPDATE public.agente_pedido_entrada
         SET estado             = CASE WHEN v_estado = 'processada' THEN 'coletando' ELSE v_estado END,
             -- a leitura em curso não inclui esta mensagem: se o lease vencer, o + 1 devolve 0, e não a última chance
             tentativas         = CASE WHEN v_estado = 'processando' THEN -1 WHEN v_estado IN ('coletando', 'processada') THEN 0 ELSE tentativas END,
             mensagens_seq      = mensagens_seq + 1,
             primeira_mensagem_em = LEAST(primeira_mensagem_em, r.created_at),  -- o commit pode chegar fora de ordem
             ultima_mensagem_em = GREATEST(ultima_mensagem_em, r.created_at),
             rodada_desde       = CASE WHEN NOT v_antiga THEN LEAST(rodada_desde, r.created_at) END  -- LEAST ignora nulo
       WHERE id = v_entrada;
      INSERT INTO public.agente_pedido_evento (entrada_id, tipo, de, para, ator)
      VALUES (v_entrada, CASE WHEN v_estado = 'processada' THEN 'entrada_reaberta' ELSE 'mensagem_anexada' END,
              v_estado, CASE WHEN v_estado = 'processada' THEN 'coletando' ELSE v_estado END, 'triagem');
    END IF;
    INSERT INTO public.agente_pedido_mensagem_destino (message_id, destino, entrada_id) VALUES (r.id, 'entrada', v_entrada);
    v_destinadas := v_destinadas + 1;
  END LOOP;

  IF v_cfg.ativo THEN
    -- c) prazo de leitura, contado da primeira mensagem não lida: quem escreve sem parar também vence
    FOR r IN SELECT e.id FROM public.agente_pedido_entrada e
              WHERE e.estado = 'coletando' AND v_agora - e.rodada_desde > make_interval(mins => v_cfg.prazo_leitura_min)
              ORDER BY e.id FOR UPDATE LOOP
      PERFORM private.agente_pedido_desistir(r.id, 'sem_leitura_no_prazo', 'processada', v_agora);
    END LOOP;
  ELSE
    -- desligado há mais que o silêncio de fechamento: encerra a que ninguém vai ler. desligado_em só é nulo se a
    -- linha da configuração foi recriada; aí vale a data dela
    FOR r IN SELECT e.id FROM public.agente_pedido_entrada e
              WHERE e.estado IN ('coletando', 'processando')
                AND v_agora - COALESCE(v_cfg.desligado_em, v_cfg.updated_at) > v_fechamento
              ORDER BY e.id FOR UPDATE LOOP
      PERFORM private.agente_pedido_desistir(r.id, 'agente_desligado', 'fechada', v_agora);
      v_fechadas := v_fechadas + 1;
    END LOOP;
  END IF;

  -- d) a já processada fecha pelo silêncio (ligado) ou pelo tempo desligado, sempre com o resultado que tem. Não fecha
  -- com mensagem da linha por destinar (fora do lote, ou confirmada durante a rodada): ela abriria outra entrada
  FOR r IN SELECT e.id FROM public.agente_pedido_entrada e
            WHERE e.estado = 'processada'
              AND CASE WHEN v_cfg.ativo THEN v_agora - e.ultima_mensagem_em >= v_fechamento
                       ELSE v_agora - COALESCE(v_cfg.desligado_em, v_cfg.updated_at) > v_fechamento END
              AND NOT EXISTS (SELECT 1 FROM private.agente_pedido_mensagem_pendente p
                               WHERE p.phone_key = ANY (private.whatsapp_linha_provada(e.telefone_chave)))
            ORDER BY e.id FOR UPDATE LOOP
    UPDATE public.agente_pedido_entrada SET estado = 'fechada', fechada_em = v_agora WHERE id = r.id;
    INSERT INTO public.agente_pedido_evento (entrada_id, tipo, de, para, ator, detalhe)
    VALUES (r.id, 'entrada_fechada', 'processada', 'fechada', 'triagem',
            jsonb_build_object('causa', CASE WHEN v_cfg.ativo THEN 'silencio' ELSE 'agente_desligado' END));
    v_fechadas := v_fechadas + 1;
  END LOOP;

  -- e) rascunho que ninguém decidiu expira no fim do dia útil seguinte ao fechamento, ligado ou não
  FOR r IN SELECT p.id, p.entrada_id
             FROM public.agente_pedido_rascunho p JOIN public.agente_pedido_entrada e ON e.id = p.entrada_id
            WHERE p.estado = 'pendente' AND e.estado = 'fechada'
              AND v_agora >= (private.agente_pedido_dia_util_seguinte((e.fechada_em AT TIME ZONE 'America/Sao_Paulo')::date) + 1)::timestamp
                             AT TIME ZONE 'America/Sao_Paulo'
            ORDER BY p.id FOR UPDATE OF p LOOP
    UPDATE public.agente_pedido_rascunho SET estado = 'expirado', atualizado_em = v_agora WHERE id = r.id;
    INSERT INTO public.agente_pedido_evento (entrada_id, rascunho_id, tipo, de, para, ator)
    VALUES (r.entrada_id, r.id, 'rascunho_expirado', 'pendente', 'expirado', 'triagem');
    v_expirados := v_expirados + 1;
  END LOOP;

  RETURN jsonb_build_object('destinadas', v_destinadas, 'entradas_abertas', v_abertas, 'fechadas', v_fechadas,
                            'expirados', v_expirados, 'leases_devolvidos', v_leases);
END
$fn$;

-- service_role entra no REVOKE: só o cron, que roda como o dono, chama isto
REVOKE ALL ON FUNCTION private.agente_pedido_dia_util_seguinte(date)                  FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION private.agente_pedido_desistir(uuid, text, text, timestamptz) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION private.agente_pedido_triar()                                 FROM PUBLIC, anon, authenticated, service_role;

-- ── 4) O cron: SQL local, sem edge e sem net.http_post. O mesmo nome atualiza o job, não duplica ───
SELECT cron.schedule('agente-pedido-triagem', '* * * * *', $$SELECT private.agente_pedido_triar()$$);

-- ------------------------------------------------------------
-- PÓS
-- ------------------------------------------------------------
DO $post$
DECLARE
  f text;
  v jsonb;
BEGIN
  FOREACH f IN ARRAY ARRAY['private.agente_pedido_dia_util_seguinte(date)',
                           'private.agente_pedido_desistir(uuid,text,text,timestamptz)', 'private.agente_pedido_triar()'] LOOP
    IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_proc x WHERE x.oid = to_regprocedure(f)
                      AND NOT x.prosecdef AND x.proconfig = ARRAY['search_path=""']) THEN
      RAISE EXCEPTION 'POS_AGENTE_TRIAGEM_FALHOU: % ausente, SECURITY DEFINER ou sem search_path vazio', f;
    END IF;
    -- pelo ACL, e não por uma lista de papéis: concessão antiga ou privilégio padrão a um papel fora da lista também conta
    IF EXISTS (SELECT 1 FROM pg_catalog.pg_proc x, pg_catalog.aclexplode(COALESCE(x.proacl, pg_catalog.acldefault('f', x.proowner))) a
                WHERE x.oid = to_regprocedure(f) AND a.grantee IS DISTINCT FROM x.proowner) THEN
      RAISE EXCEPTION 'POS_AGENTE_TRIAGEM_FALHOU: alguem além do dono executa %', f;
    END IF;
  END LOOP;
  -- em produção, relação nova no private nasce com SELECT para o papel de diagnóstico (claude_ro): só isso é aceito
  IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_class c WHERE c.oid = to_regclass('private.agente_pedido_mensagem_pendente')
                    AND 'security_invoker=on' = ANY (c.reloptions)
                    AND NOT EXISTS (SELECT 1 FROM pg_catalog.aclexplode(COALESCE(c.relacl, pg_catalog.acldefault('r', c.relowner))) a
                                     WHERE a.grantee IS DISTINCT FROM c.relowner
                                       AND (a.grantee = to_regrole('claude_ro') AND a.privilege_type = 'SELECT'
                                            AND NOT a.is_grantable) IS NOT TRUE)) THEN
    RAISE EXCEPTION 'POS_AGENTE_TRIAGEM_FALHOU: a view das pendentes não existe, perdeu o security_invoker ou está aberta';
  END IF;
  IF (SELECT count(*) FROM cron.job j WHERE j.jobname = 'agente-pedido-triagem') IS DISTINCT FROM 1
     OR NOT EXISTS (SELECT 1 FROM cron.job j WHERE j.jobname = 'agente-pedido-triagem' AND j.active
                      AND j.schedule = '* * * * *' AND j.command = 'SELECT private.agente_pedido_triar()') THEN
    RAISE EXCEPTION 'POS_AGENTE_TRIAGEM_FALHOU: o job agente-pedido-triagem não está único, ativo e a cada minuto';
  END IF;
  -- com o agente desligado e nada pendente do período ligado, uma rodada de verdade não pode dar destino a nada
  IF NOT EXISTS (SELECT 1 FROM public.agente_pedido_config c WHERE c.ativo)
     AND NOT EXISTS (SELECT 1 FROM private.agente_pedido_mensagem_pendente) THEN
    v := private.agente_pedido_triar();
    IF (v->>'destinadas')::int IS DISTINCT FROM 0 OR (v->>'entradas_abertas')::int IS DISTINCT FROM 0 THEN
      RAISE EXCEPTION 'POS_AGENTE_TRIAGEM_FALHOU: desligada, a triagem deu destino a mensagem (%)', v;
    END IF;
  END IF;
  RAISE NOTICE 'POS_AGENTE_TRIAGEM_OK';
END
$post$;
