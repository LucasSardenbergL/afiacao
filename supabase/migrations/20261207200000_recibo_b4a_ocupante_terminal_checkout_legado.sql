-- ============================================================
-- Recibo por conta — PR-B4a do 2.2: os 2 bloqueadores de servidor da virada (P1-5 e P1-4 da revisão do B3).
-- A flag private.recibo_por_conta_habilitado() CONTINUA DESLIGADA (vira no B4b). Depende da 20261206230000 (B1c).
--
--   preparar_envio            B4A_OCUPANTE (P1-5): a tentativa TERMINAL da conta (confirmada, divergente, cancelada no
--                             ERP) responde pelo próprio estado (ja_enviado / ja_enviado_diverge / ja_cancelado) mesmo
--                             quando as contas pretendidas mudaram. Antes, contas_mudaram vinha primeiro e o vendedor
--                             via "indeterminado" num PV que já estava confirmado no Omie. Ocupante NÃO terminal
--                             (aberta, despachada) com contas mudadas segue indeterminado/contas_mudaram: nunca
--                             despacha a tentativa de um pedido cuja composição mudou.
--   abrir_ou_retomar_rascunho B4A_LEGADO (P1-4): o checkout (chave do comando) que já tem documento LEGADO
--                             (sales_orders.checkout_id, OS em orders.id / afiacao_os_envio.order_id) devolve
--                             decisao 'legado' e nenhum rascunho nasce. O envelope começado no legado termina no
--                             legado; sem isto o reenvio depois da virada criaria um 2º PV com outra chave.
--   recibo_exigido (NOVA)     B4A_EXIGIDO: diz às edges (service_role) se o documento NASCEU do envio por recibo —
--                             PV cujo checkout_id é um rascunho, OS cujo order_id é um rascunho. A edge recusa esse
--                             documento quando ele chega sem recibo_id (aba antiga, reenvio genérico): sairia fora do
--                             recibo e o recibo depois criaria o 2º. Não lê a flag: documento de rascunho é recibo
--                             sempre, inclusive num rollback da flag (precisão > disponibilidade).
--
-- Ordem de locks: inalterada (preparar_envio só ganha um EXISTS sem lock antes do bloco do vínculo; abrir só lê).
-- ============================================================

SET LOCAL lock_timeout = '10s';

-- ── Pré-voo: md5 do prosrc lido na prod via psql-ro em 2026-12-07 (iguais ao repo: B1c e 20261203230000).
--    Re-aplicação passa pelo marcador do B4a.
DO $pre$
DECLARE
  v_src text;
  v record;
BEGIN
  FOR v IN SELECT * FROM (VALUES
      ('public.preparar_envio(uuid,text,text[],jsonb,uuid,jsonb)', '585031da17264f933bcf8f8de6ddc46d', 'B4A_OCUPANTE'),
      ('public.abrir_ou_retomar_rascunho(uuid,boolean,uuid,text)', 'c173d7a711fadf5dd6431e44d8c2e335', 'B4A_LEGADO')) t(f, md5_base, marca)
  LOOP
    SELECT prosrc INTO v_src FROM pg_proc WHERE oid = to_regprocedure(v.f);
    IF v_src IS NULL THEN
      RAISE EXCEPTION 'B4A PRE-VOO: % ausente', v.f;
    END IF;
    IF md5(v_src) <> v.md5_base AND position(v.marca in v_src) = 0 THEN
      RAISE EXCEPTION 'B4A PRE-VOO: % da base diverge do repo (md5 %) — reconcilie antes', v.f, md5(v_src);
    END IF;
  END LOOP;
  IF private.recibo_por_conta_habilitado() THEN
    RAISE EXCEPTION 'B4A PRE-VOO: a flag ja esta ligada — o B4a e para aplicar com ela desligada';
  END IF;
END
$pre$;

-- ═════════════════════════════════════════════════════════════
-- 1. abrir_ou_retomar_rascunho: checkout com documento legado fica no legado (P1-4).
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
      IF v_legado THEN
        RETURN jsonb_build_object('decisao', 'indeterminado', 'rascunho_id', NULL, 'motivo', 'checkout_legado_e_rascunho',
                                  'candidatos', jsonb_build_array(v_r.id));
      END IF;
      RETURN jsonb_build_object('decisao', 'criado', 'rascunho_id', v_r.id, 'estado', v_r.estado);
    END IF;
    IF v_legado THEN
      RETURN jsonb_build_object('decisao', 'legado', 'rascunho_id', NULL, 'motivo', 'checkout_com_documento_legado');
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
-- 2. preparar_envio: a tentativa terminal responde antes de contas_mudaram (P1-5).
-- ═════════════════════════════════════════════════════════════
CREATE OR REPLACE FUNCTION public.preparar_envio(
  p_rascunho_id uuid,
  p_account text,
  p_contas text[],
  p_linhas jsonb,
  p_sales_order_id uuid DEFAULT NULL,
  p_condicoes jsonb DEFAULT '{}'::jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_service boolean := auth.role() IS NOT DISTINCT FROM 'service_role';
  v_r public.pedido_rascunho%ROWTYPE;
  v_o public.pedido_recibo_conta%ROWTYPE;
  v_contas text[];
  v_can jsonb;
  v_marca text;
  v_tot numeric;
  v_cli bigint;
  v_cli_r bigint;
  v_cli_res bigint;
  v_chave text;
  v_os uuid;
  v_seq integer;
  v_id uuid;
  v_ndesp integer;
  v_decisao text;
BEGIN
  IF NOT v_service AND NOT private.cap_pedido_escrever(auth.uid()) THEN
    RAISE EXCEPTION 'PREPARAR_ENVIO_ACESSO: requer quem escreve pedido' USING ERRCODE = '42501';
  END IF;
  IF NOT private.recibo_por_conta_habilitado() THEN
    RAISE EXCEPTION 'PREPARAR_ENVIO_DESLIGADO: recibo por conta ainda nao habilitado (PR-B do 2.2)' USING ERRCODE = '55000';
  END IF;
  IF p_rascunho_id IS NULL OR p_account IS NULL OR p_account NOT IN ('oben', 'colacor', 'afiacao') THEN
    RAISE EXCEPTION 'PREPARAR_ENVIO_ARGS: rascunho e conta (oben|colacor|afiacao) obrigatorios' USING ERRCODE = '22023';
  END IF;
  SELECT array_agg(DISTINCT c ORDER BY c) INTO v_contas FROM unnest(p_contas) c;
  IF v_contas IS NULL OR NOT (v_contas <@ ARRAY['oben', 'colacor', 'afiacao']::text[])
     OR cardinality(v_contas) <> cardinality(p_contas) OR NOT (p_account = ANY (v_contas)) THEN
    RAISE EXCEPTION 'PREPARAR_ENVIO_ARGS: contas pretendidas invalidas ou sem a conta enviada' USING ERRCODE = '22023';
  END IF;
  IF p_condicoes IS NULL OR jsonb_typeof(p_condicoes) <> 'object' THEN
    RAISE EXCEPTION 'PREPARAR_ENVIO_ARGS: condicoes precisa ser objeto' USING ERRCODE = '22023';
  END IF;
  v_can := private.recibo_linhas_canonicas(p_account, p_linhas);   -- 22023 em linha inválida
  v_marca := private.recibo_marca(v_can, p_condicoes);
  v_tot := private.recibo_total(v_can);

  -- 1º lock: o advisory do rascunho (serializa preparar_envio do mesmo rascunho entre abas).
  PERFORM pg_advisory_xact_lock(hashtextextended('rascunho:' || p_rascunho_id::text, 0));
  SELECT * INTO v_r FROM public.pedido_rascunho WHERE id = p_rascunho_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'PREPARAR_ENVIO_RASCUNHO_AUSENTE: %', p_rascunho_id USING ERRCODE = 'P0002';
  END IF;
  IF NOT v_service AND v_r.vendedor_id <> auth.uid() THEN
    RAISE EXCEPTION 'PREPARAR_ENVIO_ACESSO: rascunho de outro vendedor' USING ERRCODE = '42501';
  END IF;

  -- Cliente da conta pelo vínculo CANÔNICO do titular (Afiação = colacor_sc). Sem vínculo positivo = indeterminado.
  SELECT m.omie_codigo_cliente INTO v_cli
    FROM public.omie_customer_account_map m
   WHERE m.user_id = v_r.titular_user_id
     AND m.account = CASE p_account WHEN 'afiacao' THEN 'colacor_sc' ELSE p_account END;
  IF v_cli IS NULL OR v_cli <= 0 THEN
    RETURN jsonb_build_object('decisao', 'indeterminado', 'motivo', 'sem_vinculo_cliente', 'account', p_account);
  END IF;
  v_cli_r := CASE p_account WHEN 'oben' THEN v_r.cliente_oben WHEN 'colacor' THEN v_r.cliente_colacor
                            ELSE v_r.cliente_colacor_sc END;
  IF v_cli_r IS NOT NULL AND v_cli_r <> v_cli THEN
    RETURN jsonb_build_object('decisao', 'conflito_cliente', 'motivo', 'cliente_da_conta_mudou', 'account', p_account);
  END IF;
  -- B4A_OCUPANTE: contas mudadas só barram aqui quando a conta NÃO tem tentativa terminal. A terminal (estados que
  -- nunca voltam) responde pelo próprio estado no bloco do ocupante: ja_enviado, ja_enviado_diverge ou ja_cancelado,
  -- nunca enviar/reenviar. O ocupante é único por (rascunho, conta) fora de sem_efeito, então é ESTA tentativa.
  IF v_r.contas_pretendidas IS NOT NULL AND v_r.contas_pretendidas IS DISTINCT FROM v_contas AND NOT EXISTS (
       SELECT 1 FROM public.pedido_recibo_conta o
        WHERE o.rascunho_id = p_rascunho_id AND o.account = p_account
          AND o.estado IN ('confirmada', 'divergente', 'cancelado_no_erp')) THEN
    RETURN jsonb_build_object('decisao', 'indeterminado', 'motivo', 'contas_mudaram', 'account', p_account);
  END IF;

  -- Vínculo do documento: PV pela linha de sales_orders DESTE rascunho e conta; OS pelo próprio rascunho.
  IF p_account IN ('oben', 'colacor') THEN
    IF p_sales_order_id IS NULL OR NOT EXISTS (
         SELECT 1 FROM public.sales_orders so
          WHERE so.id = p_sales_order_id AND so.checkout_id = p_rascunho_id AND so.account = p_account
            AND so.deleted_at IS NULL) THEN
      RAISE EXCEPTION 'PREPARAR_ENVIO_VINCULO: pedido % nao e deste rascunho e conta', p_sales_order_id
        USING ERRCODE = '22023';
    END IF;
    v_chave := 'PV_' || p_sales_order_id::text;
  ELSE
    IF p_sales_order_id IS NOT NULL THEN
      RAISE EXCEPTION 'PREPARAR_ENVIO_VINCULO: OS nao leva sales_order' USING ERRCODE = '22023';
    END IF;
    v_os := p_rascunho_id;
    -- Cria ou ADOTA a reserva na MESMA transação que congela o recibo: só ler deixaria o legado inserir a v1 entre o
    -- preparo e o despacho, e o recibo nasceria com uma chave que o despacho recusa. Reserva v1 já gravada mantém a
    -- chave original (não se troca chave com possibilidade de efeito).
    INSERT INTO public.afiacao_os_envio (order_id, chave_integracao, assinatura, omie_codigo_cliente)
      VALUES (v_os, private.recibo_chave_os_v2(v_os), 'recibo:preparo', v_cli)
      ON CONFLICT (order_id) DO NOTHING;
    SELECT e.chave_integracao, e.omie_codigo_cliente INTO v_chave, v_cli_res
      FROM public.afiacao_os_envio e WHERE e.order_id = v_os FOR UPDATE;
    IF v_cli_res IS DISTINCT FROM v_cli THEN
      RETURN jsonb_build_object('decisao', 'conflito_cliente', 'motivo', 'reserva_os_de_outro_cliente', 'account', p_account);
    END IF;
  END IF;
  IF EXISTS (SELECT 1 FROM public.pedido_recibo_conta o
              WHERE o.rascunho_id = p_rascunho_id AND o.account = p_account
                AND (o.chave_externa <> v_chave OR o.sales_order_id IS DISTINCT FROM p_sales_order_id)) THEN
    RETURN jsonb_build_object('decisao', 'indeterminado', 'motivo', 'vinculo_mudou', 'account', p_account);
  END IF;

  -- Ocupante (sob lock de linha).
  SELECT * INTO v_o FROM public.pedido_recibo_conta o
   WHERE o.rascunho_id = p_rascunho_id AND o.account = p_account AND o.estado <> 'sem_efeito'
   FOR UPDATE;
  IF FOUND THEN
    SELECT count(*) INTO v_ndesp FROM public.pedido_recibo_despacho d WHERE d.recibo_id = v_o.id;
    v_decisao := CASE
      -- B1C_PREPARO: a tentativa cancelada no Omie ocupa a conta para sempre (chave fixa): nunca 'enviar' sobre ela.
      WHEN v_o.estado = 'cancelado_no_erp' THEN 'ja_cancelado'
      WHEN v_o.estado = 'confirmada' AND v_o.marca = v_marca THEN 'ja_enviado'
      WHEN v_o.estado IN ('confirmada', 'divergente') THEN 'ja_enviado_diverge'
      WHEN v_o.marca <> v_marca THEN 'resolver_antes'
      WHEN v_ndesp = 0 THEN 'enviar'
      ELSE 'reenviar_mesma' END;
    RETURN jsonb_build_object(
      'decisao', v_decisao, 'account', p_account, 'recibo_id', v_o.id, 'seq', v_o.seq, 'estado', v_o.estado,
      'versao', v_o.versao, 'chave_externa', v_o.chave_externa, 'marca', v_o.marca, 'total_enviado', v_o.total_enviado,
      'total_completo', v_o.total_completo, 'erp_numero', v_o.erp_numero, 'valor_observado', v_o.valor_observado,
      'despachos', v_ndesp);
  END IF;

  IF v_r.estado <> 'aberto' THEN
    RETURN jsonb_build_object('decisao', 'indeterminado', 'motivo', 'rascunho_' || v_r.estado, 'account', p_account);
  END IF;

  -- 1ª tentativa desta conta (ou nova depois de sem_efeito provado): grava cliente e contas, congela a tentativa.
  UPDATE public.pedido_rascunho
     SET cliente_oben = CASE WHEN p_account = 'oben' THEN COALESCE(cliente_oben, v_cli) ELSE cliente_oben END,
         cliente_colacor = CASE WHEN p_account = 'colacor' THEN COALESCE(cliente_colacor, v_cli) ELSE cliente_colacor END,
         cliente_colacor_sc = CASE WHEN p_account = 'afiacao' THEN COALESCE(cliente_colacor_sc, v_cli) ELSE cliente_colacor_sc END,
         contas_pretendidas = COALESCE(contas_pretendidas, v_contas)
   WHERE id = p_rascunho_id;
  SELECT COALESCE(max(o.seq), 0) + 1 INTO v_seq
    FROM public.pedido_recibo_conta o WHERE o.rascunho_id = p_rascunho_id AND o.account = p_account;
  INSERT INTO public.pedido_recibo_conta
    (rascunho_id, account, seq, chave_externa, sales_order_id, os_order_id, cliente_conta, linhas, condicoes, marca,
     total_enviado, total_completo)
  VALUES
    (p_rascunho_id, p_account, v_seq, v_chave, p_sales_order_id, v_os, v_cli, v_can, p_condicoes, v_marca,
     v_tot, v_tot IS NOT NULL)
  RETURNING id INTO v_id;
  RETURN jsonb_build_object(
    'decisao', 'enviar', 'account', p_account, 'recibo_id', v_id, 'seq', v_seq, 'estado', 'aberta', 'versao', 1,
    'chave_externa', v_chave, 'marca', v_marca, 'total_enviado', v_tot, 'total_completo', v_tot IS NOT NULL,
    'despachos', 0);
END;
$$;

-- ═════════════════════════════════════════════════════════════
-- 3. recibo_exigido: o documento que nasceu do recibo só sai pelo recibo (edges, service_role).
-- ═════════════════════════════════════════════════════════════
CREATE OR REPLACE FUNCTION public.recibo_exigido(p_sales_order_id uuid DEFAULT NULL, p_order_id uuid DEFAULT NULL)
RETURNS boolean
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  -- B4A_EXIGIDO: só as edges perguntam (o REVOKE fecha as roles; isto fecha o JWT de outro papel num role com EXECUTE).
  IF auth.role() IS DISTINCT FROM 'service_role' THEN
    RAISE EXCEPTION 'RECIBO_EXIGIDO_ACESSO: so service_role' USING ERRCODE = '42501';
  END IF;
  IF (p_sales_order_id IS NULL) = (p_order_id IS NULL) THEN
    RAISE EXCEPTION 'RECIBO_EXIGIDO_ARGS: informe o pedido OU a OS' USING ERRCODE = '22023';
  END IF;
  -- Nasceu do recibo: o checkout/OS é o id de um rascunho. E a chave do comando de um rascunho (o envelope) que o
  -- legado reusou DEPOIS de o rascunho existir também só sai pelo recibo: sairia um 2º documento com outra chave.
  IF p_sales_order_id IS NOT NULL THEN
    RETURN EXISTS (SELECT 1 FROM public.sales_orders so
                     JOIN public.pedido_rascunho r ON r.id = so.checkout_id
                    WHERE so.id = p_sales_order_id)
        OR EXISTS (SELECT 1 FROM public.sales_orders so
                     JOIN public.pedido_rascunho r ON lower(r.chave_comando) = so.checkout_id::text
                    WHERE so.id = p_sales_order_id);
  END IF;
  RETURN EXISTS (SELECT 1 FROM public.pedido_rascunho r WHERE r.id = p_order_id)
      OR EXISTS (SELECT 1 FROM public.pedido_rascunho r WHERE lower(r.chave_comando) = p_order_id::text);
END;
$$;

-- Função NOVA: o default ACL da prod dá EXECUTE a sandbox_exec* — revoga por grantee e devolve só a service_role.
DO $acl$
DECLARE
  f regprocedure := 'public.recibo_exigido(uuid,uuid)'::regprocedure;
  g regrole;
BEGIN
  EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC, anon, authenticated', f);
  FOR g IN SELECT DISTINCT a.grantee::regrole FROM pg_proc p, aclexplode(p.proacl) a
            WHERE p.oid = f AND a.grantee <> 0 AND a.grantee <> p.proowner LOOP
    EXECUTE format('REVOKE ALL ON FUNCTION %s FROM %s', f, g);
  END LOOP;
  EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO service_role', f);
END
$acl$;

-- ── Postcondição: marcas, SECURITY DEFINER, search_path e ACL preservados pelo REPLACE; flag segue desligada.
DO $post$
DECLARE
  v record;
BEGIN
  FOR v IN SELECT * FROM (VALUES
      ('public.preparar_envio(uuid,text,text[],jsonb,uuid,jsonb)', 'B4A_OCUPANTE', 'B1C_PREPARO'),
      ('public.abrir_ou_retomar_rascunho(uuid,boolean,uuid,text)', 'B4A_LEGADO', 'RASCUNHO_ACESSO')) t(f, marca, marca_base)
  LOOP
    IF NOT EXISTS (SELECT 1 FROM pg_proc p WHERE p.oid = to_regprocedure(v.f) AND p.prosecdef
                     AND position(v.marca in p.prosrc) > 0 AND position(v.marca_base in p.prosrc) > 0
                     AND EXISTS (SELECT 1 FROM unnest(p.proconfig) x WHERE x LIKE 'search_path=public%')) THEN
      RAISE EXCEPTION 'B4A POS: % sem marca/SECURITY DEFINER/search_path', v.f;
    END IF;
    IF has_function_privilege('anon', to_regprocedure(v.f), 'EXECUTE')
       OR NOT has_function_privilege('authenticated', to_regprocedure(v.f), 'EXECUTE')
       OR NOT has_function_privilege('service_role', to_regprocedure(v.f), 'EXECUTE') THEN
      RAISE EXCEPTION 'B4A POS: ACL de % mudou', v.f;
    END IF;
  END LOOP;
  IF NOT EXISTS (SELECT 1 FROM pg_proc p WHERE p.oid = to_regprocedure('public.recibo_exigido(uuid,uuid)') AND p.prosecdef
                   AND position('B4A_EXIGIDO' in p.prosrc) > 0
                   AND EXISTS (SELECT 1 FROM unnest(p.proconfig) x WHERE x LIKE 'search_path=public%')) THEN
    RAISE EXCEPTION 'B4A POS: recibo_exigido sem marca/SECURITY DEFINER/search_path';
  END IF;
  IF has_function_privilege('anon', 'public.recibo_exigido(uuid,uuid)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public.recibo_exigido(uuid,uuid)', 'EXECUTE')
     OR NOT has_function_privilege('service_role', 'public.recibo_exigido(uuid,uuid)', 'EXECUTE')
     OR EXISTS (SELECT 1 FROM pg_proc p, aclexplode(p.proacl) a
                 WHERE p.oid = 'public.recibo_exigido(uuid,uuid)'::regprocedure AND a.grantee <> p.proowner
                   AND a.grantee <> 'service_role'::regrole) THEN
    RAISE EXCEPTION 'B4A POS: ACL de recibo_exigido aberto alem da service_role';
  END IF;
  IF private.recibo_por_conta_habilitado() THEN
    RAISE EXCEPTION 'B4A POS: a flag ligou — o B4a nao liga o recibo';
  END IF;
END
$post$;
