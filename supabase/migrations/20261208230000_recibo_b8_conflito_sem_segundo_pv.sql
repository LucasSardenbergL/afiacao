-- ============================================================
-- Recibo por conta — B8 do 2.2: revisão integrada do estado final (Fable, 2026-12-09). O recibo está LIGADO em produção
-- (B4b) e nunca rodou (0 rascunhos em 2026-12-08, sensor db/sensor-recibo-por-conta.sql).
--
--   abrir_ou_retomar_rascunho  B8_PENDENTE (P1, defesa do servidor): envelope NOVO não abre outro pedido enquanto um
--                    pedido anterior do mesmo vendedor+titular tem tentativa sem conferência (despachada, ou aberta com
--                    despacho). Devolve indeterminado/pendente_anterior com os recibos; o front os resolve pela edge
--                    (resolver_recibo) e repete. A correção do FRONT (o conflito do envelope não barra: reusa o checkoutId)
--                    vem no mesmo PR.
--   sales_orders     B8_ITENS_RECIBO (P2): `items`/`subtotal` de uma linha com tentativa despachada (ou terminal) não
--                    mudam pelo papel do app (authenticated/anon). Era a invariante "recibo confirmada ⇒ items = linhas
--                    do recibo" que o B5 quebrou: o ensureSalesOrderRow regravava o carrinho NOVO antes do preparar_envio,
--                    o resolver reconciliava a tentativa ANTIGA e a trava do cupom liberava os itens novos. O front novo
--                    só regrava depois de `decisao = enviar`; o gatilho cobre o bundle antigo (o SW só troca quando o
--                    cliente clica) e a edição local. A service_role (a edge: edição de PV aplicar_edicao_pedido_omie, que é
--                    INVOKER chamada com a chave de serviço; backfill de cor) e as funções SECURITY DEFINER (confirmar_recibo)
--                    ficam de fora: o WHEN olha o current_user, que dentro de função DEFINER é o dono.
--   atp_confirmar_pv P3: search_path ganha pg_temp (ALTER, corpo intocado).
--   ACL              P3: sandbox_exec* perde o EXECUTE nas 8 funções do recibo (o mesmo laço do B4a em recibo_exigido).
--
-- Ordem de locks: inalterada (advisory do vendedor+titular no abrir; o gatilho só lê).
-- Pré-voo: md5 do prosrc lido na prod via psql-ro em 2026-12-08 (= o do B5 no repo). Re-aplicação passa pela marca.
-- ============================================================

-- Trava ANTES de ler (database.md: a PRE anti-deriva de um CREATE OR REPLACE): o ALTER para o MESMO valor pega o lock da
-- linha de pg_proc e um CREATE concorrente espera esta transação.
ALTER FUNCTION public.abrir_ou_retomar_rascunho(uuid,boolean,uuid,text) SET search_path = public, pg_temp;

DO $pre$
DECLARE
  v_src text;
BEGIN
  SELECT prosrc INTO v_src FROM pg_proc WHERE oid = to_regprocedure('public.abrir_ou_retomar_rascunho(uuid,boolean,uuid,text)');
  IF v_src IS NULL THEN
    RAISE EXCEPTION 'B8 PRE-VOO: public.abrir_ou_retomar_rascunho ausente';
  END IF;
  IF md5(v_src) <> '496bbe4a7d2befe88640449dfbcadfb3' AND position('B8_PENDENTE' in v_src) = 0 THEN
    RAISE EXCEPTION 'B8 PRE-VOO: public.abrir_ou_retomar_rascunho da base diverge do repo (md5 %) — reconcilie antes', md5(v_src);
  END IF;
  IF to_regprocedure('public.atp_confirmar_pv(uuid,text,bigint,text,jsonb,jsonb)') IS NULL
     OR to_regclass('public.pedido_recibo_despacho') IS NULL THEN
    RAISE EXCEPTION 'B8 PRE-VOO: atp_confirmar_pv ou pedido_recibo_despacho ausente';
  END IF;
END
$pre$;


-- ═════════════════════════════════════════════════════════════
-- 1. abrir_ou_retomar_rascunho: envelope novo não passa por cima de tentativa sem conferência (P1).
-- ═════════════════════════════════════════════════════════════
CREATE OR REPLACE FUNCTION public.abrir_ou_retomar_rascunho(
  p_titular uuid,
  p_novo boolean DEFAULT false,
  p_rascunho_id uuid DEFAULT NULL,
  p_chave_comando text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_vend uuid := auth.uid();
  v_r public.pedido_rascunho%ROWTYPE;
  v_ids uuid[];
  v_id uuid;
  v_chk uuid;
  v_legado boolean;
  v_pend jsonb;
  v_cands jsonb;
BEGIN
  IF NOT private.cap_pedido_escrever(v_vend) THEN
    RAISE EXCEPTION 'RASCUNHO_ACESSO: requer quem escreve pedido' USING ERRCODE = '42501';
  END IF;
  IF p_titular IS NULL THEN
    RAISE EXCEPTION 'RASCUNHO_ARGS: titular obrigatorio (cliente confirmado)' USING ERRCODE = '22023';
  END IF;
  IF COALESCE(p_novo, false) AND (p_rascunho_id IS NOT NULL OR p_chave_comando IS NULL
                                  OR length(p_chave_comando) NOT BETWEEN 8 AND 120) THEN
    RAISE EXCEPTION 'RASCUNHO_ARGS: novo pedido exige chave do comando (8..120) e nenhum id' USING ERRCODE = '22023';
  END IF;

  PERFORM pg_advisory_xact_lock(hashtextextended('rascunho:' || v_vend::text || ':' || p_titular::text, 0));

  IF p_rascunho_id IS NOT NULL THEN
    SELECT * INTO v_r FROM public.pedido_rascunho WHERE id = p_rascunho_id;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'RASCUNHO_AUSENTE: %', p_rascunho_id USING ERRCODE = 'P0002';
    END IF;
    IF v_r.vendedor_id <> v_vend OR v_r.titular_user_id <> p_titular THEN
      RAISE EXCEPTION 'RASCUNHO_CONFLITO_CLIENTE: o rascunho e de outro vendedor ou cliente' USING ERRCODE = '42501';
    END IF;
    RETURN jsonb_build_object('decisao', 'retomado', 'rascunho_id', v_r.id, 'estado', v_r.estado);
  END IF;

  IF COALESCE(p_novo, false) THEN
    -- B4A_LEGADO: o envelope (a chave do comando é o checkoutId) que já gerou documento pelo caminho LEGADO termina no
    -- legado. Qualquer linha conta, inclusive a de sales_orders apagada (o UNIQUE (checkout_id, account) também a vê).
    -- Chave que não é uuid nunca foi checkout legado.
    v_legado := false;
    IF p_chave_comando ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' THEN
      v_chk := p_chave_comando::uuid;
      v_legado := EXISTS (SELECT 1 FROM public.sales_orders so WHERE so.checkout_id = v_chk)
               OR EXISTS (SELECT 1 FROM public.orders o WHERE o.id = v_chk)
               OR EXISTS (SELECT 1 FROM public.afiacao_os_envio e WHERE e.order_id = v_chk);
    END IF;
    SELECT * INTO v_r FROM public.pedido_rascunho WHERE vendedor_id = v_vend AND chave_comando = p_chave_comando;
    IF FOUND THEN
      IF v_r.titular_user_id <> p_titular THEN
        RAISE EXCEPTION 'RASCUNHO_CONFLITO_CLIENTE: chave do comando ja usada para outro cliente' USING ERRCODE = '42501';
      END IF;
      -- B4A_LEGADO: o rascunho JÁ existe e o legado escreveu depois com a mesma chave (aba de bundle antigo, rollback do
      -- gate): os dois caminhos tocaram o envelope. Nenhum dos dois segue sozinho — conferir no Omie antes.
      -- B5_LEGADO_ENVIADO: só conta a linha legada com EVIDÊNCIA de envio — PID gravado ou claim do envio no PV
      -- (sales_order_reivindicar_envio_conferido, antes do IncluirPedido), reserva da OS (afiacao_os_envio, antes do
      -- IncluirOS) ou espelho da OS. A linha que a edge recusou (recibo_exigido, antes de qualquer efeito) fica sem
      -- nada disso; antes ela envenenava o envelope para sempre ("enviado por dois caminhos", que era falso).
      IF v_legado AND (
           EXISTS (SELECT 1 FROM public.sales_orders so
                    WHERE so.checkout_id = v_chk
                      AND (so.omie_pedido_id IS NOT NULL OR so.envio_omie_reivindicado_em IS NOT NULL))
           OR EXISTS (SELECT 1 FROM public.afiacao_os_envio e WHERE e.order_id = v_chk)
           OR EXISTS (SELECT 1 FROM public.omie_ordens_servico s WHERE s.order_id = v_chk)) THEN
        RETURN jsonb_build_object('decisao', 'indeterminado', 'rascunho_id', NULL, 'motivo', 'checkout_legado_e_rascunho',
                                  'candidatos', jsonb_build_array(v_r.id));
      END IF;
      RETURN jsonb_build_object('decisao', 'criado', 'rascunho_id', v_r.id, 'estado', v_r.estado);
    END IF;
    IF v_legado THEN
      RETURN jsonb_build_object('decisao', 'legado', 'rascunho_id', NULL, 'motivo', 'checkout_com_documento_legado');
    END IF;
    -- B8_PENDENTE: o envelope novo (chave nunca vista) NÃO abre outro pedido enquanto um pedido anterior DESTE vendedor
    -- para ESTE titular tem tentativa que pode ter chegado ao Omie sem conferência: `despachada`, ou `aberta` com
    -- despacho registrado. Era o 2º PV da revisão integrada (Fable, P1): o vendedor perdia o envelope (outro aparelho,
    -- navegador limpo) ou "limpava o cliente", o rascunho novo ganhava outra chave PV_<id> e o IncluirPedido criava o
    -- PV B com o A vivo. A resposta lista os recibos pendentes: o front os resolve pela edge (resolver_recibo, que nunca
    -- envia) e repete; sem efeito provado ou documento reconciliado tiram a tentativa daqui. A tentativa `aberta` sem
    -- despacho nunca foi ao Omie e não prende. Só PV (oben/colacor): a edge não resolve a OS com despacho (omie-sync é
    -- outro serviço), e prender por ela deixaria o vendedor sem saída para TODO pedido deste cliente (revisão
    -- adversarial do B8, #3). Sob o advisory do vendedor+titular, como o resto do ramo.
    SELECT jsonb_agg(jsonb_build_object('recibo_id', o.id, 'account', o.account, 'rascunho_id', o.rascunho_id,
                                        'estado', o.estado) ORDER BY o.criado_em, o.id),
           jsonb_agg(DISTINCT o.rascunho_id)
      INTO v_pend, v_cands
      FROM public.pedido_recibo_conta o
      JOIN public.pedido_rascunho r ON r.id = o.rascunho_id
     WHERE r.vendedor_id = v_vend AND r.titular_user_id = p_titular
       AND o.account IN ('oben', 'colacor')
       AND (o.estado = 'despachada'
            OR (o.estado = 'aberta' AND EXISTS (SELECT 1 FROM public.pedido_recibo_despacho d WHERE d.recibo_id = o.id)));
    IF v_pend IS NOT NULL THEN
      RETURN jsonb_build_object('decisao', 'indeterminado', 'rascunho_id', NULL, 'motivo', 'pendente_anterior',
                                'candidatos', v_cands, 'pendentes', v_pend);
    END IF;
    INSERT INTO public.pedido_rascunho (vendedor_id, titular_user_id, chave_comando)
      VALUES (v_vend, p_titular, p_chave_comando) RETURNING id INTO v_id;
    RETURN jsonb_build_object('decisao', 'criado', 'rascunho_id', v_id, 'estado', 'aberto');
  END IF;

  SELECT array_agg(id ORDER BY criado_em DESC, id) INTO v_ids
    FROM public.pedido_rascunho
   WHERE vendedor_id = v_vend AND titular_user_id = p_titular AND estado = 'aberto';
  IF cardinality(v_ids) = 1 THEN
    RETURN jsonb_build_object('decisao', 'adotado', 'rascunho_id', v_ids[1], 'estado', 'aberto');
  ELSIF cardinality(v_ids) > 1 THEN
    RETURN jsonb_build_object('decisao', 'indeterminado', 'rascunho_id', NULL, 'candidatos', to_jsonb(v_ids));
  END IF;

  SELECT array_agg(id ORDER BY encerrado_em DESC, id) INTO v_ids
    FROM (SELECT id, encerrado_em FROM public.pedido_rascunho
           WHERE vendedor_id = v_vend AND titular_user_id = p_titular AND estado = 'encerrado'
           ORDER BY encerrado_em DESC, id LIMIT 5) e;
  IF cardinality(v_ids) > 0 THEN
    RETURN jsonb_build_object('decisao', 'escolha_explicita', 'rascunho_id', NULL, 'candidatos', to_jsonb(v_ids));
  END IF;

  INSERT INTO public.pedido_rascunho (vendedor_id, titular_user_id)
    VALUES (v_vend, p_titular) RETURNING id INTO v_id;
  RETURN jsonb_build_object('decisao', 'criado', 'rascunho_id', v_id, 'estado', 'aberto');
END;
$$;


-- ═════════════════════════════════════════════════════════════
-- 2. sales_orders: os itens de uma tentativa despachada não mudam pelo app (P2).
-- ═════════════════════════════════════════════════════════════
CREATE OR REPLACE FUNCTION private.sales_orders_itens_respeitam_recibo()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_estado text;
BEGIN
  -- B8_ITENS_RECIBO: a tentativa que pode ter chegado ao Omie (despachada, aberta com despacho) ou que já é terminal
  -- (confirmada, divergente, cancelado_no_erp) congela o carrinho da linha. Só `sem_efeito` provado e `aberta` sem
  -- despacho deixam regravar: nada foi ao Omie. O front novo regrava só depois do preparar_envio decidir `enviar`.
  SELECT o.estado INTO v_estado
    FROM public.pedido_recibo_conta o
   WHERE o.sales_order_id = OLD.id AND o.estado <> 'sem_efeito'
     AND (o.estado <> 'aberta' OR EXISTS (SELECT 1 FROM public.pedido_recibo_despacho d WHERE d.recibo_id = o.id))
   ORDER BY o.seq DESC
   LIMIT 1;
  IF FOUND THEN
    RAISE EXCEPTION 'SALES_ORDER_ITENS_RECIBO: o pedido % tem tentativa % no recibo — os itens nao mudam por aqui (confira no Omie ou envie de novo pelo Novo Pedido)', OLD.id, v_estado
      USING ERRCODE = '23514';
  END IF;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION private.sales_orders_itens_respeitam_recibo() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS sales_orders_itens_respeitam_recibo ON public.sales_orders;
CREATE TRIGGER sales_orders_itens_respeitam_recibo
  BEFORE UPDATE OF items, subtotal ON public.sales_orders
  FOR EACH ROW
  WHEN ((NEW.items IS DISTINCT FROM OLD.items OR NEW.subtotal IS DISTINCT FROM OLD.subtotal)
        AND current_user IN ('authenticated', 'anon'))
  EXECUTE FUNCTION private.sales_orders_itens_respeitam_recibo();


-- ═════════════════════════════════════════════════════════════
-- 3. P3: search_path do atp_confirmar_pv e EXECUTE do sandbox_exec* nas funções do recibo.
-- ═════════════════════════════════════════════════════════════
ALTER FUNCTION public.atp_confirmar_pv(uuid,text,bigint,text,jsonb,jsonb) SET search_path = public, pg_temp;

DO $acl$
DECLARE
  f regprocedure;
  g text;
BEGIN
  FOREACH f IN ARRAY ARRAY[
      'public.abrir_ou_retomar_rascunho(uuid,boolean,uuid,text)',
      'public.preparar_envio(uuid,text,text[],jsonb,uuid,jsonb)',
      'public.registrar_despacho(uuid)',
      'public.concluir_despacho(uuid,text)',
      'public.confirmar_recibo(uuid,uuid,bigint,text,numeric,jsonb,jsonb,text,jsonb,jsonb)',
      'public.resolver_recibo(uuid,integer,integer,text)',
      'public.recibo_para_envio(uuid)',
      'public.atp_confirmar_pv(uuid,text,bigint,text,jsonb,jsonb)',
      'private.sales_orders_itens_respeitam_recibo()']::regprocedure[]
  LOOP
    FOR g IN SELECT DISTINCT r.rolname FROM pg_proc p, aclexplode(p.proacl) a JOIN pg_roles r ON r.oid = a.grantee
              WHERE p.oid = f AND r.rolname LIKE 'sandbox\_exec%' LOOP
      EXECUTE format('REVOKE ALL ON FUNCTION %s FROM %I', f, g);
    END LOOP;
  END LOOP;
END
$acl$;


-- ── Postcondição: marcas, SECURITY DEFINER, search_path, gatilho e ACL.
DO $post$
DECLARE
  v_p record;
  f regprocedure;
BEGIN
  SELECT p.* INTO v_p FROM pg_proc p WHERE p.oid = to_regprocedure('public.abrir_ou_retomar_rascunho(uuid,boolean,uuid,text)');
  IF NOT FOUND OR position('B8_PENDENTE' in v_p.prosrc) = 0 OR position('B5_LEGADO_ENVIADO' in v_p.prosrc) = 0 THEN
    RAISE EXCEPTION 'B8 POS FALHOU MARCA: abrir_ou_retomar_rascunho sem B8_PENDENTE/B5_LEGADO_ENVIADO';
  END IF;
  IF NOT v_p.prosecdef OR NOT ('search_path=public, pg_temp' = ANY (v_p.proconfig)) THEN
    RAISE EXCEPTION 'B8 POS FALHOU DEFINER: abrir_ou_retomar_rascunho (secdef %, config %)', v_p.prosecdef, v_p.proconfig;
  END IF;
  IF has_function_privilege('anon', v_p.oid, 'EXECUTE') OR NOT has_function_privilege('authenticated', v_p.oid, 'EXECUTE')
     OR NOT has_function_privilege('service_role', v_p.oid, 'EXECUTE') THEN
    RAISE EXCEPTION 'B8 POS FALHOU ACL: abrir_ou_retomar_rascunho';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_trigger t JOIN pg_proc p ON p.oid = t.tgfoid
                  WHERE t.tgrelid = 'public.sales_orders'::regclass AND t.tgname = 'sales_orders_itens_respeitam_recibo'
                    AND NOT t.tgisinternal AND t.tgenabled = 'O' AND p.prosecdef
                    AND position('B8_ITENS_RECIBO' in p.prosrc) > 0
                    AND position('current_user' in lower(pg_get_triggerdef(t.oid))) > 0) THEN
    RAISE EXCEPTION 'B8 POS FALHOU GATILHO: sales_orders_itens_respeitam_recibo ausente, desligado ou sem o filtro de papel';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_proc p WHERE p.oid = 'public.atp_confirmar_pv(uuid,text,bigint,text,jsonb,jsonb)'::regprocedure
                    AND 'search_path=public, pg_temp' = ANY (p.proconfig)) THEN
    RAISE EXCEPTION 'B8 POS FALHOU SEARCH_PATH: atp_confirmar_pv sem pg_temp';
  END IF;
  IF EXISTS (SELECT 1 FROM pg_proc p, aclexplode(p.proacl) a JOIN pg_roles r ON r.oid = a.grantee
              WHERE p.oid = ANY (ARRAY[
                  'public.abrir_ou_retomar_rascunho(uuid,boolean,uuid,text)',
                  'public.preparar_envio(uuid,text,text[],jsonb,uuid,jsonb)',
                  'public.registrar_despacho(uuid)',
                  'public.concluir_despacho(uuid,text)',
                  'public.confirmar_recibo(uuid,uuid,bigint,text,numeric,jsonb,jsonb,text,jsonb,jsonb)',
                  'public.resolver_recibo(uuid,integer,integer,text)',
                  'public.recibo_para_envio(uuid)',
                  'public.atp_confirmar_pv(uuid,text,bigint,text,jsonb,jsonb)']::regprocedure[]::oid[])
                AND r.rolname LIKE 'sandbox\_exec%') THEN
    RAISE EXCEPTION 'B8 POS FALHOU SANDBOX: sandbox_exec* segue com EXECUTE em funcao do recibo';
  END IF;
  -- O laço não pode ter levado quem precisa: a edge (service_role) em todas, o app (authenticated) no preparo.
  FOREACH f IN ARRAY ARRAY['public.registrar_despacho(uuid)', 'public.concluir_despacho(uuid,text)',
      'public.confirmar_recibo(uuid,uuid,bigint,text,numeric,jsonb,jsonb,text,jsonb,jsonb)',
      'public.resolver_recibo(uuid,integer,integer,text)', 'public.recibo_para_envio(uuid)',
      'public.atp_confirmar_pv(uuid,text,bigint,text,jsonb,jsonb)',
      'public.preparar_envio(uuid,text,text[],jsonb,uuid,jsonb)']::regprocedure[]
  LOOP
    IF NOT has_function_privilege('service_role', f, 'EXECUTE') OR has_function_privilege('anon', f, 'EXECUTE') THEN
      RAISE EXCEPTION 'B8 POS FALHOU ACL: % (service_role sem EXECUTE ou anon com)', f;
    END IF;
  END LOOP;
  IF NOT has_function_privilege('authenticated', 'public.preparar_envio(uuid,text,text[],jsonb,uuid,jsonb)'::regprocedure, 'EXECUTE') THEN
    RAISE EXCEPTION 'B8 POS FALHOU ACL: preparar_envio sem authenticated';
  END IF;
  RAISE NOTICE 'B8 OK: pendente anterior barra envelope novo, itens da tentativa despachada congelados, P3 de ACL/search_path';
END
$post$;
