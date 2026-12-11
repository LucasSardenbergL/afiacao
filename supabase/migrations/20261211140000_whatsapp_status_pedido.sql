-- ============================================================
-- whatsapp_status_pedido — PR-5 do programa Canal WhatsApp: aviso transacional (utility) de
-- status de pedido, DORMENTE até o founder ligar.
-- Programa: docs/historico/programa-canal-whatsapp.md (PR-5) · edge: whatsapp-status-pedido
--
-- v0 tem UM estado: 'faturado' (sales_orders.status = 'faturado' ⇐ etapa Omie 60/70). Os outros
-- marcos pedidos (confirmado / sai na rota de amanhã / entregue) NÃO têm fonte determinística no
-- banco (medido 2026-12-11 via psql-ro) e ficaram de fora — o porquê está no histórico.
--
-- Objetos:
--  1. whatsapp_status_pedido_eventos — ledger (pedido, estado). Identidade = (account,
--     omie_pedido_id, estado), NÃO o uuid local: os gêmeos push/pull do mesmo PV existem em 2
--     linhas (medido: pares duplicados não-excluídos em prod), e o uuid de cada um daria 2 avisos.
--     Sem FK para sales_orders: a memória do disparo sobrevive à exclusão do pedido.
--  2. whatsapp_status_pedido_config — singleton: ativo (decisão do founder, default false) e
--     liberado_em (corte de ativação: nada observado ANTES da liberação efetiva sai).
--  3. whatsapp_consentimentos — autorização EXPLÍCITA do cliente (política Meta: utility
--     business-initiated exige opt-in). O opt_in_status da inbox NÃO serve: a 1ª resposta
--     qualquer ("oi") promove unknown→opt_in. Sem consentimento registrado = zero envio.
--  4. trigger AFTER INSERT/UPDATE OF status em sales_orders → registra a entrada em 'faturado'.
--     Só ESCREVE no ledger; nunca derruba o sync (exceção do INSERT do evento vira WARNING).
--  5. RPC whatsapp_status_pedido_reivindicar(p_gates_externos_ok, p_limite) — service_role só:
--     corte de ativação + expiração + reivindicação atômica (token, SKIP LOCKED) + revalidação.
--
-- Aplicar por `bun run db:aplicar` (sem BEGIN/COMMIT: o executor dá a transação). O cron vem
-- em migration SEPARADA (20261211140100_whatsapp_status_pedido_cron.sql), DEPOIS do deploy da edge.
-- ============================================================

-- ------------------------------------------------------------
-- 1. Ledger
-- ------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.whatsapp_status_pedido_eventos (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  account text NOT NULL,
  omie_pedido_id bigint NOT NULL,
  estado text NOT NULL CHECK (estado IN ('faturado')),
  sales_order_id uuid,               -- última linha local que disparou (informativo, sem FK)
  status_anterior text,              -- NULL = observado no INSERT do pedido
  observado_em timestamptz NOT NULL DEFAULT now(),
  reivindicado_em timestamptz,
  reivindicacao_token uuid,
  desfecho text CHECK (desfecho IN ('enviado', 'duplicata', 'pulado', 'falhou', 'expirado')),
  desfecho_motivo text,
  desfecho_em timestamptz,
  wa_message_id text,
  template_send_id uuid,
  created_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT whatsapp_status_pedido_eventos_identidade UNIQUE (account, omie_pedido_id, estado),
  CONSTRAINT whatsapp_status_pedido_eventos_desfecho_coerente CHECK ((desfecho IS NULL) = (desfecho_em IS NULL)),
  CONSTRAINT whatsapp_status_pedido_eventos_token_coerente CHECK ((reivindicado_em IS NULL) = (reivindicacao_token IS NULL))
);

CREATE INDEX IF NOT EXISTS idx_whatsapp_status_pedido_eventos_pendentes
  ON public.whatsapp_status_pedido_eventos (observado_em) WHERE desfecho IS NULL;

ALTER TABLE public.whatsapp_status_pedido_eventos ENABLE ROW LEVEL SECURITY;
-- Ninguém escreve pelo cliente: só o trigger (owner) e a edge (service_role, BYPASSRLS).
REVOKE INSERT, UPDATE, DELETE, TRUNCATE ON public.whatsapp_status_pedido_eventos FROM PUBLIC, anon, authenticated;
REVOKE ALL ON public.whatsapp_status_pedido_eventos FROM anon;

DROP POLICY IF EXISTS "whatsapp_status_pedido_eventos_select_staff" ON public.whatsapp_status_pedido_eventos;
CREATE POLICY "whatsapp_status_pedido_eventos_select_staff"
  ON public.whatsapp_status_pedido_eventos FOR SELECT TO authenticated
  USING (
    (SELECT public.has_role((SELECT auth.uid()), 'employee'::public.app_role))
    OR (SELECT public.has_role((SELECT auth.uid()), 'master'::public.app_role))
  );

-- ------------------------------------------------------------
-- 2. Config (singleton)
-- ------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.whatsapp_status_pedido_config (
  id boolean PRIMARY KEY DEFAULT true CHECK (id),
  ativo boolean NOT NULL DEFAULT false,
  liberado_em timestamptz,
  atualizado_em timestamptz NOT NULL DEFAULT now()
);
INSERT INTO public.whatsapp_status_pedido_config (id) VALUES (true) ON CONFLICT (id) DO NOTHING;

ALTER TABLE public.whatsapp_status_pedido_config ENABLE ROW LEVEL SECURITY;
REVOKE INSERT, UPDATE, DELETE, TRUNCATE ON public.whatsapp_status_pedido_config FROM PUBLIC, anon, authenticated;
REVOKE ALL ON public.whatsapp_status_pedido_config FROM anon;

DROP POLICY IF EXISTS "whatsapp_status_pedido_config_select_staff" ON public.whatsapp_status_pedido_config;
CREATE POLICY "whatsapp_status_pedido_config_select_staff"
  ON public.whatsapp_status_pedido_config FOR SELECT TO authenticated
  USING (
    (SELECT public.has_role((SELECT auth.uid()), 'employee'::public.app_role))
    OR (SELECT public.has_role((SELECT auth.uid()), 'master'::public.app_role))
  );

-- ------------------------------------------------------------
-- 3. Consentimento explícito (por cliente × finalidade)
-- ------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.whatsapp_consentimentos (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  customer_user_id uuid NOT NULL,
  finalidade text NOT NULL CHECK (finalidade IN ('status_pedido')),
  telefone text NOT NULL CHECK (length(regexp_replace(telefone, '\D', '', 'g')) BETWEEN 10 AND 13),
  -- Como/onde o cliente autorizou (ex.: "aceite no cadastro do balcão, ficha assinada 2026-12-11").
  evidencia text NOT NULL CHECK (length(btrim(evidencia)) >= 10),
  aceito_em timestamptz NOT NULL,
  registrado_por uuid REFERENCES auth.users(id),
  revogado_em timestamptz,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE UNIQUE INDEX IF NOT EXISTS uq_whatsapp_consentimentos_vigente
  ON public.whatsapp_consentimentos (customer_user_id, finalidade) WHERE revogado_em IS NULL;

ALTER TABLE public.whatsapp_consentimentos ENABLE ROW LEVEL SECURITY;
REVOKE TRUNCATE ON public.whatsapp_consentimentos FROM PUBLIC, anon, authenticated;
REVOKE ALL ON public.whatsapp_consentimentos FROM anon;

DROP POLICY IF EXISTS "whatsapp_consentimentos_select_staff" ON public.whatsapp_consentimentos;
CREATE POLICY "whatsapp_consentimentos_select_staff"
  ON public.whatsapp_consentimentos FOR SELECT TO authenticated
  USING (
    (SELECT public.has_role((SELECT auth.uid()), 'employee'::public.app_role))
    OR (SELECT public.has_role((SELECT auth.uid()), 'master'::public.app_role))
  );

-- Só master registra/revoga (até existir tela própria — follow-up do PR-5).
DROP POLICY IF EXISTS "whatsapp_consentimentos_master_all" ON public.whatsapp_consentimentos;
CREATE POLICY "whatsapp_consentimentos_master_all"
  ON public.whatsapp_consentimentos FOR ALL TO authenticated
  USING ((SELECT public.has_role((SELECT auth.uid()), 'master'::public.app_role)))
  WITH CHECK ((SELECT public.has_role((SELECT auth.uid()), 'master'::public.app_role)));

-- ------------------------------------------------------------
-- 4. Trigger em sales_orders: registra a ENTRADA em 'faturado'
-- ------------------------------------------------------------
CREATE OR REPLACE FUNCTION private.whatsapp_status_pedido_registrar()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  -- O WHEN dos triggers já filtra status/deleted_at/omie_pedido_id; reconfere por defesa.
  IF NEW.status IS DISTINCT FROM 'faturado' OR NEW.deleted_at IS NOT NULL
     OR NEW.omie_pedido_id IS NULL OR NEW.account IS NULL THEN
    RETURN NULL;
  END IF;
  BEGIN
    INSERT INTO public.whatsapp_status_pedido_eventos AS e
      (account, omie_pedido_id, estado, sales_order_id, status_anterior)
    VALUES
      (NEW.account, NEW.omie_pedido_id, 'faturado', NEW.id,
       CASE WHEN TG_OP = 'UPDATE' THEN OLD.status END)
    ON CONFLICT (account, omie_pedido_id, estado) DO UPDATE
      -- Reentrada (faturado → outro → faturado) de evento AINDA pendente reinicia a carência.
      -- O INSERT do gêmeo (2ª linha do mesmo PV) não reinicia nada; evento já decidido não muda.
      SET observado_em = now(),
          sales_order_id = EXCLUDED.sales_order_id,
          status_anterior = EXCLUDED.status_anterior
      WHERE e.desfecho IS NULL AND TG_OP = 'UPDATE';
  EXCEPTION WHEN OTHERS THEN
    -- Perder um aviso é melhor que derrubar o sync do Omie. Sem telefone/nome no log.
    RAISE WARNING 'whatsapp_status_pedido_registrar falhou: SQLSTATE % pedido %', SQLSTATE, NEW.id;
  END;
  RETURN NULL;
END;
$$;

REVOKE ALL ON FUNCTION private.whatsapp_status_pedido_registrar() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_sales_orders_whatsapp_status_ins ON public.sales_orders;
CREATE TRIGGER trg_sales_orders_whatsapp_status_ins
  AFTER INSERT ON public.sales_orders
  FOR EACH ROW
  WHEN (NEW.status = 'faturado' AND NEW.deleted_at IS NULL AND NEW.omie_pedido_id IS NOT NULL)
  EXECUTE FUNCTION private.whatsapp_status_pedido_registrar();

DROP TRIGGER IF EXISTS trg_sales_orders_whatsapp_status_upd ON public.sales_orders;
CREATE TRIGGER trg_sales_orders_whatsapp_status_upd
  AFTER UPDATE OF status ON public.sales_orders
  FOR EACH ROW
  -- OLD IS DISTINCT no WHEN: as reconciliações que regravam o MESMO status nem enfileiram a função.
  WHEN (NEW.status = 'faturado' AND OLD.status IS DISTINCT FROM NEW.status
        AND NEW.deleted_at IS NULL AND NEW.omie_pedido_id IS NOT NULL)
  EXECUTE FUNCTION private.whatsapp_status_pedido_registrar();

-- ------------------------------------------------------------
-- 5. RPC de reivindicação (service_role só)
-- ------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.whatsapp_status_pedido_reivindicar(
  p_gates_externos_ok boolean,
  p_limite integer
)
RETURNS TABLE (
  evento_id uuid,
  reivindicacao_token uuid,
  account text,
  omie_pedido_id bigint,
  estado text,
  observado_em timestamptz,
  status_atual text,          -- 'faturado' | 'divergente' | 'excluido'
  idade_pedido_dias integer,  -- hoje (America/Sao_Paulo) − order_date_kpi; NULL = sem data
  numero_pedido text,
  nome text,
  telefone text               -- do consentimento vigente; NULL = sem consentimento
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
#variable_conflict use_column
DECLARE
  v_cfg public.whatsapp_status_pedido_config%ROWTYPE;
  v_limite integer := LEAST(GREATEST(COALESCE(p_limite, 0), 0), 50);
BEGIN
  -- Serializa execuções concorrentes do cron (a linha única da config é o mutex).
  SELECT * INTO v_cfg FROM public.whatsapp_status_pedido_config c WHERE c.id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'whatsapp_status_pedido_config sem a linha singleton' USING ERRCODE = 'P0002';
  END IF;

  -- Dormente: qualquer gate vermelho desfaz a liberação (a próxima ativação corta de novo).
  IF NOT (v_cfg.ativo AND COALESCE(p_gates_externos_ok, false)) THEN
    IF v_cfg.liberado_em IS NOT NULL THEN
      UPDATE public.whatsapp_status_pedido_config c
         SET liberado_em = NULL, atualizado_em = now() WHERE c.id;
    END IF;
    RETURN;
  END IF;

  -- 1ª execução com tudo verde: o corte é AGORA. Nada acumulado no período dormente sai.
  IF v_cfg.liberado_em IS NULL THEN
    UPDATE public.whatsapp_status_pedido_config c
       SET liberado_em = now(), atualizado_em = now() WHERE c.id
    RETURNING c.liberado_em INTO v_cfg.liberado_em;
  END IF;

  -- Expira o que não pode mais sair: anterior ao corte, ou mais velho que 24h.
  UPDATE public.whatsapp_status_pedido_eventos e
     SET desfecho = 'expirado',
         desfecho_motivo = CASE WHEN e.observado_em < v_cfg.liberado_em THEN 'antes_da_liberacao'
                                ELSE 'janela_24h_vencida' END,
         desfecho_em = now(),
         reivindicado_em = NULL, reivindicacao_token = NULL
   WHERE e.desfecho IS NULL
     AND (e.observado_em < v_cfg.liberado_em OR e.observado_em < now() - interval '24 hours');

  IF v_limite = 0 THEN
    RETURN;
  END IF;

  RETURN QUERY
  WITH alvo AS (
    SELECT e.id
      FROM public.whatsapp_status_pedido_eventos e
     WHERE e.desfecho IS NULL
       AND e.observado_em >= v_cfg.liberado_em
       AND e.observado_em <= now() - interval '15 minutes'          -- carência
       AND (e.reivindicado_em IS NULL OR e.reivindicado_em < now() - interval '10 minutes')
     ORDER BY e.observado_em
     LIMIT v_limite
     FOR UPDATE SKIP LOCKED
  ), reivindicados AS (
    UPDATE public.whatsapp_status_pedido_eventos e
       SET reivindicado_em = now(), reivindicacao_token = gen_random_uuid()
      FROM alvo
     WHERE e.id = alvo.id
    RETURNING e.id, e.reivindicacao_token, e.account, e.omie_pedido_id, e.estado, e.observado_em
  )
  SELECT r.id, r.reivindicacao_token, r.account, r.omie_pedido_id, r.estado, r.observado_em,
         CASE
           WHEN pv.vivas = 0 THEN 'excluido'
           WHEN pv.vivas = pv.vivas_no_estado THEN r.estado
           ELSE 'divergente'
         END,
         CASE WHEN pv.order_date_kpi IS NULL THEN NULL
              ELSE ((now() AT TIME ZONE 'America/Sao_Paulo')::date - pv.order_date_kpi) END,
         pv.numero_pedido,
         p.name,
         cs.telefone
    FROM reivindicados r
    LEFT JOIN LATERAL (
      SELECT count(*) FILTER (WHERE so.deleted_at IS NULL) AS vivas,
             count(*) FILTER (WHERE so.deleted_at IS NULL AND so.status = r.estado) AS vivas_no_estado,
             (array_agg(so.customer_user_id ORDER BY so.created_at) FILTER (WHERE so.deleted_at IS NULL))[1] AS customer_user_id,
             (array_agg(so.omie_numero_pedido ORDER BY so.created_at) FILTER (WHERE so.deleted_at IS NULL AND so.omie_numero_pedido IS NOT NULL))[1] AS numero_pedido,
             max(so.order_date_kpi) FILTER (WHERE so.deleted_at IS NULL) AS order_date_kpi
        FROM public.sales_orders so
       WHERE so.account = r.account AND so.omie_pedido_id = r.omie_pedido_id
    ) pv ON true
    LEFT JOIN public.profiles p ON p.user_id = pv.customer_user_id
    LEFT JOIN public.whatsapp_consentimentos cs
           ON cs.customer_user_id = pv.customer_user_id
          AND cs.finalidade = 'status_pedido'
          AND cs.revogado_em IS NULL;
END;
$$;

REVOKE ALL ON FUNCTION public.whatsapp_status_pedido_reivindicar(boolean, integer) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_status_pedido_reivindicar(boolean, integer) TO service_role;

-- ------------------------------------------------------------
-- Postcondição (aborta a transação se algo não pegou)
-- ------------------------------------------------------------
DO $post$
DECLARE
  v_fn oid := to_regprocedure('public.whatsapp_status_pedido_reivindicar(boolean,integer)');
  v_trg oid := to_regprocedure('private.whatsapp_status_pedido_registrar()');
  v_t text;
BEGIN
  FOREACH v_t IN ARRAY ARRAY['whatsapp_status_pedido_eventos', 'whatsapp_status_pedido_config', 'whatsapp_consentimentos'] LOOP
    IF NOT EXISTS (SELECT 1 FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
                    WHERE n.nspname = 'public' AND c.relname = v_t AND c.relrowsecurity) THEN
      RAISE EXCEPTION 'P1 FALHOU: public.% ausente ou sem RLS', v_t;
    END IF;
    IF has_table_privilege('anon', format('public.%I', v_t), 'SELECT') THEN
      RAISE EXCEPTION 'P2 FALHOU: anon lê public.%', v_t;
    END IF;
  END LOOP;
  IF has_table_privilege('authenticated', 'public.whatsapp_status_pedido_eventos', 'INSERT')
     OR has_table_privilege('authenticated', 'public.whatsapp_status_pedido_eventos', 'UPDATE')
     OR has_table_privilege('authenticated', 'public.whatsapp_status_pedido_config', 'UPDATE') THEN
    RAISE EXCEPTION 'P3 FALHOU: authenticated escreve no ledger/config (deveria ser só service_role/trigger)';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.whatsapp_status_pedido_config WHERE id) THEN
    RAISE EXCEPTION 'P4 FALHOU: config sem a linha singleton';
  END IF;
  IF v_fn IS NULL OR v_trg IS NULL THEN
    RAISE EXCEPTION 'P5 FALHOU: função ausente (rpc=% trigger=%)', v_fn, v_trg;
  END IF;
  IF has_function_privilege('anon', v_fn, 'EXECUTE') OR has_function_privilege('authenticated', v_fn, 'EXECUTE')
     OR has_function_privilege('public', v_fn, 'EXECUTE') OR NOT has_function_privilege('service_role', v_fn, 'EXECUTE') THEN
    RAISE EXCEPTION 'P6 FALHOU: ACL da RPC aberta ou service_role sem EXECUTE';
  END IF;
  IF (SELECT count(*) FROM pg_trigger WHERE tgrelid = 'public.sales_orders'::regclass AND NOT tgisinternal
        AND tgfoid = v_trg AND tgenabled = 'O'
        AND tgname IN ('trg_sales_orders_whatsapp_status_ins', 'trg_sales_orders_whatsapp_status_upd')) <> 2 THEN
    RAISE EXCEPTION 'P7 FALHOU: os 2 triggers em sales_orders não estão armados';
  END IF;
  RAISE NOTICE 'whatsapp_status_pedido OK: 3 tabelas com RLS, 2 triggers, RPC só service_role';
END
$post$;
