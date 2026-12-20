-- ============================================================================================
-- 20261213120000 · Canal WhatsApp PR-6 — motor de disparo por rota (DORMENTE) [money-path]
-- Spec: docs/superpowers/specs/2026-12-11-whatsapp-pr6-motor-disparo-rota-design.md
-- Prova: db/test-whatsapp-disparo-rota.sh (PG17 + falsificação)
--
-- O QUE CRIA (tudo novo, nada recriado):
--   · whatsapp_disparo_rota_config — 1 linha: chave `envio_ativo` (DESLIGADA), piloto
--     (`modo_geral` false + `piloto_clientes` vazio), teto por dia, supressão e cadência.
--     Só o SQL Editor (founder) escreve: sem policy de escrita e sem GRANT de escrita a
--     anon/authenticated.
--   · whatsapp_disparo_rota_log — ledger de decisão por cliente (simulado/travado/pulado/adiado/
--     reservado/enviado/falhou/incerto). 1 writer: a edge whatsapp-disparo-rota (service_role).
--   · whatsapp_disparo_rota_elegibilidade(...) — supressão por compra (universo CANÔNICO de venda),
--     cadência de proposta (manual 1-toque OU motor), opt-out e janela de 24h aberta. 1 linha por
--     cliente pedido: ausência de sinal nunca some com o cliente.
--   · whatsapp_disparo_rota_reservar(...) — o PORTÃO do envio. Sob trava advisory, só reserva com
--     chave ligada + template ativo + cliente no piloto + consentimento OFERTAS vigente e dono inequívoco
--     do telefone + elegibilidade revalidada no instante + folga no tier Meta (destinatário único em 24h,
--     qualquer template) e no teto do dia. Com a chave desligada NADA reserva, mesmo que a edge tenha bug.
--   · cron `whatsapp-disparo-rota` 09:00 e 12:00 BRT, com timeout_milliseconds explícito.
--     Dormente ⇒ a edge só SIMULA e grava o porquê.
--   · helpers: whatsapp_phone_candidates (variantes com/sem o 9), whatsapp_disparo_rota_destino
--     (consentimento + dono do TELEFONE, inclusive em profiles) e whatsapp_tier_24h (destinatários únicos).
--
--   CONSENTIMENTO = a TABELA ÚNICA do #4609 (20261212090435, decisão do founder 2026-12-12). Este arquivo
--   NÃO cria coluna, tabela, trigger nem dedupe de consentimento: grava e lê só por ela.
--   · whatsapp_chave_telefone(text) — a chave da conversa. BR = private.whatsapp_consentimento_chave (o
--     número nacional EXATO, sem a variante do 9 — a MESMA chave de whatsapp_consentimentos.phone_key, então
--     o `to` (+55 || chave) e a consulta de consentimento usam a mesma chave). DDI explícito ≠ 55 =
--     '+dígitos' (conversa de estrangeiro; nunca recebe marketing). Espelho TS: waChaveTelefone.
--   · whatsapp_inbound_registrar(...) — o inbound numa TRANSAÇÃO por telefone (trava advisory):
--     find-or-create da conversa, dedupe da mensagem, opt_in_status da conversa e a mensagem; e na
--     tabela única: OFERTAS (texto exato, conversa em opt_in) = aceite 'inbound_palavra' com wa_message_id;
--     PARAR (texto OU legenda de mídia) = revogação 'inbound_parar' com wa_message_id, nas duas finalidades.
--     A edge whatsapp-inbound só chama isto e devolve 5xx se falhar (a Meta reentrega). Só service_role.
--
-- O QUE RECRIA (função VIVA — PRE trava e confere o corpo de prod antes):
--   · whatsapp_template_reservar (20261114210026) — a reserva comum de TODO template pago passa a:
--     (a) pegar a MESMA trava advisory do portão do motor (serializa motor × 1-toque × status);
--     (b) para origem de marketing ('proposta','rota') conferir o tier Meta com a MESMA contagem do
--         motor (whatsapp_tier_24h) — destinatário novo além do teto ⇒ 'cap_meta', nada reservado;
--     (c) TODA origem 'proposta' (motor E 1-toque humano — decisão do founder 2026-12-12) exige, no
--         instante do POST e de cada retry: `to` = +55 || chave, conversa da chave com cliente, e
--         private.whatsapp_consentimento_travar('ofertas', chave, cliente) seguido de
--         whatsapp_consentimento_vigente(to, 'ofertas', cliente) — a trava serializa com o PARAR;
--     (d) proposta AUTOMÁTICA (origem 'proposta' sem autor humano = service_role) só sai consumindo a
--         vaga viva do motor pela dedupe_key: relê chave, piloto, template, consentimento/dono do
--         telefone e confere conversa e destino contra a phone_key da vaga, a JANELA de disparo
--         (route_disparo_config) e a AGENDA (rota ATIVA em hoje+1: data, agenda semanal e override)
--         no instante do POST. Assinatura, retorno e ACL IGUAIS.
--
-- ORDEM DE DEPLOY: exige 20261212090435 (consentimento único) aplicada — o PRE aborta sem ela. Edges
-- `whatsapp-disparo-rota` e `whatsapp-send-template` publicadas ANTES desta migration (senão o cron bate
-- 404 — inócuo, mas é ruído em net._http_response). A edge `whatsapp-inbound` vai DEPOIS: ela chama
-- whatsapp_inbound_registrar (antes da migration, 5xx e a Meta reentrega — nada se perde, nada se registra).
-- Caminho: `bun run db:aplicar` (o executor dá a transação — por isso SEM BEGIN/COMMIT aqui).
-- Idempotente: re-aplicar é seguro (IF NOT EXISTS, ON CONFLICT DO NOTHING, cron por nome).
-- ============================================================================================

-- TRAVA antes de ler (database.md §4): o ALTER para o MESMO valor pega o lock da linha de pg_proc da
-- função VIVA que este arquivo recria — um CREATE concorrente espera esta transação e falha.
ALTER FUNCTION public.whatsapp_template_reservar(text,text,uuid,text,jsonb,text,uuid) SET search_path = pg_catalog, pg_temp;

-- PRE: o que este arquivo LÊ tem de existir na forma que ele espera; funções deste arquivo, se já
-- existirem, têm de ser ESTE corpo (outra sessão com corpo diferente ⇒ aborta, nada é sobrescrito).
-- A reserva comum TEM de existir e ser o corpo de 20261114210026 (repo, ou o de prod: o mesmo sem os
-- comentários, medido por psql-ro em 11/12) — ou já ESTE corpo (re-aplicação).
DO $pre$
DECLARE
  f record;
BEGIN
  IF (SELECT count(*) FROM information_schema.columns
       WHERE table_schema = 'public'
         AND (table_name, column_name) IN (
           ('whatsapp_templates', 'nome'), ('whatsapp_templates', 'ativo'),
           ('whatsapp_template_sends', 'dedupe_key'), ('whatsapp_template_sends', 'status'),
           ('whatsapp_template_sends', 'retry_seguro'), ('whatsapp_template_sends', 'phone_e164'),
           ('whatsapp_template_sends', 'created_at'), ('whatsapp_template_sends', 'reservado_em'),
           ('whatsapp_template_sends', 'conversation_id'), ('whatsapp_template_sends', 'origem'),
           ('whatsapp_template_sends', 'disparado_por'), ('whatsapp_template_sends', 'tentativa_id'),
           ('whatsapp_template_sends', 'wa_message_id'), ('whatsapp_template_sends', 'body_params'),
           ('whatsapp_template_sends', 'template_nome'), ('whatsapp_template_sends', 'erro'),
           ('whatsapp_template_teto_diario', 'reservas'), ('company_config', 'value'),
           ('profiles', 'user_id'), ('profiles', 'phone'),
           ('whatsapp_conversations', 'customer_user_id'), ('whatsapp_conversations', 'opt_in_status'),
           ('whatsapp_conversations', 'last_inbound_at'), ('whatsapp_conversations', 'phone_key'),
           ('whatsapp_conversations', 'legal_hold'),
           ('whatsapp_conversations', 'phone_e164'), ('whatsapp_conversations', 'contact_name'),
           ('whatsapp_conversations', 'assigned_operator_id'), ('whatsapp_conversations', 'status'),
           ('whatsapp_conversations', 'last_message_at'),
           ('whatsapp_messages', 'conversation_id'), ('whatsapp_messages', 'wa_message_id'),
           ('whatsapp_messages', 'direction'), ('whatsapp_messages', 'type'), ('whatsapp_messages', 'body'),
           ('whatsapp_messages', 'media_id'), ('whatsapp_messages', 'wa_timestamp'),
           ('carteira_assignments', 'customer_user_id'), ('carteira_assignments', 'owner_user_id'),
           ('route_disparo_config', 'meta_tier_cap'),
           ('route_disparo_config', 'disparo_inicio'), ('route_disparo_config', 'disparo_corte'),
           ('route_calendar_override', 'data'), ('route_calendar_override', 'cancela_rota'),
           ('route_schedule', 'weekday'), ('route_schedule', 'is_daily'), ('route_schedule', 'ativo'),
           ('sales_orders', 'customer_user_id'), ('sales_orders', 'status'), ('sales_orders', 'deleted_at'),
           ('sales_orders', 'order_date_kpi'), ('sales_orders', 'created_at'),
           -- decisão B: a 1ª recepção (created_at) e o bruto do webhook (prontidão)
           ('whatsapp_messages', 'created_at'), ('whatsapp_webhook_events', 'payload'),
           ('whatsapp_webhook_events', 'received_at'))) <> 55 THEN
    RAISE EXCEPTION 'PRE FALHOU: falta coluna que o motor lê (templates/sends/conversas/mensagens/carteira/rota/sales_orders/profiles)';
  END IF;
  -- O consentimento é a TABELA ÚNICA (20261212090435): sem ela nada aqui grava aceite/revogação nem decide
  -- marketing. Assinaturas congeladas pelo #4609 (to_regprocedure: NULL em vez de erro).
  IF to_regclass('public.whatsapp_consentimentos') IS NULL
     OR to_regclass('public.whatsapp_consentimento_revogacoes') IS NULL
     OR to_regprocedure('public.whatsapp_consentimento_vigente(text,text,uuid)') IS NULL
     OR to_regprocedure('private.whatsapp_consentimento_travar(text,text,uuid)') IS NULL
     OR to_regprocedure('private.whatsapp_consentimento_chave(text)') IS NULL
     OR to_regprocedure('private.whatsapp_consentimento_revogado(text,text,uuid,timestamp with time zone)') IS NULL
     OR to_regprocedure('private.whatsapp_consentimento_variantes(text)') IS NULL THEN
    RAISE EXCEPTION 'PRE FALHOU: consentimento único (20261212090435) ausente — aplique-o antes';
  END IF;
  -- o inbound decide PARAR pela MESMA função que o push da vendedora usa (20260604130000)
  IF to_regprocedure('public.wa_is_stop_keyword(text)') IS NULL THEN
    RAISE EXCEPTION 'PRE FALHOU: public.wa_is_stop_keyword(text) ausente';
  END IF;
  -- a conversa nasce/acha pela phone_key única (find-or-create com ON CONFLICT) e a dedupe é pela wa_message_id
  IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_index i WHERE i.indrelid = 'public.whatsapp_conversations'::regclass
                    AND i.indisunique AND i.indpred IS NULL
                    AND i.indkey::text = (SELECT a.attnum::text FROM pg_catalog.pg_attribute a
                                           WHERE a.attrelid = i.indrelid AND a.attname = 'phone_key'))
     OR NOT EXISTS (SELECT 1 FROM pg_catalog.pg_index i WHERE i.indrelid = 'public.whatsapp_messages'::regclass
                    AND i.indisunique AND i.indpred IS NULL
                    AND i.indkey::text = (SELECT a.attnum::text FROM pg_catalog.pg_attribute a
                                           WHERE a.attrelid = i.indrelid AND a.attname = 'wa_message_id')) THEN
    RAISE EXCEPTION 'PRE FALHOU: falta o índice único de whatsapp_conversations.phone_key ou whatsapp_messages.wa_message_id';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.whatsapp_templates WHERE nome = 'colacor_proposta_recompra') THEN
    RAISE EXCEPTION 'PRE FALHOU: template colacor_proposta_recompra ausente (seed do PR-1)';
  END IF;
  -- decisão B mudou duas assinaturas: a antiga ainda no banco viraria uma sobrecarga órfã (e o registrar de 7
  -- parâmetros, sem p_admitir, transicionaria positivo de lote recusado)
  IF to_regprocedure('public.whatsapp_inbound_registrar(text,text,text,text,text,timestamp with time zone,text)') IS NOT NULL
     OR to_regprocedure('public.whatsapp_disparo_rota_elegibilidade(uuid[],timestamp with time zone,integer,integer)') IS NOT NULL THEN
    RAISE EXCEPTION 'PRE FALHOU: assinatura antiga do registrar (7) ou da elegibilidade (4) presente — outra versão do PR-6?';
  END IF;
  FOR f IN
    SELECT x.alvo, x.aceitos, x.exigida, p.prosrc
      FROM (VALUES ('public.whatsapp_chave_telefone(text)', ARRAY['9e6135730549357aa0413fcf95b6e116'], false),
                   ('public.whatsapp_inbound_registrar(text,text,text,text,text,timestamp with time zone,text,boolean)', ARRAY['3ab0436eb5907ae938339971b41867df'], false),
                   ('public.whatsapp_vinculos_largos(text)', ARRAY['642f07eb91730ee3a2c7e5112810a39c'], false),
                   ('public.whatsapp_inbound_corte(text[],uuid[])', ARRAY['53f9fa385a595f7c858b5c2e40f189f6'], false),
                   ('public.whatsapp_inbound_pendencia_linha(text)', ARRAY['ecc7d5946f0fcee8fe07094adddd8e2c'], false),
                   ('public.whatsapp_inbound_itens(jsonb)', ARRAY['91e92f274911afced1fc9da0f1becb03'], false),
                   ('public.whatsapp_inbound_msg_valida(jsonb)', ARRAY['739952da4ef00f6effc823686e69ca71'], false),
                   ('public.whatsapp_inbound_eh_parada(jsonb)', ARRAY['b81d4916aee64db379523268026d2911'], false),
                   ('public.whatsapp_inbound_paradas_do_bruto()', ARRAY['23b8d2d2752e19ce69f41085bf88afc8'], false),
                   ('public.whatsapp_inbound_linha_descoberta(text)', ARRAY['83685d726dca7381f40c856baf827324'], false),
                   ('public.whatsapp_inbound_pendencia_cliente(uuid)', ARRAY['67607980099eaa49f8315cf4742c5e33'], false),
                   ('public.whatsapp_inbound_pendencia(text)', ARRAY['9d87c6853ed602dd5fa21acc6a86d643'], false),
                   ('public.whatsapp_inbound_reconciliar(timestamp with time zone,boolean)', ARRAY['e9d3fb13e4e05bad7d78bac0cab82bc9'], false),
                   ('public.whatsapp_messages_guarda_evidencia()', ARRAY['78c8279a190a2b7b8bf936ccfbe31bc2'], false),
                   ('public.whatsapp_conversations_guarda_evidencia()', ARRAY['0bab685f0f12306e08829c63464fb31e'], false),
                   ('public.whatsapp_phone_candidates(text)', ARRAY['e4ddd1e0d5c321946cdd1dbdd8e07ce2'], false),
                   ('public.whatsapp_tier_24h(text[],text,timestamptz)', ARRAY['c2d938d791d0c5201599bc12638a296b'], false),
                   ('public.whatsapp_disparo_rota_destino(uuid,text[])', ARRAY['0e3e524573869620728513a4753b8d76'], false),
                   ('public.whatsapp_disparo_rota_destino_leitura(uuid,text[],timestamptz)', ARRAY['82fd99220f13c36ff39213c18eb354e7'], false),
                   ('public.whatsapp_reserva_veto_final(text,uuid,text,uuid,boolean,timestamptz)', ARRAY['d935239792a273de81540f75eb488673'], false),
                   ('public.whatsapp_inbound_mesma_linha(text,text)', ARRAY['524c1de6bd99d4d40f98394a86afbeb2'], false),
                   ('public.whatsapp_reserva_gate_destino(text,uuid,uuid,boolean)', ARRAY['d4c83fece0b1e6b6dcce28fbc8a9dd7a'], false),
                   ('public.whatsapp_disparo_rota_vaga_leitura(uuid,text,uuid,text,timestamptz)', ARRAY['d1ed7ec6767a151afc3672753da05b09'], false),
                   ('public.whatsapp_reserva_pedido_cliente(text,jsonb)', ARRAY['ab59483a4e81dca37ecfa6d87e33de10'], false),
                   ('public.whatsapp_disparo_rota_elegibilidade(uuid[],timestamp with time zone,integer,integer,text)', ARRAY['8ee01e167d36b84bdd61a9a299d32124'], false),
                   ('public.whatsapp_disparo_rota_reservar(uuid,date,uuid,text,text[])', ARRAY['33f4dd3c752584f8ee7d2a420dedb035'], false),
                   ('public.whatsapp_template_reservar(text,text,uuid,text,jsonb,text,uuid)',
                    ARRAY['7d969cca83050a22427cd1781864b72d', '973bc4d71d0fcc7af69f97e99c9fd414', '9bfb70a38b0701b73d5e6c89abd3758f'], true)) x(alvo, aceitos, exigida)
      LEFT JOIN pg_catalog.pg_proc p ON p.oid = to_regprocedure(x.alvo)
  LOOP
    IF f.exigida AND f.prosrc IS NULL THEN
      RAISE EXCEPTION 'PRE FALHOU: % ausente (a reserva comum do PR-1 tem de existir)', f.alvo;
    END IF;
    IF f.prosrc IS NOT NULL AND NOT (md5(f.prosrc) = ANY (f.aceitos)) THEN
      RAISE EXCEPTION 'PRE FALHOU: % já existe com OUTRO corpo (md5 %) — outra sessão?', f.alvo, md5(f.prosrc);
    END IF;
  END LOOP;
END
$pre$;

-- ── 1. Config (1 linha) ─────────────────────────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS public.whatsapp_disparo_rota_config (
  id                     boolean PRIMARY KEY DEFAULT true CHECK (id),
  envio_ativo            boolean NOT NULL DEFAULT false,
  modo_geral             boolean NOT NULL DEFAULT false,
  piloto_clientes        uuid[]  NOT NULL DEFAULT '{}',
  max_envios_dia         integer NOT NULL DEFAULT 5  CHECK (max_envios_dia BETWEEN 0 AND 1000),
  supressao_compra_dias  integer NOT NULL DEFAULT 7  CHECK (supressao_compra_dias BETWEEN 0 AND 90),
  cadencia_proposta_dias integer NOT NULL DEFAULT 14 CHECK (cadencia_proposta_dias BETWEEN 1 AND 180),
  updated_at             timestamptz NOT NULL DEFAULT now(),
  -- Prontidão do inbound (decisão B, spec 2026-12-19 §6): a edge ANTIGA pode ter gravado sem fato a partir daqui;
  -- nenhum template pago reserva enquanto o founder não rodar whatsapp_inbound_reconciliar com sucesso.
  inbound_desde          timestamptz NOT NULL DEFAULT now(),
  inbound_reconciliado_em timestamptz,
  -- NULL no array faria `cliente = ANY(piloto)` dar NULL — e NULL não pode decidir quem recebe.
  CONSTRAINT wdrc_piloto_sem_nulo CHECK (array_position(piloto_clientes, NULL) IS NULL)
);
INSERT INTO public.whatsapp_disparo_rota_config (id) VALUES (true) ON CONFLICT (id) DO NOTHING;
COMMENT ON TABLE public.whatsapp_disparo_rota_config IS
  'PR-6 Canal WhatsApp: chave e piloto do motor de disparo por rota. Nasce DESLIGADO. Liga no SQL Editor '
  '(founder): envio_ativo=true + piloto_clientes (ou modo_geral). O portão whatsapp_disparo_rota_reservar '
  'relê esta linha a cada envio.';

ALTER TABLE public.whatsapp_disparo_rota_config ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "wdrc_staff_read" ON public.whatsapp_disparo_rota_config;
CREATE POLICY "wdrc_staff_read" ON public.whatsapp_disparo_rota_config FOR SELECT TO authenticated
  USING (EXISTS (SELECT 1 FROM public.user_roles ur
                  WHERE ur.user_id = (SELECT auth.uid()) AND ur.role IN ('employee','master')));
-- service_role entra no REVOKE: o default do Supabase dá ALL a ele, e GRANT é aditivo (matriz MÍNIMA).
REVOKE ALL ON public.whatsapp_disparo_rota_config FROM PUBLIC, anon, authenticated, service_role;
GRANT SELECT ON public.whatsapp_disparo_rota_config TO authenticated;
GRANT SELECT ON public.whatsapp_disparo_rota_config TO service_role;

-- ── 2. Ledger de decisões ───────────────────────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS public.whatsapp_disparo_rota_log (
  id               uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  execucao_id      uuid NOT NULL,
  criado_em        timestamptz NOT NULL DEFAULT now(),
  -- Codex D4-r11 #2: limite SUPERIOR imutável da decisão do portão (clock_timestamp() no INSERT, depois de todas as
  -- leituras) — conta a vaga no tier e na cadência; criado_em (início da transação) é o limite INFERIOR (dispensa)
  decidido_ate     timestamptz NOT NULL DEFAULT clock_timestamp(),
  atualizado_em    timestamptz NOT NULL DEFAULT now(),
  data_rota        date NOT NULL,
  customer_user_id uuid NOT NULL,
  decisao          text NOT NULL CHECK (decisao IN
                     ('simulado','travado','pulado','adiado','reservado','enviado','falhou','incerto')),
  motivo           text NOT NULL CHECK (length(motivo) BETWEEN 1 AND 500),
  dedupe_key       text,
  phone_key        text,   -- telefone canônico (nacional, só dígitos) da vaga: o tier conta destinatário
  phone_keys       text[], -- todas as variantes do destino (a 1ª = phone_key): a reserva final reconfere nelas
  send_id          uuid,   -- o whatsapp_template_sends que CONSUMIU a vaga (gravado pela reserva comum)
  rota_cidade      text,   -- a linha de route_schedule (city, uf, CRUS) que pôs o cliente na fila — 1 escritor:
  rota_uf          text,   -- o motor, antes do POST; a reserva final exige essa cidade ATIVA para a rota (r6 P1-8)
  conversation_id  uuid,
  orcamento_id     uuid,
  detalhe          jsonb NOT NULL DEFAULT '{}'::jsonb,
  CONSTRAINT wdrl_vaga_tem_dedupe CHECK (decisao NOT IN ('reservado','enviado','incerto')
                                          OR (dedupe_key IS NOT NULL AND phone_key IS NOT NULL
                                              AND phone_keys IS NOT NULL AND phone_keys[1] = phone_key))
);
-- Uma vaga VIVA por dedupe_key (cliente×rota): dois workers nunca seguram a mesma.
CREATE UNIQUE INDEX IF NOT EXISTS uq_wdrl_vaga_viva ON public.whatsapp_disparo_rota_log (dedupe_key)
  WHERE decisao IN ('reservado','enviado','incerto');
CREATE INDEX IF NOT EXISTS idx_wdrl_cliente ON public.whatsapp_disparo_rota_log (customer_user_id, criado_em DESC);
CREATE INDEX IF NOT EXISTS idx_wdrl_execucao ON public.whatsapp_disparo_rota_log (execucao_id);
CREATE INDEX IF NOT EXISTS idx_wdrl_vagas ON public.whatsapp_disparo_rota_log (decidido_ate)
  WHERE decisao IN ('reservado','enviado','incerto');
COMMENT ON TABLE public.whatsapp_disparo_rota_log IS
  'PR-6 Canal WhatsApp: 1 linha por decisão do motor sobre um cliente (por que enviou / não enviou). '
  'Writer único: edge whatsapp-disparo-rota (service_role); a vaga nasce pelo whatsapp_disparo_rota_reservar.';

ALTER TABLE public.whatsapp_disparo_rota_log ENABLE ROW LEVEL SECURITY;
-- O ledger guarda telefone integral (phone_key/destino) de clientes de TODAS as carteiras: só master lê
-- (a Onda D restringiu o contato à carteira; employee fora dela não pode ver por aqui).
DROP POLICY IF EXISTS "wdrl_staff_read" ON public.whatsapp_disparo_rota_log;
DROP POLICY IF EXISTS "wdrl_master_read" ON public.whatsapp_disparo_rota_log;
CREATE POLICY "wdrl_master_read" ON public.whatsapp_disparo_rota_log FOR SELECT TO authenticated
  USING (EXISTS (SELECT 1 FROM public.user_roles ur
                  WHERE ur.user_id = (SELECT auth.uid()) AND ur.role = 'master'));
REVOKE ALL ON public.whatsapp_disparo_rota_log FROM PUBLIC, anon, authenticated, service_role;
GRANT SELECT ON public.whatsapp_disparo_rota_log TO authenticated;
GRANT SELECT, INSERT, UPDATE ON public.whatsapp_disparo_rota_log TO service_role;

-- ── 3a. Helpers do portão (INVOKER: só são chamados de dentro das funções SECURITY DEFINER) ───
-- Variantes de um telefone (espelho SQL de waPhoneCandidates, src/lib/whatsapp/inbound.ts): a 1ª são os
-- dígitos nacionais (para uma chave válida, a PRÓPRIA chave — whatsapp_chave_telefone); a 2ª, a variante
-- com/sem o 9. Serve à leitura LARGA (opt-out, legal hold, telefone compartilhado), nunca ao consentimento. Ilegível ⇒ '{}' (nunca NULL). Diferença DELIBERADA do TS: zeros à esquerda saem ANTES do
-- 55 ('0055 37 99999-0001' vira a chave nacional; no TS sobra '553799990001', que não casa com nada) —
-- aqui o helper decide titularidade, e um formato que escapa da comparação libera telefone compartilhado.
CREATE OR REPLACE FUNCTION public.whatsapp_phone_candidates(p_phone text)
RETURNS text[]
LANGUAGE plpgsql IMMUTABLE SECURITY INVOKER SET search_path = public, pg_temp
AS $fn$
DECLARE
  d    text := regexp_replace(COALESCE(p_phone, ''), '\D', '', 'g');
  ddd  text;
  rest text;
BEGIN
  d := regexp_replace(d, '^0+', '');
  IF length(d) > 11 AND left(d, 2) = '55' THEN d := substr(d, 3); END IF;
  d := regexp_replace(d, '^0+', '');
  IF length(d) < 10 THEN RETURN '{}'::text[]; END IF;
  ddd := left(d, 2);
  rest := substr(d, 3);
  IF length(rest) = 9 AND left(rest, 1) = '9' THEN RETURN ARRAY[d, ddd || substr(rest, 2)]; END IF;
  IF length(rest) = 8 AND rest ~ '^[6-9]' THEN RETURN ARRAY[d, ddd || '9' || rest]; END IF;
  RETURN ARRAY[d];
END
$fn$;

-- A chave da conversa (whatsapp_conversations.phone_key) de um telefone — a MESMA para o inbound, a
-- whatsapp-send-template, o motor e o consentimento (espelho TS: waChaveTelefone, src/lib/whatsapp/inbound.ts).
--   · BR (+55, 0055, 55 com 12-13 dígitos ou sem DDI) = private.whatsapp_consentimento_chave: o número
--     nacional EXATO de whatsapp_consentimentos.phone_key — formato inteiro validado, DDD da Anatel, sem a
--     variante do 9 (precisão > recall). O `to` é '+55' || chave: whatsapp_consentimento_vigente(to, …)
--     recalcula esta MESMA chave, e a consulta nunca diverge do destino.
--   · DDI explícito que não é 55 ('+33 …', '0033 …') = '+dígitos': conversa própria do estrangeiro (o
--     francês +33 9 87 65 43 21 nunca vira a do brasileiro (33) 98765-4321). Nunca recebe marketing.
--   · Espaço em volta é QUALQUER [[:space:]] (tab/quebra de linha inclusos — Codex r5: tab antes de '+33'
--     virava chave BR). Fora do ASCII ⇒ NULL (o espelho TS não reproduz classes Unicode do locale).
-- O inbound passa '+' || from (a Meta manda sempre com DDI). Ilegível ⇒ NULL.
CREATE OR REPLACE FUNCTION public.whatsapp_chave_telefone(p_phone text)
RETURNS text
LANGUAGE plpgsql IMMUTABLE SECURITY INVOKER SET search_path = public, pg_temp
AS $fn$
DECLARE
  s text := regexp_replace(COALESCE(p_phone, ''), '^[[:space:]]+|[[:space:]]+$', '', 'g');
  d text;
BEGIN
  IF s ~ '[^\x01-\x7e]' THEN
    RETURN NULL;
  END IF;
  d := regexp_replace(s, '\D', '', 'g');
  IF (left(s, 1) = '+' OR left(d, 2) = '00') AND left(regexp_replace(d, '^0+', ''), 2) <> '55' THEN
    d := regexp_replace(d, '^0+', '');
    IF s ~ '^(\+|00)[0-9 ().-]+$' AND length(d) BETWEEN 8 AND 15 THEN
      RETURN '+' || d;
    END IF;
    RETURN NULL;
  END IF;
  RETURN private.whatsapp_consentimento_chave(s);
END
$fn$;

-- Vínculos LARGOS de um telefone (regra 5 da decisão B): TODO cliente ligado à LINHA (variantes com/sem o 9)
-- por cadastro, contato comprador, conversa ou o conjunto do contrato — cada telefone lido pela chave do PR-6,
-- pela leitura com '+' (DDI sem '+', TAB no fim) e pelas variantes de qualquer formato. UM helper, três
-- consumidores: o cliente descoberto da revogação, a ambiguidade do titular do aceite e o veto
-- telefone_compartilhado. Só VETA ou torna ambíguo — nunca prova titular (isso é da chave estrita do contrato).
CREATE OR REPLACE FUNCTION public.whatsapp_vinculos_largos(p_chave text)
RETURNS uuid[]
LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path = public, pg_temp
AS $fn$
DECLARE
  v_var text[];
BEGIN
  IF p_chave IS NULL THEN RETURN '{}'::uuid[]; END IF;
  v_var := CASE WHEN p_chave ~ '^[0-9]{10,11}$' THEN private.whatsapp_consentimento_variantes(p_chave)
                ELSE ARRAY[p_chave] END;
  RETURN COALESCE((
    SELECT array_agg(DISTINCT s.u ORDER BY s.u) FROM (
      SELECT pr.user_id AS u FROM public.profiles pr
       WHERE pr.phone IS NOT NULL
         AND (public.whatsapp_phone_candidates(pr.phone) && v_var
              OR public.whatsapp_chave_telefone(pr.phone) = ANY (v_var)
              OR public.whatsapp_chave_telefone('+' || pg_catalog.btrim(pr.phone, E' \t\r\n')) = ANY (v_var))
      UNION
      SELECT cc.customer_user_id FROM public.customer_contacts cc
       WHERE cc.phone IS NOT NULL
         AND (public.whatsapp_phone_candidates(cc.phone) && v_var
              OR public.whatsapp_chave_telefone(cc.phone) = ANY (v_var)
              OR public.whatsapp_chave_telefone('+' || pg_catalog.btrim(cc.phone, E' \t\r\n')) = ANY (v_var))
      UNION
      SELECT c.customer_user_id FROM public.whatsapp_conversations c WHERE c.phone_key = ANY (v_var)
      UNION
      SELECT k.id FROM unnest(v_var) AS vv(chave)
        CROSS JOIN LATERAL unnest(private.whatsapp_consentimento_clientes_do_telefone(vv.chave)) AS k(id)
       WHERE vv.chave ~ '^[0-9]{10,11}$') AS s
     WHERE s.u IS NOT NULL), '{}'::uuid[]);
END
$fn$;

-- S — o corte de parada da LINHA (decisão B): o maior entre os fatos duráveis 'inbound_parar' (qualquer
-- finalidade; evento_em = GREATEST(horário do provedor, relógio do banco na decisão)), as mensagens de parada
-- das conversas da linha (GREATEST(horário do provedor, 1ª recepção) — cobre o estrangeiro) e as ocorrências de
-- parada RESOLVIDAS da linha (resolvida_em ≥ a decisão; D4 §9.8 — sobrevive ao expurgo e à conversa antiga).
-- Só aumenta S (mais conservador). NULL = sem parada.
CREATE OR REPLACE FUNCTION public.whatsapp_inbound_corte(p_variantes text[], p_convs uuid[])
RETURNS timestamptz
LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path = public, pg_temp
AS $fn$
BEGIN
  RETURN GREATEST(
    (SELECT max(r.evento_em) FROM public.whatsapp_consentimento_revogacoes r
      WHERE r.origem = 'inbound_parar' AND r.phone_key = ANY (p_variantes)),
    (SELECT max(GREATEST(m.wa_timestamp, m.created_at)) FROM public.whatsapp_messages m
      WHERE m.conversation_id = ANY (p_convs) AND m.direction = 'in' AND public.wa_is_stop_keyword(m.body)),
    (SELECT max(p.resolvida_em) FROM public.whatsapp_inbound_paradas p
      WHERE p.chave = ANY (p_variantes) AND p.resolvida_em IS NOT NULL));
END
$fn$;

-- ── Pendência de parada MATERIALIZADA (decisão B, D4 — spec §9) ──────────────────────────────────────────────
-- Cada PARADA que chega no bruto do webhook vira UMA linha aqui, no MESMO INSERT do bruto (trigger abaixo): um
-- registro abortado (503) não apaga a parada. `ocorrencia` = o p_wa_message_id que a edge passa ao registrar (o id da
-- mensagem válida, ou 'sem-id:<evento>:<posição>'); `alcance` = os vínculos largos NO INSTANTE do bruto (congelado);
-- `chave` NULL = sem telefone (BSUID/remetente ilegível). Aberta (resolvida_em NULL) até o registrar cobrir ESTA
-- ocorrência. Escritores: o trigger (INSERT) e o registrar (resolvida_em) — ninguém do app lê nem escreve.
CREATE TABLE IF NOT EXISTS public.whatsapp_inbound_paradas (
  ocorrencia   text PRIMARY KEY CHECK (length(ocorrencia) BETWEEN 1 AND 300),
  evento_id    uuid NOT NULL,
  posicao      integer NOT NULL CHECK (posicao >= 0),
  chave        text,
  alcance      uuid[] NOT NULL DEFAULT '{}',
  recebido_em  timestamptz NOT NULL,
  resolvida_em timestamptz
);
CREATE INDEX IF NOT EXISTS idx_whatsapp_inbound_paradas_chave ON public.whatsapp_inbound_paradas (chave, resolvida_em);
-- Codex D4 #7: as leituras do gate só olham as ABERTAS (poucas), nunca o histórico resolvido
CREATE INDEX IF NOT EXISTS idx_whatsapp_inbound_paradas_chave_abertas ON public.whatsapp_inbound_paradas (chave)
  WHERE resolvida_em IS NULL;
CREATE INDEX IF NOT EXISTS idx_whatsapp_inbound_paradas_alcance_abertas ON public.whatsapp_inbound_paradas
  USING gin (alcance) WHERE resolvida_em IS NULL;
COMMENT ON TABLE public.whatsapp_inbound_paradas IS
  'PR-6 decisão B (D4): pendência DURÁVEL de cada parada do webhook (1 linha por ocorrência). Escrita pelo trigger do '
  'bruto e resolvida pelo whatsapp_inbound_registrar. Aberta ⇒ nenhum template pago reserva na linha/clientes alcançados. '
  'Resolução manual (founder, SQL Editor) só depois de conferir no provedor.';
ALTER TABLE public.whatsapp_inbound_paradas ENABLE ROW LEVEL SECURITY;
-- o extrator da D3 (relia o bruto a cada reserva, com jsonpath strict) nunca foi a produção; some se sobrou em ambiente de teste
DROP FUNCTION IF EXISTS public.whatsapp_inbound_paradas_brutas();
REVOKE ALL ON public.whatsapp_inbound_paradas FROM PUBLIC, anon, authenticated, service_role;

-- Os itens de `messages` do bruto, na MESMA ordem e com os MESMOS saltos de mensagensDoPayload (edge): caminhada
-- TIPADA (objeto → entry lista → objeto → changes lista → objeto → value objeto → messages lista); ausente ou de outro
-- tipo = nada. Nenhum jsonpath: um webhook só de `statuses` (entrega) ou misto não quebra (Codex D3 P0-5).
-- posicao = índice global 0-based do item — o mesmo `i` de paradasIlegiveis.
CREATE OR REPLACE FUNCTION public.whatsapp_inbound_itens(p_payload jsonb)
RETURNS TABLE (posicao integer, msg jsonb)
LANGUAGE sql IMMUTABLE SECURITY INVOKER SET search_path = public, pg_temp
AS $fn$
  SELECT (row_number() OVER (ORDER BY e.o, c.o, m.o) - 1)::integer, m.v
    FROM jsonb_array_elements(CASE WHEN jsonb_typeof(p_payload) = 'object' AND jsonb_typeof(p_payload -> 'entry') = 'array'
                                   THEN p_payload -> 'entry' ELSE '[]'::jsonb END) WITH ORDINALITY AS e(v, o)
   CROSS JOIN LATERAL jsonb_array_elements(
           CASE WHEN jsonb_typeof(e.v) = 'object' AND jsonb_typeof(e.v -> 'changes') = 'array'
                THEN e.v -> 'changes' ELSE '[]'::jsonb END) WITH ORDINALITY AS c(v, o)
   CROSS JOIN LATERAL jsonb_array_elements(
           CASE WHEN jsonb_typeof(c.v) = 'object' AND jsonb_typeof(c.v -> 'value') = 'object'
                     AND jsonb_typeof(c.v -> 'value' -> 'messages') = 'array'
                THEN c.v -> 'value' -> 'messages' ELSE '[]'::jsonb END) WITH ORDINALITY AS m(v, o)
$fn$;

-- Espelho de mensagemValida (edge e src/lib/whatsapp/inbound.ts): decide se a edge registra a parada pelo id da
-- mensagem ou por 'sem-id:<evento>:<posição>'. O id válido é ASCII imprimível sem espaço, 1..200 — nos DOIS lados (o
-- trim() Unicode e o length UTF-16 do JS não têm espelho fiel aqui). Paridade: db/fixtures/whatsapp-paradas-paridade.json.
CREATE OR REPLACE FUNCTION public.whatsapp_inbound_msg_valida(p_msg jsonb)
RETURNS boolean
LANGUAGE sql IMMUTABLE SECURITY INVOKER SET search_path = public, pg_temp
AS $fn$
  SELECT COALESCE(
           jsonb_typeof(p_msg) = 'object'
       AND jsonb_typeof(p_msg -> 'id') = 'string' AND (p_msg ->> 'id') ~ '^[\x21-\x7e]{1,200}$'
       AND (p_msg ->> 'id') !~ '^(sem-id|conflito):'  -- Codex D4-r2 #5: prefixos das identidades INTERNAS
       AND jsonb_typeof(p_msg -> 'from') = 'string' AND (p_msg ->> 'from') ~ '^[1-9][0-9]{7,14}$'
       AND jsonb_typeof(p_msg -> 'type') = 'string' AND (p_msg ->> 'type') ~ '^[a-z_]+$'
       AND NOT EXISTS (SELECT 1 FROM unnest(ARRAY['text', 'image', 'video', 'document']) AS k(campo)
                        WHERE k.campo <> (p_msg ->> 'type') AND p_msg ? k.campo)
       AND ((p_msg ->> 'type') <> 'text'
            OR (jsonb_typeof(p_msg -> 'text') = 'object' AND jsonb_typeof(p_msg -> 'text' -> 'body') = 'string'))
       AND ((p_msg ->> 'type') NOT IN ('image', 'video', 'document')
            OR (jsonb_typeof(p_msg -> (p_msg ->> 'type')) = 'object'
                AND COALESCE(jsonb_typeof(p_msg -> (p_msg ->> 'type') -> 'caption'), 'null') IN ('null', 'string'))),
         false)
$fn$;

-- Classificador de parada da edge (Codex D3 P0-1): wa_is_stop_keyword em CADA candidato string — text.body e a
-- legenda de image/video/document — com OR (o `find` de paradasIlegiveis; a mensagem válida só tem o campo do tipo).
CREATE OR REPLACE FUNCTION public.whatsapp_inbound_eh_parada(p_msg jsonb)
RETURNS boolean
LANGUAGE sql IMMUTABLE SECURITY INVOKER SET search_path = public, pg_temp
AS $fn$
  SELECT jsonb_typeof(p_msg) = 'object'
     AND EXISTS (SELECT 1 FROM unnest(ARRAY['text', 'image', 'video', 'document']) AS k(campo)
                  WHERE jsonb_typeof(p_msg -> k.campo) = 'object'
                    AND jsonb_typeof(p_msg -> k.campo -> CASE WHEN k.campo = 'text' THEN 'body' ELSE 'caption' END) = 'string'
                    AND public.wa_is_stop_keyword(p_msg -> k.campo ->> CASE WHEN k.campo = 'text' THEN 'body' ELSE 'caption' END))
$fn$;

-- Mesma LINHA (Codex D4 #2): a mesma chave, ou BR e variante do 9 uma da outra. NULL só é igual a NULL.
CREATE OR REPLACE FUNCTION public.whatsapp_inbound_mesma_linha(p_a text, p_b text)
RETURNS boolean
LANGUAGE sql STABLE SECURITY INVOKER SET search_path = public, pg_temp
AS $fn$
  SELECT p_a IS NOT DISTINCT FROM p_b
      OR (p_a ~ '^[0-9]{10,11}$' AND p_b ~ '^[0-9]{10,11}$'
          AND p_a = ANY (private.whatsapp_consentimento_variantes(p_b)))
$fn$;

-- O ESCRITOR da pendência: AFTER INSERT no bruto, na MESMA transação (a edge grava o bruto antes de processar e
-- devolve 503 se ele falhar). ON CONFLICT DO NOTHING: a reentrega da MESMA mensagem identificada não reabre (D3
-- achado 6); a de uma ilegível é outra ocorrência ('sem-id' do novo bruto — perda P12).
CREATE OR REPLACE FUNCTION public.whatsapp_inbound_paradas_do_bruto()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp
AS $fn$
DECLARE
  x record;
BEGIN
  -- Codex D4-r2 #1: o alcance de TODAS as paradas do bruto congelado na consulta do FOR (um snapshot) — recalculado a
  -- cada INSERT, a espera no ON CONFLICT de uma deixaria a correção cadastral concorrente escapar das duas.
  FOR x IN
    SELECT y.posicao, y.ocorrencia, y.chave, public.whatsapp_vinculos_largos(y.chave) AS alcance
      FROM (SELECT i.posicao,
                   CASE WHEN public.whatsapp_inbound_msg_valida(i.msg) THEN i.msg ->> 'id'
                        ELSE 'sem-id:' || NEW.id::text || ':' || i.posicao::text END AS ocorrencia,
                   CASE WHEN jsonb_typeof(i.msg -> 'from') = 'string' AND (i.msg ->> 'from') ~ '^[1-9][0-9]{7,14}$'
                        THEN public.whatsapp_chave_telefone('+' || (i.msg ->> 'from')) END AS chave
              FROM public.whatsapp_inbound_itens(NEW.payload) AS i
             WHERE public.whatsapp_inbound_eh_parada(i.msg)) AS y
     ORDER BY y.posicao
  LOOP
    INSERT INTO public.whatsapp_inbound_paradas (ocorrencia, evento_id, posicao, chave, alcance, recebido_em)
    VALUES (x.ocorrencia, NEW.id, x.posicao, x.chave, x.alcance, NEW.received_at)
    ON CONFLICT (ocorrencia) DO NOTHING;
    -- Codex D4 #2: o MESMO id já materializado para OUTRA linha (outro bruto, ou item anterior deste) não é reentrega —
    -- é outra parada. Vira ocorrência própria 'conflito:<evento>:<posição>', ABERTA até o founder resolver (nenhuma
    -- chamada do registrar a resolve: a edge registra pelo id). Lido DEPOIS do INSERT (comando novo, snapshot novo):
    -- o concorrente que confirmou o mesmo id durante a espera do ON CONFLICT é visto aqui.
    IF NOT FOUND AND NOT EXISTS (
         SELECT 1 FROM public.whatsapp_inbound_paradas p
          WHERE p.ocorrencia = x.ocorrencia AND public.whatsapp_inbound_mesma_linha(p.chave, x.chave)) THEN
      INSERT INTO public.whatsapp_inbound_paradas (ocorrencia, evento_id, posicao, chave, alcance, recebido_em)
      VALUES ('conflito:' || NEW.id::text || ':' || x.posicao::text, NEW.id, x.posicao, x.chave, x.alcance, NEW.received_at)
      ON CONFLICT (ocorrencia) DO NOTHING;
    END IF;
  END LOOP;
  RETURN NULL;
END
$fn$;
REVOKE ALL ON FUNCTION public.whatsapp_inbound_paradas_do_bruto() FROM PUBLIC, anon, authenticated, service_role;
DROP TRIGGER IF EXISTS trg_whatsapp_webhook_events_paradas ON public.whatsapp_webhook_events;
CREATE TRIGGER trg_whatsapp_webhook_events_paradas
  AFTER INSERT ON public.whatsapp_webhook_events
  FOR EACH ROW EXECUTE FUNCTION public.whatsapp_inbound_paradas_do_bruto();

-- Parada da LINHA ainda sem cobertura durável: ocorrência ABERTA com chave na linha (BR ou estrangeira), ou mensagem
-- de parada BR legada (gravada fora do registrar — edge antiga) sem os 2 fatos dela.
CREATE OR REPLACE FUNCTION public.whatsapp_inbound_linha_descoberta(p_chave text)
RETURNS boolean
LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path = public, pg_temp
AS $fn$
DECLARE
  v_br  boolean;
  v_var text[];
BEGIN
  IF p_chave IS NULL THEN RETURN false; END IF;
  v_br := p_chave ~ '^[0-9]{10,11}$';
  v_var := CASE WHEN v_br THEN private.whatsapp_consentimento_variantes(p_chave) ELSE ARRAY[p_chave] END;
  RETURN EXISTS (SELECT 1 FROM public.whatsapp_inbound_paradas p
                  WHERE p.chave = ANY (v_var) AND p.resolvida_em IS NULL)
      OR (v_br AND EXISTS (
           SELECT 1 FROM public.whatsapp_messages m JOIN public.whatsapp_conversations c ON c.id = m.conversation_id
            WHERE c.phone_key = ANY (v_var) AND m.direction = 'in' AND public.wa_is_stop_keyword(m.body)
              AND (SELECT count(DISTINCT r.finalidade) FROM public.whatsapp_consentimento_revogacoes r
                    WHERE r.wa_message_id = m.wa_message_id AND r.origem = 'inbound_parar') < 2));
END
$fn$;

-- Gate de prontidão (regra 6a): motivo para NÃO reservar template pago no telefone, ou NULL.
--   inbound_nao_reconciliado — o founder ainda não fechou a janela da edge antiga (whatsapp_inbound_reconciliar);
--   parada_sem_fato          — mensagem de parada BR da linha sem os 2 fatos duráveis dela;
--   linha_incoerente         — há corte S, nenhuma reabertura depois dele e alguma conversa da linha fora de opt_out
--                              (escrita tardia de quem não segue o núcleo).
CREATE OR REPLACE FUNCTION public.whatsapp_inbound_pendencia_linha(p_chave text)
RETURNS text
LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path = public, pg_temp
AS $fn$
DECLARE
  v_var   text[];
  v_convs uuid[];
  v_s     timestamptz;
BEGIN
  IF p_chave IS NULL THEN RETURN 'telefone_ilegivel'; END IF;
  IF public.whatsapp_inbound_linha_descoberta(p_chave) THEN RETURN 'parada_sem_fato'; END IF;
  v_var := CASE WHEN p_chave ~ '^[0-9]{10,11}$' THEN private.whatsapp_consentimento_variantes(p_chave)
                ELSE ARRAY[p_chave] END;
  v_convs := ARRAY(SELECT c.id FROM public.whatsapp_conversations c WHERE c.phone_key = ANY (v_var));
  v_s := public.whatsapp_inbound_corte(v_var, v_convs);
  -- incoerente = permissão (opt_in) depois do corte sem reabertura; 'unknown' (ex.: criada pelo send-template) não é
  IF v_s IS NOT NULL
     AND NOT EXISTS (SELECT 1 FROM public.whatsapp_messages m
                      WHERE m.conversation_id = ANY (v_convs) AND m.reabertura_em > v_s)
     AND EXISTS (SELECT 1 FROM public.whatsapp_conversations c
                  WHERE c.id = ANY (v_convs) AND c.opt_in_status = 'opt_in') THEN
    RETURN 'linha_incoerente';
  END IF;
  RETURN NULL;
END
$fn$;

-- Parada ABERTA que alcança o cliente: pelo alcance CONGELADO no bruto (Codex D3 P0-3 — a correção cadastral durante o
-- 503 não o tira) OU pelos vínculos largos ATUAIS (vínculo criado depois do bruto). Só as abertas (índice parcial),
-- nunca o histórico (D3 P2-10). Até o fato, nenhum template do cliente reserva (Codex D2 P0-5).
CREATE OR REPLACE FUNCTION public.whatsapp_inbound_pendencia_cliente(p_cliente uuid)
RETURNS text
LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path = public, pg_temp
AS $fn$
BEGIN
  IF p_cliente IS NULL THEN RETURN NULL; END IF;
  -- Codex D4 #7: `@>` usa o GIN parcial; os vínculos atuais calculados UMA vez por chave aberta distinta
  IF EXISTS (SELECT 1 FROM public.whatsapp_inbound_paradas p
              WHERE p.resolvida_em IS NULL AND p.alcance @> ARRAY[p_cliente])
     OR EXISTS (WITH a AS MATERIALIZED (SELECT DISTINCT p.chave FROM public.whatsapp_inbound_paradas p
                                         WHERE p.resolvida_em IS NULL AND p.chave IS NOT NULL)
                SELECT 1 FROM a WHERE p_cliente = ANY (public.whatsapp_vinculos_largos(a.chave))) THEN
    RETURN 'parada_sem_fato_cliente';
  END IF;
  RETURN NULL;
END
$fn$;

CREATE OR REPLACE FUNCTION public.whatsapp_inbound_pendencia(p_chave text)
RETURNS text
LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path = public, pg_temp
AS $fn$
BEGIN
  IF (SELECT cfg.inbound_reconciliado_em FROM public.whatsapp_disparo_rota_config cfg WHERE cfg.id) IS NULL THEN
    RETURN 'inbound_nao_reconciliado';
  END IF;
  -- parada sem telefone (BSUID, remetente ilegível) não tem linha a bloquear: bloqueia TODOS até o founder resolver
  IF EXISTS (SELECT 1 FROM public.whatsapp_inbound_paradas p WHERE p.chave IS NULL AND p.resolvida_em IS NULL) THEN
    RETURN 'parada_sem_telefone';
  END IF;
  RETURN public.whatsapp_inbound_pendencia_linha(p_chave);
END
$fn$;

-- Tier Meta = destinatários ÚNICOS (telefone canônico) em 24h de QUALQUER template, pelo instante efetivo
-- da tentativa (retry atualiza reservado_em). Conta o incerto e as vagas do motor em voo sem envio
-- contável. Só a recusa provada (failed+retry_seguro) sai. `contado` = o destino (qualquer variante) já
-- está entre eles (não consome vaga nova). p_ignorar_dedupe tira da conta a PRÓPRIA tentativa.
-- Usada pelos DOIS produtores (portão do motor e reserva comum), sob a MESMA trava advisory.
CREATE OR REPLACE FUNCTION public.whatsapp_tier_24h(p_phone_keys text[], p_ignorar_dedupe text, p_ref timestamptz)
RETURNS TABLE (total bigint, contado boolean, contado_ate timestamptz)
LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path = public, pg_temp
AS $fn$
BEGIN
  RETURN QUERY
  WITH envios AS (
    SELECT COALESCE(c.phone_key, (public.whatsapp_phone_candidates(t.phone_e164))[1],
                    regexp_replace(COALESCE(t.phone_e164, ''), '\D', '', 'g')) AS chave,
           GREATEST(t.created_at, COALESCE(t.reservado_em, t.created_at)) AS em,
           -- Codex D4-r9 #1: reservado_em é o limite SUPERIOR da decisão (v_fim) — serve à contagem; a dispensa do
           -- próprio destino usa o limite INFERIOR, created_at (≤ v_ref; num retry é mais velho: dispensa mais curta,
           -- só gasta uma vaga)
           t.created_at AS em_inf
      FROM public.whatsapp_template_sends t
      LEFT JOIN public.whatsapp_conversations c ON c.id = t.conversation_id
     WHERE GREATEST(t.created_at, COALESCE(t.reservado_em, t.created_at)) >= p_ref - interval '24 hours'
       AND NOT (t.status = 'failed' AND t.retry_seguro IS TRUE)
       AND t.dedupe_key IS DISTINCT FROM p_ignorar_dedupe
  ), voo AS (
    -- Codex D4-r12 #1: a vaga em voo (sem envio) OCUPA o tier, mas NUNCA dispensa outra dedupe (em_inf NULL): o portão é
    -- um pré-filtro de várias leituras; a autorização é a reserva comum (um snapshot), que reconfere a PRÓPRIA tentativa.
    -- Uma vaga indevida do portão só tira capacidade dos demais — nunca empresta inclusão a outra decisão.
    SELECT l.phone_key AS chave, l.decidido_ate AS em, NULL::timestamptz AS em_inf
      FROM public.whatsapp_disparo_rota_log l
     WHERE l.decisao IN ('reservado','incerto') AND l.decidido_ate >= p_ref - interval '24 hours'
       AND l.dedupe_key IS DISTINCT FROM p_ignorar_dedupe
       AND NOT EXISTS (SELECT 1 FROM public.whatsapp_template_sends t
                        WHERE t.dedupe_key = l.dedupe_key AND NOT (t.status = 'failed' AND t.retry_seguro IS TRUE))
  ), tudo AS (
    SELECT x.chave, max(x.em) AS em, max(x.em_inf) AS em_inf
      FROM (SELECT e.chave, e.em, e.em_inf FROM envios e UNION ALL SELECT v.chave, v.em, v.em_inf FROM voo v) x
     GROUP BY x.chave
  )
  -- `contado` só pela chave CANÔNICA do destino: as variantes servem ao consentimento, não ao tier — a
  -- variante sem o 9 de um celular pode ser a chave de um FIXO (outra conta WhatsApp), e descontar por
  -- ela deixaria 2 destinatários num tier de 1. Errar para "não contado" só gasta uma vaga.
  -- contado_ate (Codex D4-r8): até quando a inclusão do PRÓPRIO destino vale (a fronteira permissiva do tier)
  -- revisão do PR-6: `contado` sai de contado_ate (UMA fonte — a inclusão do destino canônico com limite inferior)
  SELECT x.n, x.ate IS NOT NULL, x.ate
    FROM (SELECT count(*)::bigint AS n,
                 max(tudo.em_inf) FILTER (WHERE tudo.chave = p_phone_keys[1]) + interval '24 hours' AS ate
            FROM tudo) x;
END
$fn$;

-- Consentimento e dono são do TELEFONE (todas as variantes), não da linha do cliente. NULL = pode;
-- senão o motivo. Ordem: trava de consentimento → LGPD (opt-out, legal hold) → dono (conversa e cadastro)
-- → consentimento OFERTAS → humano.
--   · TRAVA antes de ler (Codex r5 P0): private.whatsapp_consentimento_travar('ofertas', chave, cliente) — o
--     MESMO protocolo (telefone → cliente) do PARAR/aceite da tabela única. Um PARAR concorrente em OUTRO
--     telefone do mesmo cliente trava o cliente e espera esta transação, ou esta o espera e o vê.
--     Por isso a função é VOLATILE: STABLE em plpgsql lê com o snapshot de quem a chamou, e a leitura depois
--     da trava não veria o PARAR que acabou de confirmar.
--   · consentimento = whatsapp_consentimento_vigente('+55' || chave, 'ofertas', cliente) — a chave da vaga é a
--     da tabela única (whatsapp_chave_telefone), então destino e consulta são o MESMO telefone;
--   · o destino tem de SER o telefone do cadastro do cliente agora: whatsapp_chave_telefone(cadastro) = chave
--     (Codex r5 P0-6: '(33) …' do cadastro não pode virar outro número por uma leitura frouxa);
--   · telefone que casa com o cadastro (profiles) de OUTRO usuário é ambíguo, mesmo que a conversa
--     esteja associada a um só (o inbound associa ao 1º perfil que casar). Os aliases fiscais
--     `@placeholder.local` (Colacor SC + Oben) não têm profiles — não contam como "outro dono".
CREATE OR REPLACE FUNCTION public.whatsapp_disparo_rota_destino(p_customer_user_id uuid, p_phone_keys text[])
RETURNS text
LANGUAGE plpgsql VOLATILE SECURITY INVOKER SET search_path = public, pg_temp
AS $fn$
DECLARE
  v_keys text[];
  v_tent integer;
BEGIN
  IF p_customer_user_id IS NULL OR p_phone_keys IS NULL OR cardinality(p_phone_keys) NOT BETWEEN 1 AND 4
     OR EXISTS (SELECT 1 FROM unnest(p_phone_keys) k(v) WHERE k.v IS NULL OR k.v !~ '^[0-9]{10,11}$') THEN
    RAISE EXCEPTION 'whatsapp_disparo_rota_destino: parâmetro inválido' USING ERRCODE = '22023';
  END IF;
  -- A 1ª é a chave (nacional EXATA, válida pela regra da tabela única); as variantes saem do BANCO: o
  -- chamador não escolhe quais telefones são conferidos (uma lista curta esconderia o opt-out de uma variante).
  v_keys := public.whatsapp_phone_candidates(p_phone_keys[1]);
  IF v_keys[1] IS DISTINCT FROM p_phone_keys[1]
     OR public.whatsapp_chave_telefone(p_phone_keys[1]) IS DISTINCT FROM p_phone_keys[1] THEN
    RAISE EXCEPTION 'whatsapp_disparo_rota_destino: chave não canônica' USING ERRCODE = '22023';
  END IF;
  -- Codex r12 P1-4: as duas travas por TENTATIVA (o cliente ocupado solta o telefone antes de esperar) — a
  -- reserva inicial também não pode fechar ciclo com atendimento × inbound; o travar abaixo é reentrante.
  FOR v_tent IN 1..60 LOOP
    BEGIN
      IF NOT pg_catalog.pg_try_advisory_xact_lock(
               pg_catalog.hashtextextended('wa_consentimento:tel:' || 'ofertas' || ':' || v_keys[1], 0))
         OR NOT pg_catalog.pg_try_advisory_xact_lock(
               pg_catalog.hashtextextended('wa_consentimento:cli:' || 'ofertas' || ':' || p_customer_user_id::text, 0)) THEN
        RAISE EXCEPTION 'consentimento ocupado' USING ERRCODE = 'WT440';
      END IF;
      EXIT;
    EXCEPTION WHEN SQLSTATE 'WT440' THEN
      IF v_tent = 60 THEN
        RAISE EXCEPTION 'whatsapp_disparo_rota_destino: consentimento ocupado — tente de novo' USING ERRCODE = '40001';
      END IF;
      PERFORM pg_catalog.pg_sleep(0.01 * v_tent);
    END;
  END LOOP;
  PERFORM private.whatsapp_consentimento_travar('ofertas', v_keys[1], p_customer_user_id);
  -- Codex D4 #1: TODAS as leituras numa só consulta (a função STABLE abaixo lê com UM snapshot, tirado depois das
  -- travas): um VOLTAR e um PARAR confirmados entre duas leituras não compõem uma autorização que nunca existiu.
  RETURN public.whatsapp_disparo_rota_destino_leitura(p_customer_user_id, v_keys, now());
END
$fn$;

-- As leituras do destino do motor, num ÚNICO snapshot (STABLE: a de quem chama — o RETURN acima, já sob as travas).
-- Tudo o que ela chama é STABLE/IMMUTABLE (um VOLATILE no meio tiraria snapshot próprio).
CREATE OR REPLACE FUNCTION public.whatsapp_disparo_rota_destino_leitura(p_customer_user_id uuid, v_keys text[], p_ref timestamptz)
RETURNS text
LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path = public, pg_temp
AS $fn$
DECLARE
  v_pend text;
BEGIN
  -- decisão B (regra 6a): inbound não reconciliado, parada sem fato ou linha incoerente ⇒ não reserva
  v_pend := COALESCE(public.whatsapp_inbound_pendencia(v_keys[1]),
                     public.whatsapp_inbound_pendencia_cliente(p_customer_user_id));
  IF v_pend IS NOT NULL THEN
    RETURN v_pend;
  END IF;
  IF EXISTS (SELECT 1 FROM public.whatsapp_conversations c
              WHERE c.phone_key = ANY (v_keys) AND c.opt_in_status = 'opt_out') THEN
    RETURN 'opt_out';
  END IF;
  -- o cliente pediu PARAR por QUALQUER telefone dele: revoga a proposta (a reserva final relê isto)
  IF EXISTS (SELECT 1 FROM public.whatsapp_conversations c
              WHERE c.customer_user_id = p_customer_user_id AND c.opt_in_status = 'opt_out') THEN
    RETURN 'opt_out_cliente';
  END IF;
  -- o destino tem de SER o telefone do cadastro do cliente agora, pela MESMA chave. Comparar com QUALQUER
  -- variante do cadastro aprovaria o fixo (37) 3222-0001 depois de o cliente trocar para o celular
  -- (37) 93222-0001 (a variante sem o 9 do celular é o fixo).
  IF NOT EXISTS (SELECT 1 FROM public.profiles pr
                  WHERE pr.user_id = p_customer_user_id
                    AND public.whatsapp_chave_telefone(pr.phone) = v_keys[1]) THEN
    RETURN 'telefone_fora_do_cadastro';
  END IF;
  IF EXISTS (SELECT 1 FROM public.whatsapp_conversations c
              WHERE c.phone_key = ANY (v_keys) AND c.legal_hold IS TRUE) THEN
    RETURN 'legal_hold';
  END IF;
  IF EXISTS (SELECT 1 FROM public.whatsapp_conversations c
              WHERE c.phone_key = ANY (v_keys) AND c.customer_user_id IS DISTINCT FROM p_customer_user_id) THEN
    RETURN 'telefone_sem_dono_inequivoco';
  END IF;
  -- leitura LARGA (regra 5): QUALQUER outro cliente ligado à linha por qualquer vínculo e formato — errar para
  -- "compartilhado" só deixa de enviar
  IF EXISTS (SELECT 1 FROM unnest(public.whatsapp_vinculos_largos(v_keys[1])) AS k(id)
              WHERE k.id IS DISTINCT FROM p_customer_user_id) THEN
    RETURN 'telefone_compartilhado';
  END IF;
  -- Marketing exige o consentimento OFERTAS vigente DESTE cliente NESTE telefone, na tabela única (aceite
  -- posterior à última revogação do telefone e do cliente). Responder ao atendimento não é aceite.
  IF NOT public.whatsapp_consentimento_vigente('+55' || v_keys[1], 'ofertas', p_customer_user_id) THEN
    RETURN 'sem_consentimento_ofertas';
  END IF;
  IF EXISTS (SELECT 1 FROM public.whatsapp_conversations c
              WHERE c.phone_key = ANY (v_keys) AND c.last_inbound_at >= p_ref - interval '24 hours') THEN
    RETURN 'janela_aberta_com_humano';
  END IF;
  RETURN NULL;
END
$fn$;

REVOKE ALL ON FUNCTION public.whatsapp_phone_candidates(text) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.whatsapp_tier_24h(text[],text,timestamptz) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.whatsapp_disparo_rota_destino(uuid,text[]) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.whatsapp_disparo_rota_destino_leitura(uuid,text[],timestamptz) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.whatsapp_chave_telefone(text) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.whatsapp_vinculos_largos(text) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.whatsapp_inbound_corte(text[],uuid[]) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.whatsapp_inbound_pendencia_linha(text) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.whatsapp_inbound_pendencia(text) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.whatsapp_inbound_itens(jsonb) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.whatsapp_inbound_msg_valida(jsonb) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.whatsapp_inbound_eh_parada(jsonb) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.whatsapp_inbound_mesma_linha(text,text) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.whatsapp_inbound_linha_descoberta(text) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.whatsapp_inbound_pendencia_cliente(uuid) FROM PUBLIC, anon, authenticated, service_role;

-- ── 3b. Inbound: conversa + consentimento numa TRANSAÇÃO por telefone ───────────────────────
-- Chamada pela edge whatsapp-inbound, 1 vez por mensagem do webhook. Tudo junto ou nada (a edge devolve 5xx e
-- a Meta reentrega): find-or-create da conversa, dedupe pela wa_message_id, opt_in_status da conversa, a
-- mensagem e o consentimento na TABELA ÚNICA (20261212090435). A trava advisory da LINHA (par de variantes)
-- serializa os eventos do mesmo telefone.
-- NÚCLEO TEMPORAL PESSIMISTA (decisão B, spec 2026-12-19-whatsapp-pr6-inbound-temporal-pessimista-design.md):
-- na dúvida temporal, exige-se NOVA manifestação do cliente. Nada de reconstruir autorização pelo histórico.
-- Hipótese H1: o carimbo do provedor não está adiantado mais de δ = 5 s; a manifestação vale como ts − δ.
-- Precedência (exclusiva): duplicata → PARAR → admitir = false → VOLTAR qualificado → linha em opt_out → demais.
--   · 1ª recepção = now() desta transação = whatsapp_messages.created_at; reentrega é duplicata e NUNCA
--     re-transiciona. p_admitir = false (lote com mensagem ilegível, 422): registra SEM transição positiva.
--   · PARAR (wa_is_stop_keyword; texto OU legenda; inclusive o sintético da edge para parada ilegível) SEMPRE
--     vale: a linha inteira em opt_out e, BR, os 2 fatos duráveis 'inbound_parar' com evento_em =
--     GREATEST(horário do provedor — inclusive futuro —, relógio do banco sob as travas). Logo S ≥ a DECISÃO
--     de cada PARAR já processado.
--   · VOLTAR (texto exato, horário ≤ 1ª recepção e horário − δ > S) só REABRE (opção B: cliente descoberto
--     segue vetado) e grava R = relógio do banco na própria mensagem (reabertura_em). Nunca é consentimento.
--   · OFERTAS (texto exato, BR, conversa em opt_in, horário ≤ 1ª recepção) só vira aceite se não houve PARAR na
--     linha (S nulo) OU houve reabertura DEPOIS dele e o OFERTAS é posterior a ela (R > S e horário − δ > R).
--     aceito_em = horário − δ; o trigger do contrato corta o resto (outro telefone do cliente, staff).
--   · Cliente: vínculos LARGOS (whatsapp_vinculos_largos) só vetam ou tornam ambíguo; o titular positivo exige
--     a chave estrita do contrato.
--   · 1ª mensagem REAL do cliente (texto/áudio/imagem) promove unknown → opt_in; evento 'system' não promove
--     nem abre a janela de atendimento (last_inbound_at).
--   · Número estrangeiro não casa cadastro BR nem grava consentimento.

-- R mora na própria mensagem do VOLTAR que qualificou (relógio do banco). Gatilho abaixo: só o registrar o grava.
ALTER TABLE public.whatsapp_messages ADD COLUMN IF NOT EXISTS reabertura_em timestamptz;

-- Integridade da evidência (decisão B, regra 1): identidade e horários da mensagem são imutáveis (status de
-- entrega e o expurgo de conteúdo da retenção LGPD seguem livres); reabertura_em só nasce pelo DONO do
-- whatsapp_inbound_registrar (SECURITY DEFINER), num texto recebido, depois da 1ª recepção.
CREATE OR REPLACE FUNCTION public.whatsapp_messages_guarda_evidencia()
RETURNS trigger
LANGUAGE plpgsql SECURITY INVOKER SET search_path = public, pg_temp
AS $fn$
BEGIN
  IF TG_OP = 'UPDATE' THEN
    IF NEW.wa_message_id IS DISTINCT FROM OLD.wa_message_id
       OR NEW.conversation_id IS DISTINCT FROM OLD.conversation_id
       OR NEW.direction IS DISTINCT FROM OLD.direction
       OR NEW.type IS DISTINCT FROM OLD.type
       OR NEW.wa_timestamp IS DISTINCT FROM OLD.wa_timestamp
       OR NEW.created_at IS DISTINCT FROM OLD.created_at
       OR NEW.reabertura_em IS DISTINCT FROM OLD.reabertura_em THEN
      RAISE EXCEPTION 'whatsapp_messages: identidade e horários da mensagem são imutáveis' USING ERRCODE = '42501';
    END IF;
    RETURN NEW;
  END IF;
  IF NEW.reabertura_em IS NOT NULL THEN
    IF current_user IS DISTINCT FROM (SELECT pg_catalog.pg_get_userbyid(p.proowner) FROM pg_catalog.pg_proc p
          WHERE p.oid = 'public.whatsapp_inbound_registrar(text,text,text,text,text,timestamptz,text,boolean)'::regprocedure)
       OR NEW.direction IS DISTINCT FROM 'in' OR NEW.type IS DISTINCT FROM 'text'
       OR NEW.wa_timestamp IS NULL OR NEW.created_at IS NULL
       OR NOT (NEW.wa_timestamp <= NEW.created_at AND NEW.created_at <= NEW.reabertura_em) THEN
      RAISE EXCEPTION 'whatsapp_messages: reabertura_em só pelo registro do inbound' USING ERRCODE = '42501';
    END IF;
  END IF;
  RETURN NEW;
END
$fn$;
REVOKE ALL ON FUNCTION public.whatsapp_messages_guarda_evidencia() FROM PUBLIC, anon, authenticated, service_role;

-- A evidência não se apaga pelo app (Codex D1 P0-5): conversa com mensagem RECEBIDA só sai pelo servidor
-- (a cascata levaria junto positivos recusados e paradas — a próxima entrega viraria a "1ª").
CREATE OR REPLACE FUNCTION public.whatsapp_conversations_guarda_evidencia()
RETURNS trigger
LANGUAGE plpgsql SECURITY INVOKER SET search_path = public, pg_temp
AS $fn$
BEGIN
  IF current_user IN ('service_role', 'postgres', 'supabase_admin') THEN
    RETURN COALESCE(NEW, OLD);
  END IF;
  -- Codex D2 P1-8: a conversa em opt_out SUSTENTA o veto opt_out_cliente (opção B) — trocar o cliente dela
  -- liberaria o aceite antigo do cliente de antes em outro telefone
  IF TG_OP = 'UPDATE' THEN
    IF OLD.opt_in_status = 'opt_out' AND NEW.customer_user_id IS DISTINCT FROM OLD.customer_user_id THEN
      RAISE EXCEPTION 'conversa em opt_out não troca de cliente pelo client (o veto do cliente iria junto)'
        USING ERRCODE = '42501';
    END IF;
    RETURN NEW;
  END IF;
  IF EXISTS (SELECT 1 FROM public.whatsapp_messages m WHERE m.conversation_id = OLD.id AND m.direction = 'in') THEN
    RAISE EXCEPTION 'conversa com mensagem recebida não se apaga pelo client (a evidência do consentimento iria junto)'
      USING ERRCODE = '42501';
  END IF;
  RETURN OLD;
END
$fn$;
REVOKE ALL ON FUNCTION public.whatsapp_conversations_guarda_evidencia() FROM PUBLIC, anon, authenticated, service_role;

DROP TRIGGER IF EXISTS trg_whatsapp_messages_guarda_evidencia ON public.whatsapp_messages;
CREATE TRIGGER trg_whatsapp_messages_guarda_evidencia
  BEFORE INSERT OR UPDATE ON public.whatsapp_messages
  FOR EACH ROW EXECUTE FUNCTION public.whatsapp_messages_guarda_evidencia();
DROP TRIGGER IF EXISTS trg_whatsapp_conversations_guarda_evidencia ON public.whatsapp_conversations;
CREATE TRIGGER trg_whatsapp_conversations_guarda_evidencia
  BEFORE UPDATE OR DELETE ON public.whatsapp_conversations
  FOR EACH ROW EXECUTE FUNCTION public.whatsapp_conversations_guarda_evidencia();

CREATE OR REPLACE FUNCTION public.whatsapp_inbound_registrar(
  p_wa_message_id text, p_from text, p_tipo text, p_body text, p_media_id text,
  p_wa_timestamp timestamptz, p_contact_name text, p_admitir boolean)
RETURNS TABLE (resultado text, conversation_id uuid, opt_in_status text, marketing boolean)
LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path = public, pg_temp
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
      SELECT pr.user_id INTO v_cliente FROM public.profiles pr
       WHERE pr.phone IS NOT NULL
         AND public.whatsapp_phone_candidates(pr.phone) && public.whatsapp_phone_candidates(v_chave)
       ORDER BY pr.user_id LIMIT 1;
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
                       WHERE pr.user_id = v_donos[1] AND private.whatsapp_consentimento_chave(pr.phone) = v_chave)
              OR EXISTS (SELECT 1 FROM public.customer_contacts cc
                          WHERE cc.customer_user_id = v_donos[1] AND private.whatsapp_consentimento_chave(cc.phone) = v_chave)
              OR EXISTS (SELECT 1 FROM public.whatsapp_consentimentos k
                          WHERE k.customer_user_id = v_donos[1] AND k.phone_key = v_chave AND k.revogado_em IS NULL)) THEN
        v_cand := v_donos[1];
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
REVOKE ALL ON FUNCTION public.whatsapp_inbound_registrar(text,text,text,text,text,timestamptz,text,boolean)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_inbound_registrar(text,text,text,text,text,timestamptz,text,boolean) TO service_role;

-- ── 3c. Prontidão do inbound (decisão B, spec §6) — o founder roda no SQL Editor, depois do Publish da edge ──
-- A edge ANTIGA grava mensagem e opt_out SEM fatos, descarta legenda, ignora erro do bruto e responde 200 antes de
-- gravar: uma parada pode sumir SEM evidência — nenhuma consulta ao banco a recupera (Codex D2 P0-4). Por isso o
-- marco exige o ATESTADO do founder (p_canal_conferido): o provedor não mostra mensagem recebida no número até o
-- Publish da versão nova + a drenagem (prod 19/12: 0 mensagens recebidas; 1 bruto de 30/05, texto comum). Zero no
-- banco é condição NECESSÁRIA, não suficiente. Só confere e marca; não reaplica nada.
CREATE OR REPLACE FUNCTION public.whatsapp_inbound_reconciliar(p_edge_publicada_em timestamptz, p_canal_conferido boolean)
RETURNS TABLE (trafego_na_troca bigint, paradas_sem_fato bigint, linhas_incoerentes bigint, pronto boolean)
LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path = public, pg_temp
AS $fn$
DECLARE
  v_cfg public.whatsapp_disparo_rota_config%ROWTYPE;
  v_t   bigint;
  v_p   bigint;
  v_l   bigint;
BEGIN
  SELECT * INTO v_cfg FROM public.whatsapp_disparo_rota_config WHERE id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'whatsapp_inbound_reconciliar: config ausente' USING ERRCODE = 'P0002';
  END IF;
  IF p_canal_conferido IS NOT TRUE THEN
    RAISE EXCEPTION 'whatsapp_inbound_reconciliar: confira no provedor que não houve mensagem recebida até o Publish + 15 min'
      USING ERRCODE = '22023';
  END IF;
  -- 15 min depois do Publish: o teto de wall-clock das edges pagas é 400 s — nenhuma execução antiga segue em voo
  IF p_edge_publicada_em IS NULL OR p_edge_publicada_em < v_cfg.inbound_desde
     OR p_edge_publicada_em > clock_timestamp() - interval '15 minutes' THEN
    RAISE EXCEPTION 'whatsapp_inbound_reconciliar: instante do Publish inválido (entre inbound_desde e 15 min atrás)'
      USING ERRCODE = '22023';
  END IF;
  -- tráfego na troca (inclui a drenagem): mensagem recebida gravada ou bruto com mensagens em [inbound_desde, Publish + 15 min)
  v_t := (SELECT count(*) FROM public.whatsapp_messages m
           WHERE m.direction = 'in' AND m.created_at >= v_cfg.inbound_desde
             AND m.created_at < p_edge_publicada_em + interval '15 minutes')
       + (SELECT count(*) FROM public.whatsapp_webhook_events e
           WHERE e.received_at >= v_cfg.inbound_desde AND e.received_at < p_edge_publicada_em + interval '15 minutes'
             AND EXISTS (SELECT 1 FROM public.whatsapp_inbound_itens(e.payload)));
  -- paradas sem cobertura (D4 §9.7): ocorrências ABERTAS (qualquer chave, inclusive sem telefone) + mensagens de parada
  -- BR legadas sem os 2 fatos. A estrangeira RESOLVIDA não conta, mesmo com reabertura legítima posterior.
  v_p := (SELECT count(*) FROM public.whatsapp_inbound_paradas p WHERE p.resolvida_em IS NULL)
       + (SELECT count(*) FROM public.whatsapp_messages m JOIN public.whatsapp_conversations c ON c.id = m.conversation_id
           WHERE c.phone_key ~ '^[0-9]{10,11}$' AND m.direction = 'in' AND public.wa_is_stop_keyword(m.body)
             AND (SELECT count(DISTINCT r.finalidade) FROM public.whatsapp_consentimento_revogacoes r
                   WHERE r.wa_message_id = m.wa_message_id AND r.origem = 'inbound_parar') < 2);
  v_l := (SELECT count(*) FROM public.whatsapp_conversations c
           WHERE public.whatsapp_inbound_pendencia_linha(c.phone_key) = 'linha_incoerente');
  IF v_t = 0 AND v_p = 0 AND v_l = 0 THEN
    UPDATE public.whatsapp_disparo_rota_config SET inbound_reconciliado_em = clock_timestamp() WHERE id;
  END IF;
  RETURN QUERY SELECT v_t, v_p, v_l, (v_t = 0 AND v_p = 0 AND v_l = 0);
END
$fn$;
REVOKE ALL ON FUNCTION public.whatsapp_inbound_reconciliar(timestamptz,boolean) FROM PUBLIC, anon, authenticated, service_role;

-- ── 3. Elegibilidade (supressão · cadência · opt-out · janela) ─────────────────────────────
CREATE OR REPLACE FUNCTION public.whatsapp_disparo_rota_elegibilidade(
  p_customer_ids uuid[], p_agora timestamptz, p_supressao_dias integer, p_cadencia_dias integer,
  p_ignorar_dedupe text DEFAULT NULL)
RETURNS TABLE (cliente_id uuid, ultima_venda date, comprou_recente boolean, ultima_proposta_em timestamptz,
               proposta_recente boolean, opt_out boolean, janela_aberta boolean)
LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path = public, pg_temp
AS $fn$
#variable_conflict use_column
DECLARE
  v_hoje date;
BEGIN
  IF p_customer_ids IS NULL OR p_agora IS NULL OR p_supressao_dias IS NULL OR p_cadencia_dias IS NULL
     OR p_supressao_dias < 0 OR p_cadencia_dias < 1 OR cardinality(p_customer_ids) > 2000 THEN
    RAISE EXCEPTION 'whatsapp_disparo_rota_elegibilidade: parâmetro inválido' USING ERRCODE = '22023';
  END IF;
  v_hoje := (p_agora AT TIME ZONE 'America/Sao_Paulo')::date;
  RETURN QUERY
  WITH alvo AS (
    SELECT DISTINCT a.cid FROM unnest(p_customer_ids) AS a(cid) WHERE a.cid IS NOT NULL
  ), venda AS (
    -- universo CANÔNICO de venda (src/lib/farmer/universo-pedidos.ts): orçamento/cancelado/rascunho/
    -- pendente não são compra. Data comercial = order_date_kpi; ausente ⇒ o dia SP de criação (um pedido
    -- de venda sem data é compra mesmo assim — ausente não pode virar "não comprou").
    SELECT so.customer_user_id AS cid,
           max(COALESCE(so.order_date_kpi, (so.created_at AT TIME ZONE 'America/Sao_Paulo')::date)) AS ultima
      FROM public.sales_orders so
     WHERE so.customer_user_id IN (SELECT cid FROM alvo)
       AND so.status NOT IN ('cancelado','rascunho','pendente','orcamento')
       AND so.deleted_at IS NULL
     GROUP BY so.customer_user_id
  ), tentativa AS (
    -- proposta manual (1-toque) ou do motor: mesma dedupe_key 'proposta:{cliente}:{data}'. Toda
    -- tentativa conta, menos a recusa PROVADA do provedor (failed + retry_seguro). Pelo instante
    -- EFETIVO da tentativa: o retry de uma recusa reserva de novo (reservado_em) com created_at velho.
    SELECT a.cid, max(GREATEST(t.created_at, COALESCE(t.reservado_em, t.created_at))) AS em
      FROM alvo a
      JOIN public.whatsapp_template_sends t
        ON left(t.dedupe_key, length('proposta:' || a.cid::text || ':')) = 'proposta:' || a.cid::text || ':'
     WHERE NOT (t.status = 'failed' AND t.retry_seguro IS TRUE)
       -- a reserva FINAL do motor reexecuta a elegibilidade inteira sem a PRÓPRIA tentativa (send e ledger)
       AND t.dedupe_key IS DISTINCT FROM p_ignorar_dedupe
     GROUP BY a.cid
    UNION ALL
    SELECT l.customer_user_id, max(l.decidido_ate)  -- Codex D4-r11 #2: limite superior (conservador)
      FROM public.whatsapp_disparo_rota_log l
     WHERE l.customer_user_id IN (SELECT cid FROM alvo)
       AND l.decisao IN ('reservado','enviado','incerto')
       AND l.dedupe_key IS DISTINCT FROM p_ignorar_dedupe
     GROUP BY l.customer_user_id
  ), proposta AS (
    SELECT t.cid, max(t.em) AS em FROM tentativa t GROUP BY t.cid
  ), conversa AS (
    SELECT c.customer_user_id AS cid,
           bool_or(c.opt_in_status = 'opt_out') AS opt_out,
           bool_or(c.last_inbound_at >= p_agora - interval '24 hours') AS janela
      FROM public.whatsapp_conversations c
     WHERE c.customer_user_id IN (SELECT cid FROM alvo)
     GROUP BY c.customer_user_id
  )
  SELECT a.cid,
         v.ultima,
         COALESCE(v.ultima >= v_hoje - p_supressao_dias, false),
         p.em,
         COALESCE(p.em >= p_agora - make_interval(days => p_cadencia_dias), false),
         COALESCE(cv.opt_out, false),
         COALESCE(cv.janela, false)
    FROM alvo a
    LEFT JOIN venda v ON v.cid = a.cid
    LEFT JOIN proposta p ON p.cid = a.cid
    LEFT JOIN conversa cv ON cv.cid = a.cid
   ORDER BY a.cid;
END
$fn$;
REVOKE ALL ON FUNCTION public.whatsapp_disparo_rota_elegibilidade(uuid[],timestamptz,integer,integer,text)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_disparo_rota_elegibilidade(uuid[],timestamptz,integer,integer,text) TO service_role;

-- ── 4. Portão: reserva atômica de vaga ──────────────────────────────────────────────────────
-- p_phone_keys = TODAS as variantes nacionais do telefone de destino (waPhoneCandidates: com/sem o 9);
-- a 1ª é a chave (whatsapp_chave_telefone: a phone_key da conversa e da tabela única de consentimento).
-- A vaga NÃO autoriza POST sozinha: a reserva comum (whatsapp_template_reservar) a consome e reconfere.
CREATE OR REPLACE FUNCTION public.whatsapp_disparo_rota_reservar(
  p_execucao_id uuid, p_data_rota date, p_customer_user_id uuid, p_dedupe_key text, p_phone_keys text[])
RETURNS TABLE (resultado text, log_id uuid)
LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path = public, pg_temp
AS $fn$
#variable_conflict use_column
DECLARE
  v_cfg      public.whatsapp_disparo_rota_config%ROWTYPE;
  v_cap_meta integer;
  v_tpl      boolean;
  v_el       record;
  v_24h      bigint;
  v_contado  boolean;
  v_contado_ate timestamptz;
  v_fim_portao timestamptz;
  v_dia      bigint;
  v_id       uuid;
  v_motivo   text;
BEGIN
  IF p_execucao_id IS NULL OR p_data_rota IS NULL OR p_customer_user_id IS NULL
     OR p_dedupe_key IS DISTINCT FROM ('proposta:' || p_customer_user_id::text || ':' || p_data_rota::text)
     OR p_phone_keys IS NULL OR cardinality(p_phone_keys) NOT BETWEEN 1 AND 4
     OR EXISTS (SELECT 1 FROM unnest(p_phone_keys) k(v) WHERE k.v IS NULL OR k.v !~ '^[0-9]{10,11}$') THEN
    RAISE EXCEPTION 'whatsapp_disparo_rota_reservar: parâmetro inválido (dedupe_key/telefone fora do formato)'
      USING ERRCODE = '22023';
  END IF;
  -- Serializa TODA reserva: as contagens abaixo e o INSERT valem juntos (dois workers não estouram o teto).
  PERFORM pg_advisory_xact_lock(hashtextextended('whatsapp_disparo_rota_reservar', 0));

  SELECT * INTO v_cfg FROM public.whatsapp_disparo_rota_config WHERE id;
  IF NOT FOUND THEN
    RETURN QUERY SELECT 'config_ausente'::text, NULL::uuid; RETURN;
  END IF;
  IF v_cfg.envio_ativo IS NOT TRUE THEN
    RETURN QUERY SELECT 'chave_desligada'::text, NULL::uuid; RETURN;
  END IF;
  SELECT t.ativo INTO v_tpl FROM public.whatsapp_templates t WHERE t.nome = 'colacor_proposta_recompra';
  IF v_tpl IS NOT TRUE THEN
    RETURN QUERY SELECT 'template_inativo'::text, NULL::uuid; RETURN;
  END IF;
  -- IS NOT TRUE: um NULL (de onde vier) nunca põe ninguém no piloto.
  IF (v_cfg.modo_geral OR p_customer_user_id = ANY (v_cfg.piloto_clientes)) IS NOT TRUE THEN
    RETURN QUERY SELECT 'fora_do_piloto'::text, NULL::uuid; RETURN;
  END IF;
  IF EXISTS (SELECT 1 FROM public.whatsapp_disparo_rota_log l
              WHERE l.dedupe_key = p_dedupe_key AND l.decisao IN ('reservado','enviado','incerto')) THEN
    RETURN QUERY SELECT 'ja_reservado'::text, NULL::uuid; RETURN;
  END IF;
  IF EXISTS (SELECT 1 FROM public.whatsapp_template_sends t
              WHERE t.dedupe_key = p_dedupe_key AND NOT (t.status = 'failed' AND t.retry_seguro IS TRUE)) THEN
    RETURN QUERY SELECT 'ja_enviada'::text, NULL::uuid; RETURN;
  END IF;

  -- Consentimento e dono do TELEFONE (todas as variantes; OFERTAS vigente do cliente na chave, sob a trava
  -- da tabela única; cadastro de outro usuário com o mesmo número = ambíguo). A reserva comum reconfere tudo isto antes do POST.
  v_motivo := public.whatsapp_disparo_rota_destino(p_customer_user_id, p_phone_keys);
  IF v_motivo IS NOT NULL THEN
    RETURN QUERY SELECT v_motivo, NULL::uuid; RETURN;
  END IF;
  -- Codex r14 P1-4: a configuração RELIDA depois da espera nas travas do destino (chave, teto, cadência)
  SELECT * INTO v_cfg FROM public.whatsapp_disparo_rota_config WHERE id;
  IF NOT FOUND THEN
    RETURN QUERY SELECT 'config_ausente'::text, NULL::uuid; RETURN;
  END IF;
  IF v_cfg.envio_ativo IS NOT TRUE THEN
    RETURN QUERY SELECT 'chave_desligada'::text, NULL::uuid; RETURN;
  END IF;
  -- Revalida a elegibilidade NO INSTANTE da reserva (o lote leva minutos: compra/resposta no meio contam).
  SELECT e.* INTO v_el FROM public.whatsapp_disparo_rota_elegibilidade(
    ARRAY[p_customer_user_id], now(), v_cfg.supressao_compra_dias, v_cfg.cadencia_proposta_dias) e;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'whatsapp_disparo_rota_reservar: elegibilidade sem linha para o cliente (fail-closed)';
  END IF;
  IF v_el.opt_out THEN RETURN QUERY SELECT 'opt_out'::text, NULL::uuid; RETURN; END IF;
  IF v_el.janela_aberta THEN RETURN QUERY SELECT 'janela_aberta_com_humano'::text, NULL::uuid; RETURN; END IF;
  IF v_el.proposta_recente THEN RETURN QUERY SELECT 'cadencia_proposta'::text, NULL::uuid; RETURN; END IF;
  IF v_el.comprou_recente THEN RETURN QUERY SELECT 'comprou_recente'::text, NULL::uuid; RETURN; END IF;

  -- Tier Meta: a MESMA contagem da reserva comum (whatsapp_tier_24h). Destinatário já contado não consome.
  -- Codex D4-r11 #1: o limite e a ocupação no MESMO SELECT (um snapshot) — nunca o limite de um estado e a ocupação de outro
  SELECT r.meta_tier_cap, tr.total, tr.contado, tr.contado_ate INTO v_cap_meta, v_24h, v_contado, v_contado_ate
    FROM (SELECT 1) AS um
    LEFT JOIN public.route_disparo_config r ON r.id
    LEFT JOIN LATERAL public.whatsapp_tier_24h(p_phone_keys, NULL, now()) tr ON true;
  IF v_cap_meta IS NULL THEN
    RETURN QUERY SELECT 'config_ausente'::text, NULL::uuid; RETURN;
  END IF;
  -- Codex D4-r10 #1: a MESMA reconferência da reserva comum — a inclusão do destino vencida até o fim da leitura não
  -- dispensa (reservado_em é o limite superior; a dispensa vale pelo inferior, contado_ate)
  IF v_contado AND (v_contado_ate IS NULL OR v_contado_ate <= pg_catalog.clock_timestamp()) THEN
    v_contado := false;
  END IF;
  IF NOT v_contado AND v_24h >= v_cap_meta THEN
    RETURN QUERY SELECT 'cap_meta'::text, NULL::uuid; RETURN;
  END IF;
  -- Teto do motor por dia de SP (vaga viva = reservado/enviado/incerto).
  SELECT count(*) INTO v_dia FROM public.whatsapp_disparo_rota_log l
   WHERE l.decisao IN ('reservado','enviado','incerto')
     AND (l.criado_em AT TIME ZONE 'America/Sao_Paulo')::date = (now() AT TIME ZONE 'America/Sao_Paulo')::date;
  IF v_dia >= v_cfg.max_envios_dia THEN
    RETURN QUERY SELECT 'cap_dia'::text, NULL::uuid; RETURN;
  END IF;

  -- Codex D4-r12 #2: criação, decisão e consumo no MESMO dia contábil (SP): o início da transação (criado_em, que o
  -- cap_dia conta) e o fim das leituras (decidido_ate) no mesmo dia, e a rota é a de AMANHÃ desse dia — a reserva comum
  -- exige amanhã, então uma vaga não atravessa a meia-noite para ser consumida no dia seguinte
  v_fim_portao := pg_catalog.clock_timestamp();
  IF (now() AT TIME ZONE 'America/Sao_Paulo')::date <> (v_fim_portao AT TIME ZONE 'America/Sao_Paulo')::date
     OR p_data_rota <> (v_fim_portao AT TIME ZONE 'America/Sao_Paulo')::date + 1 THEN
    RETURN QUERY SELECT 'data_divergente'::text, NULL::uuid; RETURN;
  END IF;
  INSERT INTO public.whatsapp_disparo_rota_log
    (execucao_id, data_rota, customer_user_id, decisao, motivo, dedupe_key, phone_key, phone_keys, decidido_ate)
  VALUES (p_execucao_id, p_data_rota, p_customer_user_id, 'reservado', 'vaga reservada', p_dedupe_key, p_phone_keys[1],
          public.whatsapp_phone_candidates(p_phone_keys[1]), v_fim_portao)
  RETURNING id INTO v_id;
  RETURN QUERY SELECT 'reservado'::text, v_id;
END
$fn$;
REVOKE ALL ON FUNCTION public.whatsapp_disparo_rota_reservar(uuid,date,uuid,text,text[]) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_disparo_rota_reservar(uuid,date,uuid,text,text[]) TO service_role;

-- ── 4b. Reserva comum (RECRIADA — viva desde 20261114210026) ────────────────────────────────
-- Caminho ÚNICO de todo template pago (1-toque, motor, status do pedido). Mantém tudo do PR-1
-- (idempotência pela dedupe_key, retry só de recusa PROVADA por compare-and-set, teto diário) e:
--   · pega a MESMA trava advisory do portão do motor: as contagens dos dois produtores valem juntas;
--   · origem de marketing ('proposta','rota'): destinatário NOVO com o tier cheio ⇒ 'cap_meta' (a MESMA
--     contagem do motor). Transacional ('status_pedido') e 'manual' entram na conta, mas não são
--     barrados por ela — o teto do motor não pode calar um aviso de pedido faturado;
--   · proposta AUTOMÁTICA (origem 'proposta' e nenhum autor humano: o 1-toque sempre manda o staff
--     em p_disparado_por) só sai consumindo a vaga VIVA do motor desta dedupe_key — relê chave, piloto,
--     template, consentimento/dono do telefone (whatsapp_disparo_rota_destino nas variantes da vaga) e
--     exige conversa e destino = phone_key da vaga, a janela de disparo e a agenda (rota ATIVA em hoje+1)
--     relidas AGORA;
--   · TODA proposta (motor e 1-toque) exige OFERTAS vigente do cliente no telefone do `to`, lido DEPOIS
--     da trava telefone → cliente da tabela única. Recusa ⇒ 'vaga_recusada:<motivo>', nada reservado.
-- Tudo isso DEPOIS do claim e DENTRO do bloco: a recusa desfaz o claim pelo savepoint (como o teto).
-- A releitura INTEIRA da vaga do motor (Codex D4-r3 L-motor): configuração, janela de disparo, agenda, cidade, destino,
-- conversa, elegibilidade (inclusive a janela humana do CLIENTE) e o teto do dia — STABLE, para entrar na consulta final
-- única da reserva comum (whatsapp_template_reservar) junto com o veto e o tier. NULL = pode; senão o motivo.
CREATE OR REPLACE FUNCTION public.whatsapp_disparo_rota_vaga_leitura(
  p_vaga_id uuid, p_template_nome text, p_conversation_id uuid, p_dedupe_key text, p_ref timestamptz)
RETURNS text
LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path = public, pg_temp
AS $fn$
DECLARE
  v_vaga   public.whatsapp_disparo_rota_log%ROWTYPE;
  v_mcfg   public.whatsapp_disparo_rota_config%ROWTYPE;
  v_el     record;
  v_motivo text;
BEGIN
  SELECT l.* INTO v_vaga FROM public.whatsapp_disparo_rota_log l WHERE l.id = p_vaga_id AND l.decisao = 'reservado';
  IF NOT FOUND THEN
    RETURN 'vaga_ausente';
  END IF;
  SELECT m.* INTO v_mcfg FROM public.whatsapp_disparo_rota_config m WHERE m.id;
  IF NOT FOUND THEN
    v_motivo := 'config_ausente';
  ELSIF v_mcfg.envio_ativo IS NOT TRUE THEN
    v_motivo := 'chave_desligada';
  ELSIF (v_mcfg.modo_geral OR v_vaga.customer_user_id = ANY (v_mcfg.piloto_clientes)) IS NOT TRUE THEN
    v_motivo := 'fora_do_piloto';
  ELSIF (SELECT t.ativo FROM public.whatsapp_templates t WHERE t.nome = p_template_nome) IS NOT TRUE THEN
    v_motivo := 'template_inativo';
  -- janela de disparo relida AGORA (o lote leva minutos; a cotação, segundos): fora dela, nada sai
  ELSIF NOT EXISTS (SELECT 1 FROM public.route_disparo_config r
                     WHERE r.id
                       AND (p_ref AT TIME ZONE 'America/Sao_Paulo')::time >= r.disparo_inicio
                       AND (p_ref AT TIME ZONE 'America/Sao_Paulo')::time < r.disparo_corte) THEN
    v_motivo := 'fora_da_janela';
  -- a proposta promete entrega na data da rota: a MESMA regra da fila (route-schedule.ts,
  -- resolvePrepForWorkday) relida AGORA — rota = hoje+1 (SP), não cancelada por override e com agenda
  -- semanal ATIVA (não diária) nesse dia da semana (0=dom..6=sáb, como extract(dow)). Codex r5 P1.
  ELSIF v_vaga.data_rota IS DISTINCT FROM ((p_ref AT TIME ZONE 'America/Sao_Paulo')::date + 1) THEN
    v_motivo := 'rota_fora_de_amanha';
  ELSIF EXISTS (SELECT 1 FROM public.route_calendar_override o
                 WHERE o.data = v_vaga.data_rota AND o.cancela_rota IS TRUE) THEN
    v_motivo := 'rota_cancelada';
  ELSIF NOT EXISTS (SELECT 1 FROM public.route_schedule s
                     WHERE s.ativo IS TRUE AND s.is_daily IS NOT TRUE
                       AND s.weekday = pg_catalog.date_part('dow', v_vaga.data_rota)::integer) THEN
    v_motivo := 'rota_inativa';
  -- a CIDADE do cliente segue na agenda (Codex r6 P1-8): desativar Formiga não pode ser mascarado por
  -- Pimenta ativa no mesmo dia. Diária vale em qualquer dia (a mesma regra da fila); sem cidade = recusa.
  ELSIF NOT EXISTS (SELECT 1 FROM public.route_schedule s
                     WHERE s.ativo IS TRUE AND s.city = v_vaga.rota_cidade AND s.uf = v_vaga.rota_uf
                       AND (s.is_daily IS TRUE
                            OR s.weekday = pg_catalog.date_part('dow', v_vaga.data_rota)::integer)) THEN
    v_motivo := 'cidade_fora_da_rota';
  ELSE
    v_motivo := public.whatsapp_disparo_rota_destino_leitura(v_vaga.customer_user_id,
                                                            public.whatsapp_phone_candidates(v_vaga.phone_keys[1]), p_ref);
    IF v_motivo IS NULL AND NOT EXISTS (
         SELECT 1 FROM public.whatsapp_conversations c
          WHERE c.id = p_conversation_id AND c.phone_key = v_vaga.phone_key
            AND c.customer_user_id = v_vaga.customer_user_id) THEN
      v_motivo := 'conversa_divergente';
    END IF;
    -- Codex r15 P1-5 (decisão B, regra 6b): a elegibilidade INTEIRA relida sob as travas e com a configuração
    -- relida — supressão por compra, cadência (proposta manual ou não de OUTRA dedupe), opt-out do cliente e
    -- janela — sem a PRÓPRIA tentativa (send e vaga desta dedupe, inclusive o retry).
    IF v_motivo IS NULL THEN
      SELECT e.* INTO v_el FROM public.whatsapp_disparo_rota_elegibilidade(
        ARRAY[v_vaga.customer_user_id], p_ref, v_mcfg.supressao_compra_dias,
        v_mcfg.cadencia_proposta_dias, p_dedupe_key) e;
      IF NOT FOUND THEN
        RAISE EXCEPTION 'whatsapp_template_reservar: elegibilidade sem linha para o cliente (fail-closed)';
      ELSIF v_el.opt_out THEN
        v_motivo := 'opt_out';
      ELSIF v_el.janela_aberta THEN
        v_motivo := 'janela_aberta_com_humano';
      ELSIF v_el.proposta_recente THEN
        v_motivo := 'cadencia_proposta';
      ELSIF v_el.comprou_recente THEN
        v_motivo := 'comprou_recente';
      END IF;
    END IF;
    -- Codex r14 P1-4: o TETO do dia relido (v_mcfg é lido depois das travas), sem contar a própria vaga
    IF v_motivo IS NULL AND (SELECT count(*) FROM public.whatsapp_disparo_rota_log l
                              WHERE l.decisao IN ('reservado','enviado','incerto') AND l.id <> v_vaga.id
                                AND (l.criado_em AT TIME ZONE 'America/Sao_Paulo')::date
                                    = (p_ref AT TIME ZONE 'America/Sao_Paulo')::date) >= v_mcfg.max_envios_dia THEN
      v_motivo := 'cap_dia';
    END IF;
    -- o `to` do POST = +55 || chave da vaga sai do portão de consentimento abaixo (to = +55 || chave da
    -- conversa, e a conversa é a da vaga aqui): uma 2ª conferência aqui seria redundante (sabotagem S26).
  END IF;
  RETURN v_motivo;
END
$fn$;
REVOKE ALL ON FUNCTION public.whatsapp_disparo_rota_vaga_leitura(uuid,text,uuid,text,timestamptz) FROM PUBLIC, anon, authenticated, service_role;

-- O cliente ÚNICO e faturado do pedido do aviso (dedupe 'status_pedido:<conta>:<pedido>:faturado'), com o corpo falando
-- DESTE pedido; NULL = recusa. STABLE: lido no início, depois das travas e de novo na consulta final única da reserva.
CREATE OR REPLACE FUNCTION public.whatsapp_reserva_pedido_cliente(p_dedupe_key text, p_body_params jsonb)
RETURNS uuid
LANGUAGE sql STABLE SECURITY INVOKER SET search_path = public, pg_temp
AS $fn$
  SELECT CASE WHEN count(DISTINCT so.customer_user_id) = 1 AND bool_and(so.customer_user_id IS NOT NULL)
                   AND bool_and(so.status = 'faturado')
                   AND count(DISTINCT NULLIF(pg_catalog.btrim(pg_catalog.regexp_replace(so.omie_numero_pedido, '[\t\n\v\f\r \u00a0\u1680\u2000-\u200a\u2028\u2029\u202f\u205f\u3000\ufeff]+', ' ', 'g')), '')) = 1
                   AND p_body_params ->> 1 = min(NULLIF(pg_catalog.btrim(
                         pg_catalog.regexp_replace(so.omie_numero_pedido, '[\t\n\v\f\r \u00a0\u1680\u2000-\u200a\u2028\u2029\u202f\u205f\u3000\ufeff]+', ' ', 'g')), ''))
                   AND p_body_params ->> 2 = 'foi faturado'
              THEN min(so.customer_user_id::text)::uuid END
    FROM public.sales_orders so
   WHERE so.account = pg_catalog.split_part(p_dedupe_key, ':', 2)
     AND so.omie_pedido_id::text = pg_catalog.split_part(p_dedupe_key, ':', 3)
     AND so.deleted_at IS NULL
$fn$;
REVOKE ALL ON FUNCTION public.whatsapp_reserva_pedido_cliente(text,jsonb) FROM PUBLIC, anon, authenticated, service_role;

-- O gate COMUM do destino (Codex D4 #6 / D4-r2 #2/#6), numa só consulta (STABLE): pendência (global ∪ linha) e a de
-- QUALQUER cliente alcançado — o da conversa, os vínculos largos da linha e p_extra (o cliente efetivo da proposta/pedido)
-- — e, com p_opt_out, a linha do destino em opt_out (origens sem releitura própria: 'manual'/'rota'). NULL = pode.
CREATE OR REPLACE FUNCTION public.whatsapp_reserva_gate_destino(p_chave text, p_conversa uuid, p_extra uuid, p_opt_out boolean)
RETURNS text
LANGUAGE sql STABLE SECURITY INVOKER SET search_path = public, pg_temp
AS $fn$
  SELECT COALESCE(
    public.whatsapp_inbound_pendencia(p_chave),
    (SELECT min(public.whatsapp_inbound_pendencia_cliente(u.id))
       FROM (SELECT DISTINCT v.id
               FROM unnest(public.whatsapp_vinculos_largos(p_chave)
                           || ARRAY(SELECT c.customer_user_id FROM public.whatsapp_conversations c
                                     WHERE c.id = p_conversa AND c.customer_user_id IS NOT NULL)
                           || ARRAY(SELECT p_extra WHERE p_extra IS NOT NULL)) AS v(id)) AS u),
    CASE WHEN p_opt_out AND EXISTS (
           SELECT 1 FROM public.whatsapp_conversations c
            WHERE c.phone_key = ANY (CASE WHEN p_chave ~ '^[0-9]{10,11}$'
                                          THEN private.whatsapp_consentimento_variantes(p_chave) ELSE ARRAY[p_chave] END)
              AND c.opt_in_status = 'opt_out')
         THEN 'opt_out' END)
$fn$;
REVOKE ALL ON FUNCTION public.whatsapp_reserva_gate_destino(text,uuid,uuid,boolean) FROM PUBLIC, anon, authenticated, service_role;

-- Codex D4 #1: a releitura FINAL da reserva comum (proposta e aviso de pedido), depois das travas, num ÚNICO snapshot
-- (STABLE: o da consulta que a chama). Em READ COMMITTED cada consulta de uma função VOLATILE vê as confirmações até
-- ela; pendência, vigência e vetos lidos em consultas separadas compunham uma autorização que nunca valeu (um PARAR
-- novo confirmado depois da pendência, um VOLTAR antes do opt_out). NULL = pode; senão o motivo. Proposta do motor:
-- também as leituras do destino (destino_leitura), no mesmo snapshot.
CREATE OR REPLACE FUNCTION public.whatsapp_reserva_veto_final(
  p_finalidade text, p_conversa uuid, p_chave text, p_cliente uuid, p_motor boolean, p_ref timestamptz)
RETURNS text
LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path = public, pg_temp
AS $fn$
DECLARE
  v_ckey text;
  v_cli  uuid;
  v_pend text;
BEGIN
  IF p_finalidade NOT IN ('ofertas', 'status_pedido') OR p_chave IS NULL OR p_cliente IS NULL THEN
    RAISE EXCEPTION 'whatsapp_reserva_veto_final: parâmetro inválido' USING ERRCODE = '22023';
  END IF;
  IF p_finalidade = 'ofertas' THEN
    -- Codex r10 P1-7: a conversa relida DEPOIS das travas — a correção cadastral na espera (outro cliente ou outra
    -- chave no fio) recusa: o aceite lido seria o do titular de antes.
    SELECT c.phone_key, c.customer_user_id INTO v_ckey, v_cli FROM public.whatsapp_conversations c WHERE c.id = p_conversa;
    IF v_ckey IS DISTINCT FROM p_chave OR v_cli IS DISTINCT FROM p_cliente THEN
      RETURN 'conversa_divergente';
    END IF;
  END IF;
  IF NOT public.whatsapp_consentimento_vigente('+55' || p_chave, p_finalidade, p_cliente) THEN
    RETURN CASE p_finalidade WHEN 'ofertas' THEN 'sem_consentimento_ofertas' ELSE 'sem_consentimento_status' END;
  END IF;
  -- Codex D3 P0-4: a parada confirmada DURANTE a espera (inclusive sem telefone, que bloqueia todos) recusa; Codex D4-r2
  -- #2: o MESMO gate comum do topo (todos os clientes alcançados pela linha, não só p_cliente), neste snapshot
  v_pend := public.whatsapp_reserva_gate_destino(p_chave, p_conversa, p_cliente, false);
  IF v_pend IS NOT NULL THEN
    RETURN v_pend;
  END IF;
  -- Codex r8 P0-5: o PARAR confirmado entre a leitura da edge e esta reserva — a LINHA do destino em opt_out recusa
  IF EXISTS (SELECT 1 FROM public.whatsapp_conversations c
              WHERE c.phone_key = ANY (private.whatsapp_consentimento_variantes(p_chave))
                AND c.opt_in_status = 'opt_out') THEN
    RETURN 'opt_out';
  END IF;
  -- Codex r8 P0-1: ... e, na proposta, o PARAR por QUALQUER telefone do cliente (o mesmo veto do portão do motor)
  IF p_finalidade = 'ofertas' AND EXISTS (SELECT 1 FROM public.whatsapp_conversations c
                                           WHERE c.customer_user_id = p_cliente AND c.opt_in_status = 'opt_out') THEN
    RETURN 'opt_out_cliente';
  END IF;
  IF p_motor THEN
    RETURN public.whatsapp_disparo_rota_destino_leitura(p_cliente, public.whatsapp_phone_candidates(p_chave), p_ref);
  END IF;
  RETURN NULL;
END
$fn$;
REVOKE ALL ON FUNCTION public.whatsapp_reserva_veto_final(text,uuid,text,uuid,boolean,timestamptz) FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION public.whatsapp_template_reservar(
  p_dedupe_key      text,
  p_template_nome   text,
  p_conversation_id uuid,
  p_phone_e164      text,
  p_body_params     jsonb,
  p_origem          text,
  p_disparado_por   uuid
)
RETURNS TABLE (resultado text, send_id uuid, status_existente text, claim_token uuid)
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $fn$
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

    -- O template de proposta (marketing) só sai como origem 'proposta': outra origem declarada não
    -- pode dispensar o tier nem a vaga do motor.
    IF (p_template_nome = 'colacor_proposta_recompra' AND p_origem IS DISTINCT FROM 'proposta')
       OR (p_template_nome = 'colacor_status_pedido' AND p_origem IS DISTINCT FROM 'status_pedido') THEN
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
             public.whatsapp_disparo_rota_log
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
    -- um dia e a capacidade do outro): recusa RETENTÁVEL (WT429, savepoint desfaz o claim) — nunca 40001 nem terminal
    IF v_motivo IS NULL AND p_origem <> 'proposta'
       AND (v_fim AT TIME ZONE 'America/Sao_Paulo')::date <> (v_ref AT TIME ZONE 'America/Sao_Paulo')::date THEN
      RAISE EXCEPTION 'virada do dia durante a decisão' USING ERRCODE = 'WT429';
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
    WHEN SQLSTATE 'WT431' THEN
      -- idem: claim e consumo da vaga desfeitos; nada autorizado
      RETURN QUERY SELECT v_motivo, NULL::uuid, NULL::text, NULL::uuid;
      RETURN;
  END;

  RETURN QUERY SELECT 'reservado'::text, v_id, 'queued'::text, v_token;
END
$fn$;
-- CREATE OR REPLACE preserva o ACL; reemitido nomeando as roles (matriz do PR-1) por defesa.
REVOKE ALL ON FUNCTION public.whatsapp_template_reservar(text,text,uuid,text,jsonb,text,uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_template_reservar(text,text,uuid,text,jsonb,text,uuid) TO service_role;

-- ── 4b. Evidência do inbound é só do backend (Codex r8 P0-3) ─────────────────────────────────
-- O inbound decide VOLTAR/OFERTAS pelo histórico de whatsapp_messages (wa_timestamp, corpo). O staff só LÊ a
-- conversa no app (useWhatsappInbox); quem escreve são as edges, com service_role. A policy FOR ALL da
-- fundação (20260528140000) deixava um funcionário forjar o horário de um VOLTAR. TRUNCATE nem passa por RLS.
DROP POLICY IF EXISTS "wa_msg_staff_all" ON public.whatsapp_messages;
DROP POLICY IF EXISTS "wa_msg_staff_read" ON public.whatsapp_messages;
CREATE POLICY "wa_msg_staff_read" ON public.whatsapp_messages
  FOR SELECT TO authenticated
  USING (EXISTS (SELECT 1 FROM public.user_roles ur WHERE ur.user_id = (select auth.uid()) AND ur.role IN ('employee','master')));
REVOKE INSERT, UPDATE, DELETE, TRUNCATE ON public.whatsapp_messages FROM PUBLIC, anon, authenticated;

-- ── 5. Cron (09:00 e 12:00 BRT). Dormente ⇒ a edge só simula. Timeout EXPLÍCITO (sync.md). ──
SELECT cron.unschedule(jobid) FROM cron.job WHERE jobname = 'whatsapp-disparo-rota';
SELECT cron.schedule('whatsapp-disparo-rota', '0 12,15 * * *', $cron$
  SELECT net.http_post(url:='https://fzvklzpomgnyikkfkzai.supabase.co/functions/v1/whatsapp-disparo-rota',
    headers:=jsonb_build_object('Content-Type','application/json','x-cron-secret',
      (SELECT decrypted_secret FROM vault.decrypted_secrets WHERE name='CRON_SECRET')),
    body:=jsonb_build_object('origem','cron'), timeout_milliseconds:=150000);
$cron$);

-- ── PÓS: corpos, atributos, ACL, RLS, linha de config, cron ────────────────────────────────
DO $pos$
DECLARE
  r record;
  t text;
BEGIN
  FOR r IN
    SELECT x.alvo, x.este, x.definer, x.caminho, x.svc, p.prosrc, p.prosecdef, p.proconfig
      FROM (VALUES ('public.whatsapp_chave_telefone(text)', '9e6135730549357aa0413fcf95b6e116', false, 'search_path=public, pg_temp', false),
                   ('public.whatsapp_inbound_registrar(text,text,text,text,text,timestamp with time zone,text,boolean)', '3ab0436eb5907ae938339971b41867df', true, 'search_path=public, pg_temp', true),
                   ('public.whatsapp_vinculos_largos(text)', '642f07eb91730ee3a2c7e5112810a39c', false, 'search_path=public, pg_temp', false),
                   ('public.whatsapp_inbound_corte(text[],uuid[])', '53f9fa385a595f7c858b5c2e40f189f6', false, 'search_path=public, pg_temp', false),
                   ('public.whatsapp_inbound_pendencia_linha(text)', 'ecc7d5946f0fcee8fe07094adddd8e2c', false, 'search_path=public, pg_temp', false),
                   ('public.whatsapp_inbound_itens(jsonb)', '91e92f274911afced1fc9da0f1becb03', false, 'search_path=public, pg_temp', false),
                   ('public.whatsapp_inbound_msg_valida(jsonb)', '739952da4ef00f6effc823686e69ca71', false, 'search_path=public, pg_temp', false),
                   ('public.whatsapp_inbound_eh_parada(jsonb)', 'b81d4916aee64db379523268026d2911', false, 'search_path=public, pg_temp', false),
                   ('public.whatsapp_inbound_paradas_do_bruto()', '23b8d2d2752e19ce69f41085bf88afc8', true, 'search_path=public, pg_temp', false),
                   ('public.whatsapp_inbound_linha_descoberta(text)', '83685d726dca7381f40c856baf827324', false, 'search_path=public, pg_temp', false),
                   ('public.whatsapp_inbound_pendencia_cliente(uuid)', '67607980099eaa49f8315cf4742c5e33', false, 'search_path=public, pg_temp', false),
                   ('public.whatsapp_inbound_pendencia(text)', '9d87c6853ed602dd5fa21acc6a86d643', false, 'search_path=public, pg_temp', false),
                   ('public.whatsapp_inbound_reconciliar(timestamp with time zone,boolean)', 'e9d3fb13e4e05bad7d78bac0cab82bc9', true, 'search_path=public, pg_temp', false),
                   ('public.whatsapp_messages_guarda_evidencia()', '78c8279a190a2b7b8bf936ccfbe31bc2', false, 'search_path=public, pg_temp', false),
                   ('public.whatsapp_conversations_guarda_evidencia()', '0bab685f0f12306e08829c63464fb31e', false, 'search_path=public, pg_temp', false),
                   ('public.whatsapp_phone_candidates(text)', 'e4ddd1e0d5c321946cdd1dbdd8e07ce2', false, 'search_path=public, pg_temp', false),
                   ('public.whatsapp_tier_24h(text[],text,timestamptz)', 'c2d938d791d0c5201599bc12638a296b', false, 'search_path=public, pg_temp', false),
                   ('public.whatsapp_disparo_rota_destino(uuid,text[])', '0e3e524573869620728513a4753b8d76', false, 'search_path=public, pg_temp', false),
                   ('public.whatsapp_disparo_rota_destino_leitura(uuid,text[],timestamptz)', '82fd99220f13c36ff39213c18eb354e7', false, 'search_path=public, pg_temp', false),
                   ('public.whatsapp_reserva_veto_final(text,uuid,text,uuid,boolean,timestamptz)', 'd935239792a273de81540f75eb488673', false, 'search_path=public, pg_temp', false),
                   ('public.whatsapp_inbound_mesma_linha(text,text)', '524c1de6bd99d4d40f98394a86afbeb2', false, 'search_path=public, pg_temp', false),
                   ('public.whatsapp_reserva_gate_destino(text,uuid,uuid,boolean)', 'd4c83fece0b1e6b6dcce28fbc8a9dd7a', false, 'search_path=public, pg_temp', false),
                   ('public.whatsapp_disparo_rota_vaga_leitura(uuid,text,uuid,text,timestamptz)', 'd1ed7ec6767a151afc3672753da05b09', false, 'search_path=public, pg_temp', false),
                   ('public.whatsapp_reserva_pedido_cliente(text,jsonb)', 'ab59483a4e81dca37ecfa6d87e33de10', false, 'search_path=public, pg_temp', false),
                   ('public.whatsapp_disparo_rota_elegibilidade(uuid[],timestamp with time zone,integer,integer,text)', '8ee01e167d36b84bdd61a9a299d32124', false, 'search_path=public, pg_temp', true),
                   ('public.whatsapp_disparo_rota_reservar(uuid,date,uuid,text,text[])', '33f4dd3c752584f8ee7d2a420dedb035', true, 'search_path=public, pg_temp', true),
                   ('public.whatsapp_template_reservar(text,text,uuid,text,jsonb,text,uuid)', '9bfb70a38b0701b73d5e6c89abd3758f', true, 'search_path=pg_catalog, pg_temp', true)
           ) x(alvo, este, definer, caminho, svc)
      LEFT JOIN pg_catalog.pg_proc p ON p.oid = to_regprocedure(x.alvo)
  LOOP
    IF r.prosrc IS NULL OR md5(r.prosrc) <> r.este THEN
      RAISE EXCEPTION 'POS FALHOU: % ausente ou com corpo diferente deste arquivo', r.alvo;
    END IF;
    IF r.prosecdef IS DISTINCT FROM r.definer
       OR array_to_string(r.proconfig, ';') IS DISTINCT FROM r.caminho THEN
      RAISE EXCEPTION 'POS FALHOU: atributos de % (SECURITY DEFINER esperado = %, %)', r.alvo, r.definer, r.caminho;
    END IF;
    -- svc: o service_role (edge) executa; helpers: ninguém além do dono (chamados de dentro das DEFINER)
    IF has_function_privilege('anon', r.alvo, 'EXECUTE') OR has_function_privilege('authenticated', r.alvo, 'EXECUTE')
       OR has_function_privilege('service_role', r.alvo, 'EXECUTE') IS DISTINCT FROM r.svc THEN
      RAISE EXCEPTION 'POS FALHOU: ACL de % (service_role executa = %, anon/authenticated nunca)', r.alvo, r.svc;
    END IF;
  END LOOP;
  -- decisão B: nenhuma sobrecarga antiga; R, prontidão e os gatilhos de evidência no lugar
  IF to_regprocedure('public.whatsapp_inbound_registrar(text,text,text,text,text,timestamp with time zone,text)') IS NOT NULL
     OR to_regprocedure('public.whatsapp_disparo_rota_elegibilidade(uuid[],timestamp with time zone,integer,integer)') IS NOT NULL THEN
    RAISE EXCEPTION 'POS FALHOU: assinatura antiga do registrar ou da elegibilidade ainda existe';
  END IF;
  IF (SELECT count(*) FROM information_schema.columns WHERE table_schema = 'public'
        AND (table_name, column_name) IN (('whatsapp_messages', 'reabertura_em'),
                                          ('whatsapp_disparo_rota_config', 'inbound_desde'),
                                          ('whatsapp_disparo_rota_config', 'inbound_reconciliado_em'))) <> 3 THEN
    RAISE EXCEPTION 'POS FALHOU: coluna da decisão B ausente (reabertura_em / inbound_desde / inbound_reconciliado_em)';
  END IF;
  IF (SELECT count(*) FROM pg_catalog.pg_trigger g
       WHERE NOT g.tgisinternal AND g.tgenabled = 'O'
         AND ((g.tgrelid = 'public.whatsapp_messages'::regclass AND g.tgname = 'trg_whatsapp_messages_guarda_evidencia'
               AND g.tgfoid = 'public.whatsapp_messages_guarda_evidencia()'::regprocedure)
           OR (g.tgrelid = 'public.whatsapp_conversations'::regclass AND g.tgname = 'trg_whatsapp_conversations_guarda_evidencia'
               AND g.tgfoid = 'public.whatsapp_conversations_guarda_evidencia()'::regprocedure))) <> 2 THEN
    RAISE EXCEPTION 'POS FALHOU: gatilho de evidência ausente ou desligado';
  END IF;
  -- D4: a pendência de parada nasce no MESMO INSERT do bruto; ninguém do app (nem a edge) lê ou escreve a tabela
  IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_trigger g
                  WHERE NOT g.tgisinternal AND g.tgenabled = 'O'
                    AND g.tgrelid = 'public.whatsapp_webhook_events'::regclass
                    AND g.tgname = 'trg_whatsapp_webhook_events_paradas'
                    AND g.tgfoid = 'public.whatsapp_inbound_paradas_do_bruto()'::regprocedure)
     OR NOT (SELECT c.relrowsecurity FROM pg_catalog.pg_class c WHERE c.oid = 'public.whatsapp_inbound_paradas'::regclass)
     OR EXISTS (SELECT 1 FROM unnest(ARRAY['anon', 'authenticated', 'service_role']) AS gp(papel),
                              unnest(ARRAY['SELECT', 'INSERT', 'UPDATE', 'DELETE', 'TRUNCATE']) AS gv(priv)
                 WHERE has_table_privilege(gp.papel, 'public.whatsapp_inbound_paradas', gv.priv))
     OR to_regprocedure('public.whatsapp_inbound_paradas_brutas()') IS NOT NULL THEN
    RAISE EXCEPTION 'POS FALHOU: pendência de parada (trigger do bruto, RLS ou ACL da tabela) fora do desenho D4';
  END IF;
  IF (SELECT inbound_reconciliado_em FROM public.whatsapp_disparo_rota_config WHERE id) IS NULL
     AND public.whatsapp_inbound_pendencia('37999990001') IS DISTINCT FROM 'inbound_nao_reconciliado' THEN
    RAISE EXCEPTION 'POS FALHOU: o gate de prontidão não fecha a reserva antes da reconciliação';
  END IF;
  -- matriz NECESSÁRIA do writer único (sem ela o 1º envio para ao gravar a cotação): lê, insere, atualiza.
  IF NOT (has_table_privilege('service_role', 'public.whatsapp_disparo_rota_log', 'SELECT')
          AND has_table_privilege('service_role', 'public.whatsapp_disparo_rota_log', 'INSERT')
          AND has_table_privilege('service_role', 'public.whatsapp_disparo_rota_log', 'UPDATE')
          AND has_table_privilege('service_role', 'public.whatsapp_disparo_rota_config', 'SELECT')) THEN
    RAISE EXCEPTION 'POS FALHOU: service_role sem SELECT/INSERT/UPDATE no ledger (ou SELECT na config)';
  END IF;
  -- consentimento é SÓ a tabela única: nenhuma coluna de marketing na conversa (desenho anterior descartado)
  IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public'
              AND table_name = 'whatsapp_conversations' AND column_name IN ('marketing_opt_in_em', 'consentimento_evento_em')) THEN
    RAISE EXCEPTION 'POS FALHOU: coluna de marketing na conversa — o consentimento é whatsapp_consentimentos';
  END IF;
  -- a chave da conversa = a da tabela única (o `to` e o vigente leem o MESMO telefone), e espaço/DDI não enganam
  IF public.whatsapp_chave_telefone('+55 (37) 99999-0001') IS DISTINCT FROM '37999990001'
     OR public.whatsapp_chave_telefone('+55 (37) 99999-0001') IS DISTINCT FROM private.whatsapp_consentimento_chave('+55 (37) 99999-0001')
     OR public.whatsapp_chave_telefone(E'\t+33 9 87 65 43 21') IS DISTINCT FROM '+33987654321'
     OR public.whatsapp_chave_telefone('(37) 9999-0001 ramal 2') IS NOT NULL THEN
    RAISE EXCEPTION 'POS FALHOU: whatsapp_chave_telefone fora do contrato da tabela única';
  END IF;
  -- ledger com telefone integral: só master lê (policy única, por role)
  IF (SELECT count(*) FROM pg_policies WHERE schemaname = 'public' AND tablename = 'whatsapp_disparo_rota_log') <> 1
     OR NOT EXISTS (SELECT 1 FROM pg_policies WHERE schemaname = 'public' AND tablename = 'whatsapp_disparo_rota_log'
                     AND policyname = 'wdrl_master_read' AND cmd = 'SELECT'
                     AND qual LIKE '%''master''%' AND qual NOT LIKE '%employee%') THEN
    RAISE EXCEPTION 'POS FALHOU: leitura do ledger não é só de master';
  END IF;
  -- evidência do inbound: o app só lê; nenhuma policy de escrita, nenhum privilégio de escrita/TRUNCATE (r8 P0-3)
  IF EXISTS (SELECT 1 FROM pg_policies WHERE schemaname = 'public' AND tablename = 'whatsapp_messages' AND cmd <> 'SELECT')
     OR EXISTS (SELECT 1 FROM unnest(ARRAY['anon', 'authenticated']) AS gp(papel),
                              unnest(ARRAY['INSERT', 'UPDATE', 'DELETE', 'TRUNCATE']) AS gv(priv)
                 WHERE has_table_privilege(gp.papel, 'public.whatsapp_messages', gv.priv)) THEN
    RAISE EXCEPTION 'POS FALHOU: whatsapp_messages gravável fora do backend';
  END IF;
  FOREACH t IN ARRAY ARRAY['public.whatsapp_disparo_rota_config', 'public.whatsapp_disparo_rota_log'] LOOP
    IF NOT (SELECT c.relrowsecurity FROM pg_class c WHERE c.oid = to_regclass(t)) THEN
      RAISE EXCEPTION 'POS FALHOU: % sem RLS', t;
    END IF;
    IF has_table_privilege('anon', t, 'SELECT') OR has_table_privilege('anon', t, 'INSERT')
       OR has_table_privilege('authenticated', t, 'INSERT') OR has_table_privilege('authenticated', t, 'UPDATE')
       OR has_table_privilege('authenticated', t, 'DELETE') THEN
      RAISE EXCEPTION 'POS FALHOU: % com escrita (ou leitura anon) aberta', t;
    END IF;
    IF has_table_privilege('service_role', t, 'DELETE') OR has_table_privilege('service_role', t, 'TRUNCATE') THEN
      RAISE EXCEPTION 'POS FALHOU: service_role pode apagar % (matriz mínima: o ledger é append/update)', t;
    END IF;
  END LOOP;
  -- a config só o founder escreve: a edge (service_role) LÊ.
  IF has_table_privilege('service_role', 'public.whatsapp_disparo_rota_config', 'UPDATE')
     OR has_table_privilege('service_role', 'public.whatsapp_disparo_rota_config', 'INSERT') THEN
    RAISE EXCEPTION 'POS FALHOU: service_role escreve na config — a edge poderia ligar o próprio motor';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.whatsapp_disparo_rota_config WHERE id) THEN
    RAISE EXCEPTION 'POS FALHOU: linha de config ausente';
  END IF;
  IF (SELECT count(*) FROM cron.job WHERE jobname = 'whatsapp-disparo-rota'
         AND active IS TRUE AND schedule = '0 12,15 * * *'
         AND command LIKE '%timeout_milliseconds:=150000%'
         AND command LIKE '%/functions/v1/whatsapp-disparo-rota''%') <> 1 THEN
    RAISE EXCEPTION 'POS FALHOU: cron whatsapp-disparo-rota ausente, duplicado ou sem timeout explícito';
  END IF;
END
$pos$;
