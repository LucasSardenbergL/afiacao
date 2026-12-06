-- ============================================================
-- Recibo por conta — PR-B1b do 2.2: reserva de estoque e total do ERP (caminho do PV).
-- A flag private.recibo_por_conta_habilitado() CONTINUA DESLIGADA (quem liga é o B4, depois do B1c e do B3).
-- Depende da 20261010150000 (atp_confirmar_pv), 20261203230000 (PR-A) e 20261205200000 (B1a).
--
-- Fecha os P0-3 do desenho do B1 (Codex r1) — revisão adversarial independente do desenho (Caminho B: Codex sem
-- cota) virou o D1 do avesso: quando atp_confirmar_pv roda, o PV JÁ EXISTE no Omie.
--   P0-3a  atp_confirmar_pv (LEGADO e recibo) firma a reserva como antes — expirar a de um PV real esconderia
--          demanda — e passa a MEDIR a cobertura: reserva vencida antes do carimbo e reserva criada/aumentada pelo
--          ajuste ao PV reconciliado contra atp_disponivel EXCLUINDO o próprio checkout, pela quantidade total.
--          A falta vira `sem_cobertura` (retorno + ledger atp_decisoes). A reserva criada pelo ajuste não nasce
--          mais vencida. A auditoria nunca derruba o write-back (contexto válido no CHECK, checkout_id não nulo,
--          bloco próprio). Prod: 2 reservas firmadas em toda a história, 1 depois de vencer (psql-ro 2026-12-06).
--   P0-3b  registrar_despacho estende a reserva VIGENTE do PV para 240 min (o teto do reservar_estoque) com os
--          locks do ATP na ordem global; nada é devolvido em sem_efeito (expira sozinha; devolver por checkout
--          soltaria a reserva de uma aba legada em voo).
--   P0-3c  confirmar_recibo grava sales_orders.total = valor do ERP também na 'despachada' (linhas inconclusivas,
--          "a orçar"), só com valor > 0 (ausente ≠ zero). A edge manda valor e linhas de forma independente.
--   P1     o replay ja_resolvida devolve a pendência de estoque (reconstituída do ledger, nunca da prova).
--
-- Ordem de locks: rascunho → atp:checkout → atp:sku → afiacao_os_envio → recibo FOR UPDATE → advisory do gêmeo →
-- sales_orders FOR UPDATE. registrar_despacho entra no prefixo checkout → SKUs → OS → recibo.
-- ============================================================

-- ── Pré-voo: as três funções da prod têm de ser as do repo (md5 do prosrc lido via psql-ro em 2026-12-06).
--    Re-aplicação passa pelo marcador do B1b.
DO $pre$
DECLARE
  v_src text;
  v record;
BEGIN
  FOR v IN SELECT * FROM (VALUES
      ('public.atp_confirmar_pv(uuid,text,bigint,text,jsonb,jsonb)', '945af59d43e91bf1b07fc4cd9e579ee3', 'B1B_COBERTURA'),
      ('public.confirmar_recibo(uuid,uuid,bigint,text,numeric,jsonb,jsonb,text,jsonb,jsonb)', 'c6b3200b11ab9cb07e401f2f54add20a', 'B1B_TOTAL'),
      ('public.registrar_despacho(uuid)', '5f5621aa8f61505202765dae91621713', 'B1B_TTL')) t(f, md5_base, marca)
  LOOP
    SELECT prosrc INTO v_src FROM pg_proc WHERE oid = to_regprocedure(v.f);
    IF v_src IS NULL THEN
      RAISE EXCEPTION 'B1B PRE-VOO: % ausente', v.f;
    END IF;
    IF md5(v_src) <> v.md5_base AND position(v.marca in v_src) = 0 THEN
      RAISE EXCEPTION 'B1B PRE-VOO: % da base diverge do repo (md5 %) — reconcilie antes', v.f, md5(v_src);
    END IF;
  END LOOP;
END
$pre$;

-- ═════════════════════════════════════════════════════════════
-- 1. atp_confirmar_pv — firma sempre, mede a cobertura (P0-3a). REPLACE preserva o ACL; a PÓS confere.
-- ═════════════════════════════════════════════════════════════
CREATE OR REPLACE FUNCTION public.atp_confirmar_pv(
  p_sales_order_id uuid,
  p_account text,
  p_omie_pedido_id bigint,
  p_omie_numero_pedido text,
  p_omie_payload jsonb,
  p_omie_response jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
  v_ck uuid;
  v_lock record;
  v_n_so integer;
  v_n_res integer;
  v_reconciliado boolean := COALESCE(p_omie_response->>'reconciled', '') = 'true';
  v_det jsonb;
  v_pv jsonb;            -- {sku: quantidade} do PV no Omie, agregado por SKU
  v_legivel boolean;     -- NULL = não se aplica (envio normal ou conta sem reserva)
  v_cks uuid[];
  v_cks_sob_lock uuid[];
  v_expira timestamptz;
  v_aj record;
  v_ajustes jsonb := '[]'::jsonb;
  v_falha text;
  v_n integer;
  v_ck_ref uuid;
  v_sem jsonb := '[]'::jsonb;   -- B1b: o que o PV compromete e o saldo NÃO cobria (sinal; a reserva firma igual)
  v_novos bigint[] := '{}'::bigint[];  -- B1b: SKUs cuja reserva este ajuste criou ou aumentou
BEGIN
  -- Defesa em profundidade: o EXECUTE já é só de service_role (REVOKE da 3.1).
  IF auth.role() IS DISTINCT FROM 'service_role' THEN
    RAISE EXCEPTION 'atp_confirmar_pv é exclusiva do edge (service_role)'
      USING ERRCODE = '42501';
  END IF;
  IF p_sales_order_id IS NULL THEN
    RAISE EXCEPTION 'p_sales_order_id é obrigatório' USING ERRCODE = '22023';
  END IF;
  IF p_account IS NULL OR btrim(p_account) = '' THEN
    RAISE EXCEPTION 'p_account é obrigatório' USING ERRCODE = '22023';
  END IF;
  IF p_omie_pedido_id IS NULL OR p_omie_pedido_id <= 0 THEN
    RAISE EXCEPTION 'p_omie_pedido_id inválido: %', p_omie_pedido_id USING ERRCODE = '22023';
  END IF;

  -- Itens do PV reconciliado, lidos da resposta do ConsultarPedido. Só o pool
  -- oben reserva. Qualquer item fora do formato (código não inteiro positivo,
  -- quantidade não numérica ou ≤ 0, soma fora do domínio da reserva) torna a
  -- leitura INTEIRA ilegível: ajustar metade seria fabricar reserva.
  IF v_reconciliado AND p_account = 'oben' THEN
    v_det := COALESCE(p_omie_response #> '{consulta,pedido_venda_produto,det}',
                      p_omie_response #> '{consulta,det}');
    -- CASE (não AND): jsonb_array_length/jsonb_array_elements LANÇAM sobre
    -- não-array, e um erro aqui desfaria o write-back de um PV que existe.
    v_legivel := CASE
      WHEN COALESCE(jsonb_typeof(v_det), '') <> 'array' THEN false
      WHEN jsonb_array_length(v_det) = 0 THEN false
      ELSE NOT EXISTS (
        SELECT 1 FROM jsonb_array_elements(v_det) e
         WHERE NOT (
           CASE WHEN COALESCE(e #>> '{produto,codigo_produto}', '') !~ '^[0-9]{1,18}$' THEN false
                WHEN jsonb_typeof(e #> '{produto,quantidade}') IS DISTINCT FROM 'number' THEN false
                ELSE (e #>> '{produto,quantidade}')::numeric > 0 END))
    END;
    IF v_legivel THEN
      -- Item que o Omie não baixa do estoque (nao_movimentar_estoque = 'S') não
      -- é reservado. PV só com esses itens ⇒ {} (o pedido não compromete estoque).
      SELECT COALESCE(jsonb_object_agg(s.sku::text, s.qtd), '{}'::jsonb),
             COALESCE(bool_and(s.sku > 0 AND s.qtd > 0 AND s.qtd <= 1000000), true)
        INTO v_pv, v_legivel
        FROM (SELECT (e #>> '{produto,codigo_produto}')::bigint AS sku,
                     sum((e #>> '{produto,quantidade}')::numeric) AS qtd
                FROM jsonb_array_elements(v_det) e
               WHERE COALESCE(e #>> '{inf_adic,nao_movimentar_estoque}', 'N') <> 'S'
               GROUP BY 1) s;
    END IF;
    IF NOT v_legivel THEN
      v_pv := NULL;
    END IF;
  END IF;

  -- O ajuste só existe sobre reserva viva do pedido, num checkout só (o índice
  -- único da reserva é por checkout; dois checkouts no mesmo pedido = estado
  -- que nenhum writer produz, e então não se ajusta nada).
  SELECT array_agg(DISTINCT r.checkout_id ORDER BY r.checkout_id)
    INTO v_cks
    FROM public.estoque_reservas r
   WHERE r.sales_order_id = p_sales_order_id AND r.status = 'ativa';

  -- Serialização com reservar_estoque, na MESMA ordem global dele: checkout(s)
  -- primeiro, depois SKUs em ordem crescente, mesmo namespace. O conjunto de
  -- SKUs inclui os do PV: o ajuste pode CRIAR reserva de SKU que o pedido não
  -- tinha.
  FOREACH v_ck IN ARRAY COALESCE(v_cks, '{}'::uuid[])
  LOOP
    PERFORM pg_advisory_xact_lock(hashtextextended('atp:checkout:' || v_ck::text, 0));
  END LOOP;
  FOR v_lock IN
    SELECT DISTINCT x.pool, x.sku
      FROM (SELECT r.pool, r.omie_codigo_produto AS sku
              FROM public.estoque_reservas r
             WHERE r.sales_order_id = p_sales_order_id AND r.status = 'ativa'
            UNION
            SELECT 'oben', k::bigint
              FROM jsonb_object_keys(COALESCE(v_pv, '{}'::jsonb)) k) x
     ORDER BY x.sku, x.pool
  LOOP
    PERFORM pg_advisory_xact_lock(hashtextextended('atp:sku:' || v_lock.pool || ':' || v_lock.sku::text, 0));
  END LOOP;

  -- B1B_LINHA (P2-1 da revisão do código): trava as LINHAS das reservas ativas antes da releitura. O cron de
  -- expiração não toma advisory; sem este lock ele podia expirar a vencida entre a releitura e o carimbo — o PV
  -- ficava sem reserva e SEM sinal. Com ele: o cron espera e, ao reavaliar, vê o PID e pula; se o cron chegou
  -- antes, a releitura já não vê a reserva e o 'todas_expiradas' dispara. Deadlock com o cron (ordem de linhas
  -- diferente) não pode derrubar o write-back de um PV que existe: a subtransação solta as linhas e tenta de novo.
  FOR v_tent IN 1..2 LOOP
    BEGIN
      PERFORM 1 FROM public.estoque_reservas r
        WHERE r.sales_order_id = p_sales_order_id AND r.status = 'ativa'
        ORDER BY r.id
        FOR UPDATE OF r;
      EXIT;
    EXCEPTION WHEN deadlock_detected THEN
      RAISE WARNING 'atp_confirmar_pv: deadlock com o cron nas reservas do pedido % (tentativa %)', p_sales_order_id, v_tent;
    END;
  END LOOP;

  -- Releitura SOB o lock (Codex 3.3): a leitura acima foi feita antes de esperar
  -- o lock do checkout; uma substituição concorrente pode ter trocado o conjunto.
  SELECT array_agg(DISTINCT r.checkout_id ORDER BY r.checkout_id), max(r.expira_em)
    INTO v_cks_sob_lock, v_expira
    FROM public.estoque_reservas r
   WHERE r.sales_order_id = p_sales_order_id AND r.status = 'ativa';
  IF v_pv IS NOT NULL
     AND (v_cks_sob_lock IS DISTINCT FROM v_cks OR COALESCE(array_length(v_cks_sob_lock, 1), 0) <> 1) THEN
    v_pv := NULL;
  END IF;

  UPDATE public.sales_orders
     SET omie_pedido_id = p_omie_pedido_id,
         omie_numero_pedido = p_omie_numero_pedido,
         omie_payload = p_omie_payload,
         omie_response = p_omie_response,
         status = 'enviado'
   WHERE id = p_sales_order_id
     AND account = p_account;
  GET DIAGNOSTICS v_n_so = ROW_COUNT;
  IF v_n_so <> 1 THEN
    RAISE EXCEPTION 'write-back do PV % não casou exatamente 1 linha (id=%, account=%)',
      p_omie_pedido_id, p_sales_order_id, p_account
      USING ERRCODE = 'P0002';
  END IF;

  -- #1: a reserva passa a ser a do PV. ANTES do carimbo: a reserva criada
  -- aqui nasce sem par (o trigger write-once exige) e é carimbada abaixo.
  -- Subtransação: o ajuste pode falhar; o write-back acima NÃO.
  IF v_pv IS NOT NULL THEN
    BEGIN
      FOR v_aj IN
        SELECT COALESCE(r.sku, p.sku) AS sku, r.id, r.quantidade AS antes, p.qtd AS depois
          FROM (SELECT er.id, er.omie_codigo_produto AS sku, er.quantidade
                  FROM public.estoque_reservas er
                 WHERE er.sales_order_id = p_sales_order_id AND er.status = 'ativa'
                   AND er.pool = 'oben') r
          FULL JOIN (SELECT k::bigint AS sku, (v_pv ->> k)::numeric AS qtd
                       FROM jsonb_object_keys(v_pv) k) p ON p.sku = r.sku
         WHERE r.quantidade IS DISTINCT FROM p.qtd
         ORDER BY 1
      LOOP
        IF v_aj.id IS NULL THEN
          INSERT INTO public.estoque_reservas
            (pool, omie_codigo_produto, quantidade, checkout_id, sales_order_id,
             status, expira_em, motivo)
          VALUES
            ('oben', v_aj.sku, v_aj.depois, v_cks_sob_lock[1], p_sales_order_id,
             -- B1b: nunca nasce vencida (o max(expira_em) das ativas podia estar no passado); o carimbo a firma logo abaixo.
             'ativa', GREATEST(v_expira, clock_timestamp() + interval '30 minutes'), 'pv_divergente: item do PV no Omie sem reserva');
          v_novos := v_novos || v_aj.sku;
        ELSIF v_aj.depois IS NULL THEN
          UPDATE public.estoque_reservas
             SET status = 'liberada',
                 motivo = 'pv_divergente: SKU fora do PV no Omie',
                 atualizado_em = now()
           WHERE id = v_aj.id;
        ELSE
          UPDATE public.estoque_reservas
             SET quantidade = v_aj.depois,
                 atualizado_em = now()
           WHERE id = v_aj.id;
          IF v_aj.depois > v_aj.antes THEN
            v_novos := v_novos || v_aj.sku;
          END IF;
        END IF;
        v_ajustes := v_ajustes || jsonb_build_object(
          'sku', v_aj.sku, 'antes', COALESCE(v_aj.antes, 0), 'depois', COALESCE(v_aj.depois, 0));
      END LOOP;
    EXCEPTION WHEN OTHERS THEN
      -- desfaz SÓ o ajuste; a reserva fica a do carrinho e a falha é exposta
      v_ajustes := '[]'::jsonb;
      v_novos := '{}'::bigint[];
      v_falha := SQLSTATE || ': ' || SQLERRM;
    END;
  END IF;
  -- B1B_COBERTURA (P0-3a do 2.2). Quando esta função roda, o PV JÁ EXISTE no Omie: as unidades estão comprometidas,
  -- cobertas ou não. Expirar ou recusar a reserva esconderia demanda real (o ATP voltaria a prometer o que já foi
  -- vendido). Por isso a reserva FIRMA sempre (carimbo abaixo, como antes) e a falta de cobertura vira SINAL: a
  -- reserva vencida antes do carimbo (o saldo pode ter sido prometido a outro checkout no intervalo) e a reserva
  -- criada/aumentada pelo ajuste ao PV reconciliado são medidas contra o saldo — atp_disponivel EXCLUINDO o próprio
  -- checkout (o pedido já tem PID e a reserva dele contaria como firme, provando contra si mesma), pela quantidade
  -- TOTAL. Saldo não confiável (NULL) também é sinal. Bloco próprio: medir nunca desfaz o write-back nem o ajuste.
  BEGIN
    SELECT COALESCE(jsonb_agg(jsonb_build_object('sku', m.sku, 'reserva_id', m.id, 'tipo', m.tipo,
                                                 'quantidade', m.quantidade, 'disponivel', m.disponivel)
                              ORDER BY m.sku, m.id), '[]'::jsonb)
      INTO v_sem
      FROM (SELECT r.id, r.omie_codigo_produto AS sku, r.quantidade,
                   CASE WHEN r.omie_codigo_produto = ANY (v_novos) THEN 'ajuste_ao_pv' ELSE 'vencida' END AS tipo,
                   (SELECT d.disponivel FROM private.atp_disponivel(r.pool, r.omie_codigo_produto, r.checkout_id) d) AS disponivel
              FROM public.estoque_reservas r
             WHERE r.sales_order_id = p_sales_order_id AND r.status = 'ativa' AND r.omie_pedido_id IS NULL
               AND (r.expira_em <= clock_timestamp() OR r.omie_codigo_produto = ANY (v_novos))) m
     WHERE m.disponivel IS NULL OR m.disponivel < m.quantidade;
    -- Nenhuma reserva viva, mas o pedido teve reserva do pool e todas expiraram: o PV fica sem reserva nenhuma.
    -- Não se recompõe aqui (sem checkout vivo, e recompor seria reservar sem prova); a pendência é registrada.
    IF p_account = 'oben' AND v_cks_sob_lock IS NULL
       AND EXISTS (SELECT 1 FROM public.estoque_reservas r
                    WHERE r.sales_order_id = p_sales_order_id AND r.status = 'expirada' AND r.omie_pedido_id IS NULL) THEN
      v_sem := v_sem || jsonb_build_array(jsonb_build_object('tipo', 'todas_expiradas'));
    END IF;
  EXCEPTION WHEN OTHERS THEN
    v_sem := jsonb_build_array(jsonb_build_object('tipo', 'medicao_falhou', 'erro', SQLSTATE || ': ' || SQLERRM));
  END;

  -- Carimba SÓ as ativas: reserva já encerrada (expirada/liberada/consumida)
  -- continua encerrada — o cálculo exige 'ativa' e a fase 3 já travou que
  -- expirada não ressuscita (assert A5). O trigger write-once barra PID trocado.
  UPDATE public.estoque_reservas r
     SET omie_pedido_id = p_omie_pedido_id,
         omie_account = p_account,
         atualizado_em = now()
   WHERE r.sales_order_id = p_sales_order_id
     AND r.status = 'ativa';
  GET DIAGNOSTICS v_n_res = ROW_COUNT;

  IF jsonb_array_length(v_ajustes) > 0 OR v_falha IS NOT NULL OR jsonb_array_length(v_sem) > 0 THEN
    -- B1b: a auditoria nunca derruba o write-back (o PV existe). checkout_id é NOT NULL: sem reserva viva, o da
    -- reserva mais recente do pedido; sem nenhuma, o próprio pedido (padrão do gate da fase 2).
    BEGIN
      v_ck_ref := COALESCE(v_cks_sob_lock[1],
                           (SELECT r.checkout_id FROM public.estoque_reservas r
                             WHERE r.sales_order_id = p_sales_order_id AND r.checkout_id IS NOT NULL
                             ORDER BY r.atualizado_em DESC, r.id LIMIT 1),
                           p_sales_order_id);
      INSERT INTO public.atp_decisoes
        (sales_order_id, checkout_id, pool, account, decisao, contexto, enforcement, atp_snapshot)
      VALUES
        (p_sales_order_id, v_ck_ref, 'oben', p_account,
         CASE WHEN v_falha IS NULL AND jsonb_array_length(v_sem) = 0 THEN 'reservado' ELSE 'verificacao_indisponivel' END,
         'reconciliacao', true,
         jsonb_build_object('reserva_ajustada', v_falha IS NULL AND jsonb_array_length(v_ajustes) > 0,
                            'omie_pedido_id', p_omie_pedido_id,
                            'ajustes', v_ajustes,
                            'ajuste_falhou', v_falha,
                            'sem_cobertura', v_sem));
    EXCEPTION WHEN OTHERS THEN
      RAISE WARNING 'atp_confirmar_pv: auditoria do PV % nao gravada (%: %)', p_omie_pedido_id, SQLSTATE, SQLERRM;
    END;
  END IF;

  RETURN jsonb_build_object('ok', true,
                            'sales_order_id', p_sales_order_id,
                            'omie_pedido_id', p_omie_pedido_id,
                            'reservas_firmadas', v_n_res,
                            'pv_itens_legiveis', v_legivel,
                            'reserva_ajustada', jsonb_array_length(v_ajustes) > 0,
                            'ajuste_falhou', v_falha,
                            'ajustes', v_ajustes,
                            'sem_cobertura', v_sem);
END;
$function$;

-- ═════════════════════════════════════════════════════════════
-- 2. registrar_despacho — estende a reserva vigente do PV em voo (P0-3b).
-- ═════════════════════════════════════════════════════════════
CREATE OR REPLACE FUNCTION public.registrar_despacho(p_recibo_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_o public.pedido_recibo_conta%ROWTYPE;
  v_res record;
  v_id uuid;
  v_n integer;
  v_pre record;
  v_lock record;
  v_cks uuid[];
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN
    RAISE EXCEPTION 'REGISTRAR_DESPACHO_ACESSO: exclusiva do edge (service_role)' USING ERRCODE = '42501';
  END IF;
  IF p_recibo_id IS NULL THEN
    RAISE EXCEPTION 'REGISTRAR_DESPACHO_ARGS: recibo obrigatorio' USING ERRCODE = '22023';
  END IF;
  -- B1B_TTL (P0-3b do 2.2): a reserva de estoque do PV não pode vencer com o IncluirPedido em voo (o saldo voltaria
  -- ao ATP e outro checkout levaria a mesma unidade). Os locks do ATP vêm ANTES de tudo, na ordem global
  -- (checkout → SKUs → reserva da OS → recibo), lidos sem lock de linha; a extensão revalida sob o recibo.
  SELECT o.account, o.sales_order_id INTO v_pre FROM public.pedido_recibo_conta o WHERE o.id = p_recibo_id;
  IF v_pre.account = 'oben' AND v_pre.sales_order_id IS NOT NULL THEN
    SELECT array_agg(DISTINCT r.checkout_id ORDER BY r.checkout_id) INTO v_cks
      FROM public.estoque_reservas r WHERE r.sales_order_id = v_pre.sales_order_id AND r.status = 'ativa';
    FOR v_lock IN SELECT unnest(COALESCE(v_cks, '{}'::uuid[])) AS ck ORDER BY 1 LOOP
      PERFORM pg_advisory_xact_lock(hashtextextended('atp:checkout:' || v_lock.ck::text, 0));
    END LOOP;
    FOR v_lock IN
      SELECT DISTINCT r.pool, r.omie_codigo_produto AS sku FROM public.estoque_reservas r
       WHERE r.sales_order_id = v_pre.sales_order_id AND r.status = 'ativa' AND r.checkout_id = ANY (COALESCE(v_cks, '{}'::uuid[]))
       ORDER BY 2, 1
    LOOP
      PERFORM pg_advisory_xact_lock(hashtextextended('atp:sku:' || v_lock.pool || ':' || v_lock.sku::text, 0));
    END LOOP;
  END IF;
  -- OS: a reserva ANTES do recibo, a mesma ordem do preparar_envio e do confirmar_recibo (reserva → recibo). Na
  -- ordem oposta, preparo/confirmação e despacho simultâneos travam um ao outro (40P01). Sem advisory do rascunho:
  -- o despacho segue livre enquanto uma confirmação espera o ATP.
  PERFORM 1 FROM public.afiacao_os_envio e JOIN public.pedido_recibo_conta o ON o.os_order_id = e.order_id
   WHERE o.id = p_recibo_id FOR UPDATE OF e;
  SELECT * INTO v_o FROM public.pedido_recibo_conta WHERE id = p_recibo_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'REGISTRAR_DESPACHO_RECIBO_AUSENTE: %', p_recibo_id USING ERRCODE = 'P0002';
  END IF;
  IF v_o.estado NOT IN ('aberta', 'despachada') THEN
    RAISE EXCEPTION 'REGISTRAR_DESPACHO_TERMINAL: tentativa % nao despacha', v_o.estado USING ERRCODE = '55000';
  END IF;
  IF v_o.account = 'afiacao' THEN
    INSERT INTO public.afiacao_os_envio (order_id, chave_integracao, assinatura, omie_codigo_cliente)
      VALUES (v_o.os_order_id, v_o.chave_externa, 'recibo:' || v_o.marca, v_o.cliente_conta)
      ON CONFLICT (order_id) DO NOTHING;
    SELECT e.chave_integracao, e.omie_codigo_cliente INTO v_res
      FROM public.afiacao_os_envio e WHERE e.order_id = v_o.os_order_id;
    IF v_res.chave_integracao IS DISTINCT FROM v_o.chave_externa
       OR v_res.omie_codigo_cliente IS DISTINCT FROM v_o.cliente_conta THEN
      RAISE EXCEPTION 'REGISTRAR_DESPACHO_RESERVA_OS: a reserva da OS tem outra chave ou cliente' USING ERRCODE = '23514';
    END IF;
    -- Renova a janela: o IncluirOS deste despacho está em voo (o reenvio legado não reabre reserva "recente").
    UPDATE public.afiacao_os_envio SET reservado_em = now()
     WHERE order_id = v_o.os_order_id AND omie_codigo_os IS NULL;
  END IF;
  -- B1B_TTL: estende SÓ a reserva VIGENTE e sem PV dos checkouts travados acima — a vencida pode já ter ido a outro
  -- checkout (na confirmação ela firma igual e vira sinal de falta de cobertura). 240 min = o teto do reservar_estoque.
  -- Nada é devolvido em sem_efeito: a reserva não firmada expira sozinha, e devolver por checkout soltaria a de uma
  -- aba legada em voo.
  IF v_o.account = 'oben' AND v_o.sales_order_id IS NOT NULL AND v_o.sales_order_id = v_pre.sales_order_id THEN
    UPDATE public.estoque_reservas r
       SET expira_em = clock_timestamp() + interval '240 minutes', atualizado_em = now()
     WHERE r.sales_order_id = v_o.sales_order_id AND r.status = 'ativa' AND r.omie_pedido_id IS NULL
       AND r.checkout_id = ANY (COALESCE(v_cks, '{}'::uuid[]))
       AND r.expira_em > clock_timestamp()
       AND r.expira_em < clock_timestamp() + interval '240 minutes';
  END IF;
  IF v_o.estado = 'aberta' THEN
    UPDATE public.pedido_recibo_conta SET estado = 'despachada', versao = versao + 1 WHERE id = p_recibo_id;
  END IF;
  INSERT INTO public.pedido_recibo_despacho (recibo_id) VALUES (p_recibo_id) RETURNING id INTO v_id;
  SELECT count(*) INTO v_n FROM public.pedido_recibo_despacho WHERE recibo_id = p_recibo_id;
  RETURN jsonb_build_object('despacho_id', v_id, 'chave_externa', v_o.chave_externa, 'despachos', v_n);
END;
$$;

-- ═════════════════════════════════════════════════════════════
-- 3. confirmar_recibo (texto da prod/B1a) — total do ERP na despachada (P0-3c) e aviso no replay (P1).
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
-- 4. Postcondição.
-- ═════════════════════════════════════════════════════════════
DO $post$
DECLARE
  v record;
  v_oid regprocedure;
BEGIN
  FOR v IN SELECT * FROM (VALUES
      ('public.atp_confirmar_pv(uuid,text,bigint,text,jsonb,jsonb)', 'search_path=public', ARRAY['B1B_COBERTURA', 'B1B_LINHA', 'sem_cobertura', 'reserva_ajustada']),
      ('public.registrar_despacho(uuid)', 'search_path=public, pg_temp', ARRAY['B1B_TTL', 'atp:sku:']),
      ('public.confirmar_recibo(uuid,uuid,bigint,text,numeric,jsonb,jsonb,text,jsonb,jsonb)', 'search_path=public, pg_temp',
       ARRAY['B1B_TOTAL', 'B1B_AVISO', 'B1B_RECONF', 'B1A_LEITURA', 'CONFIRMAR_RECIBO_CANCELADO'])) t(f, cfg, marcas)
  LOOP
    v_oid := to_regprocedure(v.f);
    IF v_oid IS NULL THEN
      RAISE EXCEPTION 'B1B POS: % ausente', v.f;
    END IF;
    IF NOT (SELECT prosecdef AND array_to_string(proconfig, ',') = v.cfg FROM pg_proc WHERE oid = v_oid) THEN
      RAISE EXCEPTION 'B1B POS: % perdeu SECURITY DEFINER ou o search_path (%)', v.f, v.cfg;
    END IF;
    IF EXISTS (SELECT 1 FROM unnest(v.marcas) m WHERE position(m in (SELECT prosrc FROM pg_proc WHERE oid = v_oid)) = 0) THEN
      RAISE EXCEPTION 'B1B POS: % sem as marcas do B1b', v.f;
    END IF;
    IF has_function_privilege('anon', v_oid, 'EXECUTE') OR has_function_privilege('authenticated', v_oid, 'EXECUTE') THEN
      RAISE EXCEPTION 'B1B POS: % executavel por anon/authenticated', v.f;
    END IF;
    IF NOT has_function_privilege('service_role', v_oid, 'EXECUTE') THEN
      RAISE EXCEPTION 'B1B POS: % sem EXECUTE para service_role (a edge quebraria)', v.f;
    END IF;
  END LOOP;
END
$post$;
