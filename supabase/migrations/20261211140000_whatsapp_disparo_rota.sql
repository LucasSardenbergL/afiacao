-- ============================================================================================
-- 20261211140000 · Canal WhatsApp PR-6 — motor de disparo por rota (DORMENTE) [money-path]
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
--
-- ORDEM DE DEPLOY: edge `whatsapp-disparo-rota` publicada ANTES desta migration (senão o cron
-- bate 404 — inócuo, mas é ruído em net._http_response).
-- Caminho: `bun run db:aplicar` (o executor dá a transação — por isso SEM BEGIN/COMMIT aqui).
-- Idempotente: re-aplicar é seguro (IF NOT EXISTS, ON CONFLICT DO NOTHING, cron por nome).
-- ============================================================================================

-- PRE: o que este arquivo LÊ tem de existir na forma que ele espera; funções deste arquivo, se já
-- existirem, têm de ser ESTE corpo (outra sessão com corpo diferente ⇒ aborta, nada é sobrescrito).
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
           ('whatsapp_template_sends', 'conversation_id'),
           ('whatsapp_conversations', 'customer_user_id'), ('whatsapp_conversations', 'opt_in_status'),
           ('whatsapp_conversations', 'last_inbound_at'), ('whatsapp_conversations', 'phone_key'),
           ('whatsapp_conversations', 'legal_hold'),
           ('route_disparo_config', 'meta_tier_cap'),
           ('sales_orders', 'customer_user_id'), ('sales_orders', 'status'), ('sales_orders', 'deleted_at'),
           ('sales_orders', 'order_date_kpi'), ('sales_orders', 'created_at'))) <> 20 THEN
    RAISE EXCEPTION 'PRE FALHOU: falta coluna que o motor lê (templates/sends/conversas/route_disparo_config/sales_orders)';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.whatsapp_templates WHERE nome = 'colacor_proposta_recompra') THEN
    RAISE EXCEPTION 'PRE FALHOU: template colacor_proposta_recompra ausente (seed do PR-1)';
  END IF;
  FOR f IN
    SELECT x.alvo, x.este, p.prosrc
      FROM (VALUES ('public.whatsapp_disparo_rota_elegibilidade(uuid[],timestamp with time zone,integer,integer)', '7db9ba394dd0d94222503d77355421b7'),
                   ('public.whatsapp_disparo_rota_reservar(uuid,date,uuid,text,text[])', '7ace64130bffaffdf8b627e4ac6a5008')) x(alvo, este)
      LEFT JOIN pg_catalog.pg_proc p ON p.oid = to_regprocedure(x.alvo)
  LOOP
    IF f.prosrc IS NOT NULL AND md5(f.prosrc) <> f.este THEN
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
  conversation_id  uuid,
  orcamento_id     uuid,
  detalhe          jsonb NOT NULL DEFAULT '{}'::jsonb,
  CONSTRAINT wdrl_vaga_tem_dedupe CHECK (decisao NOT IN ('reservado','enviado','incerto')
                                          OR (dedupe_key IS NOT NULL AND phone_key IS NOT NULL))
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
DROP POLICY IF EXISTS "wdrl_staff_read" ON public.whatsapp_disparo_rota_log;
CREATE POLICY "wdrl_staff_read" ON public.whatsapp_disparo_rota_log FOR SELECT TO authenticated
  USING (EXISTS (SELECT 1 FROM public.user_roles ur
                  WHERE ur.user_id = (SELECT auth.uid()) AND ur.role IN ('employee','master')));
REVOKE ALL ON public.whatsapp_disparo_rota_log FROM PUBLIC, anon, authenticated, service_role;
GRANT SELECT ON public.whatsapp_disparo_rota_log TO authenticated;
GRANT SELECT, INSERT, UPDATE ON public.whatsapp_disparo_rota_log TO service_role;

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
    -- tentativa conta, menos a recusa PROVADA do provedor (failed + retry_seguro).
    SELECT a.cid, max(t.created_at) AS em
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

  -- Consentimento e dono são do TELEFONE (todas as variantes), não da linha do cliente.
  IF EXISTS (SELECT 1 FROM public.whatsapp_conversations c
              WHERE c.phone_key = ANY (p_phone_keys) AND c.opt_in_status = 'opt_out') THEN
    RETURN QUERY SELECT 'opt_out'::text, NULL::uuid; RETURN;
  END IF;
  IF EXISTS (SELECT 1 FROM public.whatsapp_conversations c
              WHERE c.phone_key = ANY (p_phone_keys) AND c.customer_user_id IS DISTINCT FROM p_customer_user_id) THEN
    RETURN QUERY SELECT 'telefone_sem_dono_inequivoco'::text, NULL::uuid; RETURN;
  END IF;
  -- Marketing exige opt-in REGISTRADO (spec do canal: piloto só com opt-in). 'unknown' não autoriza.
  IF NOT EXISTS (SELECT 1 FROM public.whatsapp_conversations c
                  WHERE c.phone_key = ANY (p_phone_keys) AND c.customer_user_id = p_customer_user_id
                    AND c.opt_in_status = 'opt_in' AND c.legal_hold IS NOT TRUE) THEN
    RETURN QUERY SELECT 'sem_opt_in'::text, NULL::uuid; RETURN;
  END IF;
  IF EXISTS (SELECT 1 FROM public.whatsapp_conversations c
              WHERE c.phone_key = ANY (p_phone_keys) AND c.last_inbound_at >= now() - interval '24 hours') THEN
    RETURN QUERY SELECT 'janela_aberta_com_humano'::text, NULL::uuid; RETURN;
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
  -- Tier Meta = destinatários ÚNICOS (telefone canônico) em 24h de QUALQUER template, pelo instante
  -- efetivo da tentativa (retry atualiza reservado_em). Conta o incerto e as vagas do motor em voo sem
  -- envio contável. Só a recusa provada (failed+retry_seguro) sai. Destinatário já contado não consome.
  WITH envios AS (
    SELECT COALESCE(c.phone_key, regexp_replace(t.phone_e164, '\D', '', 'g')) AS chave
      FROM public.whatsapp_template_sends t
      LEFT JOIN public.whatsapp_conversations c ON c.id = t.conversation_id
     WHERE GREATEST(t.created_at, COALESCE(t.reservado_em, t.created_at)) >= now() - interval '24 hours'
       AND NOT (t.status = 'failed' AND t.retry_seguro IS TRUE)
  ), voo AS (
    SELECT l.phone_key AS chave
      FROM public.whatsapp_disparo_rota_log l
     WHERE l.decisao IN ('reservado','incerto') AND l.criado_em >= now() - interval '24 hours'
       AND NOT EXISTS (SELECT 1 FROM public.whatsapp_template_sends t
                        WHERE t.dedupe_key = l.dedupe_key AND NOT (t.status = 'failed' AND t.retry_seguro IS TRUE))
  ), tudo AS (
    SELECT chave FROM envios UNION SELECT chave FROM voo
  )
  SELECT count(*), COALESCE(bool_or(tudo.chave = ANY (p_phone_keys)), false) INTO v_24h, v_contado FROM tudo;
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
    (execucao_id, data_rota, customer_user_id, decisao, motivo, dedupe_key, phone_key)
  VALUES (p_execucao_id, p_data_rota, p_customer_user_id, 'reservado', 'vaga reservada', p_dedupe_key, p_phone_keys[1])
  RETURNING id INTO v_id;
  RETURN QUERY SELECT 'reservado'::text, v_id;
END
$fn$;
REVOKE ALL ON FUNCTION public.whatsapp_disparo_rota_reservar(uuid,date,uuid,text,text[]) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_disparo_rota_reservar(uuid,date,uuid,text,text[]) TO service_role;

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
    SELECT x.alvo, x.este, x.definer, p.prosrc, p.prosecdef, p.proconfig
      FROM (VALUES ('public.whatsapp_disparo_rota_elegibilidade(uuid[],timestamp with time zone,integer,integer)', '7db9ba394dd0d94222503d77355421b7', false),
                   ('public.whatsapp_disparo_rota_reservar(uuid,date,uuid,text,text[])', '7ace64130bffaffdf8b627e4ac6a5008', true)) x(alvo, este, definer)
      LEFT JOIN pg_catalog.pg_proc p ON p.oid = to_regprocedure(x.alvo)
  LOOP
    IF r.prosrc IS NULL OR md5(r.prosrc) <> r.este THEN
      RAISE EXCEPTION 'POS FALHOU: % ausente ou com corpo diferente deste arquivo', r.alvo;
    END IF;
    IF r.prosecdef IS DISTINCT FROM r.definer
       OR array_to_string(r.proconfig, ';') IS DISTINCT FROM 'search_path=public, pg_temp' THEN
      RAISE EXCEPTION 'POS FALHOU: atributos de % (SECURITY DEFINER esperado = %, search_path)', r.alvo, r.definer;
    END IF;
    IF has_function_privilege('anon', r.alvo, 'EXECUTE') OR has_function_privilege('authenticated', r.alvo, 'EXECUTE')
       OR NOT has_function_privilege('service_role', r.alvo, 'EXECUTE') THEN
      RAISE EXCEPTION 'POS FALHOU: % deveria ser executável só por service_role', r.alvo;
    END IF;
  END LOOP;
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
