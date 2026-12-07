-- ============================================================
-- Recibo por conta — PR-B1d do 2.2: correções da revisão independente (Fable) do B1c.
-- A flag private.recibo_por_conta_habilitado() CONTINUA DESLIGADA. Depende da 20261206230000 (B1c).
--
--   atp_confirmar_pv   a recomposição (B1C_RECOMPOE) só vale para PV ANTES do faturamento: etapa 10/20/50. Em 60/70
--                      o Omie já baixou o saldo e a reserva contaria a unidade duas vezes (P2-3). VALE JÁ NO APPLY
--                      para a aba LEGADA, que é a única que chama a recomposição hoje.
--   edição pelo app    o fato do cancelamento (pedido_recibo_cancelamento) barra a posse com EDICAO_RECIBO_CANCELADO
--                      mesmo com a tentativa confirmada/divergente (P2-1). Dormente com a flag desligada (só há fato
--                      para chave com recibo).
--
-- Ordem de locks: inalterada (o trigger só LÊ duas tabelas, sem lock novo).
-- ============================================================

SET LOCAL lock_timeout = '10s';

-- ── Pré-voo: md5 do prosrc lido na prod via psql-ro em 2026-12-07 (as versões do B1c, recibo #1810). Re-aplicação
--    passa pelo marcador do B1d.
DO $pre$
DECLARE
  v_src text;
  v record;
BEGIN
  FOR v IN SELECT * FROM (VALUES
      ('public.atp_confirmar_pv(uuid,text,bigint,text,jsonb,jsonb)', '8bd9496adb3a22a88a749b86fb027386', 'B1D_NAO_FATURADO'),
      ('private.edicao_omie_respeita_recibo()', '6106224e7d80c1a8d022067ecdc5d6f7', 'B1D_CANCELAMENTO')) t(f, md5_base, marca)
  LOOP
    SELECT prosrc INTO v_src FROM pg_proc WHERE oid = to_regprocedure(v.f);
    IF v_src IS NULL THEN
      RAISE EXCEPTION 'B1D PRE-VOO: % ausente', v.f;
    END IF;
    IF md5(v_src) <> v.md5_base AND position(v.marca in v_src) = 0 THEN
      RAISE EXCEPTION 'B1D PRE-VOO: % da base diverge do repo (md5 %) — reconcilie antes', v.f, md5(v_src);
    END IF;
  END LOOP;
END
$pre$;

-- ═════════════════════════════════════════════════════════════
-- 1. Edição pelo app: o fato do cancelamento barra (P2-1).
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
  -- B1D_CANCELAMENTO: o FATO do cancelamento barra a edição mesmo quando a tentativa ficou confirmada/divergente (o
  -- cancelamento posterior não muda o estado delas). Sem isso a posse nascia e o AlterarPedido morria no Omie com erro
  -- opaco (revisão Fable, P2-1).
  IF EXISTS (SELECT 1 FROM public.pedido_recibo_conta o
               JOIN public.pedido_recibo_cancelamento c ON c.account = o.account AND c.chave_externa = o.chave_externa
              WHERE o.sales_order_id = NEW.sales_order_id) THEN
    RAISE EXCEPTION 'EDICAO_RECIBO_CANCELADO: o PV deste pedido foi visto CANCELADO no Omie — nao ha venda para editar; faca um pedido novo'
      USING ERRCODE = '23514';
  END IF;
  SELECT o.estado INTO v_estado FROM public.pedido_recibo_conta o
   -- B1C_DIVERGENTE: a divergente é terminal (nenhum writer do recibo mexe mais no PV) e a edição pelo app é a SAÍDA
   -- dela — antes ficava barrada para sempre. A cancelada segue barrada (não há venda viva para editar).
   WHERE o.sales_order_id = NEW.sales_order_id AND o.estado NOT IN ('confirmada', 'sem_efeito', 'divergente')
   ORDER BY o.seq DESC LIMIT 1;
  IF FOUND AND v_estado = 'cancelado_no_erp' THEN
    RAISE EXCEPTION 'EDICAO_RECIBO_CANCELADO: o PV deste pedido foi visto CANCELADO no Omie — nao ha venda para editar; faca um pedido novo'
      USING ERRCODE = '23514';
  END IF;
  IF FOUND THEN
    RAISE EXCEPTION 'EDICAO_RECIBO_PENDENTE: o pedido tem recibo % (pendente) — a edicao pelo app fica barrada ate o envio se resolver', v_estado
      USING ERRCODE = '23514';
  END IF;
  RETURN NEW;
END;
$$;

-- ═════════════════════════════════════════════════════════════
-- 2. atp_confirmar_pv: recomposição só antes do faturamento (P2-3).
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
  v_pv_lido jsonb;       -- B1c: o PV legível ANTES da conferência do checkout (a recomposição usa)
  v_ck_rec uuid;         -- B1c: checkout da reserva expirada mais recente (todas expiraram)
  v_recompostos bigint[] := '{}'::bigint[];
  v_recomp jsonb := '[]'::jsonb;
  v_recomp_falha text;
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
  -- B1C_RECOMPOE: o pedido não tem reserva viva, mas teve (todas expiraram) e o PV no Omie é legível. O checkout da
  -- expirada mais recente entra no prefixo de locks (checkout → SKUs), e a recomposição abaixo reserva o que o PV
  -- compromete — a prova é o próprio PV, não o carrinho.
  -- Só sobre PV VIVO: marca 'N' explícita e etapa ≠ 80 (a exclusão legada vincula PV cancelado — revisão
  -- independente, P1-1); marca ausente/ilegível = não recompõe. E só uma vez: pedido que já teve reserva FIRMADA
  -- (qualquer status — consumida/liberada pela reconciliação) não recompõe de novo (P2-1).
  IF v_pv IS NOT NULL AND v_cks IS NULL
     AND COALESCE(p_omie_response #> '{consulta,pedido_venda_produto}', p_omie_response -> 'consulta') #>> '{infoCadastro,cancelado}' = 'N'
     -- B1D_NAO_FATURADO: só etapa ANTES do faturamento (10/20/50 — a régua de omieEtapaToStatus). Em 60/70 o Omie já
     -- baixou o saldo no faturamento, e reservar de novo contaria a unidade duas vezes (revisão Fable, P2-3). Etapa
     -- ausente ou desconhecida não recompõe.
     AND COALESCE(p_omie_response #> '{consulta,pedido_venda_produto}', p_omie_response -> 'consulta') #>> '{cabecalho,etapa}' IN ('10', '20', '50')
     AND NOT EXISTS (SELECT 1 FROM public.estoque_reservas f
                      WHERE f.sales_order_id = p_sales_order_id AND f.omie_pedido_id IS NOT NULL) THEN
    SELECT r.checkout_id INTO v_ck_rec
      FROM public.estoque_reservas r
     WHERE r.sales_order_id = p_sales_order_id AND r.status = 'expirada' AND r.omie_pedido_id IS NULL
       AND r.pool = 'oben'
     ORDER BY r.atualizado_em DESC, r.id DESC
     LIMIT 1;
  END IF;
  FOREACH v_ck IN ARRAY COALESCE(v_cks, CASE WHEN v_ck_rec IS NOT NULL THEN ARRAY[v_ck_rec] END, '{}'::uuid[])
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

  -- B1C_CANCELAMENTO (P1-3 r1 + P1-b da revisão do B1a): a chave PV_<pedido> vista CANCELADA no Omie nunca vira venda
  -- ativa por aqui — nem pela aba LEGADA (sem recibo), que não passa pelo confirmar_recibo. KEY SHARE nas tentativas
  -- da chave serializa com o registrar_cancelamento_observado (FOR UPDATE nelas) na ordem global (atp → recibo):
  -- quem chega depois enxerga o fato. Só existe fato para chave COM recibo: o legado puro não muda.
  PERFORM 1 FROM public.pedido_recibo_conta o
    WHERE o.account = p_account AND o.chave_externa = 'PV_' || p_sales_order_id::text
    ORDER BY o.id
    FOR KEY SHARE;
  IF EXISTS (SELECT 1 FROM public.pedido_recibo_cancelamento c
              WHERE c.account = p_account AND c.chave_externa = 'PV_' || p_sales_order_id::text) THEN
    RAISE EXCEPTION 'ATP_CONFIRMAR_PV_CHAVE_CANCELADA: a chave PV_% foi vista CANCELADA no Omie — o PV % nao vira venda ativa',
      p_sales_order_id, p_omie_pedido_id USING ERRCODE = '23514';
  END IF;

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
  v_pv_lido := v_pv;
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
  -- B1C_RECOMPOE: ainda sem nenhuma reserva viva SOB o lock (o checkout não ganhou reserva no intervalo) → reserva o
  -- que o PV legível compromete, no checkout da expirada mais recente; o carimbo abaixo a firma e a medição a confere
  -- (tipo 'recomposta'). Falha (ex.: índice único do checkout) desfaz SÓ a recomposição e volta a ser pendência.
  IF v_ck_rec IS NOT NULL AND v_cks_sob_lock IS NULL AND v_pv_lido IS NOT NULL THEN
    BEGIN
      FOR v_aj IN SELECT k::bigint AS sku, (v_pv_lido ->> k)::numeric AS qtd
                    FROM jsonb_object_keys(v_pv_lido) k ORDER BY 1
      LOOP
        INSERT INTO public.estoque_reservas
          (pool, omie_codigo_produto, quantidade, checkout_id, sales_order_id, status, expira_em, motivo)
        VALUES
          ('oben', v_aj.sku, v_aj.qtd, v_ck_rec, p_sales_order_id, 'ativa', clock_timestamp() + interval '30 minutes',
           'recomposta: reservas do pedido expiraram antes do PV no Omie');
        v_recompostos := v_recompostos || v_aj.sku;
        v_recomp := v_recomp || jsonb_build_object('sku', v_aj.sku, 'quantidade', v_aj.qtd);
      END LOOP;
    EXCEPTION WHEN OTHERS THEN
      v_recompostos := '{}'::bigint[];
      v_recomp := '[]'::jsonb;
      v_recomp_falha := SQLSTATE || ': ' || SQLERRM;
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
                   CASE WHEN r.omie_codigo_produto = ANY (v_recompostos) THEN 'recomposta'
                        WHEN r.omie_codigo_produto = ANY (v_novos) THEN 'ajuste_ao_pv' ELSE 'vencida' END AS tipo,
                   (SELECT d.disponivel FROM private.atp_disponivel(r.pool, r.omie_codigo_produto, r.checkout_id) d) AS disponivel
              FROM public.estoque_reservas r
             WHERE r.sales_order_id = p_sales_order_id AND r.status = 'ativa' AND r.omie_pedido_id IS NULL
               AND (r.expira_em <= clock_timestamp() OR r.omie_codigo_produto = ANY (v_novos)
                    OR r.omie_codigo_produto = ANY (v_recompostos))) m
     WHERE m.disponivel IS NULL OR m.disponivel < m.quantidade;
    -- Nenhuma reserva viva, mas o pedido teve reserva do pool e todas expiraram: o PV fica sem reserva nenhuma.
    -- Não se recompõe aqui (sem checkout vivo, e recompor seria reservar sem prova); a pendência é registrada.
    -- B1c: recomposta (ou PV legível que não compromete estoque) não é pendência; recomposição que falhou é.
    IF p_account = 'oben' AND v_cks_sob_lock IS NULL
       AND NOT (v_ck_rec IS NOT NULL AND v_pv_lido IS NOT NULL AND v_recomp_falha IS NULL)
       AND EXISTS (SELECT 1 FROM public.estoque_reservas r
                    WHERE r.sales_order_id = p_sales_order_id AND r.status = 'expirada' AND r.omie_pedido_id IS NULL) THEN
      v_sem := v_sem || jsonb_build_array(CASE WHEN v_recomp_falha IS NULL THEN jsonb_build_object('tipo', 'todas_expiradas')
                                               ELSE jsonb_build_object('tipo', 'todas_expiradas', 'erro', v_recomp_falha) END);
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

  IF jsonb_array_length(v_ajustes) > 0 OR v_falha IS NOT NULL OR jsonb_array_length(v_sem) > 0
     OR jsonb_array_length(v_recomp) > 0 OR v_recomp_falha IS NOT NULL THEN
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
                            'sem_cobertura', v_sem,
                            'recomposta', v_recomp,
                            'recomposicao_falhou', v_recomp_falha));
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
                            'sem_cobertura', v_sem,
                            'recomposta', v_recomp,
                            'recomposicao_falhou', v_recomp_falha);
END;
$function$;

-- ── Postcondição: marcas do B1d e do B1c presentes, SECURITY DEFINER e ACL preservados pelo REPLACE.
DO $post$
DECLARE
  v record;
BEGIN
  FOR v IN SELECT * FROM (VALUES
      ('public.atp_confirmar_pv(uuid,text,bigint,text,jsonb,jsonb)', 'B1D_NAO_FATURADO', 'B1C_RECOMPOE', true),
      ('private.edicao_omie_respeita_recibo()', 'B1D_CANCELAMENTO', 'B1C_DIVERGENTE', false)) t(f, marca, marca_b1c, svc)
  LOOP
    IF NOT EXISTS (SELECT 1 FROM pg_proc p WHERE p.oid = to_regprocedure(v.f) AND p.prosecdef
                     AND position(v.marca in p.prosrc) > 0 AND position(v.marca_b1c in p.prosrc) > 0
                     AND EXISTS (SELECT 1 FROM unnest(p.proconfig) x WHERE x LIKE 'search_path=public%')) THEN
      RAISE EXCEPTION 'B1D POS: % sem marca/SECURITY DEFINER/search_path', v.f;
    END IF;
    IF has_function_privilege('anon', to_regprocedure(v.f), 'EXECUTE')
       OR has_function_privilege('authenticated', to_regprocedure(v.f), 'EXECUTE')
       OR has_function_privilege('service_role', to_regprocedure(v.f), 'EXECUTE') <> v.svc THEN
      RAISE EXCEPTION 'B1D POS: ACL de % mudou', v.f;
    END IF;
  END LOOP;
  IF position('''10'', ''20'', ''50''' in (SELECT prosrc FROM pg_proc WHERE oid = to_regprocedure('public.atp_confirmar_pv(uuid,text,bigint,text,jsonb,jsonb)'))) = 0 THEN
    RAISE EXCEPTION 'B1D POS: atp_confirmar_pv sem a lista de etapas antes do faturamento';
  END IF;
END
$post$;
