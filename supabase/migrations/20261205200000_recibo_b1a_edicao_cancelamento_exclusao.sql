-- ============================================================
-- Recibo por conta — PR-B1a do 2.2: edição, cancelamento observado e exclusão (caminho do PV).
-- A flag private.recibo_por_conta_habilitado() CONTINUA DESLIGADA: quem a liga é o B4, depois do B1b (reserva e
-- total) e do B3 (tela e cupom). Depende da 20261203230000 (PR-A) e da 20261127120100 (posse durável da edição).
--
-- Fecha os P0 do comportamento ligado que o Codex achou na r4 do PR-A e no desenho do B1 (r1, AJUSTAR):
--   P0-1a  uma edição que conclui entre o ConsultarPedido e a confirmação: cada leitura do ERP é REGISTRADA antes
--          do HTTP (pedido_recibo_leitura), com a versão do pedido local naquele instante. confirmar_recibo, sob
--          o lock de sales_orders, recusa versão mudada ou edição reservada/em voo/divergente, ANTES do ATP.
--   P0-1b  edição sobre PV com recibo não resolvido (inclui 'aberta' com PID de aba legada): trigger na posse da
--          edição (pedido_edicao_omie_tentativa), só para a posse VIVA (desfecho NULL — a lápide 'abandonada' do
--          encerrar_envio segue livre). A recuperação do 'aberta' com PID local é da edge.
--   P0-2a  cancelamento só vira FATO com prova explícita (cancelado='S' ou etapa 80). A leitura que viu o
--          cancelamento e não conseguiu gravá-lo não fica para trás: a leitura registrada e não concluída barra,
--          por 10 minutos (mais que a vida de uma invocação), a confirmação com qualquer leitura mais antiga.
--   P0-2b  a observação mora numa tabela própria por (conta, chave) — sobrevive ao recibo terminal e à troca de
--          tentativa (seq); confirmar_recibo e resolver_recibo a leem.
--   P0-4   DELETE de pedido SEM PID local com prova de documento no recibo (PID, terminal, despacho criado/
--          duplicidade ou em voo recente) é recusado — salvo cancelamento observado.
--
-- Ordem de locks (inalterada): advisory do rascunho → checkout → SKUs → reserva da OS → recibo FOR UPDATE →
-- sales_orders FOR UPDATE. registrar_cancelamento_observado segue o prefixo rascunho → recibo.
-- ============================================================

-- ── Pré-voo: confirmar_recibo e resolver_recibo da prod têm de ser os do PR-A (md5 do prosrc lido em 2026-12-05).
--    Já com o B1a (re-aplicação), passa pelo marcador.
DO $pre$
DECLARE
  v_src text;
BEGIN
  SELECT prosrc INTO v_src FROM pg_proc
   WHERE oid = to_regprocedure('public.confirmar_recibo(uuid,uuid,bigint,text,numeric,jsonb,jsonb,text,jsonb,jsonb)');
  IF v_src IS NULL THEN
    RAISE EXCEPTION 'B1A PRE-VOO: confirmar_recibo ausente (aplique a 20261203230000 antes)';
  END IF;
  IF md5(v_src) <> '7e8902c3f762f1c5324f67895aa0f041' AND position('B1A_LEITURA' in v_src) = 0 THEN
    RAISE EXCEPTION 'B1A PRE-VOO: confirmar_recibo da base diverge do PR-A (md5 %) — reconcilie antes', md5(v_src);
  END IF;
  SELECT prosrc INTO v_src FROM pg_proc WHERE oid = to_regprocedure('public.resolver_recibo(uuid,integer,integer,text)');
  IF v_src IS NULL THEN
    RAISE EXCEPTION 'B1A PRE-VOO: resolver_recibo ausente';
  END IF;
  IF md5(v_src) <> '764d64c1305ed139a1efe67787679128' AND position('cancelado_no_erp' in v_src) = 0 THEN
    RAISE EXCEPTION 'B1A PRE-VOO: resolver_recibo da base diverge do PR-A (md5 %) — reconcilie antes', md5(v_src);
  END IF;
  IF to_regclass('public.pedido_edicao_omie_tentativa') IS NULL THEN
    RAISE EXCEPTION 'B1A PRE-VOO: pedido_edicao_omie_tentativa ausente (posse durável da edição)';
  END IF;
END
$pre$;

-- ═════════════════════════════════════════════════════════════
-- 1. Cancelamento observado: 1 linha por (conta, chave), só INSERT.
-- ═════════════════════════════════════════════════════════════
CREATE TABLE IF NOT EXISTS public.pedido_recibo_cancelamento (
  account        text NOT NULL CHECK (account IN ('oben', 'colacor')),
  chave_externa  text NOT NULL CHECK (btrim(chave_externa) <> ''),
  erp_id         bigint NOT NULL CHECK (erp_id > 0),
  recibo_id      uuid REFERENCES public.pedido_recibo_conta(id),
  prova          jsonb NOT NULL CHECK (jsonb_typeof(prova) = 'object'),
  observado_em   timestamptz NOT NULL DEFAULT clock_timestamp(),
  PRIMARY KEY (account, chave_externa)
);

-- ═════════════════════════════════════════════════════════════
-- 2. Leitura do ERP registrada ANTES do HTTP (B1A_LEITURA).
-- ═════════════════════════════════════════════════════════════
CREATE TABLE IF NOT EXISTS public.pedido_recibo_leitura (
  id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  recibo_id       uuid NOT NULL REFERENCES public.pedido_recibo_conta(id),
  account         text NOT NULL,
  chave_externa   text NOT NULL,
  sales_order_id  uuid,
  so_versao       timestamptz,          -- sales_orders.updated_at no instante do registro (NULL = sem linha)
  iniciada_em     timestamptz NOT NULL DEFAULT clock_timestamp(),
  concluida_em    timestamptz,
  desfecho        text CHECK (desfecho IN ('usada', 'cancelado', 'sem_cancelamento')),
  CONSTRAINT pedido_recibo_leitura_coerente CHECK ((concluida_em IS NULL) = (desfecho IS NULL))
);
CREATE INDEX IF NOT EXISTS pedido_recibo_leitura_chave_idx
  ON public.pedido_recibo_leitura (account, chave_externa, iniciada_em);

ALTER TABLE public.pedido_recibo_cancelamento ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.pedido_recibo_leitura ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.pedido_recibo_cancelamento, public.pedido_recibo_leitura FROM PUBLIC, anon, authenticated;

-- Invariantes na tabela (valem para QUALQUER writer, inclusive service_role direto).
CREATE OR REPLACE FUNCTION private.pedido_recibo_cancelamento_imutavel()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  RAISE EXCEPTION 'CANCELAMENTO_OBSERVADO_IMUTAVEL: a observacao de cancelamento nao muda nem sai' USING ERRCODE = '23514';
END;
$$;
DROP TRIGGER IF EXISTS pedido_recibo_cancelamento_imutavel ON public.pedido_recibo_cancelamento;
CREATE TRIGGER pedido_recibo_cancelamento_imutavel BEFORE UPDATE OR DELETE ON public.pedido_recibo_cancelamento
  FOR EACH ROW EXECUTE FUNCTION private.pedido_recibo_cancelamento_imutavel();

CREATE OR REPLACE FUNCTION private.pedido_recibo_leitura_guarda()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF TG_OP = 'DELETE' THEN
    RAISE EXCEPTION 'LEITURA_IMUTAVEL: leitura registrada nao sai' USING ERRCODE = '23514';
  END IF;
  IF NEW.id IS DISTINCT FROM OLD.id OR NEW.recibo_id IS DISTINCT FROM OLD.recibo_id
     OR NEW.account IS DISTINCT FROM OLD.account OR NEW.chave_externa IS DISTINCT FROM OLD.chave_externa
     OR NEW.sales_order_id IS DISTINCT FROM OLD.sales_order_id OR NEW.so_versao IS DISTINCT FROM OLD.so_versao
     OR NEW.iniciada_em IS DISTINCT FROM OLD.iniciada_em OR OLD.desfecho IS NOT NULL THEN
    RAISE EXCEPTION 'LEITURA_IMUTAVEL: so o desfecho muda, uma vez' USING ERRCODE = '23514';
  END IF;
  RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS pedido_recibo_leitura_guarda ON public.pedido_recibo_leitura;
CREATE TRIGGER pedido_recibo_leitura_guarda BEFORE UPDATE OR DELETE ON public.pedido_recibo_leitura
  FOR EACH ROW EXECUTE FUNCTION private.pedido_recibo_leitura_guarda();

-- ═════════════════════════════════════════════════════════════
-- 3. RPCs da leitura e do cancelamento (só a edge, service_role).
-- ═════════════════════════════════════════════════════════════
CREATE OR REPLACE FUNCTION public.iniciar_leitura_recibo(p_recibo_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_o public.pedido_recibo_conta%ROWTYPE;
  v_versao timestamptz;
  v_id uuid;
  v_ini timestamptz;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN
    RAISE EXCEPTION 'INICIAR_LEITURA_ACESSO: exclusiva do edge (service_role)' USING ERRCODE = '42501';
  END IF;
  SELECT * INTO v_o FROM public.pedido_recibo_conta WHERE id = p_recibo_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'INICIAR_LEITURA_RECIBO_AUSENTE: %', p_recibo_id USING ERRCODE = 'P0002';
  END IF;
  IF v_o.account NOT IN ('oben', 'colacor') THEN
    RAISE EXCEPTION 'INICIAR_LEITURA_CONTA: so o PV registra leitura (conta %)', v_o.account USING ERRCODE = '22023';
  END IF;
  IF v_o.estado NOT IN ('aberta', 'despachada') THEN
    RAISE EXCEPTION 'INICIAR_LEITURA_TERMINAL: tentativa % nao le mais o ERP', v_o.estado USING ERRCODE = '55000';
  END IF;
  SELECT so.updated_at INTO v_versao FROM public.sales_orders so WHERE so.id = v_o.sales_order_id;
  INSERT INTO public.pedido_recibo_leitura (recibo_id, account, chave_externa, sales_order_id, so_versao)
    VALUES (v_o.id, v_o.account, v_o.chave_externa, v_o.sales_order_id, v_versao)
    RETURNING id, iniciada_em INTO v_id, v_ini;
  RETURN jsonb_build_object('leitura_id', v_id, 'iniciada_em', v_ini);
END;
$$;

-- A leitura que NÃO viu cancelamento (marca 'N', marca ilegível, outra chave/cliente, HTTP falhou) se declara
-- assim e deixa de barrar as outras abas. Leitura que viu 'S' fecha pelo registrar_cancelamento_observado.
CREATE OR REPLACE FUNCTION public.concluir_leitura_recibo(p_leitura_id uuid)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_n integer;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN
    RAISE EXCEPTION 'CONCLUIR_LEITURA_ACESSO: exclusiva do edge (service_role)' USING ERRCODE = '42501';
  END IF;
  UPDATE public.pedido_recibo_leitura SET concluida_em = clock_timestamp(), desfecho = 'sem_cancelamento'
   WHERE id = p_leitura_id AND concluida_em IS NULL;
  GET DIAGNOSTICS v_n = ROW_COUNT;
  RETURN v_n = 1;
END;
$$;

CREATE OR REPLACE FUNCTION public.registrar_cancelamento_observado(
  p_account text, p_chave text, p_erp_id bigint, p_prova jsonb, p_leitura_id uuid DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_lock record;
  v_recibo uuid;
  v_atual bigint;
  v_n integer;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN
    RAISE EXCEPTION 'CANCELAMENTO_OBSERVADO_ACESSO: exclusiva do edge (service_role)' USING ERRCODE = '42501';
  END IF;
  IF p_account IS NULL OR p_account NOT IN ('oben', 'colacor') OR p_chave IS NULL OR btrim(p_chave) = ''
     OR p_erp_id IS NULL OR p_erp_id <= 0 OR p_prova IS NULL OR jsonb_typeof(p_prova) <> 'object' THEN
    RAISE EXCEPTION 'CANCELAMENTO_OBSERVADO_ARGS: conta oben|colacor, chave, erp_id>0 e prova obrigatorios'
      USING ERRCODE = '22023';
  END IF;
  -- Fato permanente só com prova EXPLÍCITA: marca ausente/ilegível é "não sei" e admite releitura (P0-2a).
  IF NOT (p_prova->>'cancelado' IS NOT DISTINCT FROM 'S' OR p_prova->>'etapa' IS NOT DISTINCT FROM '80') THEN
    RAISE EXCEPTION 'CANCELAMENTO_OBSERVADO_SEM_PROVA: exige cancelado=S ou etapa 80' USING ERRCODE = '22023';
  END IF;
  -- Mesmo prefixo de locks do confirmar_recibo: advisory do(s) rascunho(s) → recibo(s) FOR UPDATE.
  FOR v_lock IN SELECT DISTINCT o.rascunho_id FROM public.pedido_recibo_conta o
                 WHERE o.account = p_account AND o.chave_externa = p_chave ORDER BY 1 LOOP
    PERFORM pg_advisory_xact_lock(hashtextextended('rascunho:' || v_lock.rascunho_id::text, 0));
  END LOOP;
  FOR v_lock IN SELECT o.id FROM public.pedido_recibo_conta o
                 WHERE o.account = p_account AND o.chave_externa = p_chave ORDER BY o.id FOR UPDATE LOOP
    v_recibo := v_lock.id;              -- o último (por id) fica como origem; a chave é a identidade
  END LOOP;
  IF p_leitura_id IS NOT NULL THEN
    SELECT l.recibo_id INTO v_recibo FROM public.pedido_recibo_leitura l
     WHERE l.id = p_leitura_id AND l.account = p_account AND l.chave_externa = p_chave;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'CANCELAMENTO_OBSERVADO_LEITURA: leitura % nao e desta chave', p_leitura_id USING ERRCODE = '22023';
    END IF;
  END IF;
  INSERT INTO public.pedido_recibo_cancelamento (account, chave_externa, erp_id, recibo_id, prova)
    VALUES (p_account, p_chave, p_erp_id, v_recibo, p_prova)
    ON CONFLICT (account, chave_externa) DO NOTHING;
  GET DIAGNOSTICS v_n = ROW_COUNT;
  IF v_n = 0 THEN
    SELECT c.erp_id INTO v_atual FROM public.pedido_recibo_cancelamento c
     WHERE c.account = p_account AND c.chave_externa = p_chave;
    IF v_atual <> p_erp_id THEN
      RAISE EXCEPTION 'CANCELAMENTO_OBSERVADO_PID_CONFLITANTE: chave % ja observada cancelada no PV %, nao %',
        p_chave, v_atual, p_erp_id USING ERRCODE = '23514';
    END IF;
  END IF;
  IF p_leitura_id IS NOT NULL THEN
    UPDATE public.pedido_recibo_leitura SET concluida_em = clock_timestamp(), desfecho = 'cancelado'
     WHERE id = p_leitura_id AND concluida_em IS NULL;
  END IF;
  RETURN jsonb_build_object('registrado', v_n = 1, 'erp_id', p_erp_id, 'chave_externa', p_chave);
END;
$$;

-- ═════════════════════════════════════════════════════════════
-- 4. Posse da edição respeita o recibo não resolvido (P0-1b).
-- ═════════════════════════════════════════════════════════════
CREATE OR REPLACE FUNCTION private.edicao_omie_respeita_recibo()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_estado text;
BEGIN
  -- Só a posse VIVA: a lápide 'abandonada' do encerrar_envio (desfecho já preenchido) impede um token atrasado e
  -- tem de nascer sempre.
  IF NEW.desfecho IS NOT NULL THEN
    RETURN NEW;
  END IF;
  SELECT o.estado INTO v_estado FROM public.pedido_recibo_conta o
   WHERE o.sales_order_id = NEW.sales_order_id AND o.estado NOT IN ('confirmada', 'sem_efeito')
   ORDER BY o.seq DESC LIMIT 1;
  IF FOUND THEN
    RAISE EXCEPTION 'EDICAO_RECIBO_PENDENTE: o pedido tem recibo % (pendente, ou divergente do Omie) — a edicao pelo app fica barrada; resolva o envio ou corrija no Omie', v_estado
      USING ERRCODE = '23514';
  END IF;
  RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS edicao_omie_respeita_recibo ON public.pedido_edicao_omie_tentativa;
CREATE TRIGGER edicao_omie_respeita_recibo BEFORE INSERT ON public.pedido_edicao_omie_tentativa
  FOR EACH ROW EXECUTE FUNCTION private.edicao_omie_respeita_recibo();

-- ═════════════════════════════════════════════════════════════
-- 5. DELETE do pedido sem PID local respeita a prova de documento do recibo (P0-4).
-- ═════════════════════════════════════════════════════════════
CREATE OR REPLACE FUNCTION private.sales_orders_exclusao_respeita_recibo()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_rec record;
BEGIN
  -- Com PID local, a exclusão já exige a prova de cancelamento do gêmeo (sales_order_excluir_conferido).
  IF OLD.omie_pedido_id IS NOT NULL THEN
    RETURN OLD;
  END IF;
  SELECT o.id, o.estado, o.erp_id INTO v_rec
    FROM public.pedido_recibo_conta o
   WHERE o.sales_order_id = OLD.id
     AND (o.erp_id IS NOT NULL
          OR o.estado IN ('confirmada', 'divergente')
          OR EXISTS (SELECT 1 FROM public.pedido_recibo_despacho d
                      WHERE d.recibo_id = o.id
                        AND (d.desfecho IN ('criado', 'duplicidade')
                             OR (d.concluido_em IS NULL AND d.despachado_em >= clock_timestamp() - interval '10 minutes'))))
     AND NOT EXISTS (SELECT 1 FROM public.pedido_recibo_cancelamento c
                      WHERE c.account = o.account AND c.chave_externa = o.chave_externa)
   LIMIT 1;
  IF FOUND THEN
    RAISE EXCEPTION 'EXCLUSAO_RECIBO_DOCUMENTO: o recibo % (%) prova que o PV existe no Omie — nao apago o pedido local', v_rec.id, v_rec.estado
      USING ERRCODE = '23514';
  END IF;
  RETURN OLD;
END;
$$;
DROP TRIGGER IF EXISTS sales_orders_exclusao_respeita_recibo ON public.sales_orders;
CREATE TRIGGER sales_orders_exclusao_respeita_recibo BEFORE DELETE ON public.sales_orders
  FOR EACH ROW EXECUTE FUNCTION private.sales_orders_exclusao_respeita_recibo();

-- ═════════════════════════════════════════════════════════════
-- 6. confirmar_recibo (a partir do texto da prod/PR-A): no PV, leitura registrada + cancelamento + versão do pedido
--    + edição conferidos sob os locks, ANTES do ATP.
-- ═════════════════════════════════════════════════════════════
CREATE OR REPLACE FUNCTION public.confirmar_recibo(p_recibo_id uuid, p_despacho_id uuid, p_erp_id bigint, p_erp_numero text, p_valor_observado numeric, p_linhas_erp jsonb, p_prova jsonb, p_desfecho text, p_omie_payload jsonb DEFAULT NULL::jsonb, p_omie_response jsonb DEFAULT NULL::jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_acc text;
  v_so uuid;
  v_ras uuid;
  v_o public.pedido_recibo_conta%ROWTYPE;
  v_lock record;
  v_det jsonb;
  v_pid_local bigint;
  v_numero text;
  v_wb jsonb;
  v_n integer;
  v_can_erp jsonb;
  v_estado text;
  v_valor numeric(14,2);
  v_leitura_id uuid;
  v_lei public.pedido_recibo_leitura%ROWTYPE;
  v_cancelado bigint;
  v_versao timestamptz;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN
    RAISE EXCEPTION 'CONFIRMAR_RECIBO_ACESSO: exclusiva do edge (service_role)' USING ERRCODE = '42501';
  END IF;
  IF p_recibo_id IS NULL OR p_despacho_id IS NULL OR p_erp_id IS NULL OR p_erp_id <= 0
     OR p_desfecho IS NULL OR p_desfecho NOT IN ('criado', 'duplicidade')
     OR p_prova IS NULL OR jsonb_typeof(p_prova) <> 'object' THEN
    RAISE EXCEPTION 'CONFIRMAR_RECIBO_ARGS: recibo, despacho, erp_id>0, desfecho criado|duplicidade e prova obrigatorios'
      USING ERRCODE = '22023';
  END IF;
  IF p_valor_observado IS NOT NULL AND (p_valor_observado = 'NaN'::numeric OR p_valor_observado < 0
                                        OR p_valor_observado >= 1000000000) THEN
    RAISE EXCEPTION 'CONFIRMAR_RECIBO_ARGS: valor observado fora da faixa' USING ERRCODE = '22023';
  END IF;
  IF p_valor_observado IS NOT NULL AND round(p_valor_observado, 2) <> p_valor_observado THEN
    RAISE EXCEPTION 'CONFIRMAR_RECIBO_ARGS: valor observado com fracao de centavo' USING ERRCODE = '22023';
  END IF;
  v_valor := p_valor_observado;

  SELECT account, sales_order_id, rascunho_id INTO v_acc, v_so, v_ras FROM public.pedido_recibo_conta WHERE id = p_recibo_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'CONFIRMAR_RECIBO_AUSENTE: %', p_recibo_id USING ERRCODE = 'P0002';
  END IF;
  -- B1A_LEITURA: no PV, a leitura do ERP tem de ter sido registrada ANTES do HTTP (iniciar_leitura_recibo).
  IF v_acc IN ('oben', 'colacor') THEN
    IF COALESCE(p_prova->>'leitura_id', '') !~ '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$' THEN
      RAISE EXCEPTION 'CONFIRMAR_RECIBO_ARGS: prova.leitura_id obrigatoria no PV (leitura registrada antes da consulta)'
        USING ERRCODE = '22023';
    END IF;
    v_leitura_id := (p_prova->>'leitura_id')::uuid;
  END IF;
  -- O advisory do RASCUNHO vem primeiro (o mesmo do preparar_envio): duas contas confirmando juntas se serializam, e o
  -- encerramento lá embaixo enxerga a confirmação da outra (senão as duas veem a outra pendente e o rascunho vendido
  -- fica 'aberto' — a próxima abertura o adotaria).
  PERFORM pg_advisory_xact_lock(hashtextextended('rascunho:' || v_ras::text, 0));

  IF v_so IS NOT NULL THEN
    -- Pré-lock na ordem do ATP, com um SUPERCONJUNTO do que atp_confirmar_pv vai travar: assim todo lock que ela
    -- pedir já é nosso (reentrante) e a ordem global checkout → SKUs ordenados se mantém.
    -- O checkout do PRÓPRIO pedido entra mesmo sem reserva viva: uma 1ª reserva que nasça no meio faria o ATP
    -- interno pedir o checkout já segurando um SKU (deadlock com quem reserva: checkout → SKU).
    FOR v_lock IN SELECT x.checkout_id FROM (
                    SELECT r.checkout_id FROM public.estoque_reservas r
                     WHERE r.sales_order_id = v_so AND r.status = 'ativa'
                    UNION
                    SELECT so.checkout_id FROM public.sales_orders so WHERE so.id = v_so AND so.checkout_id IS NOT NULL) x
                   ORDER BY 1 LOOP
      PERFORM pg_advisory_xact_lock(hashtextextended('atp:checkout:' || v_lock.checkout_id::text, 0));
    END LOOP;
    v_det := COALESCE(p_omie_response #> '{consulta,pedido_venda_produto,det}', p_omie_response #> '{consulta,det}');
    FOR v_lock IN
      SELECT DISTINCT x.pool, x.sku
        FROM (SELECT r.pool, r.omie_codigo_produto AS sku FROM public.estoque_reservas r
               WHERE r.sales_order_id = v_so AND r.status = 'ativa'
              UNION
              SELECT 'oben', (e #>> '{produto,codigo_produto}')::bigint
                FROM jsonb_array_elements(CASE WHEN jsonb_typeof(v_det) = 'array' THEN v_det ELSE '[]'::jsonb END) e
               WHERE COALESCE(e #>> '{produto,codigo_produto}', '') ~ '^[0-9]{1,18}$') x
       ORDER BY x.sku, x.pool
    LOOP
      PERFORM pg_advisory_xact_lock(hashtextextended('atp:sku:' || v_lock.pool || ':' || v_lock.sku::text, 0));
    END LOOP;
  END IF;
  -- OS: a reserva antes do recibo (a mesma ordem do preparar_envio e do registrar_despacho).
  IF v_acc = 'afiacao' THEN
    PERFORM 1 FROM public.afiacao_os_envio e JOIN public.pedido_recibo_conta o ON o.os_order_id = e.order_id
     WHERE o.id = p_recibo_id FOR UPDATE OF e;
  END IF;

  SELECT * INTO v_o FROM public.pedido_recibo_conta WHERE id = p_recibo_id FOR UPDATE;
  IF NOT EXISTS (SELECT 1 FROM public.pedido_recibo_despacho d WHERE d.id = p_despacho_id AND d.recibo_id = p_recibo_id) THEN
    RAISE EXCEPTION 'CONFIRMAR_RECIBO_DESPACHO: despacho % nao e desta tentativa', p_despacho_id USING ERRCODE = '22023';
  END IF;
  IF v_o.estado = 'sem_efeito' THEN
    RAISE EXCEPTION 'CONFIRMAR_RECIBO_SEM_EFEITO: tentativa ja provada sem efeito' USING ERRCODE = '23514';
  END IF;
  IF v_o.estado = 'aberta' THEN
    RAISE EXCEPTION 'CONFIRMAR_RECIBO_SEM_DESPACHO: tentativa nunca despachada' USING ERRCODE = '23514';
  END IF;
  IF v_o.erp_id IS NOT NULL AND v_o.erp_id <> p_erp_id THEN
    RAISE EXCEPTION 'CONFIRMAR_RECIBO_PID_TARDIO: tentativa ja vinculada ao documento %, nao a %', v_o.erp_id, p_erp_id
      USING ERRCODE = '23514';
  END IF;
  -- Número comercial já gravado do MESMO documento vence a chave (duas abas: a 2ª leu o recibo antes do número).
  v_numero := CASE WHEN v_o.erp_numero IS NOT NULL AND v_o.erp_numero <> v_o.chave_externa AND v_o.erp_id = p_erp_id
                        AND (p_erp_numero IS NULL OR p_erp_numero = v_o.chave_externa)
                   THEN v_o.erp_numero ELSE p_erp_numero END;
  IF v_o.estado IN ('confirmada', 'divergente') THEN
    -- Resposta perdida + reenvio: devolve o que já está gravado (o mesmo documento).
    UPDATE public.pedido_recibo_despacho SET concluido_em = clock_timestamp(), desfecho = p_desfecho
     WHERE id = p_despacho_id AND concluido_em IS NULL;
    UPDATE public.pedido_recibo_leitura SET concluida_em = clock_timestamp(), desfecho = 'usada'
     WHERE id = v_leitura_id AND recibo_id = p_recibo_id AND concluida_em IS NULL;
    RETURN jsonb_build_object('ok', true, 'estado', v_o.estado, 'erp_id', v_o.erp_id, 'erp_numero', v_o.erp_numero,
                              'valor_observado', v_o.valor_observado, 'total_enviado', v_o.total_enviado,
                              'ja_resolvida', true);
  END IF;

  -- Vínculo/ATP na MESMA transação.
  IF v_o.account IN ('oben', 'colacor') THEN
    -- B1A_LEITURA (sob o lock do recibo, ANTES do ATP): a leitura é desta chave, está aberta e é recente.
    SELECT * INTO v_lei FROM public.pedido_recibo_leitura l WHERE l.id = v_leitura_id;
    IF NOT FOUND OR v_lei.account <> v_o.account OR v_lei.chave_externa <> v_o.chave_externa THEN
      RAISE EXCEPTION 'CONFIRMAR_RECIBO_LEITURA: leitura % nao registrada para esta chave', v_leitura_id
        USING ERRCODE = '23514';
    END IF;
    IF v_lei.concluida_em IS NOT NULL THEN
      RAISE EXCEPTION 'CONFIRMAR_RECIBO_LEITURA: leitura % ja encerrada (%) — consulte de novo', v_leitura_id, v_lei.desfecho
        USING ERRCODE = '23514';
    END IF;
    IF v_lei.iniciada_em < clock_timestamp() - interval '10 minutes' THEN
      RAISE EXCEPTION 'CONFIRMAR_RECIBO_LEITURA: leitura % vencida (iniciada em %) — consulte de novo', v_leitura_id, v_lei.iniciada_em
        USING ERRCODE = '23514';
    END IF;
    -- Cancelamento observado (por qualquer aba, tentativa ou caminho) desta chave: nunca venda ativa.
    SELECT c.erp_id INTO v_cancelado FROM public.pedido_recibo_cancelamento c
     WHERE c.account = v_o.account AND c.chave_externa = v_o.chave_externa;
    IF FOUND THEN
      RAISE EXCEPTION 'CONFIRMAR_RECIBO_CANCELADO: a chave % foi vista CANCELADA no Omie (PV %) — nada confirmado', v_o.chave_externa, v_cancelado
        USING ERRCODE = '23514';
    END IF;
    -- Outra leitura ainda não concluída que pode ser MAIS NOVA que esta (começou depois, ou antes mas dentro da vida
    -- de uma invocação): ela pode ter visto o cancelamento sem conseguir gravá-lo. Esta leitura não vale; consulte de novo.
    IF EXISTS (SELECT 1 FROM public.pedido_recibo_leitura l
                WHERE l.account = v_o.account AND l.chave_externa = v_o.chave_externa AND l.id <> v_lei.id
                  AND l.concluida_em IS NULL AND l.iniciada_em > v_lei.iniciada_em - interval '10 minutes') THEN
      RAISE EXCEPTION 'CONFIRMAR_RECIBO_LEITURA_CONCORRENTE: outra leitura desta chave esta em aberto — consulte de novo em instantes'
        USING ERRCODE = '23514';
    END IF;

    SELECT so.omie_pedido_id, so.updated_at INTO v_pid_local, v_versao
      FROM public.sales_orders so WHERE so.id = v_o.sales_order_id FOR UPDATE;
    IF v_pid_local IS NOT NULL AND v_pid_local <> p_erp_id THEN
      RAISE EXCEPTION 'CONFIRMAR_RECIBO_PID_TARDIO: o pedido local ja aponta para o PV %, nao %', v_pid_local, p_erp_id
        USING ERRCODE = '23514';
    END IF;
    -- Sob o lock de sales_orders (o mesmo da reivindicação da edição): o pedido local não mudou desde a leitura e
    -- nenhuma edição está reservada, em voo ou divergente.
    IF v_versao IS DISTINCT FROM v_lei.so_versao THEN
      RAISE EXCEPTION 'CONFIRMAR_RECIBO_PEDIDO_ALTERADO: o pedido local mudou depois da leitura do Omie — consulte de novo'
        USING ERRCODE = '23514';
    END IF;
    IF EXISTS (SELECT 1 FROM public.pedido_edicao_omie_tentativa t
                WHERE (t.sales_order_id = v_o.sales_order_id OR (t.account = v_o.account AND t.omie_pedido_id = p_erp_id))
                  AND public.pedido_edicao_omie_situacao(t.reivindicada_em, t.despachada_em, t.desfecho)
                      IN ('reservada', 'em_voo', 'divergente')) THEN
      RAISE EXCEPTION 'CONFIRMAR_RECIBO_EDICAO_EM_CURSO: ha edicao do PV % reservada, em voo ou divergente — nada confirmado', p_erp_id
        USING ERRCODE = '23514';
    END IF;
    v_wb := public.atp_confirmar_pv(v_o.sales_order_id, v_o.account, p_erp_id, v_numero,
                                    p_omie_payload, p_omie_response);   -- P0002 se não casar 1 linha
  ELSE
    UPDATE public.afiacao_os_envio
       SET omie_codigo_os = p_erp_id, omie_numero_os = v_numero,
           desfecho = CASE p_desfecho WHEN 'criado' THEN 'incluida' ELSE 'reconciliada' END,
           confirmado_em = now()
     WHERE order_id = v_o.os_order_id AND chave_integracao = v_o.chave_externa AND omie_codigo_os IS NULL;
    GET DIAGNOSTICS v_n = ROW_COUNT;
    IF v_n = 0 AND NOT EXISTS (SELECT 1 FROM public.afiacao_os_envio e
                                WHERE e.order_id = v_o.os_order_id AND e.chave_integracao = v_o.chave_externa
                                  AND e.omie_codigo_os = p_erp_id) THEN
      RAISE EXCEPTION 'CONFIRMAR_RECIBO_VINCULO_OS: reserva da OS ausente ou vinculada a outra OS'
        USING ERRCODE = 'P0002';
    END IF;
    v_wb := jsonb_build_object('ok', true, 'os_vinculada', v_n = 1);
  END IF;

  -- Veredito sobre o que o ERP TEM.
  IF p_linhas_erp IS NULL OR v_valor IS NULL THEN
    v_estado := 'despachada';                 -- erp_id conhecido, leitura inconclusiva: PENDENTE
  ELSE
    BEGIN
      v_can_erp := private.recibo_linhas_canonicas(v_o.account, p_linhas_erp);
    EXCEPTION WHEN invalid_parameter_value THEN
      -- Linha do ERP que nem cabe na gramática do recibo (ex.: unitário 0 num PV) não é a do recibo: diverge.
      -- Não lança: lançar desfaria o write-back de um documento que EXISTE.
      v_can_erp := NULL;
    END;
    IF v_can_erp IS NULL
       OR private.recibo_chaves(v_can_erp, v_o.total_completo) IS DISTINCT FROM private.recibo_chaves(v_o.linhas, v_o.total_completo) THEN
      v_estado := 'divergente';
    ELSIF v_o.total_completo AND v_valor = v_o.total_enviado THEN
      v_estado := 'confirmada';
    ELSIF v_o.total_completo THEN
      v_estado := 'divergente';               -- mesmas linhas, outro valor no ERP
    ELSE
      v_estado := 'despachada';               -- "a orçar": o valor ainda não é o do recibo — nunca confirmada
    END IF;
  END IF;

  UPDATE public.pedido_recibo_conta
     SET estado = v_estado,
         erp_id = p_erp_id,
         erp_numero = v_numero,
         valor_observado = v_valor,
         prova = p_prova || jsonb_build_object('linhas_erp', COALESCE(v_can_erp, p_linhas_erp), 'desfecho', p_desfecho),
         resolvida_por = CASE WHEN v_estado = 'despachada' THEN NULL ELSE 'edge' END,
         confirmada_em = CASE WHEN v_estado = 'confirmada' THEN clock_timestamp() END,
         versao = versao + 1
   WHERE id = p_recibo_id;

  UPDATE public.pedido_recibo_despacho SET concluido_em = clock_timestamp(), desfecho = p_desfecho
   WHERE id = p_despacho_id AND concluido_em IS NULL;
  UPDATE public.pedido_recibo_leitura SET concluida_em = clock_timestamp(), desfecho = 'usada'
   WHERE id = v_leitura_id AND concluida_em IS NULL;

  -- Reimpressão/listagem leem sales_orders: o total passa a ser o OBSERVADO no ERP — na confirmada (= recibo) e na
  -- divergente com leitura válida (o vínculo foi gravado pelo ATP; o local não pode seguir com o valor antigo).
  IF v_estado IN ('confirmada', 'divergente') AND v_valor IS NOT NULL AND v_o.sales_order_id IS NOT NULL THEN
    UPDATE public.sales_orders SET total = v_valor WHERE id = v_o.sales_order_id AND account = v_o.account;
    GET DIAGNOSTICS v_n = ROW_COUNT;
    IF v_n <> 1 THEN
      RAISE EXCEPTION 'CONFIRMAR_RECIBO_TOTAL: valor observado nao casou 1 linha de sales_orders' USING ERRCODE = 'P0002';
    END IF;
  END IF;

  -- Rascunho encerra quando TODAS as contas pretendidas têm tentativa confirmada (ele não some: a aba atrasada lê).
  UPDATE public.pedido_rascunho r
     SET estado = 'encerrado', encerrado_em = clock_timestamp()
   WHERE r.id = v_o.rascunho_id AND r.estado = 'aberto' AND r.contas_pretendidas IS NOT NULL
     AND NOT EXISTS (SELECT 1 FROM unnest(r.contas_pretendidas) c
                      WHERE NOT EXISTS (SELECT 1 FROM public.pedido_recibo_conta o
                                         WHERE o.rascunho_id = r.id AND o.account = c AND o.estado = 'confirmada'));

  RETURN jsonb_build_object('ok', true, 'estado', v_estado, 'erp_id', p_erp_id, 'erp_numero', v_numero,
                            'valor_observado', v_valor, 'total_enviado', v_o.total_enviado,
                            'total_completo', v_o.total_completo, 'ja_resolvida', false, 'write_back', v_wb);
END;
$function$;

-- ═════════════════════════════════════════════════════════════
-- 7. resolver_recibo (a partir do texto da prod/PR-A): cancelamento observado = o documento existiu — nunca sem_efeito.
-- ═════════════════════════════════════════════════════════════
CREATE OR REPLACE FUNCTION public.resolver_recibo(p_recibo_id uuid, p_versao integer, p_despachos integer, p_consulta text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_o public.pedido_recibo_conta%ROWTYPE;
  v_n integer;
  v_r text;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN
    RAISE EXCEPTION 'RESOLVER_RECIBO_ACESSO: exclusiva do edge (service_role)' USING ERRCODE = '42501';
  END IF;
  IF p_recibo_id IS NULL OR p_versao IS NULL OR p_despachos IS NULL
     OR p_consulta IS NULL OR p_consulta NOT IN ('ausente_eof', 'inconclusiva', 'nao_consultada') THEN
    RAISE EXCEPTION 'RESOLVER_RECIBO_ARGS: versao, despachos e consulta (ausente_eof|inconclusiva|nao_consultada)'
      USING ERRCODE = '22023';
  END IF;
  SELECT * INTO v_o FROM public.pedido_recibo_conta WHERE id = p_recibo_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'RESOLVER_RECIBO_AUSENTE: %', p_recibo_id USING ERRCODE = 'P0002';
  END IF;
  SELECT count(*) INTO v_n FROM public.pedido_recibo_despacho WHERE recibo_id = p_recibo_id;
  v_r := CASE
    WHEN v_o.estado NOT IN ('aberta', 'despachada') THEN 'nao_aplica'
    WHEN v_o.versao <> p_versao OR v_n <> p_despachos THEN 'cas_falhou'
    -- Cancelamento observado desta chave (B1a): o documento EXISTIU no Omie — nunca sem_efeito, nem por EOF posterior.
    WHEN EXISTS (SELECT 1 FROM public.pedido_recibo_cancelamento c
                  WHERE c.account = v_o.account AND c.chave_externa = v_o.chave_externa) THEN 'cancelado_no_erp'
    -- Leitura desta chave em aberto e recente: ela pode ter visto o cancelamento sem gravá-lo — o EOF trazido de
    -- uma consulta anterior não prova ausência enquanto ela não se encerrar (revisão independente do B1a, P1-4).
    WHEN EXISTS (SELECT 1 FROM public.pedido_recibo_leitura l
                  WHERE l.account = v_o.account AND l.chave_externa = v_o.chave_externa
                    AND l.concluida_em IS NULL AND l.iniciada_em > clock_timestamp() - interval '10 minutes') THEN 'leitura_em_aberto'
    -- PV já vinculado na linha local (uma aba sem recibo enviou depois do preparo): existe documento — nunca sem_efeito.
    WHEN v_o.sales_order_id IS NOT NULL AND EXISTS (
           SELECT 1 FROM public.sales_orders so
            WHERE so.id = v_o.sales_order_id AND so.omie_pedido_id IS NOT NULL) THEN 'consultar'
    WHEN v_n = 0 THEN 'sem_efeito'
    WHEN v_o.erp_id IS NOT NULL THEN 'consultar'
    WHEN EXISTS (SELECT 1 FROM public.pedido_recibo_despacho d
                  WHERE d.recibo_id = p_recibo_id AND d.concluido_em IS NULL) THEN 'despacho_em_voo'
    WHEN EXISTS (SELECT 1 FROM public.pedido_recibo_despacho d
                  WHERE d.recibo_id = p_recibo_id AND d.desfecho IN ('criado', 'duplicidade')) THEN 'consultar'
    WHEN p_consulta <> 'ausente_eof' THEN 'consultar'
    ELSE 'sem_efeito' END;
  IF v_r = 'sem_efeito' THEN
    UPDATE public.pedido_recibo_conta
       SET estado = 'sem_efeito', resolvida_por = 'resolver_recibo', versao = versao + 1,
           prova = jsonb_build_object('consulta', p_consulta, 'despachos', v_n)
     WHERE id = p_recibo_id;
  END IF;
  RETURN jsonb_build_object('resultado', v_r, 'estado', CASE WHEN v_r = 'sem_efeito' THEN 'sem_efeito' ELSE v_o.estado END,
                            'versao', v_o.versao + CASE WHEN v_r = 'sem_efeito' THEN 1 ELSE 0 END, 'despachos', v_n,
                            'erp_id', v_o.erp_id, 'chave_externa', v_o.chave_externa);
END;
$function$;

-- ═════════════════════════════════════════════════════════════
-- 8. ACL: RPCs novas só do dono e da service_role; privadas, só do dono (o default ACL da prod dá EXECUTE a
--    sandbox_exec* em função nova — revoga por grantee). confirmar/resolver: REPLACE preserva o ACL do PR-A.
-- ═════════════════════════════════════════════════════════════
DO $acl$
DECLARE
  f regprocedure;
  g regrole;
BEGIN
  FOREACH f IN ARRAY ARRAY['public.iniciar_leitura_recibo(uuid)', 'public.concluir_leitura_recibo(uuid)',
                           'public.registrar_cancelamento_observado(text,text,bigint,jsonb,uuid)',
                           'private.pedido_recibo_cancelamento_imutavel()', 'private.pedido_recibo_leitura_guarda()',
                           'private.edicao_omie_respeita_recibo()', 'private.sales_orders_exclusao_respeita_recibo()']::regprocedure[] LOOP
    EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC, anon, authenticated', f);
    FOR g IN SELECT DISTINCT a.grantee::regrole FROM pg_proc p, aclexplode(p.proacl) a
              WHERE p.oid = f AND a.grantee <> 0 AND a.grantee <> p.proowner LOOP
      EXECUTE format('REVOKE ALL ON FUNCTION %s FROM %s', f, g);
    END LOOP;
    IF (SELECT p.pronamespace = 'public'::regnamespace FROM pg_proc p WHERE p.oid = f) THEN
      EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO service_role', f);
    END IF;
  END LOOP;
END
$acl$;

-- ═════════════════════════════════════════════════════════════
-- 9. Postcondição.
-- ═════════════════════════════════════════════════════════════
DO $post$
DECLARE
  f text;
  t record;
BEGIN
  FOREACH f IN ARRAY ARRAY['public.iniciar_leitura_recibo(uuid)', 'public.concluir_leitura_recibo(uuid)',
                           'public.registrar_cancelamento_observado(text,text,bigint,jsonb,uuid)',
                           'public.confirmar_recibo(uuid,uuid,bigint,text,numeric,jsonb,jsonb,text,jsonb,jsonb)',
                           'public.resolver_recibo(uuid,integer,integer,text)',
                           'private.pedido_recibo_cancelamento_imutavel()', 'private.pedido_recibo_leitura_guarda()',
                           'private.edicao_omie_respeita_recibo()', 'private.sales_orders_exclusao_respeita_recibo()'] LOOP
    IF to_regprocedure(f) IS NULL THEN
      RAISE EXCEPTION 'B1A POS: % ausente', f;
    END IF;
    IF NOT (SELECT prosecdef AND coalesce(array_to_string(proconfig, ',') LIKE '%search_path=public, pg_temp%', false)
              FROM pg_proc WHERE oid = to_regprocedure(f)) THEN
      RAISE EXCEPTION 'B1A POS: % nao e SECURITY DEFINER com search_path fixo', f;
    END IF;
    IF has_function_privilege('anon', to_regprocedure(f), 'EXECUTE')
       OR has_function_privilege('authenticated', to_regprocedure(f), 'EXECUTE') THEN
      RAISE EXCEPTION 'B1A POS: % executavel por anon/authenticated', f;
    END IF;
    IF f LIKE 'public.%' AND NOT has_function_privilege('service_role', to_regprocedure(f), 'EXECUTE') THEN
      RAISE EXCEPTION 'B1A POS: % sem EXECUTE para service_role', f;
    END IF;
  END LOOP;
  IF position('B1A_LEITURA' in (SELECT prosrc FROM pg_proc
        WHERE oid = to_regprocedure('public.confirmar_recibo(uuid,uuid,bigint,text,numeric,jsonb,jsonb,text,jsonb,jsonb)'))) = 0
     OR position('CONFIRMAR_RECIBO_CANCELADO' in (SELECT prosrc FROM pg_proc
        WHERE oid = to_regprocedure('public.confirmar_recibo(uuid,uuid,bigint,text,numeric,jsonb,jsonb,text,jsonb,jsonb)'))) = 0 THEN
    RAISE EXCEPTION 'B1A POS: confirmar_recibo sem as conferencias do B1a';
  END IF;
  IF position('cancelado_no_erp' in (SELECT prosrc FROM pg_proc
        WHERE oid = to_regprocedure('public.resolver_recibo(uuid,integer,integer,text)'))) = 0
     OR position('leitura_em_aberto' in (SELECT prosrc FROM pg_proc
        WHERE oid = to_regprocedure('public.resolver_recibo(uuid,integer,integer,text)'))) = 0 THEN
    RAISE EXCEPTION 'B1A POS: resolver_recibo sem o cancelamento observado';
  END IF;
  -- Triggers: habilitados, na tabela certa, função certa, BEFORE, por linha, eventos exatos, sem WHEN nem colunas.
  FOR t IN SELECT * FROM (VALUES
             ('public.pedido_recibo_cancelamento'::regclass, 'pedido_recibo_cancelamento_imutavel',
              'private.pedido_recibo_cancelamento_imutavel()', 2 | 1 | 8 | 16),    -- ROW|BEFORE|DELETE|UPDATE
             ('public.pedido_recibo_leitura'::regclass, 'pedido_recibo_leitura_guarda',
              'private.pedido_recibo_leitura_guarda()', 2 | 1 | 8 | 16),
             ('public.pedido_edicao_omie_tentativa'::regclass, 'edicao_omie_respeita_recibo',
              'private.edicao_omie_respeita_recibo()', 2 | 1 | 4),                 -- ROW|BEFORE|INSERT
             ('public.sales_orders'::regclass, 'sales_orders_exclusao_respeita_recibo',
              'private.sales_orders_exclusao_respeita_recibo()', 2 | 1 | 8)        -- ROW|BEFORE|DELETE
           ) AS x(tab, nome, fn, tipo) LOOP
    IF NOT EXISTS (SELECT 1 FROM pg_trigger g
                    WHERE g.tgrelid = t.tab AND g.tgname = t.nome AND NOT g.tgisinternal
                      AND g.tgfoid = to_regprocedure(t.fn) AND g.tgenabled = 'O' AND g.tgtype = t.tipo
                      AND g.tgqual IS NULL AND g.tgattr = ''::int2vector AND g.tgnargs = 0) THEN
      RAISE EXCEPTION 'B1A POS: trigger % ausente ou fora do desenho em %', t.nome, t.tab;
    END IF;
  END LOOP;
  IF NOT (SELECT relrowsecurity FROM pg_class WHERE oid = 'public.pedido_recibo_cancelamento'::regclass)
     OR NOT (SELECT relrowsecurity FROM pg_class WHERE oid = 'public.pedido_recibo_leitura'::regclass) THEN
    RAISE EXCEPTION 'B1A POS: tabela nova sem RLS';
  END IF;
  IF has_table_privilege('anon', 'public.pedido_recibo_cancelamento', 'SELECT')
     OR has_table_privilege('authenticated', 'public.pedido_recibo_cancelamento', 'SELECT')
     OR has_table_privilege('anon', 'public.pedido_recibo_leitura', 'SELECT')
     OR has_table_privilege('authenticated', 'public.pedido_recibo_leitura', 'SELECT') THEN
    RAISE EXCEPTION 'B1A POS: tabela nova legivel por anon/authenticated';
  END IF;
  -- A flag segue DESLIGADA: quem liga é o B4.
  IF private.recibo_por_conta_habilitado() IS NOT FALSE THEN
    RAISE EXCEPTION 'B1A POS: a flag do recibo por conta tem de seguir desligada';
  END IF;
  RAISE NOTICE 'B1A OK: leitura registrada, cancelamento observado, edicao e exclusao conferidas (flag desligada)';
END
$post$;
