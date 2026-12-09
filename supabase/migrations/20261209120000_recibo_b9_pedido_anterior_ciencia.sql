-- ============================================================
-- Recibo por conta — B9 do 2.2: os 3 achados que a revisão adversarial do B8 deixou abertos (2026-12-09).
-- O recibo está LIGADO em produção e sem uso (db/sensor-recibo-por-conta.sql → SEM_DADO_DE_USO, 0 rascunhos).
--
--   abrir_ou_retomar_rascunho  B9_ANTERIOR (achados 1 e 2; UX do founder em 2026-12-09: "parar 1x" DURÁVEL).
--                    Um envelope NOVO (chave nunca vista) não abre outro pedido calado quando um pedido anterior do mesmo
--                    vendedor+titular já está no Omie e o vendedor ainda não disse que este é OUTRO pedido:
--                    · achado 1: rascunho ABERTO (pedido pela metade) com conta terminal, por exemplo oben `confirmada`
--                      e colacor `aberta` sem despacho. Com o envelope perdido, a chave nova gerava a chave PV_<id> nova e
--                      a oben saía de novo (2º PV);
--                    · achado 2: tentativa que o servidor já devolveu como `pendente_anterior` e que depois se resolveu
--                      no Omie. O "parar 1x" do B8 vivia só na aba: se ela fechava depois do resolver, o clique seguinte
--                      abria o pedido novo sem o aviso.
--                    Devolve indeterminado/anterior_no_omie com o que já está no Omie (conta, PV) e o que ficou faltando.
--                    A ciência fica no servidor (pedido_recibo_ciencia): o aviso grava a chave do envelope que o viu, e a
--                    ciência é EXPLÍCITA (ciente_do_anterior, abaixo), mandada só pelo front novo, no 2º clique da aba
--                    que MOSTROU o aviso. O abrir nunca a infere da repetição da chamada (revisão Fable do B9, P1-a/P2-a):
--                    o bundle antigo mostra um erro genérico e a resposta perdida não mostra nada, e nos dois casos o
--                    2º clique passaria sem o vendedor ter lido qual PV existia. Sem a ciência, o aviso volta sempre
--                    (fail-closed; o bundle antigo para até atualizar).
--   ciente_do_anterior  RPC nova: grava a ciência dos avisos dados a ESTE envelope (vendedor+titular+chave).
--                    P3: o ramo "aberta com despacho" do B8_PENDENTE saiu. Ele era inalcançável: o registrar_despacho
--                    vira `despachada` na mesma transação em que grava o despacho, e a guarda do recibo
--                    (RECIBO_TRANSICAO) não deixa voltar a `aberta`. A prova executa as duas pontas.
--   pedido_recibo_ciencia  tabela nova, com RLS e sem policy: só a função DEFINER escreve. A service_role lê
--                    (sensor); o sandbox_exec* não toca (o default ACL da prod dá ALL a ele em tabela nova).
--   Premissa do gatilho de itens (P3, I7 do B8): nenhum escritor real de sales_orders.items é executável pelo app.
--                    Lido na prod por psql-ro em 2026-12-09 (3 overloads): aplicar_edicao_pedido_omie de 8 args INVOKER
--                    (EXECUTE só do dono), a de 9 args (a da posse) DEFINER com EXECUTE só da service_role, e
--                    reconciliar_pedidos_omie INVOKER com EXECUTE da service_role. A postcondição confere que nenhum
--                    overload é executável por authenticated/anon: se um ganhar EXECUTE do app, o WHEN do gatilho por
--                    current_user (DEFINER = dono, que passa) deixa de proteger o cupom. Ser DEFINER, sozinho, não fura
--                    nada: só a service_role chega lá (revisão Fable final, P1-1: a 1ª versão barrava o DEFINER e abortava
--                    na prod).
--
-- Achado 3 (corrida abrir × registrar_despacho de outra aba): sem mudança de código aqui. O raciocínio está em
-- docs/historico/recibo-por-conta-pr-b9.md: o advisory do vendedor+titular não cobre o despacho, e pegá-lo no despacho
-- só ORDENA as duas transações. Ele não impede que o rascunho novo, criado antes, envie depois.
--
-- Ordem de locks: inalterada (advisory do vendedor+titular no abrir e no ciente_do_anterior; a ciência é escrita sob ele).
-- Pré-voo: md5 do prosrc lido na prod via psql-ro em 2026-12-09 (= o B8 aplicado, recibo #1851). A re-aplicação
-- passa pela marca.
-- ============================================================

-- Trava ANTES de ler (database.md): o ALTER para o MESMO valor pega o lock da linha de pg_proc, e um CREATE concorrente
-- espera esta transação.
ALTER FUNCTION public.abrir_ou_retomar_rascunho(uuid,boolean,uuid,text) SET search_path = public, pg_temp;

DO $pre$
DECLARE
  v_src text;
BEGIN
  SELECT prosrc INTO v_src FROM pg_proc WHERE oid = to_regprocedure('public.abrir_ou_retomar_rascunho(uuid,boolean,uuid,text)');
  IF v_src IS NULL THEN
    RAISE EXCEPTION 'B9 PRE-VOO: public.abrir_ou_retomar_rascunho ausente';
  END IF;
  IF md5(v_src) <> '2bf5f083b617b386fb690ca7f4fe3cb5' AND position('B9_ANTERIOR' in v_src) = 0 THEN
    RAISE EXCEPTION 'B9 PRE-VOO: public.abrir_ou_retomar_rascunho da base diverge do repo (md5 %) — reconcilie antes', md5(v_src);
  END IF;
  IF to_regclass('public.pedido_recibo_conta') IS NULL OR to_regclass('public.pedido_recibo_despacho') IS NULL THEN
    RAISE EXCEPTION 'B9 PRE-VOO: pedido_recibo_conta ou pedido_recibo_despacho ausente';
  END IF;
END
$pre$;


-- ═════════════════════════════════════════════════════════════
-- 1. A ciência do vendedor sobre o pedido anterior que já está no Omie.
-- ═════════════════════════════════════════════════════════════
CREATE TABLE IF NOT EXISTS public.pedido_recibo_ciencia (
  recibo_id        uuid        PRIMARY KEY REFERENCES public.pedido_recibo_conta (id),
  vendedor_id      uuid        NOT NULL,
  titular_user_id  uuid        NOT NULL,
  -- o servidor devolveu esta tentativa como pendente_anterior (B8): o desfecho dela não chegou ao vendedor
  pendente_em      timestamptz,
  -- o servidor mostrou o aviso anterior_no_omie ao envelope com esta chave
  avisado_chave    text        CHECK (avisado_chave IS NULL OR length(avisado_chave) BETWEEN 8 AND 120),
  avisado_em       timestamptz,
  -- o front que mostrou o aviso a este envelope mandou a ciência: o vendedor leu e decidiu que o pedido novo é OUTRO
  ciente_chave     text        CHECK (ciente_chave IS NULL OR length(ciente_chave) BETWEEN 8 AND 120),
  ciente_em        timestamptz,
  criado_em        timestamptz NOT NULL DEFAULT clock_timestamp(),
  CONSTRAINT pedido_recibo_ciencia_aviso_coerente CHECK ((avisado_chave IS NULL) = (avisado_em IS NULL)),
  CONSTRAINT pedido_recibo_ciencia_ciente_coerente CHECK ((ciente_chave IS NULL) = (ciente_em IS NULL)),
  CONSTRAINT pedido_recibo_ciencia_ciente_avisado CHECK (ciente_chave IS NULL OR ciente_chave = avisado_chave)
);
CREATE INDEX IF NOT EXISTS pedido_recibo_ciencia_vendedor_titular_idx
  ON public.pedido_recibo_ciencia (vendedor_id, titular_user_id);
ALTER TABLE public.pedido_recibo_ciencia ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.pedido_recibo_ciencia FROM PUBLIC, anon, authenticated, service_role;
GRANT SELECT ON public.pedido_recibo_ciencia TO service_role;
DO $acl_t$
DECLARE
  g text;
BEGIN
  FOR g IN SELECT rolname FROM pg_roles WHERE rolname LIKE 'sandbox\_exec%' LOOP
    EXECUTE format('REVOKE ALL ON public.pedido_recibo_ciencia FROM %I', g);
  END LOOP;
END
$acl_t$;
COMMENT ON TABLE public.pedido_recibo_ciencia IS
  'B9 do recibo por conta: ciência do vendedor sobre o pedido anterior que já está no Omie (aviso por envelope; a ciência é explícita, por ciente_do_anterior). Só as funções DEFINER escrevem.';


-- ═════════════════════════════════════════════════════════════
-- 2. abrir_ou_retomar_rascunho: o pedido anterior no Omie para uma vez, e a parada sobrevive à aba (achados 1 e 2).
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
  v_ant_ids uuid[];
  v_ant jsonb;
  v_falta jsonb;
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
    -- para ESTE titular tem tentativa `despachada`: ela pode ter chegado ao Omie sem conferência. Era o 2º PV da revisão
    -- integrada (Fable, P1): o vendedor perdia o envelope (outro aparelho, navegador limpo) ou "limpava o cliente", o
    -- rascunho novo ganhava outra chave PV_<id> e o IncluirPedido criava o PV B com o A vivo. A resposta lista os
    -- recibos pendentes: o front os resolve pela edge (resolver_recibo, que nunca envia) e repete. A tentativa `aberta`
    -- nunca foi ao Omie e não prende. "aberta com despacho" não existe (B9, P3): o registrar_despacho vira `despachada`
    -- na mesma transação do despacho, e RECIBO_TRANSICAO não deixa voltar. Só PV (oben/colacor): a edge não resolve a
    -- OS com despacho (omie-sync é outro serviço), e prender por ela deixaria o vendedor sem saída para TODO pedido deste
    -- cliente (revisão adversarial do B8, #3). Sob o advisory do vendedor+titular, como o resto do ramo.
    SELECT jsonb_agg(jsonb_build_object('recibo_id', o.id, 'account', o.account, 'rascunho_id', o.rascunho_id,
                                        'estado', o.estado) ORDER BY o.criado_em, o.id),
           jsonb_agg(DISTINCT o.rascunho_id)
      INTO v_pend, v_cands
      FROM public.pedido_recibo_conta o
      JOIN public.pedido_rascunho r ON r.id = o.rascunho_id
     WHERE r.vendedor_id = v_vend AND r.titular_user_id = p_titular
       AND o.account IN ('oben', 'colacor')
       AND o.estado = 'despachada';
    IF v_pend IS NOT NULL THEN
      -- B9_ANTERIOR (achado 2): o desfecho destas tentativas não chegou ao vendedor. Fica registrado no SERVIDOR; quando
      -- a tentativa se resolver no Omie, o aviso abaixo para o envelope novo, mesmo que a aba tenha fechado.
      INSERT INTO public.pedido_recibo_ciencia (recibo_id, vendedor_id, titular_user_id, pendente_em)
        SELECT (e->>'recibo_id')::uuid, v_vend, p_titular, clock_timestamp() FROM jsonb_array_elements(v_pend) e
      ON CONFLICT (recibo_id) DO UPDATE
        SET pendente_em = COALESCE(public.pedido_recibo_ciencia.pendente_em, EXCLUDED.pendente_em);
      RETURN jsonb_build_object('decisao', 'indeterminado', 'rascunho_id', NULL, 'motivo', 'pendente_anterior',
                                'candidatos', v_cands, 'pendentes', v_pend);
    END IF;
    -- B9_ANTERIOR: o pedido anterior DESTE vendedor para ESTE titular que já está no Omie (confirmada/divergente) para o
    -- envelope novo UMA vez, até o vendedor dizer que este é OUTRO pedido (UX do founder, 2026-12-09: "parar 1x"
    -- durável). Entra a tentativa:
    --   · de um rascunho ainda ABERTO (achado 1, pedido pela metade: a conta que já foi sairia de novo com a chave
    --     PV_<id> nova); ou
    --   · que o servidor já devolveu como pendente_anterior (achado 2: o vendedor nunca viu o desfecho dela).
    -- O pedido anterior completo, cujo sucesso o vendedor viu na tela, não entra: o envelope novo é pedido novo (P7b do
    -- B8). O aviso grava a chave do envelope; a ciência é explícita (ciente_do_anterior) e só tira o que foi avisado
    -- a ESTE envelope; a tentativa que virar terminal depois do aviso para de novo. Só PV, como o B8_PENDENTE.
    SELECT array_agg(o.id ORDER BY o.criado_em, o.id),
           jsonb_agg(jsonb_build_object('recibo_id', o.id, 'account', o.account, 'rascunho_id', o.rascunho_id,
                                        'estado', o.estado, 'erp_numero', o.erp_numero,
                                        'rascunho_aberto', r.estado = 'aberto') ORDER BY o.criado_em, o.id),
           jsonb_agg(DISTINCT o.rascunho_id)
      INTO v_ant_ids, v_ant, v_cands
      FROM public.pedido_recibo_conta o
      JOIN public.pedido_rascunho r ON r.id = o.rascunho_id
      LEFT JOIN public.pedido_recibo_ciencia c ON c.recibo_id = o.id
     WHERE r.vendedor_id = v_vend AND r.titular_user_id = p_titular
       AND o.account IN ('oben', 'colacor')
       AND o.estado IN ('confirmada', 'divergente')
       AND c.ciente_em IS NULL
       AND (r.estado = 'aberto' OR c.pendente_em IS NOT NULL);
    IF v_ant_ids IS NOT NULL THEN
        INSERT INTO public.pedido_recibo_ciencia (recibo_id, vendedor_id, titular_user_id, avisado_chave, avisado_em)
          SELECT a.id, v_vend, p_titular, p_chave_comando, clock_timestamp() FROM unnest(v_ant_ids) AS a(id)
        ON CONFLICT (recibo_id) DO UPDATE SET avisado_chave = EXCLUDED.avisado_chave, avisado_em = EXCLUDED.avisado_em;
        -- O que ficou faltando nos pedidos pela metade: conta pretendida sem tentativa no Omie.
        SELECT jsonb_agg(jsonb_build_object('rascunho_id', r.id, 'account', c.conta) ORDER BY r.criado_em, r.id, c.conta)
          INTO v_falta
          FROM public.pedido_rascunho r
          CROSS JOIN LATERAL unnest(r.contas_pretendidas) AS c(conta)
         WHERE r.id IN (SELECT (e #>> '{}')::uuid FROM jsonb_array_elements(v_cands) e)
           AND r.estado = 'aberto'
           AND NOT EXISTS (SELECT 1 FROM public.pedido_recibo_conta o
                            WHERE o.rascunho_id = r.id AND o.account = c.conta
                              AND o.estado IN ('confirmada', 'divergente'));
        RETURN jsonb_build_object('decisao', 'indeterminado', 'rascunho_id', NULL, 'motivo', 'anterior_no_omie',
                                  'candidatos', v_cands, 'anteriores', v_ant,
                                  'faltando', COALESCE(v_falta, '[]'::jsonb));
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
REVOKE ALL ON FUNCTION public.abrir_ou_retomar_rascunho(uuid,boolean,uuid,text) FROM PUBLIC, anon;


-- ═════════════════════════════════════════════════════════════
-- 3. ciente_do_anterior: a ciência explícita do aviso dado a ESTE envelope.
-- ═════════════════════════════════════════════════════════════
CREATE OR REPLACE FUNCTION public.ciente_do_anterior(p_titular uuid, p_chave_comando text)
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_vend uuid := auth.uid();
  v_n integer;
BEGIN
  IF NOT private.cap_pedido_escrever(v_vend) THEN
    RAISE EXCEPTION 'CIENCIA_ACESSO: requer quem escreve pedido' USING ERRCODE = '42501';
  END IF;
  IF p_titular IS NULL OR p_chave_comando IS NULL OR length(p_chave_comando) NOT BETWEEN 8 AND 120 THEN
    RAISE EXCEPTION 'CIENCIA_ARGS: titular e chave do comando (8..120) obrigatorios' USING ERRCODE = '22023';
  END IF;
  -- B9_CIENCIA: o mesmo advisory do abrir (o aviso e a ciência do vendedor+titular são serializados). Só o que foi
  -- avisado a ESTE envelope deste vendedor; a tentativa avisada a outro envelope, ou nunca avisada, continua parando.
  PERFORM pg_advisory_xact_lock(hashtextextended('rascunho:' || v_vend::text || ':' || p_titular::text, 0));
  UPDATE public.pedido_recibo_ciencia
     SET ciente_chave = p_chave_comando, ciente_em = clock_timestamp()
   WHERE vendedor_id = v_vend AND titular_user_id = p_titular
     AND avisado_chave = p_chave_comando AND ciente_em IS NULL;
  GET DIAGNOSTICS v_n = ROW_COUNT;
  RETURN v_n;
END;
$$;
REVOKE ALL ON FUNCTION public.ciente_do_anterior(uuid,text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.ciente_do_anterior(uuid,text) TO authenticated, service_role;
DO $acl_f$
DECLARE
  g text;
BEGIN
  FOR g IN SELECT rolname FROM pg_roles WHERE rolname LIKE 'sandbox\_exec%' LOOP
    EXECUTE format('REVOKE ALL ON FUNCTION public.ciente_do_anterior(uuid,text) FROM %I', g);
  END LOOP;
END
$acl_f$;


-- ═════════════════════════════════════════════════════════════
-- 4. Postcondição.
-- ═════════════════════════════════════════════════════════════
DO $post$
DECLARE
  v_p record;
BEGIN
  SELECT p.* INTO v_p FROM pg_proc p WHERE p.oid = to_regprocedure('public.abrir_ou_retomar_rascunho(uuid,boolean,uuid,text)');
  IF NOT FOUND OR position('B9_ANTERIOR' in v_p.prosrc) = 0 OR position('B8_PENDENTE' in v_p.prosrc) = 0
     OR position('B5_LEGADO_ENVIADO' in v_p.prosrc) = 0 THEN
    RAISE EXCEPTION 'B9 POS FALHOU MARCA: abrir_ou_retomar_rascunho sem B9_ANTERIOR/B8_PENDENTE/B5_LEGADO_ENVIADO';
  END IF;
  IF NOT v_p.prosecdef OR NOT ('search_path=public, pg_temp' = ANY (v_p.proconfig)) THEN
    RAISE EXCEPTION 'B9 POS FALHOU DEFINER: abrir_ou_retomar_rascunho (secdef %, config %)', v_p.prosecdef, v_p.proconfig;
  END IF;
  IF has_function_privilege('anon', v_p.oid, 'EXECUTE') OR NOT has_function_privilege('authenticated', v_p.oid, 'EXECUTE')
     OR NOT has_function_privilege('service_role', v_p.oid, 'EXECUTE') THEN
    RAISE EXCEPTION 'B9 POS FALHOU ACL: abrir_ou_retomar_rascunho';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_proc p WHERE p.oid = to_regprocedure('public.ciente_do_anterior(uuid,text)')
                    AND p.prosecdef AND 'search_path=public, pg_temp' = ANY (p.proconfig)
                    AND position('B9_CIENCIA' in p.prosrc) > 0
                    AND has_function_privilege('authenticated', p.oid, 'EXECUTE')
                    AND NOT has_function_privilege('anon', p.oid, 'EXECUTE')
                    AND NOT EXISTS (SELECT 1 FROM pg_roles r WHERE r.rolname LIKE 'sandbox\_exec%'
                                       AND has_function_privilege(r.oid, p.oid, 'EXECUTE'))) THEN
    RAISE EXCEPTION 'B9 POS FALHOU CIENTE: ciente_do_anterior ausente, sem DEFINER/marca ou com ACL errada';
  END IF;
  -- RLS ligada e sem policy: quem escreve é a função DEFINER, e só escreve se o dono dela for o dono da tabela ou
  -- tiver BYPASSRLS (CREATE OR REPLACE preserva o dono antigo; a tabela nasce com o de quem aplica).
  IF NOT EXISTS (SELECT 1 FROM pg_proc p JOIN pg_roles r ON r.oid = p.proowner, pg_class c
                  WHERE c.oid = 'public.pedido_recibo_ciencia'::regclass
                    AND p.oid IN (to_regprocedure('public.abrir_ou_retomar_rascunho(uuid,boolean,uuid,text)'),
                                  to_regprocedure('public.ciente_do_anterior(uuid,text)'))
                  GROUP BY c.oid
                 HAVING bool_and(p.proowner = c.relowner OR r.rolbypassrls) AND count(*) = 2) THEN
    RAISE EXCEPTION 'B9 POS FALHOU DONO: dono das funções sem passagem pela RLS de pedido_recibo_ciencia';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_class WHERE oid = 'public.pedido_recibo_ciencia'::regclass AND relrowsecurity)
     OR EXISTS (SELECT 1 FROM pg_policy WHERE polrelid = 'public.pedido_recibo_ciencia'::regclass)
     OR has_table_privilege('authenticated', 'public.pedido_recibo_ciencia', 'SELECT,INSERT,UPDATE,DELETE')
     OR has_table_privilege('anon', 'public.pedido_recibo_ciencia', 'SELECT,INSERT,UPDATE,DELETE')
     OR has_table_privilege('service_role', 'public.pedido_recibo_ciencia', 'INSERT,UPDATE,DELETE,TRUNCATE')
     OR EXISTS (SELECT 1 FROM pg_roles r WHERE r.rolname LIKE 'sandbox\_exec%'
                   AND has_table_privilege(r.oid, 'public.pedido_recibo_ciencia', 'SELECT,INSERT,UPDATE,DELETE,TRUNCATE')) THEN
    RAISE EXCEPTION 'B9 POS FALHOU CIENCIA: pedido_recibo_ciencia sem RLS, com policy ou com acesso fora da função DEFINER';
  END IF;
  -- Premissa do gatilho de itens do B8 (WHEN current_user IN authenticated/anon): nenhum overload dos escritores reais
  -- de items é executável pelo app (o DEFINER de 9 args da posse existe na prod e é só da service_role). Os dois nomes
  -- têm de existir: sumir um deles é deriva, não liberação.
  IF (SELECT count(DISTINCT p.proname) FROM pg_proc p
       WHERE p.pronamespace = 'public'::regnamespace
         AND p.proname IN ('aplicar_edicao_pedido_omie', 'reconciliar_pedidos_omie')) <> 2
     OR EXISTS (SELECT 1 FROM pg_proc p
                 WHERE p.pronamespace = 'public'::regnamespace
                   AND p.proname IN ('aplicar_edicao_pedido_omie', 'reconciliar_pedidos_omie')
                   AND (has_function_privilege('authenticated', p.oid, 'EXECUTE')
                        OR has_function_privilege('anon', p.oid, 'EXECUTE'))) THEN
    RAISE EXCEPTION 'B9 POS FALHOU ESCRITOR: aplicar_edicao_pedido_omie/reconciliar_pedidos_omie ausente ou executavel pelo app';
  END IF;
END
$post$;
