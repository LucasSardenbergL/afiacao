-- ============================================================
-- Recibo por conta — B5 do 2.2: a saída do beco (P1-1) e dois P2 da revisão adversarial retroativa (Fable, 2026-12-07).
-- O recibo está LIGADO em produção (B4b, #4551). Depende da 20261207230000 (B4b) e, nos corpos, do B4a e do B1c.
--
--   pedido_rascunho_guarda  B5_CONTAS: contas_pretendidas deixam de ser congeladas para sempre. Mudam com o rascunho
--                           aberto e quando nenhuma conta RETIRADA tem tentativa viva (fora de sem_efeito).
--   preparar_envio          B5_CONTAS: contas mudadas sem conta retirada viva → grava as novas e segue (antes:
--                           indeterminado/contas_mudaram para sempre). Com conta retirada viva, a resposta traz
--                           `bloqueios` [{account, recibo_id, estado}]: o front resolve as não terminais pela edge
--                           (resolver_recibo, service_role) e repete; a terminal (já no Omie) não sai do pedido.
--                           O resolver_antes não muda aqui: a saída dele é a ação nova da edge omie-vendas-sync
--                           (resolver_recibo → sem_efeito com prova, ou reconciliação → confirmada/divergente).
--   abrir_ou_retomar_...    B5_LEGADO_ENVIADO: com o rascunho já existente, só conta como legado a linha com
--                           evidência de envio (PID, claim do envio, reserva/espelho da OS). A linha que a edge
--                           recusou pelo recibo_exigido não envenena mais o envelope.
--   confirmar_recibo        B5_VALOR_ZERO: total 0 do ERP com recibo de total > 0 = leitura inconclusiva
--                           (despachada), nunca divergente terminal nem sales_orders.total = 0.
--   resolver_recibo         B5_EOF_RECENTE: EOF com despacho erro_transporte concluído há < 10 min → aguardar_omie
--                           (o Omie pode ainda gravar o PV de um IncluirPedido que estourou o relógio); sem isso a
--                           conta sairia do pedido e o PV tardio da chave ficaria órfão (revisão adversarial do B5).
--   (preparar_envio também encerra o rascunho quando toda conta que fica já é terminal — a regra do B1C_ENCERRA.)
--
-- Ordem de locks: inalterada. O UPDATE de contas_pretendidas roda sob o advisory do rascunho que o preparar_envio já
-- toma (o mesmo que o resolver_recibo e o confirmar_recibo pedem antes de tocar a tentativa).
-- ACL: CREATE OR REPLACE preserva; a postcondição confere.
-- Prova: db/test-recibo-b5.sh (PG17, B1a→B4b REAIS na base).
-- ============================================================

SET LOCAL lock_timeout = '10s';

-- ── Pré-voo: md5 do prosrc lido na prod via psql-ro em 2026-12-07 (iguais ao repo: a prova confere no M0).
--    Re-aplicação passa pelo marcador do B5.
DO $pre$
DECLARE
  v_src text;
  v record;
BEGIN
  FOR v IN SELECT * FROM (VALUES
      ('private.pedido_rascunho_guarda()', '61f052fc008c5cf2d1f3a846a792d2e9', 'B5_CONTAS'),
      ('public.preparar_envio(uuid,text,text[],jsonb,uuid,jsonb)', '4aa3236e520f52432eab0fdbe702eb2a', 'B5_CONTAS'),
      ('public.abrir_ou_retomar_rascunho(uuid,boolean,uuid,text)', 'e630b3a32eb9a627e8cb63d73c15aa8c', 'B5_LEGADO_ENVIADO'),
      ('public.confirmar_recibo(uuid,uuid,bigint,text,numeric,jsonb,jsonb,text,jsonb,jsonb)', 'bf63916f52443d0eb938bdb85700abc2', 'B5_VALOR_ZERO'),
      ('public.resolver_recibo(uuid,integer,integer,text)', '94a150750fffa8c999ae55b0689b9f64', 'B5_EOF_RECENTE')
    ) t(f, md5_base, marca)
  LOOP
    SELECT prosrc INTO v_src FROM pg_proc WHERE oid = to_regprocedure(v.f);
    IF v_src IS NULL THEN
      RAISE EXCEPTION 'B5 PRE-VOO: % ausente', v.f;
    END IF;
    IF md5(v_src) <> v.md5_base AND position(v.marca in v_src) = 0 THEN
      RAISE EXCEPTION 'B5 PRE-VOO: % da base diverge do repo (md5 %) — reconcilie antes', v.f, md5(v_src);
    END IF;
  END LOOP;
  IF to_regclass('public.sales_orders') IS NULL OR NOT EXISTS (
       SELECT 1 FROM information_schema.columns
        WHERE table_schema = 'public' AND table_name = 'sales_orders' AND column_name = 'envio_omie_reivindicado_em') THEN
    RAISE EXCEPTION 'B5 PRE-VOO: sales_orders.envio_omie_reivindicado_em ausente (o B5_LEGADO_ENVIADO a le)';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM information_schema.columns
                  WHERE table_schema = 'public' AND table_name = 'omie_ordens_servico' AND column_name = 'order_id') THEN
    RAISE EXCEPTION 'B5 PRE-VOO: omie_ordens_servico.order_id ausente (o B5_LEGADO_ENVIADO a le)';
  END IF;
END
$pre$;

-- ═════════════════════════════════════════════════════════════
-- 1. Guarda do rascunho: contas pretendidas mudam sem conta retirada viva (P1-1).
-- ═════════════════════════════════════════════════════════════
CREATE OR REPLACE FUNCTION private.pedido_rascunho_guarda()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER   -- a invariante vale para QUALQUER writer (inclusive service_role direto)
SET search_path = public, pg_temp
AS $$
BEGIN
  IF NEW.id IS DISTINCT FROM OLD.id OR NEW.vendedor_id IS DISTINCT FROM OLD.vendedor_id
     OR NEW.titular_user_id IS DISTINCT FROM OLD.titular_user_id
     OR NEW.chave_comando IS DISTINCT FROM OLD.chave_comando OR NEW.criado_em IS DISTINCT FROM OLD.criado_em
     OR (OLD.cliente_oben IS NOT NULL AND NEW.cliente_oben IS DISTINCT FROM OLD.cliente_oben)
     OR (OLD.cliente_colacor IS NOT NULL AND NEW.cliente_colacor IS DISTINCT FROM OLD.cliente_colacor)
     OR (OLD.cliente_colacor_sc IS NOT NULL AND NEW.cliente_colacor_sc IS DISTINCT FROM OLD.cliente_colacor_sc)
     -- B5_CONTAS: as contas pretendidas só mudam com o rascunho aberto e quando nenhuma conta RETIRADA tem tentativa
     -- viva (fora de sem_efeito). O que sai do pedido nunca chegou ao Omie (ou foi provado sem efeito); o conteúdo de
     -- cada conta que fica segue preso à marca da própria tentativa. Vale para QUALQUER writer.
     OR (OLD.contas_pretendidas IS NOT NULL AND NEW.contas_pretendidas IS DISTINCT FROM OLD.contas_pretendidas
         AND (NEW.contas_pretendidas IS NULL OR OLD.estado <> 'aberto' OR NEW.estado <> 'aberto' OR EXISTS (
               SELECT 1 FROM public.pedido_recibo_conta o
                WHERE o.rascunho_id = OLD.id AND o.estado <> 'sem_efeito'
                  AND NOT (o.account = ANY (NEW.contas_pretendidas))))) THEN
    RAISE EXCEPTION 'RASCUNHO_CONGELADO: identidade, cliente da conta e contas pretendidas nao mudam depois de gravados'
      USING ERRCODE = '23514';
  END IF;
  IF OLD.estado <> 'aberto' AND NEW.estado IS DISTINCT FROM OLD.estado THEN
    RAISE EXCEPTION 'RASCUNHO_TERMINAL: % nao muda de estado', OLD.estado USING ERRCODE = '23514';
  END IF;
  RETURN NEW;
END;
$$;


-- ═════════════════════════════════════════════════════════════
-- 2. preparar_envio: a saída do contas_mudaram (P1-1).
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
  v_bloq jsonb;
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
  -- B5_CONTAS: contas_mudaram não tinha saída (revisão Fable P1-1). As contas pretendidas passam a mudar, sob este
  -- lock, quando nenhuma conta RETIRADA tem tentativa viva (o guarda do rascunho exige o mesmo de qualquer writer).
  -- Com tentativa viva numa conta retirada, a resposta lista os `bloqueios`: o front resolve as não terminais
  -- (resolver_recibo pela edge) e repete; a terminal (já no Omie) não sai do pedido.
  IF v_r.contas_pretendidas IS NOT NULL AND v_r.contas_pretendidas IS DISTINCT FROM v_contas THEN
    SELECT COALESCE(jsonb_agg(jsonb_build_object('account', o.account, 'recibo_id', o.id, 'estado', o.estado)
                              ORDER BY o.account, o.seq), '[]'::jsonb)
      INTO v_bloq
      FROM public.pedido_recibo_conta o
     WHERE o.rascunho_id = p_rascunho_id AND o.estado <> 'sem_efeito'
       AND NOT (o.account = ANY (v_contas));
    IF jsonb_array_length(v_bloq) = 0 AND v_r.estado = 'aberto' THEN
      UPDATE public.pedido_rascunho SET contas_pretendidas = v_contas WHERE id = p_rascunho_id;
      v_r.contas_pretendidas := v_contas;
      -- B5_CONTAS: se toda conta que fica já é terminal, o rascunho encerra agora (a regra do B1C_ENCERRA).
      PERFORM private.recibo_encerrar_rascunho(p_rascunho_id);
    ELSIF NOT EXISTS (
       SELECT 1 FROM public.pedido_recibo_conta o
        WHERE o.rascunho_id = p_rascunho_id AND o.account = p_account
          AND o.estado IN ('confirmada', 'divergente', 'cancelado_no_erp')) THEN
      RETURN jsonb_build_object('decisao', 'indeterminado', 'motivo', 'contas_mudaram', 'account', p_account,
                                'bloqueios', v_bloq);
    END IF;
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
-- 3. abrir_ou_retomar_rascunho: linha legada recusada não envenena o envelope (P2-2).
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
-- 4. confirmar_recibo: total 0 do ERP é leitura inconclusiva (P2-1).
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
  v_sem_ledger jsonb;
  v_n integer;
  v_can_erp jsonb;
  v_estado text;
  v_valor numeric(14,2);
  v_zero boolean := false;
  v_leitura_id uuid;
  v_lei public.pedido_recibo_leitura%ROWTYPE;
  v_cancelado bigint;
  v_versao timestamptz;
  v_payload_local jsonb;
  v_resp_local jsonb;
  v_payload jsonb;
  v_resp jsonb;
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
                    SELECT so.checkout_id FROM public.sales_orders so WHERE so.id = v_so AND so.checkout_id IS NOT NULL
                    UNION
                    -- B1C_PRELOCK: o checkout de onde a recomposição (todas expiraram) reserva.
                    SELECT r.checkout_id FROM public.estoque_reservas r
                     WHERE r.sales_order_id = v_so AND r.status = 'expirada' AND r.omie_pedido_id IS NULL) x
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
  IF v_o.estado = 'cancelado_no_erp' THEN
    RAISE EXCEPTION 'CONFIRMAR_RECIBO_CANCELADO: tentativa encerrada como cancelada no Omie (PV %) — nada confirmado', v_o.erp_id
      USING ERRCODE = '23514';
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
                              'ja_resolvida', true,
                              -- B1B_AVISO: a pendência de estoque da 1ª confirmação volta no replay (a resposta se
                              -- perdeu). Fonte = ledger atp_decisoes (escritor único: atp_confirmar_pv), nunca a prova.
                              'write_back', (SELECT jsonb_build_object('ajuste_falhou', d.atp_snapshot -> 'ajuste_falhou',
                                                                      'sem_cobertura', d.atp_snapshot -> 'sem_cobertura')
                                               FROM public.atp_decisoes d
                                              WHERE v_o.sales_order_id IS NOT NULL AND d.sales_order_id = v_o.sales_order_id
                                                AND d.atp_snapshot ->> 'omie_pedido_id' = v_o.erp_id::text
                                              ORDER BY d.created_at DESC, d.id DESC LIMIT 1));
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

    -- O advisory do gêmeo ANTES do lock da linha (Codex r1 do código, P1-2): o write-back do ATP dispara o trigger
    -- do gêmeo (trg_sales_orders_gemeo_app), que pede este advisory; o importador o pega primeiro e depois atualiza a
    -- MESMA linha. Linha → advisory aqui e advisory → linha lá fechavam um 40P01. Reentrante para o trigger.
    PERFORM pg_advisory_xact_lock(hashtextextended('sales_orders.gemeo:' || v_o.account || ':' || p_erp_id, 0));
    SELECT so.omie_pedido_id, so.updated_at, so.omie_payload, so.omie_response
      INTO v_pid_local, v_versao, v_payload_local, v_resp_local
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
    -- PID já gravado por uma aba legada (recuperação do 'aberta', Codex r1 do código, P1-1): o payload que ELA
    -- enviou é a âncora de cliente da edição — não troca pelo consultado; a origem dele segue a da linha.
    IF v_pid_local IS NOT NULL AND v_payload_local IS NOT NULL THEN
      v_payload := v_payload_local;
      v_resp := COALESCE(p_omie_response, '{}'::jsonb) || jsonb_build_object('payload_origem',
                  CASE WHEN COALESCE(v_resp_local->>'reconciled', '') <> 'true'
                         OR v_resp_local->>'payload_origem' IS NOT DISTINCT FROM 'enviado'
                       THEN 'enviado' ELSE 'consulta' END);
    ELSE
      v_payload := p_omie_payload;
      v_resp := p_omie_response;
    END IF;
    v_wb := public.atp_confirmar_pv(v_o.sales_order_id, v_o.account, p_erp_id, v_numero,
                                    v_payload, v_resp);   -- P0002 se não casar 1 linha
    -- B1B_RECONF (P2-2 da revisão): na reconfirmação (recibo que ficou 'despachada', sem replay) a reserva já está
    -- firmada e não é medida de novo; a pendência registrada na 1ª vez volta do ledger (mesmo pedido, mesmo PID).
    IF COALESCE(jsonb_array_length(CASE WHEN jsonb_typeof(v_wb -> 'sem_cobertura') = 'array'
                                        THEN v_wb -> 'sem_cobertura' END), 0) = 0 THEN
      SELECT d.atp_snapshot -> 'sem_cobertura' INTO v_sem_ledger
        FROM public.atp_decisoes d
       WHERE d.sales_order_id = v_o.sales_order_id
         AND d.atp_snapshot ->> 'omie_pedido_id' = p_erp_id::text
         AND jsonb_typeof(d.atp_snapshot -> 'sem_cobertura') = 'array'
         AND jsonb_array_length(d.atp_snapshot -> 'sem_cobertura') > 0
       ORDER BY d.created_at DESC, d.id DESC
       LIMIT 1;
      IF v_sem_ledger IS NOT NULL THEN
        v_wb := v_wb || jsonb_build_object('sem_cobertura', v_sem_ledger, 'sem_cobertura_do_ledger', true);
      END IF;
    END IF;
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

  -- B5_VALOR_ZERO: total 0 lido do ERP para um recibo com total > 0 é leitura inconclusiva (ausente ≠ zero): nunca vira
  -- divergente terminal nem zera sales_orders.total (antes travava o cupom). O "a orçar" (total_completo false) não
  -- tem total a comparar e segue como era.
  IF v_valor = 0 AND v_o.total_completo AND v_o.total_enviado > 0 THEN
    v_valor := NULL;
    v_zero := true;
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
         prova = p_prova || jsonb_build_object('linhas_erp', COALESCE(v_can_erp, p_linhas_erp), 'desfecho', p_desfecho)
                 || CASE WHEN v_zero THEN jsonb_build_object('valor_zero_descartado', true) ELSE '{}'::jsonb END,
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
  -- B1B_TOTAL (P0-3c): também na 'despachada' (linhas inconclusivas, "a orçar"), porque a identidade do documento já
  -- foi validada acima — mas aí só valor POSITIVO: uma resposta truncada com total 0 não é o total (ausente ≠ zero).
  IF v_valor IS NOT NULL AND v_o.sales_order_id IS NOT NULL
     AND (v_estado IN ('confirmada', 'divergente') OR v_valor > 0) THEN
    UPDATE public.sales_orders SET total = v_valor WHERE id = v_o.sales_order_id AND account = v_o.account;
    GET DIAGNOSTICS v_n = ROW_COUNT;
    IF v_n <> 1 THEN
      RAISE EXCEPTION 'CONFIRMAR_RECIBO_TOTAL: valor observado nao casou 1 linha de sales_orders' USING ERRCODE = 'P0002';
    END IF;
  END IF;

  -- B1C_ENCERRA: o rascunho sai de 'aberto' quando nenhuma conta pretendida pode mais avançar (confirmada,
  -- divergente ou cancelada) — antes a divergente o deixava aberto para sempre (e adotável). Ele não some.
  PERFORM private.recibo_encerrar_rascunho(v_o.rascunho_id);

  RETURN jsonb_build_object('ok', true, 'estado', v_estado, 'erp_id', p_erp_id, 'erp_numero', v_numero,
                            'valor_observado', v_valor, 'total_enviado', v_o.total_enviado,
                            'total_completo', v_o.total_completo, 'ja_resolvida', false, 'write_back', v_wb);
END;
$function$;


-- ═════════════════════════════════════════════════════════════
-- 5. resolver_recibo: EOF logo após erro de transporte não prova ausência (revisão adversarial do B5, P2-a).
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
  v_ras uuid;
  v_canc integer := 0;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN
    RAISE EXCEPTION 'RESOLVER_RECIBO_ACESSO: exclusiva do edge (service_role)' USING ERRCODE = '42501';
  END IF;
  IF p_recibo_id IS NULL OR p_versao IS NULL OR p_despachos IS NULL
     OR p_consulta IS NULL OR p_consulta NOT IN ('ausente_eof', 'inconclusiva', 'nao_consultada') THEN
    RAISE EXCEPTION 'RESOLVER_RECIBO_ARGS: versao, despachos e consulta (ausente_eof|inconclusiva|nao_consultada)'
      USING ERRCODE = '22023';
  END IF;
  -- B1C_RESOLVER: a transição para cancelado_no_erp encerra o rascunho — o advisory do RASCUNHO vem ANTES do lock do
  -- recibo (a ordem do confirmar_recibo e do registrar_cancelamento_observado). rascunho_id é imutável.
  SELECT o.rascunho_id INTO v_ras FROM public.pedido_recibo_conta o WHERE o.id = p_recibo_id;
  IF v_ras IS NOT NULL THEN
    PERFORM pg_advisory_xact_lock(hashtextextended('rascunho:' || v_ras::text, 0));
  END IF;
  SELECT * INTO v_o FROM public.pedido_recibo_conta WHERE id = p_recibo_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'RESOLVER_RECIBO_AUSENTE: %', p_recibo_id USING ERRCODE = 'P0002';
  END IF;
  SELECT count(*) INTO v_n FROM public.pedido_recibo_despacho WHERE recibo_id = p_recibo_id;
  v_r := CASE
    WHEN v_o.estado = 'cancelado_no_erp' THEN 'cancelado_no_erp'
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
    -- B5_EOF_RECENTE: um despacho que caiu por tempo/transporte há pouco pode ter chegado ao Omie, que ainda não o
    -- grava — o EOF de agora não prova ausência. Sem esta janela, a conta sai do pedido (saída do contas_mudaram) e o
    -- PV tardio da chave fica órfão. Mesmo horizonte da leitura em aberto.
    WHEN p_consulta = 'ausente_eof' AND EXISTS (
           SELECT 1 FROM public.pedido_recibo_despacho d
            WHERE d.recibo_id = p_recibo_id AND d.desfecho = 'erro_transporte'
              AND d.concluido_em > clock_timestamp() - interval '10 minutes') THEN 'aguardar_omie'
    WHEN p_consulta <> 'ausente_eof' THEN 'consultar'
    ELSE 'sem_efeito' END;
  -- Cancelamento observado sobre tentativa ainda aberta/despachada (ex.: nova tentativa da chave depois de uma
  -- sem_efeito): vira o terminal agora, sob o mesmo lock.
  IF v_r = 'cancelado_no_erp' AND v_o.estado IN ('aberta', 'despachada') THEN
    v_canc := private.recibo_marcar_cancelado(p_recibo_id, 'resolver_recibo');
    PERFORM private.recibo_encerrar_rascunho(v_o.rascunho_id);
  END IF;
  IF v_r = 'sem_efeito' THEN
    UPDATE public.pedido_recibo_conta
       SET estado = 'sem_efeito', resolvida_por = 'resolver_recibo', versao = versao + 1,
           prova = jsonb_build_object('consulta', p_consulta, 'despachos', v_n)
     WHERE id = p_recibo_id;
  END IF;
  IF v_canc = 1 THEN
    SELECT * INTO v_o FROM public.pedido_recibo_conta WHERE id = p_recibo_id;
    RETURN jsonb_build_object('resultado', v_r, 'estado', v_o.estado, 'versao', v_o.versao, 'despachos', v_n,
                              'erp_id', v_o.erp_id, 'chave_externa', v_o.chave_externa);
  END IF;
  RETURN jsonb_build_object('resultado', v_r, 'estado', CASE WHEN v_r = 'sem_efeito' THEN 'sem_efeito' ELSE v_o.estado END,
                            'versao', v_o.versao + CASE WHEN v_r = 'sem_efeito' THEN 1 ELSE 0 END, 'despachos', v_n,
                            'erp_id', v_o.erp_id, 'chave_externa', v_o.chave_externa);
END;
$function$

;


-- ── Postcondição: as 5 marcas, SECURITY DEFINER com search_path fixo, e o ACL de sempre (anon fechado em todas;
--    authenticated só no preparar/abrir; o guarda e o confirmar_recibo fechados para authenticated).
DO $post$
DECLARE
  v record;
  v_p pg_proc%ROWTYPE;
BEGIN
  FOR v IN SELECT * FROM (VALUES
      ('private.pedido_rascunho_guarda()', 'B5_CONTAS', false),
      ('public.preparar_envio(uuid,text,text[],jsonb,uuid,jsonb)', 'B5_CONTAS', true),
      ('public.abrir_ou_retomar_rascunho(uuid,boolean,uuid,text)', 'B5_LEGADO_ENVIADO', true),
      ('public.confirmar_recibo(uuid,uuid,bigint,text,numeric,jsonb,jsonb,text,jsonb,jsonb)', 'B5_VALOR_ZERO', false),
      ('public.resolver_recibo(uuid,integer,integer,text)', 'B5_EOF_RECENTE', false)
    ) t(f, marca, autenticado)
  LOOP
    SELECT * INTO v_p FROM pg_proc WHERE oid = to_regprocedure(v.f);
    IF NOT FOUND OR position(v.marca in v_p.prosrc) = 0 THEN
      RAISE EXCEPTION 'B5 POS FALHOU MARCA: % sem %', v.f, v.marca;
    END IF;
    IF NOT v_p.prosecdef OR NOT EXISTS (SELECT 1 FROM unnest(v_p.proconfig) c WHERE replace(c, '"', '') = 'search_path=public, pg_temp') THEN
      RAISE EXCEPTION 'B5 POS FALHOU DEFINER: % (secdef %, config %)', v.f, v_p.prosecdef, v_p.proconfig;
    END IF;
    IF has_function_privilege('anon', v_p.oid, 'EXECUTE')
       OR has_function_privilege('authenticated', v_p.oid, 'EXECUTE') IS DISTINCT FROM v.autenticado THEN
      RAISE EXCEPTION 'B5 POS FALHOU ACL: % (anon %, authenticated %)', v.f,
        has_function_privilege('anon', v_p.oid, 'EXECUTE'), has_function_privilege('authenticated', v_p.oid, 'EXECUTE');
    END IF;
  END LOOP;
END
$post$;
