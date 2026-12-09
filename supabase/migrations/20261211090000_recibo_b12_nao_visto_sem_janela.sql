-- ============================================================
-- Recibo por conta — B12 do 2.2: a conta confirmada no Omie e não vista para o pedido seguinte SEM prazo
-- (2026-12-11). O recibo está LIGADO em produção e sem uso (0 linhas em pedido_rascunho/pedido_recibo_conta/
-- pedido_recibo_ciencia, lidas por psql-ro em 2026-12-09).
--
--   Achado (P2 residual da revisão do B11): um 2º PV sem aviso ainda é possível quando três coisas acontecem juntas.
--   (1) a conta se confirma no Omie sem a tela gravar nem o "pendente" (recibo_pendente_mostrado) nem o "visto"
--       (recibo_visto): rede caindo duas vezes, aba fechada no meio do envio, erro inesperado ou app antigo;
--   (2) o vendedor refaz o pedido ao mesmo cliente mais de 7 dias depois (o B11_JANELA);
--   (3) o sistema não reconhece o pedido anterior (envelope novo, chave nova).
--   A janela existia para não prender o app antigo para sempre, mas perdeu a razão desde o B9: a confirmação explícita
--   (ciente_do_anterior, o 2º clique no Enviar) libera o pedido com um clique, e só para o envelope avisado.
--
--   abrir_ou_retomar_rascunho
--                    B12_SEM_JANELA: o ramo do não visto (B10_NAO_VISTO) perde o prazo. Toda tentativa PV no Omie
--                    (confirmada/divergente) sem visto e sem ciência para o envelope novo deste vendedor+titular até a
--                    ciência explícita. Nada mais muda: o rascunho aberto (B9 achado 1), a marca pendente_em (B9 achado
--                    2 / B11) e o B8_PENDENTE seguem como estão; a ciência continua tirando só o que foi avisado ao
--                    envelope; o pedido cujo sucesso a tela mostrou (visto gravado) não para.
--
-- Por bundle (sem uso real hoje, o custo é zero):
--   · B10/B11 (gravam o visto): o pedido seguinte ao mesmo cliente só para quando o visto falhou — 1 clique.
--   · B9 (não grava visto, entende anterior_no_omie): para 1x por pedido seguinte ao mesmo cliente, sem prazo, e segue
--     pela ciência (o 2º clique) — não fica preso.
--   · anterior ao B9 (não entende anterior_no_omie): erro genérico fail-closed para esse cliente até o SW trocar de
--     build; nunca 2º PV. Registrado no diário (fora do escopo).
-- Ordem de locks: o advisory do vendedor+titular, inalterada.
-- Pré-voo: md5 do prosrc do abrir lido na prod via psql-ro em 2026-12-09 (= B11, recibo #1857). A re-aplicação passa
-- pela marca.
-- ============================================================

-- Trava ANTES de ler (database.md): o ALTER para o MESMO valor pega o lock da linha de pg_proc.
ALTER FUNCTION public.abrir_ou_retomar_rascunho(uuid,boolean,uuid,text) SET search_path = public, pg_temp;

DO $pre$
DECLARE
  v_src text;
BEGIN
  SELECT prosrc INTO v_src FROM pg_proc WHERE oid = to_regprocedure('public.abrir_ou_retomar_rascunho(uuid,boolean,uuid,text)');
  IF v_src IS NULL OR (md5(v_src) <> '7ecae3ff29007ee4a8d05347e01b2d87' AND position('B12_SEM_JANELA' in v_src) = 0) THEN
    RAISE EXCEPTION 'B12 PRE-VOO: public.abrir_ou_retomar_rascunho ausente ou diverge do repo (md5 %) — reconcilie antes', md5(v_src);
  END IF;
  IF to_regprocedure('public.ciente_do_anterior(uuid,text)') IS NULL
     OR to_regprocedure('public.recibo_visto(uuid)') IS NULL
     OR to_regprocedure('public.recibo_pendente_mostrado(uuid)') IS NULL THEN
    RAISE EXCEPTION 'B12 PRE-VOO: a saída do B9 (ciente_do_anterior), o visto do B10 ou a marca do B11 não está aplicada';
  END IF;
END
$pre$;


-- ═════════════════════════════════════════════════════════════
-- 1. abrir_ou_retomar_rascunho: o não visto para sem prazo (B12_SEM_JANELA).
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
  v_todos uuid[];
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
    --   · B10_NAO_VISTO: do pedido anterior COMPLETO cujo desfecho o vendedor NÃO viu na tela (o front grava o visto por
    --     recibo_visto ao mostrar a conta no Omie). Era o residual do B9 (A9): a tela mostrou "pendente ERP", a edge
    --     confirmou segundos depois, o vendedor limpou/trocou/descartou o envelope e o pedido novo saía como 2º PV.
    --     B12_SEM_JANELA: SEM prazo (era 7 dias no B11, 24h no B10). A conta que se confirmou no Omie sem a tela gravar
    --     nem a marca nem o visto (rede caindo duas vezes, aba fechada no meio do envio, erro inesperado, app antigo)
    --     escapava depois do prazo como 2º PV calado. Agora para o envelope novo até o vendedor dizer que é OUTRO pedido
    --     (ciente_do_anterior, o 2º clique do B9): é essa ciência, e não um prazo, a saída do bundle que não grava o
    --     visto (B9). O custo é 1 clique a mais no pedido seguinte ao mesmo cliente, nunca um PV.
    --   · B11_PENDENTE_MOSTRADO: a tentativa que a tela MOSTROU sem desfecho final ("pendente ERP", "conferir no
    --     Omie", a recusa com a tentativa anterior no Omie) — o front grava recibo_pendente_mostrado, que reusa o
    --     pendente_em do B9 (achado 2): para SEM janela até a ciência explícita, em qualquer envelope.
    -- O pedido anterior completo, cujo sucesso o vendedor VIU na tela, não entra: o envelope novo é pedido novo (P7b do
    -- B8). O aviso grava a chave do envelope; a ciência é explícita (ciente_do_anterior) e só tira o que foi avisado
    -- a ESTE envelope; a tentativa que virar terminal depois do aviso para de novo. Só PV, como o B8_PENDENTE.
    SELECT array_agg(o.id ORDER BY o.criado_em, o.id),
           jsonb_agg(DISTINCT o.rascunho_id)
      INTO v_ant_ids, v_cands
      FROM public.pedido_recibo_conta o
      JOIN public.pedido_rascunho r ON r.id = o.rascunho_id
      LEFT JOIN public.pedido_recibo_ciencia c ON c.recibo_id = o.id
     WHERE r.vendedor_id = v_vend AND r.titular_user_id = p_titular
       AND o.account IN ('oben', 'colacor')
       AND o.estado IN ('confirmada', 'divergente')
       AND c.ciente_em IS NULL
       AND (r.estado = 'aberto' OR c.pendente_em IS NOT NULL
            OR c.visto_em IS NULL);
    IF v_ant_ids IS NOT NULL THEN
        -- B10_AVISO_COMPLETO: o aviso cita TODA tentativa PV no Omie dos pedidos candidatos, e não só as que casaram o
        -- filtro acima (oben confirmada e vista + colacor que foi pendente: antes só a colacor aparecia). A ciência
        -- vale para todas as citadas; a que já tem ciência de outro envelope fica como está (ciente_chave = avisado_chave).
        SELECT array_agg(o.id ORDER BY o.criado_em, o.id),
               jsonb_agg(jsonb_build_object('recibo_id', o.id, 'account', o.account, 'rascunho_id', o.rascunho_id,
                                            'estado', o.estado, 'erp_numero', o.erp_numero,
                                            'rascunho_aberto', r.estado = 'aberto') ORDER BY o.criado_em, o.id)
          INTO v_todos, v_ant
          FROM public.pedido_recibo_conta o
          JOIN public.pedido_rascunho r ON r.id = o.rascunho_id
         WHERE r.id IN (SELECT (e #>> '{}')::uuid FROM jsonb_array_elements(v_cands) e)
           AND o.account IN ('oben', 'colacor')
           AND o.estado IN ('confirmada', 'divergente');
        INSERT INTO public.pedido_recibo_ciencia (recibo_id, vendedor_id, titular_user_id, avisado_chave, avisado_em)
          SELECT a.id, v_vend, p_titular, p_chave_comando, clock_timestamp() FROM unnest(v_todos) AS a(id)
        ON CONFLICT (recibo_id) DO UPDATE SET avisado_chave = EXCLUDED.avisado_chave, avisado_em = EXCLUDED.avisado_em
         WHERE public.pedido_recibo_ciencia.ciente_em IS NULL;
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
-- 2. Postcondição.
-- ═════════════════════════════════════════════════════════════
DO $post$
DECLARE
  v_p record;
BEGIN
  SELECT p.* INTO v_p FROM pg_proc p WHERE p.oid = to_regprocedure('public.abrir_ou_retomar_rascunho(uuid,boolean,uuid,text)');
  IF NOT FOUND OR position('B12_SEM_JANELA' in v_p.prosrc) = 0
     OR position('OR c.visto_em IS NULL);' in v_p.prosrc) = 0
     OR position('encerrado_em >= clock_timestamp()' in v_p.prosrc) > 0
     OR position('B11_PENDENTE_MOSTRADO' in v_p.prosrc) = 0
     OR position('B10_NAO_VISTO' in v_p.prosrc) = 0 OR position('B10_AVISO_COMPLETO' in v_p.prosrc) = 0
     OR position('B9_ANTERIOR' in v_p.prosrc) = 0 OR position('B8_PENDENTE' in v_p.prosrc) = 0
     OR position('B5_LEGADO_ENVIADO' in v_p.prosrc) = 0 THEN
    RAISE EXCEPTION 'B12 POS FALHOU MARCA: abrir_ou_retomar_rascunho sem B12_SEM_JANELA, com prazo no não visto ou sem B11/B10/B9/B8/B5';
  END IF;
  IF NOT v_p.prosecdef OR NOT ('search_path=public, pg_temp' = ANY (v_p.proconfig))
     OR has_function_privilege('anon', v_p.oid, 'EXECUTE') OR NOT has_function_privilege('authenticated', v_p.oid, 'EXECUTE')
     OR EXISTS (SELECT 1 FROM aclexplode(v_p.proacl) a WHERE a.grantee = 0) THEN
    RAISE EXCEPTION 'B12 POS FALHOU ABRIR: abrir_ou_retomar_rascunho sem DEFINER/search_path ou com ACL errada';
  END IF;
  -- A saída do bundle sem visto é a ciência: ela tem de existir, ser executável pelo app e fechada ao anon.
  IF NOT EXISTS (SELECT 1 FROM pg_proc p WHERE p.oid = to_regprocedure('public.ciente_do_anterior(uuid,text)')
                    AND p.prosecdef
                    AND has_function_privilege('authenticated', p.oid, 'EXECUTE')
                    AND NOT has_function_privilege('anon', p.oid, 'EXECUTE')) THEN
    RAISE EXCEPTION 'B12 POS FALHOU CIENCIA: ciente_do_anterior ausente, sem DEFINER ou com ACL errada — sem ela o pedido seguinte fica preso';
  END IF;
  -- O abrir escreve em pedido_recibo_ciencia (RLS ligada, sem policy): o dono tem de passar pela RLS.
  IF NOT EXISTS (SELECT 1 FROM pg_proc p JOIN pg_roles r ON r.oid = p.proowner, pg_class c
                  WHERE c.oid = 'public.pedido_recibo_ciencia'::regclass
                    AND p.oid = to_regprocedure('public.abrir_ou_retomar_rascunho(uuid,boolean,uuid,text)')
                    AND (p.proowner = c.relowner OR r.rolbypassrls)) THEN
    RAISE EXCEPTION 'B12 POS FALHOU DONO: dono do abrir sem passagem pela RLS de pedido_recibo_ciencia';
  END IF;
END
$post$;
