-- ============================================================================================
-- 20261211150000 · Canal WhatsApp PR-6 — motor de disparo por rota (DORMENTE) [money-path]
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
--     chave ligada + template ativo + cliente no piloto + opt-in REGISTRADO e dono inequívoco do
--     telefone + elegibilidade revalidada no instante + folga no tier Meta (destinatário único em 24h,
--     qualquer template) e no teto do dia. Com a chave desligada NADA reserva, mesmo que a edge tenha bug.
--   · cron `whatsapp-disparo-rota` 09:00 e 12:00 BRT, com timeout_milliseconds explícito.
--     Dormente ⇒ a edge só SIMULA e grava o porquê.
--   · helpers: whatsapp_phone_candidates (espelho SQL de waPhoneCandidates), whatsapp_disparo_rota_destino
--     (consentimento + dono do TELEFONE, inclusive em profiles) e whatsapp_tier_24h (destinatários únicos).
--
--   · whatsapp_conversations.marketing_opt_in_em — consentimento EXPLÍCITO para marketing (decisão do
--     founder 2026-12-11): só a palavra-chave OFERTAS do cliente grava (whatsapp-inbound, writer único);
--     PARAR zera. Responder uma pergunta de atendimento NÃO é aceite de ofertas. Trigger novo
--     (whatsapp_conversations_guarda_marketing) impede que staff/client grave a coluna.
--   · whatsapp_conversations.consentimento_evento_em — instante (wa_timestamp) do último evento de
--     consentimento aplicado: um VOLTAR/OFERTAS mais velho que ele não muda nada (entrega fora de ordem).
--   · trigger whatsapp_conversations_opt_out_zera_marketing — INVARIANTE da tabela: opt_out ⇒ sem aceite de
--     ofertas, venha a escrita de onde vier (edge velha, SQL na mão).
--   · whatsapp_chave_telefone(text) — a chave da conversa: BR = nacional canônica; DDI explícito ≠ 55 =
--     '+dígitos'. Espelhada (bloco MIRROR wa-chave-telefone) na whatsapp-send-template.
--   · whatsapp_inbound_registrar(...) — o consentimento do inbound numa TRANSAÇÃO por telefone (trava
--     advisory): find-or-create da conversa, dedupe da mensagem, transição ordenada por wa_timestamp e a
--     mensagem gravada juntas. A edge whatsapp-inbound só chama isto e devolve 5xx se falhar (a Meta
--     reentrega). Só service_role executa.
--
-- O QUE RECRIA (função VIVA — PRE trava e confere o corpo de prod antes):
--   · whatsapp_template_reservar (20261114210026) — a reserva comum de TODO template pago passa a:
--     (a) pegar a MESMA trava advisory do portão do motor (serializa motor × 1-toque × status);
--     (b) para origem de marketing ('proposta','rota') conferir o tier Meta com a MESMA contagem do
--         motor (whatsapp_tier_24h) — destinatário novo além do teto ⇒ 'cap_meta', nada reservado;
--     (c) proposta AUTOMÁTICA (origem 'proposta' sem autor humano = service_role) só sai consumindo a
--         vaga viva do motor pela dedupe_key: relê chave, piloto, template, consentimento/dono do
--         telefone e confere conversa e destino contra a phone_key da vaga, a JANELA de disparo
--         (route_disparo_config) e a AGENDA (rota não cancelada, não vencida) no instante do POST. O
--         1-toque (autor humano) segue sem vaga. Assinatura, retorno e ACL IGUAIS.
--
-- ORDEM DE DEPLOY: edges `whatsapp-disparo-rota` e `whatsapp-send-template` publicadas ANTES desta
-- migration (senão o cron bate 404 — inócuo, mas é ruído em net._http_response). A edge
-- `whatsapp-inbound` vai DEPOIS: ela chama whatsapp_inbound_registrar (antes da migration, 5xx e a Meta
-- reentrega — nada se perde, mas nada se registra).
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
           ('sales_orders', 'customer_user_id'), ('sales_orders', 'status'), ('sales_orders', 'deleted_at'),
           ('sales_orders', 'order_date_kpi'), ('sales_orders', 'created_at'))) <> 49 THEN
    RAISE EXCEPTION 'PRE FALHOU: falta coluna que o motor lê (templates/sends/conversas/mensagens/carteira/rota/sales_orders/profiles)';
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
  FOR f IN
    SELECT x.alvo, x.aceitos, x.exigida, p.prosrc
      FROM (VALUES ('public.whatsapp_conversations_guarda_marketing()', ARRAY['c05afd1144d283244304ca03f54bf69f'], false),
                   ('public.whatsapp_conversations_opt_out_zera_marketing()', ARRAY['4686eedd05b37c1ceec11490bcbba549'], false),
                   ('public.whatsapp_chave_telefone(text)', ARRAY['97bb2fa95c21a6175312bd5ccbbaf8b7'], false),
                   ('public.whatsapp_inbound_registrar(text,text,text,text,text,timestamp with time zone,text)', ARRAY['20776563aa4e3da8c61b2a6b665c3bd4'], false),
                   ('public.whatsapp_phone_candidates(text)', ARRAY['e4ddd1e0d5c321946cdd1dbdd8e07ce2'], false),
                   ('public.whatsapp_tier_24h(text[],text)', ARRAY['900c65d5b5771f242686262817559e9d'], false),
                   ('public.whatsapp_disparo_rota_destino(uuid,text[])', ARRAY['39a7681a949de9a90ca58314aa4a7540'], false),
                   ('public.whatsapp_disparo_rota_elegibilidade(uuid[],timestamp with time zone,integer,integer)', ARRAY['e5308bd7ca9befd66c5af1c6f00dcd73'], false),
                   ('public.whatsapp_disparo_rota_reservar(uuid,date,uuid,text,text[])', ARRAY['db8aace528ea7b45ece2f173c8cce6c6'], false),
                   ('public.whatsapp_template_reservar(text,text,uuid,text,jsonb,text,uuid)',
                    ARRAY['7d969cca83050a22427cd1781864b72d', '973bc4d71d0fcc7af69f97e99c9fd414', 'ca3dc69ec154343e10f1439cdb78993c'], true)) x(alvo, aceitos, exigida)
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

-- ── 1b. Consentimento de MARKETING explícito (coluna dedicada, 1 writer) ─────────────────────
-- opt_in_status segue sendo o consentimento de CONVERSA (1ª resposta ⇒ opt_in; PARAR/VOLTAR). Para
-- marketing (proposta do motor) o aceite tem FINALIDADE: o cliente manda OFERTAS. Escritor único:
-- whatsapp_inbound_registrar (chamada pela edge whatsapp-inbound) — grava o instante da mensagem OFERTAS e
-- NULL no PARAR (VOLTAR não revive marketing).
ALTER TABLE public.whatsapp_conversations ADD COLUMN IF NOT EXISTS marketing_opt_in_em timestamptz;
COMMENT ON COLUMN public.whatsapp_conversations.marketing_opt_in_em IS
  'PR-6: instante (wa_timestamp) do aceite EXPLÍCITO de ofertas (o cliente mandou OFERTAS neste número). NULL = sem '
  'aceite. Writer único: whatsapp_inbound_registrar. opt_out zera (trigger). Exigido por whatsapp_disparo_rota_destino.';
ALTER TABLE public.whatsapp_conversations ADD COLUMN IF NOT EXISTS consentimento_evento_em timestamptz;
COMMENT ON COLUMN public.whatsapp_conversations.consentimento_evento_em IS
  'PR-6: wa_timestamp do último evento de consentimento aplicado (PARAR/VOLTAR/OFERTAS). Um VOLTAR/OFERTAS com '
  'instante <= este não muda nada (entrega fora de ordem). Writer único: whatsapp_inbound_registrar.';

CREATE OR REPLACE FUNCTION public.whatsapp_conversations_guarda_marketing()
RETURNS trigger
LANGUAGE plpgsql SECURITY INVOKER SET search_path = public, pg_temp
AS $fn$
BEGIN
  -- Allowlist (fail-closed), igual à guarda do opt_in_status: só os papéis de servidor.
  IF current_user IN ('service_role', 'postgres', 'supabase_admin') THEN
    RETURN NEW;
  END IF;
  IF (TG_OP = 'INSERT' AND (NEW.marketing_opt_in_em IS NOT NULL OR NEW.consentimento_evento_em IS NOT NULL))
     OR (TG_OP = 'UPDATE' AND (NEW.marketing_opt_in_em IS DISTINCT FROM OLD.marketing_opt_in_em
                               OR NEW.consentimento_evento_em IS DISTINCT FROM OLD.consentimento_evento_em)) THEN
    RAISE EXCEPTION 'aceite de ofertas só muda pelo próprio cliente (OFERTAS no WhatsApp)' USING ERRCODE = '42501';
  END IF;
  RETURN NEW;
END
$fn$;
REVOKE ALL ON FUNCTION public.whatsapp_conversations_guarda_marketing() FROM PUBLIC, anon, authenticated, service_role;
DROP TRIGGER IF EXISTS trg_whatsapp_conversations_guarda_marketing ON public.whatsapp_conversations;
CREATE TRIGGER trg_whatsapp_conversations_guarda_marketing
  BEFORE INSERT OR UPDATE OF marketing_opt_in_em, consentimento_evento_em ON public.whatsapp_conversations
  FOR EACH ROW EXECUTE FUNCTION public.whatsapp_conversations_guarda_marketing();

-- INVARIANTE da tabela (não da edge): conversa em opt_out nunca carrega aceite de ofertas. Vale para
-- qualquer escritor — edge publicada antes desta migration, PostgREST com cache velho, SQL na mão.
-- Todos os papéis (inclusive service_role): é a regra, não uma permissão.
CREATE OR REPLACE FUNCTION public.whatsapp_conversations_opt_out_zera_marketing()
RETURNS trigger
LANGUAGE plpgsql SECURITY INVOKER SET search_path = public, pg_temp
AS $fn$
BEGIN
  IF NEW.opt_in_status = 'opt_out' THEN
    NEW.marketing_opt_in_em := NULL;
  END IF;
  RETURN NEW;
END
$fn$;
REVOKE ALL ON FUNCTION public.whatsapp_conversations_opt_out_zera_marketing() FROM PUBLIC, anon, authenticated, service_role;
DROP TRIGGER IF EXISTS trg_whatsapp_conversations_opt_out_zera_marketing ON public.whatsapp_conversations;
CREATE TRIGGER trg_whatsapp_conversations_opt_out_zera_marketing
  BEFORE INSERT OR UPDATE ON public.whatsapp_conversations
  FOR EACH ROW EXECUTE FUNCTION public.whatsapp_conversations_opt_out_zera_marketing();

-- ── 2. Ledger de decisões ───────────────────────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS public.whatsapp_disparo_rota_log (
  id               uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  execucao_id      uuid NOT NULL,
  criado_em        timestamptz NOT NULL DEFAULT now(),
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
CREATE INDEX IF NOT EXISTS idx_wdrl_vagas ON public.whatsapp_disparo_rota_log (criado_em)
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
-- Espelho SQL de waPhoneCandidates (src/lib/whatsapp/inbound.ts): a 1ª é a chave CANÔNICA (a mesma que
-- whatsapp-send-template/whatsapp-inbound gravam em whatsapp_conversations.phone_key); a 2ª, a variante
-- com/sem o 9. Ilegível ⇒ '{}' (nunca NULL). Diferença DELIBERADA do TS: zeros à esquerda saem ANTES do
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

-- A chave da conversa (whatsapp_conversations.phone_key) de um telefone — a MESMA para o inbound e para a
-- whatsapp-send-template (espelho TS no bloco MIRROR wa-chave-telefone). DDI explícito ('+' ou '00'):
-- 55 com 12-13 dígitos = BR (chave nacional canônica); 55 fora disso = ilegível; outro DDI = '+dígitos'
-- (chave própria: o francês +33 9 87 65 43 21 nunca vira a conversa do brasileiro (33) 98765-4321).
-- Sem DDI explícito = número BR (cadastro). O inbound passa '+' || from (a Meta manda sempre com DDI).
-- Ilegível ⇒ NULL.
CREATE OR REPLACE FUNCTION public.whatsapp_chave_telefone(p_phone text)
RETURNS text
LANGUAGE plpgsql IMMUTABLE SECURITY INVOKER SET search_path = public, pg_temp
AS $fn$
DECLARE
  s text := btrim(COALESCE(p_phone, ''));
  d text := regexp_replace(COALESCE(p_phone, ''), '\D', '', 'g');
BEGIN
  IF left(s, 1) = '+' OR left(d, 2) = '00' THEN
    d := regexp_replace(d, '^0+', '');
    IF left(d, 2) = '55' THEN
      IF length(d) BETWEEN 12 AND 13 THEN RETURN (public.whatsapp_phone_candidates(d))[1]; END IF;
      RETURN NULL;
    END IF;
    IF length(d) BETWEEN 8 AND 15 THEN RETURN '+' || d; END IF;
    RETURN NULL;
  END IF;
  RETURN (public.whatsapp_phone_candidates(d))[1];
END
$fn$;

-- Tier Meta = destinatários ÚNICOS (telefone canônico) em 24h de QUALQUER template, pelo instante efetivo
-- da tentativa (retry atualiza reservado_em). Conta o incerto e as vagas do motor em voo sem envio
-- contável. Só a recusa provada (failed+retry_seguro) sai. `contado` = o destino (qualquer variante) já
-- está entre eles (não consome vaga nova). p_ignorar_dedupe tira da conta a PRÓPRIA tentativa.
-- Usada pelos DOIS produtores (portão do motor e reserva comum), sob a MESMA trava advisory.
CREATE OR REPLACE FUNCTION public.whatsapp_tier_24h(p_phone_keys text[], p_ignorar_dedupe text)
RETURNS TABLE (total bigint, contado boolean)
LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path = public, pg_temp
AS $fn$
BEGIN
  RETURN QUERY
  WITH envios AS (
    SELECT COALESCE(c.phone_key, (public.whatsapp_phone_candidates(t.phone_e164))[1],
                    regexp_replace(COALESCE(t.phone_e164, ''), '\D', '', 'g')) AS chave
      FROM public.whatsapp_template_sends t
      LEFT JOIN public.whatsapp_conversations c ON c.id = t.conversation_id
     WHERE GREATEST(t.created_at, COALESCE(t.reservado_em, t.created_at)) >= now() - interval '24 hours'
       AND NOT (t.status = 'failed' AND t.retry_seguro IS TRUE)
       AND t.dedupe_key IS DISTINCT FROM p_ignorar_dedupe
  ), voo AS (
    SELECT l.phone_key AS chave
      FROM public.whatsapp_disparo_rota_log l
     WHERE l.decisao IN ('reservado','incerto') AND l.criado_em >= now() - interval '24 hours'
       AND l.dedupe_key IS DISTINCT FROM p_ignorar_dedupe
       AND NOT EXISTS (SELECT 1 FROM public.whatsapp_template_sends t
                        WHERE t.dedupe_key = l.dedupe_key AND NOT (t.status = 'failed' AND t.retry_seguro IS TRUE))
  ), tudo AS (
    SELECT e.chave FROM envios e UNION SELECT v.chave FROM voo v
  )
  -- `contado` só pela chave CANÔNICA do destino: as variantes servem ao consentimento, não ao tier — a
  -- variante sem o 9 de um celular pode ser a chave de um FIXO (outra conta WhatsApp), e descontar por
  -- ela deixaria 2 destinatários num tier de 1. Errar para "não contado" só gasta uma vaga.
  SELECT count(*)::bigint, COALESCE(bool_or(tudo.chave = p_phone_keys[1]), false) FROM tudo;
END
$fn$;

-- Consentimento e dono são do TELEFONE (todas as variantes), não da linha do cliente. NULL = pode;
-- senão o motivo. Ordem: LGPD (opt-out, legal hold) → dono (conversa e cadastro) → opt-in → humano.
--   · o opt-in tem de estar na conversa da chave CANÔNICA (p_phone_keys[1]) — a MESMA que a
--     whatsapp-send-template acha/cria para postar: o opt-in de uma variante (ex.: o fixo (37) 3222-0001
--     é a variante sem o 9 do celular (37) 93222-0001) não autoriza outro número;
--   · telefone que casa com o cadastro (profiles) de OUTRO usuário é ambíguo, mesmo que a conversa
--     esteja associada a um só (o inbound associa ao 1º perfil que casar). Os aliases fiscais
--     `@placeholder.local` (Colacor SC + Oben) não têm profiles — não contam como "outro dono".
CREATE OR REPLACE FUNCTION public.whatsapp_disparo_rota_destino(p_customer_user_id uuid, p_phone_keys text[])
RETURNS text
LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path = public, pg_temp
AS $fn$
DECLARE
  v_keys text[];
BEGIN
  IF p_customer_user_id IS NULL OR p_phone_keys IS NULL OR cardinality(p_phone_keys) NOT BETWEEN 1 AND 4
     OR EXISTS (SELECT 1 FROM unnest(p_phone_keys) k(v) WHERE k.v IS NULL OR k.v !~ '^[0-9]{10,11}$') THEN
    RAISE EXCEPTION 'whatsapp_disparo_rota_destino: parâmetro inválido' USING ERRCODE = '22023';
  END IF;
  -- As variantes saem do BANCO, da chave canônica: o chamador não escolhe quais telefones são conferidos
  -- (uma lista curta esconderia o opt-out/legal hold de uma variante).
  v_keys := public.whatsapp_phone_candidates(p_phone_keys[1]);
  IF v_keys[1] IS DISTINCT FROM p_phone_keys[1] THEN
    RAISE EXCEPTION 'whatsapp_disparo_rota_destino: chave não canônica' USING ERRCODE = '22023';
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
  -- o destino tem de SER o telefone do cadastro do cliente agora: a chave CANÔNICA da vaga = a chave canônica
  -- do cadastro. Comparar com QUALQUER candidata do cadastro aprovaria o fixo (37) 3222-0001 depois de o
  -- cliente trocar para o celular (37) 93222-0001 (a variante sem o 9 do celular é o fixo).
  IF NOT EXISTS (SELECT 1 FROM public.profiles pr
                  WHERE pr.user_id = p_customer_user_id
                    AND (public.whatsapp_phone_candidates(pr.phone))[1] = v_keys[1]) THEN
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
  IF EXISTS (SELECT 1 FROM public.profiles pr
              WHERE pr.user_id IS DISTINCT FROM p_customer_user_id
                AND pr.phone IS NOT NULL
                AND public.whatsapp_phone_candidates(pr.phone) && v_keys) THEN
    RETURN 'telefone_compartilhado';
  END IF;
  -- Marketing exige o aceite EXPLÍCITO de ofertas (OFERTAS) na conversa canônica, com a conversa em opt_in.
  -- Responder ao atendimento (opt_in de conversa) não basta; 'unknown' muito menos.
  IF NOT EXISTS (SELECT 1 FROM public.whatsapp_conversations c
                  WHERE c.phone_key = v_keys[1] AND c.customer_user_id = p_customer_user_id
                    AND c.opt_in_status = 'opt_in' AND c.marketing_opt_in_em IS NOT NULL) THEN
    RETURN 'sem_opt_in_marketing';
  END IF;
  IF EXISTS (SELECT 1 FROM public.whatsapp_conversations c
              WHERE c.phone_key = ANY (v_keys) AND c.last_inbound_at >= now() - interval '24 hours') THEN
    RETURN 'janela_aberta_com_humano';
  END IF;
  RETURN NULL;
END
$fn$;

REVOKE ALL ON FUNCTION public.whatsapp_phone_candidates(text) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.whatsapp_tier_24h(text[],text) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.whatsapp_disparo_rota_destino(uuid,text[]) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.whatsapp_chave_telefone(text) FROM PUBLIC, anon, authenticated, service_role;

-- ── 3b. Inbound: consentimento numa TRANSAÇÃO por telefone ──────────────────────────────────
-- Chamada pela edge whatsapp-inbound, 1 vez por mensagem do webhook. Tudo junto ou nada (a edge devolve 5xx e
-- a Meta reentrega): find-or-create da conversa, dedupe pela wa_message_id, transição de consentimento e a
-- mensagem. A trava advisory por chave serializa os eventos do MESMO telefone (corrida da 1ª conversa).
-- Regras (precisão > recall: na dúvida, NÃO autoriza marketing):
--   · PARAR (wa_is_stop_keyword — a mesma do push da vendedora; tolera pontuação) SEMPRE vale, em qualquer
--     ordem de entrega: opt_out e sem aceite de ofertas. Revogar a mais nunca manda mensagem a quem não quer.
--   · VOLTAR (sai do opt_out) e OFERTAS (aceite de marketing) são ACEITES: só a mensagem EXATA (espaços nas
--     pontas, caixa e acento normalizados; nada de pontuação/emoji — 'OFERTAS?' é pergunta) e só se o
--     wa_timestamp for POSTERIOR ao último evento de consentimento aplicado (um OFERTAS antigo entregue depois
--     de PARAR+VOLTAR não ressuscita o marketing; empate no mesmo segundo = não aplica). Sem wa_timestamp, não.
--   · OFERTAS só vale com a conversa em opt_in (no opt_out, só VOLTAR). 1ª mensagem REAL do cliente
--     (texto/áudio/imagem) promove unknown → opt_in; evento 'system' não promove.
--   · Nunca altera OUTRA conversa: o VOLTAR de um número não mexe no opt_out de outro.
--   · Cliente da conversa NOVA: o perfil cujo telefone casa (varredura completa no banco, sem o teto de
--     1.000 do PostgREST). Número estrangeiro não casa cadastro BR.
CREATE OR REPLACE FUNCTION public.whatsapp_inbound_registrar(
  p_wa_message_id text, p_from text, p_tipo text, p_body text, p_media_id text,
  p_wa_timestamp timestamptz, p_contact_name text)
RETURNS TABLE (resultado text, conversation_id uuid, opt_in_status text, marketing boolean)
LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path = public, pg_temp
AS $fn$
#variable_conflict use_column
DECLARE
  v_digitos  text := regexp_replace(COALESCE(p_from, ''), '\D', '', 'g');
  v_chave    text;
  v_conv     public.whatsapp_conversations%ROWTYPE;
  v_cliente  uuid;
  v_operador uuid;
  v_palavra  text;
  v_aceite   boolean;
  v_status   text;
  v_mkt      timestamptz;
  v_evento   timestamptz;
  v_agora    timestamptz := clock_timestamp();
BEGIN
  IF p_wa_message_id IS NULL OR btrim(p_wa_message_id) = '' OR length(p_wa_message_id) > 200
     OR p_tipo IS NULL OR p_tipo NOT IN ('text', 'audio', 'image', 'system')
     OR v_digitos !~ '^[0-9]{8,15}$' THEN
    RAISE EXCEPTION 'whatsapp_inbound_registrar: parâmetro inválido' USING ERRCODE = '22023';
  END IF;
  v_chave := public.whatsapp_chave_telefone('+' || v_digitos);
  IF v_chave IS NULL THEN
    RAISE EXCEPTION 'whatsapp_inbound_registrar: telefone ilegível' USING ERRCODE = '22023';
  END IF;

  PERFORM pg_advisory_xact_lock(hashtextextended('whatsapp_inbound:' || v_chave, 0));

  -- dedupe: mensagem já registrada não re-transiciona (um VOLTAR reentregue depois de um PARAR não reabre)
  SELECT c.* INTO v_conv
    FROM public.whatsapp_messages m JOIN public.whatsapp_conversations c ON c.id = m.conversation_id
   WHERE m.wa_message_id = p_wa_message_id;
  IF FOUND THEN
    RETURN QUERY SELECT 'duplicata'::text, v_conv.id, v_conv.opt_in_status, v_conv.marketing_opt_in_em IS NOT NULL;
    RETURN;
  END IF;

  SELECT c.* INTO v_conv FROM public.whatsapp_conversations c WHERE c.phone_key = v_chave FOR UPDATE;
  IF NOT FOUND THEN
    IF left(v_chave, 1) <> '+' THEN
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

  v_status := v_conv.opt_in_status;
  v_mkt    := v_conv.marketing_opt_in_em;
  v_evento := v_conv.consentimento_evento_em;
  v_palavra := upper(translate(regexp_replace(COALESCE(p_body, ''), '^\s+|\s+$', '', 'g'),
                 'àáâãäåèéêëìíîïòóôõöùúûüçñÀÁÂÃÄÅÈÉÊËÌÍÎÏÒÓÔÕÖÙÚÛÜÇÑ',
                 'aaaaaaeeeeiiiiooooouuuucnAAAAAAEEEEIIIIOOOOOUUUUCN'));
  v_aceite := p_tipo = 'text' AND p_wa_timestamp IS NOT NULL
              AND (v_evento IS NULL OR p_wa_timestamp > v_evento);

  IF public.wa_is_stop_keyword(p_body) THEN
    v_status := 'opt_out';
    v_mkt    := NULL;
    v_evento := GREATEST(v_evento, COALESCE(p_wa_timestamp, v_agora));
  ELSIF v_status = 'opt_out' THEN
    IF v_aceite AND v_palavra = 'VOLTAR' THEN
      v_status := 'opt_in';
      v_evento := p_wa_timestamp;
    END IF;
  ELSE
    IF v_status IS DISTINCT FROM 'opt_in' AND p_tipo IN ('text', 'audio', 'image') THEN
      v_status := 'opt_in';
    END IF;
    IF v_status = 'opt_in' AND v_aceite AND v_palavra = 'OFERTAS' THEN
      v_mkt    := p_wa_timestamp;
      v_evento := p_wa_timestamp;
    END IF;
  END IF;

  UPDATE public.whatsapp_conversations AS c
     SET status = 'aberta', last_inbound_at = v_agora, last_message_at = v_agora,
         opt_in_status = v_status, marketing_opt_in_em = v_mkt, consentimento_evento_em = v_evento
   WHERE c.id = v_conv.id;

  INSERT INTO public.whatsapp_messages (conversation_id, wa_message_id, direction, type, body, media_id, wa_timestamp)
  VALUES (v_conv.id, p_wa_message_id, 'in', p_tipo, p_body, p_media_id, p_wa_timestamp);

  -- relê: o trigger de invariante (opt_out ⇒ sem aceite) tem a última palavra
  SELECT c.* INTO v_conv FROM public.whatsapp_conversations c WHERE c.id = v_conv.id;
  RETURN QUERY SELECT 'registrada'::text, v_conv.id, v_conv.opt_in_status, v_conv.marketing_opt_in_em IS NOT NULL;
END
$fn$;
REVOKE ALL ON FUNCTION public.whatsapp_inbound_registrar(text,text,text,text,text,timestamptz,text)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_inbound_registrar(text,text,text,text,text,timestamptz,text) TO service_role;

-- ── 3. Elegibilidade (supressão · cadência · opt-out · janela) ─────────────────────────────
CREATE OR REPLACE FUNCTION public.whatsapp_disparo_rota_elegibilidade(
  p_customer_ids uuid[], p_agora timestamptz, p_supressao_dias integer, p_cadencia_dias integer)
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
     GROUP BY a.cid
    UNION ALL
    SELECT l.customer_user_id, max(l.criado_em)
      FROM public.whatsapp_disparo_rota_log l
     WHERE l.customer_user_id IN (SELECT cid FROM alvo)
       AND l.decisao IN ('reservado','enviado','incerto')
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
REVOKE ALL ON FUNCTION public.whatsapp_disparo_rota_elegibilidade(uuid[],timestamptz,integer,integer)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_disparo_rota_elegibilidade(uuid[],timestamptz,integer,integer) TO service_role;

-- ── 4. Portão: reserva atômica de vaga ──────────────────────────────────────────────────────
-- p_phone_keys = TODAS as variantes nacionais do telefone de destino (waPhoneCandidates: com/sem o 9);
-- a 1ª é a canônica (a mesma phone_key que a whatsapp-send-template usa para achar/criar a conversa).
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

  -- Consentimento e dono do TELEFONE (todas as variantes; opt-in na chave canônica; cadastro de outro
  -- usuário com o mesmo número = ambíguo). A reserva comum reconfere tudo isto antes do POST.
  v_motivo := public.whatsapp_disparo_rota_destino(p_customer_user_id, p_phone_keys);
  IF v_motivo IS NOT NULL THEN
    RETURN QUERY SELECT v_motivo, NULL::uuid; RETURN;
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

  SELECT r.meta_tier_cap INTO v_cap_meta FROM public.route_disparo_config r WHERE r.id;
  IF v_cap_meta IS NULL THEN
    RETURN QUERY SELECT 'config_ausente'::text, NULL::uuid; RETURN;
  END IF;
  -- Tier Meta: a MESMA contagem da reserva comum (whatsapp_tier_24h). Destinatário já contado não consome.
  SELECT tr.total, tr.contado INTO v_24h, v_contado FROM public.whatsapp_tier_24h(p_phone_keys, NULL) tr;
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

  INSERT INTO public.whatsapp_disparo_rota_log
    (execucao_id, data_rota, customer_user_id, decisao, motivo, dedupe_key, phone_key, phone_keys)
  VALUES (p_execucao_id, p_data_rota, p_customer_user_id, 'reservado', 'vaga reservada', p_dedupe_key, p_phone_keys[1],
          public.whatsapp_phone_candidates(p_phone_keys[1]))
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
--     exige conversa e destino = phone_key da vaga, a janela de disparo e a agenda (rota não vencida nem
--     cancelada) relidas AGORA. Recusa ⇒ 'vaga_recusada:<motivo>', nada reservado.
-- Tudo isso DEPOIS do claim e DENTRO do bloco: a recusa desfaz o claim pelo savepoint (como o teto).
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
  v_mcfg     public.whatsapp_disparo_rota_config%ROWTYPE;
  v_motivo   text;
  v_cap      integer;
  v_chaves   text[];
  v_total    bigint;
  v_contado  boolean;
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
    IF p_template_nome = 'colacor_proposta_recompra' AND p_origem IS DISTINCT FROM 'proposta' THEN
      v_motivo := 'vaga_recusada:origem_incompativel';
      RAISE EXCEPTION 'origem incompatível com o template' USING ERRCODE = 'WT431';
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
                             AND (pg_catalog.clock_timestamp() AT TIME ZONE 'America/Sao_Paulo')::time >= r.disparo_inicio
                             AND (pg_catalog.clock_timestamp() AT TIME ZONE 'America/Sao_Paulo')::time < r.disparo_corte) THEN
          v_motivo := 'fora_da_janela';
        -- a proposta promete entrega na data da rota: rota de hoje/passada ou cancelada depois da vaga ⇒ não sai
        ELSIF v_vaga.data_rota <= (pg_catalog.clock_timestamp() AT TIME ZONE 'America/Sao_Paulo')::date THEN
          v_motivo := 'rota_vencida';
        ELSIF EXISTS (SELECT 1 FROM public.route_calendar_override o
                       WHERE o.data = v_vaga.data_rota AND o.cancela_rota IS TRUE) THEN
          v_motivo := 'rota_cancelada';
        ELSE
          v_motivo := public.whatsapp_disparo_rota_destino(v_vaga.customer_user_id, v_vaga.phone_keys);
          IF v_motivo IS NULL AND NOT EXISTS (
               SELECT 1 FROM public.whatsapp_conversations c
                WHERE c.id = p_conversation_id AND c.phone_key = v_vaga.phone_key
                  AND c.customer_user_id = v_vaga.customer_user_id) THEN
            v_motivo := 'conversa_divergente';
          END IF;
          -- o que vai no POST (`to` = dígitos do phone_e164) TEM de ser +55 + a chave da vaga
          IF v_motivo IS NULL AND pg_catalog.regexp_replace(COALESCE(p_phone_e164, ''), '\D', '', 'g')
                                  IS DISTINCT FROM ('55' || v_vaga.phone_key) THEN
            v_motivo := 'destino_divergente';
          END IF;
        END IF;
      END IF;
      IF v_motivo IS NOT NULL THEN
        v_motivo := 'vaga_recusada:' || v_motivo;
        RAISE EXCEPTION 'reserva recusada' USING ERRCODE = 'WT431';
      END IF;
      UPDATE public.whatsapp_disparo_rota_log AS l
         SET send_id = v_id, atualizado_em = pg_catalog.clock_timestamp()
       WHERE l.id = v_vaga.id;
    END IF;

    -- Tier Meta (marketing): a MESMA contagem do motor; a própria tentativa fora da conta.
    IF p_origem IN ('proposta', 'rota') THEN
      SELECT r.meta_tier_cap INTO v_cap FROM public.route_disparo_config r WHERE r.id;
      IF v_cap IS NULL THEN
        RAISE EXCEPTION 'route_disparo_config.meta_tier_cap ausente — nada reservado' USING ERRCODE = '22023';
      END IF;
      -- o destinatário do tier é a chave CANÔNICA (a da conversa; sem conversa, a 1ª candidata do destino)
      v_chaves := ARRAY[COALESCE(
        (SELECT c.phone_key FROM public.whatsapp_conversations c WHERE c.id = p_conversation_id),
        (public.whatsapp_phone_candidates(p_phone_e164))[1])];
      IF v_chaves[1] IS NULL THEN v_chaves := '{}'::text[]; END IF;
      SELECT tr.total, tr.contado INTO v_total, v_contado
        FROM public.whatsapp_tier_24h(COALESCE(v_chaves, '{}'::text[]), p_dedupe_key) tr;
      IF NOT v_contado AND v_total >= v_cap THEN
        v_motivo := 'cap_meta';
        RAISE EXCEPTION 'tier cheio' USING ERRCODE = 'WT431';
      END IF;
    END IF;

    -- O dia contábil é o do instante da reserva, depois do claim (não o início da transação).
    v_instante := pg_catalog.clock_timestamp();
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
      FROM (VALUES ('public.whatsapp_conversations_guarda_marketing()', 'c05afd1144d283244304ca03f54bf69f', false, 'search_path=public, pg_temp', false),
                   ('public.whatsapp_conversations_opt_out_zera_marketing()', '4686eedd05b37c1ceec11490bcbba549', false, 'search_path=public, pg_temp', false),
                   ('public.whatsapp_chave_telefone(text)', '97bb2fa95c21a6175312bd5ccbbaf8b7', false, 'search_path=public, pg_temp', false),
                   ('public.whatsapp_inbound_registrar(text,text,text,text,text,timestamp with time zone,text)', '20776563aa4e3da8c61b2a6b665c3bd4', true, 'search_path=public, pg_temp', true),
                   ('public.whatsapp_phone_candidates(text)', 'e4ddd1e0d5c321946cdd1dbdd8e07ce2', false, 'search_path=public, pg_temp', false),
                   ('public.whatsapp_tier_24h(text[],text)', '900c65d5b5771f242686262817559e9d', false, 'search_path=public, pg_temp', false),
                   ('public.whatsapp_disparo_rota_destino(uuid,text[])', '39a7681a949de9a90ca58314aa4a7540', false, 'search_path=public, pg_temp', false),
                   ('public.whatsapp_disparo_rota_elegibilidade(uuid[],timestamp with time zone,integer,integer)', 'e5308bd7ca9befd66c5af1c6f00dcd73', false, 'search_path=public, pg_temp', true),
                   ('public.whatsapp_disparo_rota_reservar(uuid,date,uuid,text,text[])', 'db8aace528ea7b45ece2f173c8cce6c6', true, 'search_path=public, pg_temp', true),
                   ('public.whatsapp_template_reservar(text,text,uuid,text,jsonb,text,uuid)', 'ca3dc69ec154343e10f1439cdb78993c', true, 'search_path=pg_catalog, pg_temp', true)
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
  -- matriz NECESSÁRIA do writer único (sem ela o 1º envio para ao gravar a cotação): lê, insere, atualiza.
  IF NOT (has_table_privilege('service_role', 'public.whatsapp_disparo_rota_log', 'SELECT')
          AND has_table_privilege('service_role', 'public.whatsapp_disparo_rota_log', 'INSERT')
          AND has_table_privilege('service_role', 'public.whatsapp_disparo_rota_log', 'UPDATE')
          AND has_table_privilege('service_role', 'public.whatsapp_disparo_rota_config', 'SELECT')) THEN
    RAISE EXCEPTION 'POS FALHOU: service_role sem SELECT/INSERT/UPDATE no ledger (ou SELECT na config)';
  END IF;
  -- aceite de ofertas: coluna existe e a guarda está ativa na tabela
  IF NOT EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public'
                  AND table_name = 'whatsapp_conversations' AND column_name = 'marketing_opt_in_em')
     OR NOT EXISTS (SELECT 1 FROM pg_trigger WHERE tgname = 'trg_whatsapp_conversations_guarda_marketing'
                     AND tgrelid = 'public.whatsapp_conversations'::regclass AND tgenabled = 'O')
     OR NOT EXISTS (SELECT 1 FROM pg_trigger WHERE tgname = 'trg_whatsapp_conversations_opt_out_zera_marketing'
                     AND tgrelid = 'public.whatsapp_conversations'::regclass AND tgenabled = 'O')
     OR NOT EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public'
                     AND table_name = 'whatsapp_conversations' AND column_name = 'consentimento_evento_em') THEN
    RAISE EXCEPTION 'POS FALHOU: marketing_opt_in_em/consentimento_evento_em ou as guardas delas ausentes';
  END IF;
  -- ledger com telefone integral: só master lê (policy única, por role)
  IF (SELECT count(*) FROM pg_policies WHERE schemaname = 'public' AND tablename = 'whatsapp_disparo_rota_log') <> 1
     OR NOT EXISTS (SELECT 1 FROM pg_policies WHERE schemaname = 'public' AND tablename = 'whatsapp_disparo_rota_log'
                     AND policyname = 'wdrl_master_read' AND cmd = 'SELECT'
                     AND qual LIKE '%''master''%' AND qual NOT LIKE '%employee%') THEN
    RAISE EXCEPTION 'POS FALHOU: leitura do ledger não é só de master';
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
