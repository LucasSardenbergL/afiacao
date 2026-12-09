-- ============================================================
-- Recibo por conta — B10 do 2.2: o pedido confirmado e NÃO visto não duplica o PV (+ os P3 da revisão do B8/B9)
-- (2026-12-09). O recibo está LIGADO em produção e sem uso (db/sensor-recibo-por-conta.sql → SEM_DADO_DE_USO).
--
--   Achado (classe P1, residual do B9, A9 de db/test-recibo-b9.sh): a resposta da edge se perde, a releitura ainda vê
--   `despachada` e a tela mostra "pendente ERP". Segundos depois a edge confirma (recibo `confirmada`, rascunho
--   `encerrado`). O vendedor limpa/troca/descarta o envelope e refaz o pedido: com a chave nova o B8_PENDENTE não vê
--   nada (não há despachada) e o B9_ANTERIOR não casa (rascunho encerrado, nunca foi pendente_anterior) → 2º PV calado.
--   Decisão do founder (2026-12-09): fechar com um "visto" gravado pela tela, aceitando 1 clique a mais em pedidos
--   seguidos ao mesmo cliente quando o visto não existe.
--
--   pedido_recibo_ciencia  + visto_em/visto_por: o front gravou que MOSTROU a conta no Omie (auditável: quem e quando).
--   recibo_visto     RPC nova (authenticated, só o vendedor dono, idempotente): grava o visto da tentativa terminal.
--   abrir_ou_retomar_rascunho
--                    B10_NAO_VISTO: o B9_ANTERIOR passa a incluir a tentativa PV terminal (confirmada/divergente) SEM
--                    visto e sem ciência de pedido encerrado há menos de 24h. Mesmo aviso e mesma ciência do B9.
--                    B10_AVISO_COMPLETO (P3): o aviso cita todas as tentativas PV no Omie dos pedidos candidatos.
--   concluir_despacho
--                    B10_TTL_RECUSADO (P3): a recusa definitiva do Omie devolve a reserva estendida (240 min pelo
--                    registrar_despacho) à janela comum de 30 min do reservar_estoque, se nenhum despacho do pedido segue
--                    em voo. Locks na ordem global (atp:checkout → SKUs → recibo), como o registrar_despacho.
--   private.sales_orders_itens_respeitam_recibo
--                    B10_CLAIM (P3, corrida PLAUSÍVEL): entre o claim da edge (sales_order_reivindicar_envio_conferido)
--                    e o registrar_despacho, a tentativa é `aberta` sem despacho e o gatilho do B8 a deixava passar. O
--                    CONFIRMAR_RECIBO_PEDIDO_ALTERADO NÃO cobre essa janela: ele compara com a versão lida no
--                    iniciar_leitura, que é DEPOIS do IncluirPedido. Agora o claim recente (10 min) sobre tentativa
--                    `aberta` nascida antes dele também barra.
--
-- Janela de 24h (B10_NAO_VISTO), por quê: o residual é o vendedor refazendo o pedido na mesma jornada, minutos depois
-- do "pendente". Sem janela, todo pedido seguinte ao mesmo cliente pararia uma vez para sempre com o bundle que não
-- grava o visto. Âncora = pedido_rascunho.encerrado_em: o recibo_encerrar_rascunho o grava no instante em que a ÚLTIMA
-- conta virou terminal (o rascunho aberto já é o achado 1 do B9, sem janela). Comportamento por bundle:
--   · bundle B10: grava o visto ao mostrar a conta → pedido seguinte ao mesmo cliente não para;
--   · bundle B9 (no ar): não grava o visto → o pedido seguinte ao mesmo cliente nas 24h para 1x com o PV, e o 2º
--     clique manda a ciência e segue (1 clique a mais, o custo aceito pelo founder);
--   · bundle B8 ou anterior: não entende `anterior_no_omie` → erro genérico fail-closed até o SW trocar (≤ 24h por
--     cliente). Nunca 2º PV.
--
-- B5_VALOR_ZERO na OS (P3): decidido NÃO mudar o confirmar_recibo. Um 0 lido do ERP para recibo > 0 é indistinguível de
-- leitura quebrada (ausente ≠ zero); virar divergente/confirmada nesse caso fabricaria veredito. A OS fica `despachada`
-- com o erp_id (fail-closed: o cupom não sai, nunca confirma em falso) e NÃO prende pedido novo (B8/B9/B10 são só PV).
-- Uma leitura posterior com o valor real confirma. A prova executa os três (db/test-recibo-b10.sh, zona Z).
--
-- Ordem de locks: inalterada no abrir/ciência/visto (advisory do vendedor+titular). concluir_despacho: atp:checkout →
-- SKUs → recibo, a mesma do registrar_despacho e do confirmar_recibo.
-- Pré-voo: md5 do prosrc lido na prod via psql-ro em 2026-12-09 (abrir = B9 aplicado, recibo #1853; concluir_despacho
-- = PR-A; gatilho = B8, recibo #1851). A re-aplicação passa pela marca.
-- ============================================================

-- Trava ANTES de ler (database.md): o ALTER para o MESMO valor pega o lock da linha de pg_proc, e um CREATE concorrente
-- espera esta transação.
ALTER FUNCTION public.abrir_ou_retomar_rascunho(uuid,boolean,uuid,text) SET search_path = public, pg_temp;
ALTER FUNCTION public.concluir_despacho(uuid,text) SET search_path = public, pg_temp;
ALTER FUNCTION private.sales_orders_itens_respeitam_recibo() SET search_path = public, pg_temp;

DO $pre$
DECLARE
  v_src text;
BEGIN
  SELECT prosrc INTO v_src FROM pg_proc WHERE oid = to_regprocedure('public.abrir_ou_retomar_rascunho(uuid,boolean,uuid,text)');
  IF v_src IS NULL OR (md5(v_src) <> '730977ab3002e11c5a2f7713306042a8' AND position('B10_NAO_VISTO' in v_src) = 0) THEN
    RAISE EXCEPTION 'B10 PRE-VOO: public.abrir_ou_retomar_rascunho ausente ou diverge do repo (md5 %) — reconcilie antes', md5(v_src);
  END IF;
  SELECT prosrc INTO v_src FROM pg_proc WHERE oid = to_regprocedure('public.concluir_despacho(uuid,text)');
  IF v_src IS NULL OR (md5(v_src) <> '4fcd6f42f6b7454e66f96b4c15b7381c' AND position('B10_TTL_RECUSADO' in v_src) = 0) THEN
    RAISE EXCEPTION 'B10 PRE-VOO: public.concluir_despacho ausente ou diverge do repo (md5 %) — reconcilie antes', md5(v_src);
  END IF;
  SELECT prosrc INTO v_src FROM pg_proc WHERE oid = to_regprocedure('private.sales_orders_itens_respeitam_recibo()');
  IF v_src IS NULL OR (md5(v_src) <> 'fe402c07e3f24dcebad7e53466104272' AND position('B10_CLAIM' in v_src) = 0) THEN
    RAISE EXCEPTION 'B10 PRE-VOO: private.sales_orders_itens_respeitam_recibo ausente ou diverge do repo (md5 %) — reconcilie antes', md5(v_src);
  END IF;
  IF to_regclass('public.pedido_recibo_ciencia') IS NULL THEN
    RAISE EXCEPTION 'B10 PRE-VOO: pedido_recibo_ciencia ausente (o B9 não está aplicado)';
  END IF;
END
$pre$;


-- ═════════════════════════════════════════════════════════════
-- 1. O visto: o front mostrou ao vendedor a conta que está no Omie.
-- ═════════════════════════════════════════════════════════════
ALTER TABLE public.pedido_recibo_ciencia
  ADD COLUMN IF NOT EXISTS visto_em  timestamptz,
  ADD COLUMN IF NOT EXISTS visto_por uuid;
ALTER TABLE public.pedido_recibo_ciencia DROP CONSTRAINT IF EXISTS pedido_recibo_ciencia_visto_coerente;
ALTER TABLE public.pedido_recibo_ciencia
  ADD CONSTRAINT pedido_recibo_ciencia_visto_coerente CHECK ((visto_em IS NULL) = (visto_por IS NULL));
COMMENT ON COLUMN public.pedido_recibo_ciencia.visto_em IS
  'B10: quando o front mostrou ao vendedor esta tentativa no Omie (recibo_visto). Sem visto, o pedido encerrado há < 24h para o envelope novo uma vez.';


-- ═════════════════════════════════════════════════════════════
-- 2. abrir_ou_retomar_rascunho: o pedido anterior no Omie que o vendedor não viu para uma vez (B10_NAO_VISTO).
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
    --     Só por 24h depois que o rascunho encerrou: o bundle antigo nunca grava o visto, e sem janela ele pararia em
    --     todo pedido seguinte deste cliente (o bundle B9 para 1x e segue pela ciência; o B8 para até atualizar).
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
            OR (c.visto_em IS NULL AND r.encerrado_em >= clock_timestamp() - interval '24 hours'));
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
-- 3. recibo_visto: o front grava que mostrou a conta no Omie.
-- ═════════════════════════════════════════════════════════════
CREATE OR REPLACE FUNCTION public.recibo_visto(p_recibo_id uuid)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_vend uuid := auth.uid();
  v_dono uuid;
  v_tit uuid;
BEGIN
  IF NOT private.cap_pedido_escrever(v_vend) THEN
    RAISE EXCEPTION 'VISTO_ACESSO: requer quem escreve pedido' USING ERRCODE = '42501';
  END IF;
  IF p_recibo_id IS NULL THEN
    RAISE EXCEPTION 'VISTO_ARGS: recibo obrigatorio' USING ERRCODE = '22023';
  END IF;
  SELECT r.vendedor_id, r.titular_user_id INTO v_dono, v_tit
    FROM public.pedido_recibo_conta o JOIN public.pedido_rascunho r ON r.id = o.rascunho_id
   WHERE o.id = p_recibo_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'VISTO_AUSENTE: %', p_recibo_id USING ERRCODE = 'P0002';
  END IF;
  -- B10_VISTO: só o vendedor dono do pedido. O visto de outro (gestor, outra conta) não diz que ESTE vendedor viu.
  IF v_dono IS DISTINCT FROM v_vend THEN
    RAISE EXCEPTION 'VISTO_ACESSO: o recibo e de outro vendedor' USING ERRCODE = '42501';
  END IF;
  -- O mesmo advisory do abrir e da ciência: visto, aviso e ciência do vendedor+titular são serializados.
  PERFORM pg_advisory_xact_lock(hashtextextended('rascunho:' || v_vend::text || ':' || v_tit::text, 0));
  -- Só a tentativa terminal no Omie: o visto de uma `despachada` diria "viu" de um desfecho que ainda não existia.
  IF NOT EXISTS (SELECT 1 FROM public.pedido_recibo_conta o
                  WHERE o.id = p_recibo_id AND o.estado IN ('confirmada', 'divergente')) THEN
    RETURN false;
  END IF;
  INSERT INTO public.pedido_recibo_ciencia (recibo_id, vendedor_id, titular_user_id, visto_em, visto_por)
    VALUES (p_recibo_id, v_vend, v_tit, clock_timestamp(), v_vend)
  ON CONFLICT (recibo_id) DO UPDATE
    SET visto_em = COALESCE(public.pedido_recibo_ciencia.visto_em, EXCLUDED.visto_em),
        visto_por = COALESCE(public.pedido_recibo_ciencia.visto_por, EXCLUDED.visto_por);
  RETURN true;
END;
$$;
REVOKE ALL ON FUNCTION public.recibo_visto(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.recibo_visto(uuid) TO authenticated, service_role;
DO $acl_v$
DECLARE
  g text;
BEGIN
  FOR g IN SELECT rolname FROM pg_roles WHERE rolname LIKE 'sandbox\_exec%' LOOP
    EXECUTE format('REVOKE ALL ON FUNCTION public.recibo_visto(uuid) FROM %I', g);
  END LOOP;
END
$acl_v$;


-- ═════════════════════════════════════════════════════════════
-- 4. concluir_despacho: a recusa definitiva devolve a reserva à janela comum (P3).
-- ═════════════════════════════════════════════════════════════
CREATE OR REPLACE FUNCTION public.concluir_despacho(p_despacho_id uuid, p_desfecho text)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_n integer;
  v_rec uuid;
  v_estado text;
  v_so uuid;
  v_acc text;
  v_so_pre uuid;
  v_lock record;
  v_cks uuid[];
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN
    RAISE EXCEPTION 'CONCLUIR_DESPACHO_ACESSO: exclusiva do edge (service_role)' USING ERRCODE = '42501';
  END IF;
  IF p_despacho_id IS NULL OR p_desfecho IS NULL OR p_desfecho NOT IN ('erro_transporte', 'recusado', 'duplicidade') THEN
    RAISE EXCEPTION 'CONCLUIR_DESPACHO_ARGS: desfecho erro_transporte|recusado|duplicidade' USING ERRCODE = '22023';
  END IF;
  SELECT d.recibo_id INTO v_rec FROM public.pedido_recibo_despacho d WHERE d.id = p_despacho_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'CONCLUIR_DESPACHO_AUSENTE: %', p_despacho_id USING ERRCODE = 'P0002';
  END IF;
  -- B10_TTL_RECUSADO: só a recusa de PV oben com reserva mexe no ATP. Os locks do ATP vêm ANTES do recibo, na ordem
  -- global (checkout → SKUs → recibo), lidos sem lock de linha, como no registrar_despacho; a decisão revalida sob ele.
  IF p_desfecho = 'recusado' THEN
    SELECT o.account, o.sales_order_id INTO v_acc, v_so_pre FROM public.pedido_recibo_conta o WHERE o.id = v_rec;
    IF v_acc = 'oben' AND v_so_pre IS NOT NULL THEN
      SELECT array_agg(DISTINCT r.checkout_id ORDER BY r.checkout_id) INTO v_cks
        FROM public.estoque_reservas r WHERE r.sales_order_id = v_so_pre AND r.status = 'ativa';
      FOR v_lock IN SELECT unnest(COALESCE(v_cks, '{}'::uuid[])) AS ck ORDER BY 1 LOOP
        PERFORM pg_advisory_xact_lock(hashtextextended('atp:checkout:' || v_lock.ck::text, 0));
      END LOOP;
      FOR v_lock IN
        SELECT DISTINCT r.pool, r.omie_codigo_produto AS sku FROM public.estoque_reservas r
         WHERE r.sales_order_id = v_so_pre AND r.status = 'ativa' AND r.checkout_id = ANY (COALESCE(v_cks, '{}'::uuid[]))
         ORDER BY 2, 1
      LOOP
        PERFORM pg_advisory_xact_lock(hashtextextended('atp:sku:' || v_lock.pool || ':' || v_lock.sku::text, 0));
      END LOOP;
    END IF;
  END IF;
  SELECT o.estado, o.sales_order_id INTO v_estado, v_so FROM public.pedido_recibo_conta o WHERE o.id = v_rec FOR UPDATE;
  UPDATE public.pedido_recibo_despacho
     SET concluido_em = clock_timestamp(), desfecho = p_desfecho
   WHERE id = p_despacho_id AND concluido_em IS NULL;
  GET DIAGNOSTICS v_n = ROW_COUNT;
  IF v_n = 1 AND v_estado IN ('aberta', 'despachada') THEN
    UPDATE public.pedido_recibo_conta SET versao = versao + 1 WHERE id = v_rec;
  END IF;
  -- A reserva estendida para o IncluirPedido em voo volta à janela comum (30 min, o default do reservar_estoque) quando
  -- o Omie recusou e NENHUM despacho deste pedido (desta ou de outra tentativa) segue em voo, criou documento ou ficou
  -- ambíguo (erro_transporte: o PV pode ter nascido tarde — revisão Fable do B10, A2) numa tentativa ainda não provada
  -- sem_efeito. Só encurta: a que já vence antes fica. A firmada (com PV) e a de outro checkout não são tocadas.
  IF v_n = 1 AND p_desfecho = 'recusado' AND v_acc = 'oben' AND v_so_pre IS NOT NULL
     AND v_so = v_so_pre AND v_estado IN ('aberta', 'despachada')
     AND NOT EXISTS (SELECT 1 FROM public.pedido_recibo_despacho d
                       JOIN public.pedido_recibo_conta o ON o.id = d.recibo_id
                      WHERE o.sales_order_id = v_so
                        AND (d.concluido_em IS NULL OR d.desfecho IN ('criado', 'duplicidade')
                             OR (d.desfecho = 'erro_transporte' AND o.estado <> 'sem_efeito'))) THEN
    UPDATE public.estoque_reservas r
       SET expira_em = clock_timestamp() + interval '30 minutes', atualizado_em = now()
     WHERE r.sales_order_id = v_so AND r.status = 'ativa' AND r.omie_pedido_id IS NULL
       AND r.checkout_id = ANY (COALESCE(v_cks, '{}'::uuid[]))
       AND r.expira_em > clock_timestamp() + interval '30 minutes';
  END IF;
  RETURN v_n = 1;
END;
$$;
REVOKE ALL ON FUNCTION public.concluir_despacho(uuid,text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.concluir_despacho(uuid,text) TO service_role;
DO $acl_c$
DECLARE
  g text;
BEGIN
  FOR g IN SELECT rolname FROM pg_roles WHERE rolname LIKE 'sandbox\_exec%' LOOP
    EXECUTE format('REVOKE ALL ON FUNCTION public.concluir_despacho(uuid,text) FROM %I', g);
  END LOOP;
END
$acl_c$;


-- ═════════════════════════════════════════════════════════════
-- 5. sales_orders: os itens não mudam pelo app com o envio reivindicado e ainda sem despacho (P3, corrida).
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
  -- B10_CLAIM: a edge reivindicou o envio (claim conferido com ESTES itens) e o IncluirPedido está a caminho, mas o
  -- registrar_despacho ainda não rodou: a tentativa é `aberta` sem despacho. Barra a troca enquanto o claim é recente
  -- (10 min, o teto do voo da edge, o mesmo da leitura concorrente) e a tentativa aberta nasceu ANTES dele. A tentativa
  -- nova (preparada depois do claim) não é presa: o front novo grava o carrinho dela depois do `enviar`.
  IF OLD.envio_omie_reivindicado_em IS NOT NULL AND OLD.envio_omie_reivindicado_em > clock_timestamp() - interval '10 minutes' THEN
    SELECT o.estado INTO v_estado
      FROM public.pedido_recibo_conta o
     WHERE o.sales_order_id = OLD.id AND o.estado = 'aberta' AND o.criado_em <= OLD.envio_omie_reivindicado_em
     ORDER BY o.seq DESC
     LIMIT 1;
    IF FOUND THEN
      RAISE EXCEPTION 'SALES_ORDER_ITENS_RECIBO: o pedido % esta sendo enviado ao Omie agora — os itens nao mudam por aqui (aguarde o desfecho e confira no Omie)', OLD.id
        USING ERRCODE = '23514';
    END IF;
  END IF;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION private.sales_orders_itens_respeitam_recibo() FROM PUBLIC, anon, authenticated;
DO $acl_g$
DECLARE
  g text;
BEGIN
  FOR g IN SELECT rolname FROM pg_roles WHERE rolname LIKE 'sandbox\_exec%' LOOP
    EXECUTE format('REVOKE ALL ON FUNCTION private.sales_orders_itens_respeitam_recibo() FROM %I', g);
  END LOOP;
END
$acl_g$;


-- ═════════════════════════════════════════════════════════════
-- 6. Postcondição.
-- ═════════════════════════════════════════════════════════════
DO $post$
DECLARE
  v_p record;
BEGIN
  SELECT p.* INTO v_p FROM pg_proc p WHERE p.oid = to_regprocedure('public.abrir_ou_retomar_rascunho(uuid,boolean,uuid,text)');
  IF NOT FOUND OR position('B10_NAO_VISTO' in v_p.prosrc) = 0 OR position('B10_AVISO_COMPLETO' in v_p.prosrc) = 0
     OR position('B9_ANTERIOR' in v_p.prosrc) = 0 OR position('B8_PENDENTE' in v_p.prosrc) = 0
     OR position('B5_LEGADO_ENVIADO' in v_p.prosrc) = 0 THEN
    RAISE EXCEPTION 'B10 POS FALHOU MARCA: abrir_ou_retomar_rascunho sem B10_NAO_VISTO/B10_AVISO_COMPLETO/B9_ANTERIOR/B8_PENDENTE/B5_LEGADO_ENVIADO';
  END IF;
  IF NOT v_p.prosecdef OR NOT ('search_path=public, pg_temp' = ANY (v_p.proconfig))
     OR has_function_privilege('anon', v_p.oid, 'EXECUTE') OR NOT has_function_privilege('authenticated', v_p.oid, 'EXECUTE') THEN
    RAISE EXCEPTION 'B10 POS FALHOU ABRIR: abrir_ou_retomar_rascunho sem DEFINER/search_path ou com ACL errada';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_proc p WHERE p.oid = to_regprocedure('public.recibo_visto(uuid)')
                    AND p.prosecdef AND 'search_path=public, pg_temp' = ANY (p.proconfig)
                    AND position('B10_VISTO' in p.prosrc) > 0
                    AND has_function_privilege('authenticated', p.oid, 'EXECUTE')
                    AND NOT has_function_privilege('anon', p.oid, 'EXECUTE')
                    AND NOT EXISTS (SELECT 1 FROM pg_roles r WHERE r.rolname LIKE 'sandbox\_exec%'
                                       AND has_function_privilege(r.oid, p.oid, 'EXECUTE'))) THEN
    RAISE EXCEPTION 'B10 POS FALHOU VISTO: recibo_visto ausente, sem DEFINER/marca ou com ACL errada';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_proc p WHERE p.oid = to_regprocedure('public.concluir_despacho(uuid,text)')
                    AND p.prosecdef AND 'search_path=public, pg_temp' = ANY (p.proconfig)
                    AND position('B10_TTL_RECUSADO' in p.prosrc) > 0
                    AND has_function_privilege('service_role', p.oid, 'EXECUTE')
                    AND NOT has_function_privilege('authenticated', p.oid, 'EXECUTE')
                    AND NOT has_function_privilege('anon', p.oid, 'EXECUTE')
                    AND NOT EXISTS (SELECT 1 FROM pg_roles r WHERE r.rolname LIKE 'sandbox\_exec%'
                                       AND has_function_privilege(r.oid, p.oid, 'EXECUTE'))) THEN
    RAISE EXCEPTION 'B10 POS FALHOU CONCLUIR: concluir_despacho sem marca/DEFINER ou com ACL errada';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_proc p WHERE p.oid = to_regprocedure('private.sales_orders_itens_respeitam_recibo()')
                    AND p.prosecdef AND position('B10_CLAIM' in p.prosrc) > 0 AND position('B8_ITENS_RECIBO' in p.prosrc) > 0
                    AND NOT has_function_privilege('authenticated', p.oid, 'EXECUTE')
                    AND NOT has_function_privilege('anon', p.oid, 'EXECUTE'))
     OR NOT EXISTS (SELECT 1 FROM pg_trigger t WHERE t.tgrelid = 'public.sales_orders'::regclass
                       AND t.tgname = 'sales_orders_itens_respeitam_recibo' AND t.tgenabled = 'O') THEN
    RAISE EXCEPTION 'B10 POS FALHOU GATILHO: sales_orders_itens_respeitam_recibo sem B10_CLAIM, executável pelo app ou desligado';
  END IF;
  -- RLS da tabela (herdada do B9) e o dono das funções que escrevem nela (visto incluído).
  IF NOT EXISTS (SELECT 1 FROM pg_proc p JOIN pg_roles r ON r.oid = p.proowner, pg_class c
                  WHERE c.oid = 'public.pedido_recibo_ciencia'::regclass
                    AND p.oid IN (to_regprocedure('public.abrir_ou_retomar_rascunho(uuid,boolean,uuid,text)'),
                                  to_regprocedure('public.ciente_do_anterior(uuid,text)'),
                                  to_regprocedure('public.recibo_visto(uuid)'))
                  GROUP BY c.oid
                 HAVING bool_and(p.proowner = c.relowner OR r.rolbypassrls) AND count(*) = 3) THEN
    RAISE EXCEPTION 'B10 POS FALHOU DONO: dono das funções sem passagem pela RLS de pedido_recibo_ciencia';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_class WHERE oid = 'public.pedido_recibo_ciencia'::regclass AND relrowsecurity)
     OR EXISTS (SELECT 1 FROM pg_policy WHERE polrelid = 'public.pedido_recibo_ciencia'::regclass)
     OR has_table_privilege('authenticated', 'public.pedido_recibo_ciencia', 'SELECT,INSERT,UPDATE,DELETE')
     OR has_table_privilege('anon', 'public.pedido_recibo_ciencia', 'SELECT,INSERT,UPDATE,DELETE')
     OR NOT EXISTS (SELECT 1 FROM pg_attribute WHERE attrelid = 'public.pedido_recibo_ciencia'::regclass
                       AND attname = 'visto_em' AND NOT attisdropped) THEN
    RAISE EXCEPTION 'B10 POS FALHOU CIENCIA: pedido_recibo_ciencia sem RLS/visto, com policy ou com acesso do app';
  END IF;
END
$post$;
