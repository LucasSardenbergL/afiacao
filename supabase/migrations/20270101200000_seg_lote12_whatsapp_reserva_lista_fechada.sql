-- Scanner de segurança do Lovable, lote 12 (F1) — a reserva de template do WhatsApp só aceita os pares conferidos.
-- Até aqui a reserva só amarrava os dois templates conhecidos à sua origem: colacor_proposta_recompra ⇒ 'proposta' e
-- colacor_status_pedido ⇒ 'status_pedido'. Um TERCEIRO template, com origem 'manual' ou 'rota', passava só por opt-out
-- e teto diário — sem vínculo de cliente e sem consentimento. Agora a lista é fechada: só esses dois pares reservam;
-- qualquer outro sai como 'vaga_recusada:origem_incompativel' (WT431: a reserva é desfeita; a edge
-- whatsapp-send-template já devolve 409). Os chamadores vivos só usam os dois pares (motor whatsapp-disparo-rota,
-- 1-toque enviarProposta, whatsapp-status-pedido).
-- Mudança no corpo: SÓ a condição desse IF. O ramo das demais origens fica no corpo, inalcançável — tirá-lo é outra
-- entrega. Assinatura, retorno, SECURITY e ACL iguais.
-- Medido em prod (psql-ro, 2027-01-01): corpo vivo = o de 20261224180000; os 2 templates com ativo=false;
-- whatsapp_template_sends com 0 linhas. Prova: db/test-whatsapp-disparo-rota.sh.
-- Molde TRAVA → PRE → CREATE → PÓS. Sem BEGIN/COMMIT: a transação é do executor (bun run db:aplicar).

SET LOCAL lock_timeout = '5s';

-- TRAVA, antes de ler: ninguém troca o corpo entre a PRE e o CREATE (a volatilidade viva é VOLATILE).
DO $trava$
BEGIN
  IF to_regprocedure('public.whatsapp_template_reservar(text,text,uuid,text,jsonb,text,uuid)') IS NOT NULL THEN
    ALTER FUNCTION public.whatsapp_template_reservar(text,text,uuid,text,jsonb,text,uuid) VOLATILE;
  END IF;
END
$trava$;

-- PRE: o corpo vivo é o de 20261224180000 ou já o desta migration
DO $pre$
DECLARE v_md5 text;
BEGIN
  SELECT md5(p.prosrc) INTO v_md5 FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure('public.whatsapp_template_reservar(text,text,uuid,text,jsonb,text,uuid)');
  IF v_md5 IS NULL THEN
    RAISE EXCEPTION 'PRE FALHOU: whatsapp_template_reservar ausente — aplique antes 20261224180000_whatsapp_manual_dia_sem_entrega';
  END IF;
  IF v_md5 NOT IN ('5911af9e1832dc4d2eecd70a4038d0d8', '08200defcd602e73f67dcb346f752411') THEN
    RAISE EXCEPTION 'PRE FALHOU: corpo alheio vivo em whatsapp_template_reservar (md5 %) — conciliar antes', v_md5;
  END IF;
END
$pre$;

CREATE OR REPLACE FUNCTION public.whatsapp_template_reservar(p_dedupe_key text, p_template_nome text, p_conversation_id uuid, p_phone_e164 text, p_body_params jsonb, p_origem text, p_disparado_por uuid)
 RETURNS TABLE(resultado text, send_id uuid, status_existente text, claim_token uuid)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
DECLARE
  v_cfg      text;
  v_teto     integer;
  v_token    uuid := pg_catalog.gen_random_uuid();
  v_id       uuid;
  v_n        integer;
  v_instante timestamptz;
  v_ex       public.whatsapp_template_sends%ROWTYPE;
  v_motor    boolean := (p_origem = 'proposta' AND p_disparado_por IS NULL);
  v_vaga     public.whatsapp_disparo_rota_log%ROWTYPE;
  v_motivo   text;
  v_cap      integer;
  v_total    bigint;
  v_contado  boolean;
  v_chave    text;
  v_cliente  uuid;
  v_ckey     text;
  v_data     date;
  v_hoje     date := (pg_catalog.clock_timestamp() AT TIME ZONE 'America/Sao_Paulo')::date;
  v_tent     integer;
  v_passo    integer;
  v_cliente2 uuid;
  v_cfg_existe boolean;
  v_ref      timestamptz;
  v_fim      timestamptz;
  v_contado_ate timestamptz;
  v_corte_disparo time;
BEGIN
  IF p_dedupe_key IS NULL OR pg_catalog.btrim(p_dedupe_key) = '' THEN
    RAISE EXCEPTION 'dedupe_key obrigatória' USING ERRCODE = '22023';
  END IF;

  -- A MESMA trava do portão do motor: reserva comum e vaga do motor nunca contam o tier em paralelo.
  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('whatsapp_disparo_rota_reservar', 0));

  -- Teto: ausente = 200 (default declarado). Presente e NULL, vazio, não-inteiro, zero ou
  -- grande demais = erro: nada é reservado, nada é enviado.
  SELECT c.value INTO v_cfg FROM public.company_config c WHERE c.key = 'whatsapp_template_teto_diario';
  IF NOT FOUND THEN
    v_teto := 200;
  ELSIF v_cfg IS NULL OR pg_catalog.btrim(v_cfg) !~ '^[0-9]{1,6}$'
        OR pg_catalog.btrim(v_cfg)::integer <= 0 THEN
    RAISE EXCEPTION 'whatsapp_template_teto_diario inválido em company_config' USING ERRCODE = '22023';
  ELSE
    v_teto := pg_catalog.btrim(v_cfg)::integer;
  END IF;

  BEGIN
    INSERT INTO public.whatsapp_template_sends AS s
      (template_nome, conversation_id, phone_e164, body_params, dedupe_key, status, origem,
       disparado_por, tentativa_id, retry_seguro)
    VALUES
      (p_template_nome, p_conversation_id, p_phone_e164, COALESCE(p_body_params, '[]'::jsonb),
       p_dedupe_key, 'queued', p_origem, p_disparado_por, v_token, false)
    ON CONFLICT (dedupe_key) DO NOTHING
    RETURNING s.id INTO v_id;

    IF v_id IS NULL THEN
      -- Retry só de recusa PROVADA, como compare-and-set: o 2º retry concorrente espera o lock da
      -- linha, reavalia o WHERE (já 'queued') e não pega nada. Destinatário, template e origem
      -- são da chave: diferente → conflito_payload. Os body_params podem mudar (recotação).
      UPDATE public.whatsapp_template_sends AS s
         SET status = 'queued', erro = NULL, tentativa_id = v_token, retry_seguro = false,
             body_params = COALESCE(p_body_params, '[]'::jsonb), disparado_por = p_disparado_por
       WHERE s.dedupe_key = p_dedupe_key
         AND s.status = 'failed' AND s.retry_seguro AND s.wa_message_id IS NULL
         AND s.template_nome = p_template_nome
         AND s.phone_e164 = p_phone_e164
         AND s.conversation_id IS NOT DISTINCT FROM p_conversation_id
         AND s.origem = p_origem
      RETURNING s.id INTO v_id;

      IF v_id IS NULL THEN
        SELECT s.* INTO v_ex FROM public.whatsapp_template_sends s WHERE s.dedupe_key = p_dedupe_key;
        IF NOT FOUND THEN
          RAISE EXCEPTION 'reserva sumiu no meio da chamada; nenhum envio autorizado' USING ERRCODE = '40001';
        END IF;
        IF v_ex.template_nome IS DISTINCT FROM p_template_nome
           OR v_ex.phone_e164 IS DISTINCT FROM p_phone_e164
           OR v_ex.conversation_id IS DISTINCT FROM p_conversation_id
           OR v_ex.origem IS DISTINCT FROM p_origem THEN
          RETURN QUERY SELECT 'conflito_payload'::text, v_ex.id, v_ex.status, NULL::uuid;
        ELSE
          RETURN QUERY SELECT 'duplicata'::text, v_ex.id, v_ex.status, NULL::uuid;
        END IF;
        RETURN;
      END IF;
    END IF;

    -- Lista FECHADA de pares template/origem: só os dois templates que têm vínculo de cliente e consentimento
    -- conferidos reservam, cada um na sua origem. Qualquer outro par (3º template, ou origem 'manual'/'rota') passaria
    -- só por opt-out e teto diário, e é recusado aqui, com a reserva desfeita.
    IF ((p_template_nome = 'colacor_proposta_recompra' AND p_origem = 'proposta')
        OR (p_template_nome = 'colacor_status_pedido' AND p_origem = 'status_pedido')) IS NOT TRUE THEN
      v_motivo := 'vaga_recusada:origem_incompativel';
      RAISE EXCEPTION 'origem incompatível com o template' USING ERRCODE = 'WT431';
    END IF;

    -- Decisão B (regra 6a): TODA origem — inbound não reconciliado, parada sem fato (da linha ou de QUALQUER cliente
    -- alcançado) ou linha incoerente no destino ⇒ nenhum template pago reserva. Codex D4-r3: o gate é SÓ o da consulta
    -- final única (whatsapp_reserva_gate_destino, direto em 'manual'/'rota' com o opt_out; no veto final em proposta/aviso).
    -- Proposta e aviso recusam CEDO pelo mesmo gate (antes das travas; o motivo da pendência já existente precede os
    -- demais) — a autoridade é a consulta final; 'manual'/'rota' não esperam trava nenhuma entre um e outro, então
    -- só a final (D4-r3 #2).
    v_chave := public.whatsapp_chave_telefone(p_phone_e164);
    IF p_origem IN ('proposta', 'status_pedido') THEN
      v_motivo := public.whatsapp_reserva_gate_destino(v_chave, p_conversation_id, NULL, false);
      IF v_motivo IS NOT NULL THEN
        v_motivo := 'vaga_recusada:' || v_motivo;
        RAISE EXCEPTION 'inbound pendente' USING ERRCODE = 'WT431';
      END IF;
    END IF;

    -- Proposta automática: consome a vaga viva do motor (e só ela autoriza), relendo tudo AGORA.
    IF v_motor THEN
      SELECT l.* INTO v_vaga FROM public.whatsapp_disparo_rota_log l
       WHERE l.dedupe_key = p_dedupe_key AND l.decisao = 'reservado'
       FOR UPDATE;
      IF NOT FOUND THEN
        v_motivo := 'vaga_ausente';
      ELSIF v_vaga.send_id IS NOT NULL THEN
        v_motivo := 'vaga_ja_consumida';
      ELSIF p_template_nome IS DISTINCT FROM 'colacor_proposta_recompra' THEN
        v_motivo := 'template_diferente';
      ELSE
        -- Codex r10 P1-8: as travas de consentimento da vaga ANTES da validação final — chave, piloto, janela e
        -- agenda são lidas DEPOIS de qualquer espera (o destino abaixo as retoma, reentrantes, sem esperar):
        -- desligar o motor ou passar o corte durante a espera não deixa a vaga sair.
        FOR v_tent IN 1..60 LOOP
          BEGIN
            IF NOT pg_catalog.pg_try_advisory_xact_lock(
                     pg_catalog.hashtextextended('wa_consentimento:tel:' || 'ofertas' || ':' || v_vaga.phone_keys[1], 0))
               OR NOT pg_catalog.pg_try_advisory_xact_lock(
                     pg_catalog.hashtextextended('wa_consentimento:cli:' || 'ofertas' || ':' || v_vaga.customer_user_id::text, 0)) THEN
              RAISE EXCEPTION 'consentimento ocupado' USING ERRCODE = 'WT440';
            END IF;
            EXIT;
          EXCEPTION WHEN SQLSTATE 'WT440' THEN
            IF v_tent = 60 THEN
              RAISE EXCEPTION 'whatsapp_template_reservar: consentimento ocupado — tente de novo' USING ERRCODE = '40001';
            END IF;
            PERFORM pg_catalog.pg_sleep(0.01 * v_tent);
          END;
        END LOOP;
        -- Codex D4-r3 L-motor: aqui só as travas do destino (reentrantes); TODA a leitura da vaga (configuração, janela,
        -- agenda, destino, elegibilidade, teto do dia) é whatsapp_disparo_rota_vaga_leitura, na consulta final única
        PERFORM public.whatsapp_disparo_rota_destino(v_vaga.customer_user_id, v_vaga.phone_keys);
      END IF;
      IF v_motivo IS NOT NULL THEN
        v_motivo := 'vaga_recusada:' || v_motivo;
        RAISE EXCEPTION 'reserva recusada' USING ERRCODE = 'WT431';
      END IF;
      UPDATE public.whatsapp_disparo_rota_log AS l
         SET send_id = v_id, atualizado_em = pg_catalog.clock_timestamp()
       WHERE l.id = v_vaga.id;
    END IF;

    -- TODA proposta (motor E 1-toque humano — decisão do founder 2026-12-12) exige o consentimento OFERTAS do
    -- cliente neste telefone, no instante desta reserva (antes do POST e de cada retry, que passa por aqui):
    -- `to` = +55 || chave da tabela única; conversa da chave com cliente (motor: o da vaga); trava
    -- telefone → cliente (serializa com o PARAR em QUALQUER telefone do cliente) e SÓ ENTÃO lê o vigente.
    IF p_origem = 'proposta' THEN
      -- Codex r7 P1-6: a data da chave é uma data CIVIL (2026-99-99 não é outra proposta)
      v_data := NULL;
      IF p_dedupe_key ~ '^proposta:[^:]+:[0-9]{4}-[0-9]{2}-[0-9]{2}$' THEN
        BEGIN
          v_data := pg_catalog.right(p_dedupe_key, 10)::date;
        EXCEPTION WHEN datetime_field_overflow OR invalid_datetime_format THEN
          v_data := NULL;
        END;
      END IF;
      v_chave := public.whatsapp_chave_telefone(p_phone_e164);
      IF v_chave IS NULL OR v_chave !~ '^[0-9]{10,11}$'
         OR pg_catalog.regexp_replace(COALESCE(p_phone_e164, ''), '\D', '', 'g') IS DISTINCT FROM ('55' || v_chave) THEN
        v_motivo := 'destino_divergente';
      ELSE
        SELECT c.phone_key, c.customer_user_id INTO v_ckey, v_cliente FROM public.whatsapp_conversations c
         WHERE c.id = p_conversation_id;
        IF v_ckey IS DISTINCT FROM v_chave
           OR (v_motor AND v_cliente IS DISTINCT FROM v_vaga.customer_user_id) THEN
          v_motivo := 'conversa_divergente';
        ELSIF v_cliente IS NULL THEN
          v_motivo := 'conversa_sem_cliente';
        -- Codex r6 P0-1: a proposta é de UM cliente (dedupe 'proposta:<cliente>:<data>', dedupeKeyProposta) e
        -- só sai na conversa DELE — os preços de A nunca vão para o fio de B, com o consentimento de B.
        ELSIF p_dedupe_key !~ ('^proposta:' || v_cliente::text || ':[0-9]{4}-[0-9]{2}-[0-9]{2}$') THEN
          v_motivo := 'cliente_divergente';
        -- Codex r7 P1-6: ... e é o PRAZO que a mensagem promete: o 2º parâmetro do corpo é o rótulo dela
        -- (formatarPrazoEntrega: 'dd/mm' ou 'amanhã (dd/mm)'), numa janela de 60 dias a partir de hoje (SP) —
        -- trocar só a data da chave, com o mesmo prazo no texto, não compra um 2º POST da mesma proposta.
        ELSIF v_data IS NULL
              OR pg_catalog.to_char(v_data, 'YYYY-MM-DD') IS DISTINCT FROM pg_catalog.right(p_dedupe_key, 10)
              -- Codex D4-r14: a janela [hoje, hoje+60] CEDO (dia do início — recusa antes das travas, sem 40001 sob
              -- contenção) E de novo na consulta final (dia de v_ref): na virada do dia cada uma decide um lado
              OR v_data < v_hoje OR v_data > v_hoje + 60
              OR COALESCE(p_body_params ->> 1, '') NOT IN (pg_catalog.to_char(v_data, 'DD/MM'),
                                                         'amanhã (' || pg_catalog.to_char(v_data, 'DD/MM') || ')') THEN
          v_motivo := 'prazo_divergente';
        -- ... e outra data na chave não compra um 2º POST enquanto o 1º está INCERTO (pode ter saído). Cedo só no
        -- 1-toque (Codex D4-r4 #5: no motor, os motivos da vaga precedem — o classificador do lote depende deles).
        ELSIF NOT v_motor AND EXISTS (SELECT 1 FROM public.whatsapp_template_sends t
                       WHERE pg_catalog.starts_with(t.dedupe_key, 'proposta:' || v_cliente::text || ':')
                         AND t.dedupe_key <> p_dedupe_key
                         AND GREATEST(t.created_at, COALESCE(t.reservado_em, t.created_at)) >= now() - interval '24 hours'
                         AND t.status NOT IN ('sent', 'delivered', 'read')
                         AND NOT (t.status = 'failed' AND t.retry_seguro IS TRUE)) THEN
          v_motivo := 'proposta_incerta_em_voo';
        ELSE
          -- Codex r7 P1-4 / r10 P1-6: trava telefone → cliente; o atendimento pode segurar o cliente e querer ESTE
          -- telefone (troca de telefone: tel(Y) → cli(C) → tel(X)). Não dependemos de quem o Postgres escolhe como
          -- vítima do 40P01: as DUAS travas por TENTATIVA, em subtransação — o cliente ocupado solta o telefone, o
          -- atendimento termina, e só então a reserva as pega (travar abaixo é reentrante, não espera).
          FOR v_tent IN 1..60 LOOP
            BEGIN
              IF NOT pg_catalog.pg_try_advisory_xact_lock(
                       pg_catalog.hashtextextended('wa_consentimento:tel:' || 'ofertas' || ':' || v_chave, 0))
                 OR NOT pg_catalog.pg_try_advisory_xact_lock(
                       pg_catalog.hashtextextended('wa_consentimento:cli:' || 'ofertas' || ':' || v_cliente::text, 0)) THEN
                RAISE EXCEPTION 'consentimento ocupado' USING ERRCODE = 'WT440';
              END IF;
              EXIT;
            EXCEPTION WHEN SQLSTATE 'WT440' THEN
              IF v_tent = 60 THEN
                RAISE EXCEPTION 'whatsapp_template_reservar: consentimento ocupado — tente de novo' USING ERRCODE = '40001';
              END IF;
              PERFORM pg_catalog.pg_sleep(0.01 * v_tent);
            END;
          END LOOP;
          PERFORM private.whatsapp_consentimento_travar('ofertas', v_chave, v_cliente);
          -- Codex D4 #1 / D4-r3: conversa, vigência, pendência, vetos, proposta incerta e tier relidos na consulta final única
        END IF;
      END IF;
      IF v_motivo IS NOT NULL THEN
        v_motivo := 'vaga_recusada:' || v_motivo;
        RAISE EXCEPTION 'proposta sem consentimento' USING ERRCODE = 'WT431';
      END IF;
    END IF;

    -- Codex r6 P0-4 (lacuna do PR-5 atribuída a este PR): o aviso de pedido exige, AGORA (reserva e cada retry),
    -- o consentimento 'status_pedido' do cliente REAL do pedido (dedupe 'status_pedido:<conta>:<pedido>:<estado>')
    -- neste telefone — o atendimento pode ter trocado o telefone do consentimento depois da decisão da edge.
    IF p_origem = 'status_pedido' THEN
      v_chave := public.whatsapp_chave_telefone(p_phone_e164);
      IF v_chave IS NULL OR v_chave !~ '^[0-9]{10,11}$'
         OR pg_catalog.regexp_replace(COALESCE(p_phone_e164, ''), '\D', '', 'g') IS DISTINCT FROM ('55' || v_chave) THEN
        v_motivo := 'destino_divergente';
      -- Codex r7 P0-3: a chave CANÔNICA do único estado que o PR-5 avisa (decisao.ts: ESTADOS = ['faturado']) —
      -- outro sufixo seria uma 2ª reserva (e um 2º POST pago) do mesmo aviso.
      ELSIF p_dedupe_key !~ '^status_pedido:[^:]+:[0-9]+:faturado$' THEN
        v_motivo := 'pedido_ilegivel';
      ELSE
        -- TODAS as linhas vivas do pedido, sem filtrar estado antes da unicidade: cliente único e não nulo, e
        -- todas faturadas — um gêmeo de outro cliente (ou que deixou de ser faturado) recusa.
        -- Codex r8 P1-2: ... e o corpo fala DESTE pedido — o número comercial único das linhas vivas, normalizado
        -- como o PR-5 (decisao.ts: limpo), e o texto canônico do estado. Outro pedido do mesmo cliente não
        -- empresta a chave para repetir o aviso incerto de um 1º.
        -- Codex r9 P1-3: lido, TRAVADO e RELIDO — o pedido pode ser cancelado enquanto a reserva espera a trava
        -- do consentimento (e o retry do 40P01 não reaproveita a leitura de antes). P2-1: a unicidade do número é
        -- sobre o texto JÁ normalizado (PV210 e ' PV210 ' são o mesmo parâmetro no PR-5). Codex r11 P1-6: gêmeo
        -- SEM número não recusa (o PR-5 escolhe entre os não nulos); exige-se UM número não nulo normalizado.
        -- Codex r12 P1-6: número só de espaços é AUSENTE (decisao.ts) — NULLIF(…, '').
        -- Codex r13 P1-4: o \s do JS (decisao.ts) EXPLÍCITO — o do Postgres depende do locale (U+00A0 em C não).
        FOR v_passo IN 1..2 LOOP
          v_cliente2 := public.whatsapp_reserva_pedido_cliente(p_dedupe_key, p_body_params);
          EXIT WHEN v_passo = 2;
          v_cliente := v_cliente2;
          EXIT WHEN v_cliente IS NULL;
          -- Codex r7 P1-4 / r10 P1-6 (idem à proposta): por tentativa, sem depender da vítima do 40P01
          FOR v_tent IN 1..60 LOOP
            BEGIN
              IF NOT pg_catalog.pg_try_advisory_xact_lock(
                       pg_catalog.hashtextextended('wa_consentimento:tel:' || 'status_pedido' || ':' || v_chave, 0))
                 OR NOT pg_catalog.pg_try_advisory_xact_lock(
                       pg_catalog.hashtextextended('wa_consentimento:cli:' || 'status_pedido' || ':' || v_cliente::text, 0)) THEN
                RAISE EXCEPTION 'consentimento ocupado' USING ERRCODE = 'WT440';
              END IF;
              EXIT;
            EXCEPTION WHEN SQLSTATE 'WT440' THEN
              IF v_tent = 60 THEN
                RAISE EXCEPTION 'whatsapp_template_reservar: consentimento ocupado — tente de novo' USING ERRCODE = '40001';
              END IF;
              PERFORM pg_catalog.pg_sleep(0.01 * v_tent);
            END;
          END LOOP;
          PERFORM private.whatsapp_consentimento_travar('status_pedido', v_chave, v_cliente);
        END LOOP;
        IF v_cliente IS NULL OR v_cliente2 IS DISTINCT FROM v_cliente THEN
          v_motivo := 'pedido_sem_cliente';
        END IF;  -- o veto final vem na consulta final única (com o pedido relido de novo)
      END IF;
      IF v_motivo IS NOT NULL THEN
        v_motivo := 'vaga_recusada:' || v_motivo;
        RAISE EXCEPTION 'aviso de pedido sem consentimento' USING ERRCODE = 'WT431';
      END IF;
    END IF;

    -- Codex D4-r4 #1/#2: UM instante de referência, tomado depois de TODAS as travas e antes da consulta final, para
    -- todo predicado temporal da decisão (janela de disparo, agenda, elegibilidade, janela humana, tier 24h, proposta
    -- incerta, teto do dia) E para o dia contábil do contador — o relógio não anda entre um predicado e outro.
    -- Codex D4-r6 #1: as travas de relação da consulta final (as do PLANO, que o PG17 adquire ANTES do snapshot do SPI)
    -- são tomadas AQUI, antes de v_ref — reduz a espera entre v_ref e o snapshot, mas não a elimina (Codex D4-r8): a
    -- garantia é a reconferência contra v_fim depois da consulta final e o uso de v_fim no que se grava. As leituras aninhadas (funções STABLE) usam o snapshot já tomado: esperar nelas não descasa estado e instante.
    -- Codex D4-r7: EXECUTE (planejado a CADA chamada: o planejador abre e trava também os ÍNDICES dessas tabelas) e
    -- com o log da vaga (o tipo de v_vaga.id é resolvido na preparação da consulta final)
    EXECUTE $locks$
      SELECT 1
        FROM public.route_disparo_config,
             public.company_config,
             public.whatsapp_conversations,
             public.whatsapp_template_sends,
             public.whatsapp_disparo_rota_log,
             public.route_calendar_override,
             public.route_schedule
       LIMIT 0
    $locks$;
    v_ref := pg_catalog.clock_timestamp();
    -- Codex D4-r3: a autorização INTEIRA numa ÚNICA consulta, depois de TODAS as travas (um snapshot) — a vaga do motor
    -- relida, o veto final (consentimento, pendências, vetos), o pedido do aviso relido, a proposta incerta, o tier Meta
    -- (a MESMA contagem do motor; a própria tentativa fora da conta; destinatário = chave CANÔNICA: a da conversa, sem
    -- conversa a 1ª candidata) e a configuração do teto diário. O contador só muda sob a trava global (já tomada).
    SELECT CASE WHEN p_origem = 'status_pedido' THEN public.whatsapp_reserva_pedido_cliente(p_dedupe_key, p_body_params) END,
           CASE p_origem
             -- sem cliente/chave resolvidos (só se um ramo acima faltar) recusa — nunca erro fora do WT431
             WHEN 'proposta' THEN CASE WHEN v_cliente IS NULL OR v_chave IS NULL THEN 'conversa_sem_cliente'
               -- Codex D4-r5 #2: o prazo [hoje, hoje+60] pelo dia de v_ref (a virada do dia na espera recusa)
               WHEN v_data IS NULL OR v_data < (v_ref AT TIME ZONE 'America/Sao_Paulo')::date
                    OR v_data > (v_ref AT TIME ZONE 'America/Sao_Paulo')::date + 60 THEN 'prazo_divergente'
               ELSE COALESCE(
               CASE WHEN v_motor THEN public.whatsapp_disparo_rota_vaga_leitura(v_vaga.id, p_template_nome,
                                                                                 p_conversation_id, p_dedupe_key, v_ref) END,
               -- 'amanhã (dd/mm)' só vale se a entrega É o dia seguinte ao da decisão (v_ref): a tela aberta na véspera
               -- mandava "amanhã (22/12)" no próprio dia 22. Depois da vaga — no motor os motivos dela precedem.
               CASE WHEN p_body_params ->> 1 = 'amanhã (' || pg_catalog.to_char(v_data, 'DD/MM') || ')'
                         AND v_data <> (v_ref AT TIME ZONE 'America/Sao_Paulo')::date + 1 THEN 'prazo_divergente' END,
               -- 1-toque: dia sem entrega recusa AQUI também (antes só o navegador barrava — build antigo prometia sábado).
               -- MESMA regra de semEntregaAmanha (src/lib/whatsapp/route-schedule.ts): dia cancelado, ou sábado/domingo sem
               -- rota SEMANAL ativa (a diária não conta: não entrega no fim de semana). O motor já confere na vaga.
               CASE WHEN NOT v_motor
                         AND (EXISTS (SELECT 1 FROM public.route_calendar_override o
                                       WHERE o.data = v_data AND o.cancela_rota IS TRUE)
                              OR (pg_catalog.date_part('dow', v_data)::integer IN (0, 6)
                                  AND NOT EXISTS (SELECT 1 FROM public.route_schedule s
                                                   WHERE s.is_daily IS NOT TRUE AND s.ativo IS TRUE
                                                     AND s.weekday = pg_catalog.date_part('dow', v_data)::integer)))
                    THEN 'sem_entrega' END,
               public.whatsapp_reserva_veto_final('ofertas', p_conversation_id, v_chave, v_cliente, v_motor, v_ref),
               CASE WHEN EXISTS (SELECT 1 FROM public.whatsapp_template_sends t
                                  WHERE pg_catalog.starts_with(t.dedupe_key, 'proposta:' || v_cliente::text || ':')
                                    AND t.dedupe_key <> p_dedupe_key
                                    AND GREATEST(t.created_at, COALESCE(t.reservado_em, t.created_at)) >= v_ref - interval '24 hours'
                                    AND t.status NOT IN ('sent', 'delivered', 'read')
                                    AND NOT (t.status = 'failed' AND t.retry_seguro IS TRUE))
                    THEN 'proposta_incerta_em_voo' END) END
             WHEN 'status_pedido' THEN CASE WHEN v_cliente IS NULL OR v_chave IS NULL THEN 'pedido_sem_cliente'
               ELSE public.whatsapp_reserva_veto_final('status_pedido', p_conversation_id, v_chave, v_cliente, false, v_ref) END
             ELSE public.whatsapp_reserva_gate_destino(public.whatsapp_chave_telefone(p_phone_e164), p_conversation_id, NULL, true)
           END,
           r.meta_tier_cap, tr.total, tr.contado, cfg.key IS NOT NULL, cfg.value, tr.contado_ate, r.disparo_corte
      INTO v_cliente2, v_motivo, v_cap, v_total, v_contado, v_cfg_existe, v_cfg, v_contado_ate, v_corte_disparo
      FROM (SELECT 1) AS um
      LEFT JOIN public.route_disparo_config r ON r.id
      LEFT JOIN LATERAL public.whatsapp_tier_24h(
             pg_catalog.array_remove(ARRAY[COALESCE(
               (SELECT c.phone_key FROM public.whatsapp_conversations c WHERE c.id = p_conversation_id),
               (public.whatsapp_phone_candidates(p_phone_e164))[1])], NULL),
             p_dedupe_key, v_ref) tr ON p_origem IN ('proposta', 'rota')
      LEFT JOIN public.company_config cfg ON cfg.key = 'whatsapp_template_teto_diario';
    -- Codex D4-r8: entre v_ref e o snapshot pode haver espera (trava de catálogo/índice, VACUUM…). As fronteiras em que
    -- o instante ANTERIOR é PERMISSIVO são reconferidas contra v_fim (≥ o instante do snapshot), em CÁLCULO PURO sobre o
    -- que a consulta final leu (nenhuma leitura nova de estado): a inclusão do próprio destino no tier vencida até v_fim
    -- deixa de dispensá-lo (o total lido, que ainda o conta, decide — conservador); o corte da janela de disparo do
    -- motor atravessado; e a virada do dia (SP) na proposta (prazo, rota de amanhã). Os demais predicados temporais com
    -- o instante anterior só recusam a mais (janela humana, cadência, supressão, tier total, proposta incerta).
    v_fim := pg_catalog.clock_timestamp();
    IF v_contado AND (v_contado_ate IS NULL OR v_contado_ate <= v_fim) THEN
      v_contado := false;
    END IF;
    IF v_motivo IS NULL AND v_motor
       AND ((v_fim AT TIME ZONE 'America/Sao_Paulo')::time >= v_corte_disparo OR v_corte_disparo IS NULL) THEN
      v_motivo := 'fora_da_janela';
    END IF;
    IF v_motivo IS NULL AND p_origem = 'proposta'
       AND (v_fim AT TIME ZONE 'America/Sao_Paulo')::date <> (v_ref AT TIME ZONE 'America/Sao_Paulo')::date THEN
      v_motivo := 'prazo_divergente';
    END IF;
    -- Codex D4-r10 #2: nas demais origens, a virada do dia entre v_ref e v_fim não autoriza (o estado lido pode ser de
    -- um dia e a capacidade do outro): recusa RETENTÁVEL (savepoint desfaz o claim) — nunca 40001 nem terminal.
    -- Motivo PRÓPRIO (WT432 ⇒ 'virada_do_dia'): antes saía como WT429 e a edge dizia "teto diário atingido".
    IF v_motivo IS NULL AND p_origem <> 'proposta'
       AND (v_fim AT TIME ZONE 'America/Sao_Paulo')::date <> (v_ref AT TIME ZONE 'America/Sao_Paulo')::date THEN
      RAISE EXCEPTION 'virada do dia durante a decisão' USING ERRCODE = 'WT432';
    END IF;
    IF p_origem = 'status_pedido' AND v_cliente2 IS DISTINCT FROM v_cliente THEN
      v_motivo := 'pedido_sem_cliente';
    END IF;
    IF v_motivo IS NOT NULL THEN
      v_motivo := 'vaga_recusada:' || v_motivo;
      RAISE EXCEPTION 'reserva recusada na consulta final' USING ERRCODE = 'WT431';
    END IF;
    IF p_origem IN ('proposta', 'rota') THEN
      IF v_cap IS NULL THEN
        RAISE EXCEPTION 'route_disparo_config.meta_tier_cap ausente — nada reservado' USING ERRCODE = '22023';
      END IF;
      IF NOT v_contado AND v_total >= v_cap THEN
        v_motivo := 'cap_meta';
        RAISE EXCEPTION 'tier cheio' USING ERRCODE = 'WT431';
      END IF;
    END IF;
    -- o teto do dia da MESMA consulta (o do início foi só a recusa cedo): ausente = 200; inválido = erro
    IF NOT v_cfg_existe THEN
      v_teto := 200;
    ELSIF v_cfg IS NULL OR pg_catalog.btrim(v_cfg) !~ '^[0-9]{1,6}$' OR pg_catalog.btrim(v_cfg)::integer <= 0 THEN
      RAISE EXCEPTION 'whatsapp_template_teto_diario inválido em company_config' USING ERRCODE = '22023';
    ELSE
      v_teto := pg_catalog.btrim(v_cfg)::integer;
    END IF;

    -- O dia contábil é o do instante da reserva, depois do claim (não o início da transação).
    -- Codex D4-r9: o LIMITE SUPERIOR da decisão (v_fim ≥ o instante do snapshot) — reservado_em alimenta a contagem
    -- do tier, a proposta incerta e a cadência das PRÓXIMAS decisões (conservador: conta até mais tarde), e o dia do
    -- contador é o mais tardio possível (a virada do dia na espera debita o dia NOVO, em toda origem)
    v_instante := v_fim;
    UPDATE public.whatsapp_template_sends AS s SET reservado_em = v_instante WHERE s.id = v_id;

    INSERT INTO public.whatsapp_template_teto_diario AS t (dia, reservas)
    VALUES ((v_instante AT TIME ZONE 'America/Sao_Paulo')::date, 1)
    ON CONFLICT (dia) DO UPDATE SET reservas = t.reservas + 1
     WHERE t.reservas < v_teto
    RETURNING t.reservas INTO v_n;

    IF v_n IS NULL THEN  -- o WHERE do upsert recusou: o contador já está no teto
      RAISE EXCEPTION 'teto diário de template atingido' USING ERRCODE = 'WT429';
    END IF;
  EXCEPTION
    WHEN SQLSTATE 'WT429' THEN
      -- o savepoint do bloco desfez a reserva (INSERT novo ou claim do 'failed', com token e erro)
      RETURN QUERY SELECT 'teto_excedido'::text, NULL::uuid, NULL::text, NULL::uuid;
      RETURN;
    WHEN SQLSTATE 'WT432' THEN
      -- idem: o savepoint desfez a reserva; nada autorizado, e repetir em seguida é seguro (dia novo, estado novo)
      RETURN QUERY SELECT 'virada_do_dia'::text, NULL::uuid, NULL::text, NULL::uuid;
      RETURN;
    WHEN SQLSTATE 'WT431' THEN
      -- idem: claim e consumo da vaga desfeitos; nada autorizado
      RETURN QUERY SELECT v_motivo, NULL::uuid, NULL::text, NULL::uuid;
      RETURN;
  END;

  RETURN QUERY SELECT 'reservado'::text, v_id, 'queued'::text, v_token;
END
$function$;

REVOKE ALL ON FUNCTION public.whatsapp_template_reservar(text,text,uuid,text,jsonb,text,uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_template_reservar(text,text,uuid,text,jsonb,text,uuid) TO service_role;

-- PÓS: corpo novo vivo, SECURITY DEFINER com o search_path fechado e ACL fechado (PUBLIC, anon e authenticated sem EXECUTE; service_role com)
DO $pos$
DECLARE v_oid regprocedure := to_regprocedure('public.whatsapp_template_reservar(text,text,uuid,text,jsonb,text,uuid)');
BEGIN
  IF (SELECT md5(p.prosrc) FROM pg_catalog.pg_proc p WHERE p.oid = v_oid) IS DISTINCT FROM '08200defcd602e73f67dcb346f752411' THEN
    RAISE EXCEPTION 'PÓS FALHOU: corpo de whatsapp_template_reservar diferente do esperado';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_proc p
                  WHERE p.oid = v_oid AND p.prosecdef AND p.provolatile = 'v'
                    AND p.proconfig = ARRAY['search_path=pg_catalog, pg_temp']) THEN
    RAISE EXCEPTION 'PÓS FALHOU: SECURITY DEFINER/search_path/volatilidade de whatsapp_template_reservar';
  END IF;
  IF has_function_privilege('anon', v_oid, 'EXECUTE') OR has_function_privilege('authenticated', v_oid, 'EXECUTE')
     OR has_function_privilege('public', v_oid, 'EXECUTE') OR NOT has_function_privilege('service_role', v_oid, 'EXECUTE') THEN
    RAISE EXCEPTION 'PÓS FALHOU: ACL de whatsapp_template_reservar';
  END IF;
END
$pos$;
