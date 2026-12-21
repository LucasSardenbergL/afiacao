-- Canal WhatsApp PR-6 — follow-up do Codex D4-r9 #3 (P2): a cadência da proposta em HORAS (24 h × dias).
-- `p_agora - make_interval(days => N)` faz aritmética de dia CIVIL no TimeZone da SESSÃO: numa sessão com horário de
-- verão (ex.: Australia/Sydney) o limite inferior da cadência recua 1 h na troca e uma proposta antiga volta a ser
-- "recente". Em UTC (configuração do projeto) o resultado é o mesmo de antes; agora ele não depende mais do fuso.
-- Única mudança no corpo: make_interval(days => p_cadencia_dias) → make_interval(hours => 24 * p_cadencia_dias).
-- Assinatura, retorno, volatilidade e SECURITY iguais (CREATE OR REPLACE preserva o ACL; REVOKE/GRANT reemitidos).

-- PRE: o corpo vivo é o do PR-6 (20261213120000) ou já o desta migration (re-aplicação idempotente)
DO $pre$
DECLARE v_md5 text;
BEGIN
  SELECT md5(p.prosrc) INTO v_md5 FROM pg_catalog.pg_proc p
   WHERE p.oid = to_regprocedure('public.whatsapp_disparo_rota_elegibilidade(uuid[],timestamp with time zone,integer,integer,text)');
  IF v_md5 IS NULL THEN
    RAISE EXCEPTION 'PRE FALHOU: whatsapp_disparo_rota_elegibilidade ausente — aplique antes 20261213120000_whatsapp_disparo_rota';
  END IF;
  IF v_md5 NOT IN ('8ee01e167d36b84bdd61a9a299d32124', '22531eea10091319189c3f10114e1288') THEN
    RAISE EXCEPTION 'PRE FALHOU: corpo alheio vivo em whatsapp_disparo_rota_elegibilidade (md5 %) — conciliar antes', v_md5;
  END IF;
END
$pre$;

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
         COALESCE(p.em >= p_agora - make_interval(hours => 24 * p_cadencia_dias), false),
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

-- PÓS: corpo novo vivo e ACL fechado (PUBLIC/anon/authenticated sem EXECUTE; service_role com)
DO $pos$
DECLARE v_oid regprocedure :=
  to_regprocedure('public.whatsapp_disparo_rota_elegibilidade(uuid[],timestamp with time zone,integer,integer,text)');
BEGIN
  IF (SELECT md5(p.prosrc) FROM pg_catalog.pg_proc p WHERE p.oid = v_oid) IS DISTINCT FROM '22531eea10091319189c3f10114e1288' THEN
    RAISE EXCEPTION 'PÓS FALHOU: corpo de whatsapp_disparo_rota_elegibilidade diferente do esperado';
  END IF;
  IF has_function_privilege('anon', v_oid, 'EXECUTE') OR has_function_privilege('authenticated', v_oid, 'EXECUTE')
     OR has_function_privilege('public', v_oid, 'EXECUTE') OR NOT has_function_privilege('service_role', v_oid, 'EXECUTE') THEN
    RAISE EXCEPTION 'PÓS FALHOU: ACL de whatsapp_disparo_rota_elegibilidade';
  END IF;
END
$pos$;
