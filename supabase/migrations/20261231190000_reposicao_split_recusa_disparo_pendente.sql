-- ============================================================================================================
-- Dividir pedido da Sayerlack não pode apagar um disparo sem resposta do Omie.
--
-- pedido_compra_split troca o pedido por filhos com códigos AFI-<id> novos. Se o pai já tinha pedido de compra no Omie com a
-- resposta perdida (disparo_claim_em), os filhos compravam tudo de novo. Agora a divisão é recusada, com a linha do pai
-- travada: SA011 = disparo sem desfecho; SA012 = já há PO ou protocolo da fábrica;
-- SA013 = já recomprado em pedido mais novo.
--
-- A segunda função é a saída: com a negativa do Omie, reposicao_encerrar_disparo_sem_po fecha a pendência também do aprovado.
-- Corpos = os vivos em prod (md5 na PRE) + os guards.
-- Prova: db/test-split-disparo-pendente.sh
-- ============================================================================================================

DO $trava$
BEGIN
  -- ALTER sem mudança: segura a função até o COMMIT, para ninguém recriá-la entre a PRE e o CREATE.
  IF to_regprocedure('public.pedido_compra_split(bigint, integer)') IS NOT NULL THEN
    ALTER FUNCTION public.pedido_compra_split(bigint, integer) VOLATILE;
  END IF;
  IF to_regprocedure('public.reposicao_falha_recomprada(bigint[])') IS NOT NULL THEN
    ALTER FUNCTION public.reposicao_falha_recomprada(bigint[]) STABLE;
  END IF;
  IF to_regprocedure('public.reposicao_encerrar_disparo_sem_po(bigint, timestamptz, text)') IS NOT NULL THEN
    ALTER FUNCTION public.reposicao_encerrar_disparo_sem_po(bigint, timestamptz, text) VOLATILE;
  END IF;
END
$trava$;

DO $pre$
DECLARE v text;
BEGIN
  v := (SELECT md5(p.prosrc) FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure('public.pedido_compra_split(bigint, integer)'));
  IF v IS NULL OR v NOT IN ('c63b848867f0c5c3eccfd63723da846c', 'b77cdb5e6a395ac35439c42f0c56cc16') THEN
    RAISE EXCEPTION 'PRE FALHOU: pedido_compra_split viva (md5 %) não é a revisada nem esta — reconcilie antes de aplicar', v;
  END IF;
  v := (SELECT md5(p.prosrc) FROM pg_catalog.pg_proc p
         WHERE p.oid = to_regprocedure('public.reposicao_encerrar_disparo_sem_po(bigint, timestamptz, text)'));
  IF v IS NULL OR v NOT IN ('7eb3592f77c99d91344d307cd7ab94f0', 'd675077d7b4a5407c13c3c3f3b21e861') THEN
    RAISE EXCEPTION 'PRE FALHOU: reposicao_encerrar_disparo_sem_po viva (md5 %) não é a revisada nem esta — reconcilie antes de aplicar', v;
  END IF;
  v := (SELECT md5(p.prosrc) FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure('public.reposicao_falha_recomprada(bigint[])'));
  IF v IS NULL OR v NOT IN ('99dc6ffb18048a6f1aff04074521d3a1', '311a63a66fb0e78da11ccbc6fc7ddb18') THEN
    RAISE EXCEPTION 'PRE FALHOU: reposicao_falha_recomprada viva (md5 %) não é a revisada nem esta — reconcilie antes de aplicar', v;
  END IF;
  -- Lote de pedido já dividido com disparo pendente no pai: esta migration não o alcança, e disparar o lote compraria em dobro.
  IF EXISTS (SELECT 1 FROM public.pedido_compra_sugerido pai JOIN public.pedido_compra_sugerido f ON f.split_parent_id = pai.id
              WHERE pai.disparo_claim_em IS NOT NULL AND f.status IN ('aprovado_aguardando_disparo', 'falha_envio')) THEN
    RAISE EXCEPTION 'PRE FALHOU: há lote a disparar de pedido com disparo sem resposta — confira no Omie antes de aplicar';
  END IF;
  IF (SELECT count(*) FROM information_schema.columns
       WHERE table_schema = 'public' AND table_name = 'pedido_compra_sugerido'
         AND column_name IN ('disparo_claim_em', 'omie_pedido_compra_id', 'omie_pedido_compra_numero', 'portal_protocolo')) IS DISTINCT FROM 4 THEN
    RAISE EXCEPTION 'PRE FALHOU: pedido_compra_sugerido sem as colunas do disparo';
  END IF;
END
$pre$;

CREATE OR REPLACE FUNCTION public.pedido_compra_split(p_pedido_id bigint, p_chunk_size integer DEFAULT 4)
 RETURNS TABLE(filho_id bigint, lote integer, total integer)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_status        text;
  v_split_parent  bigint;
  v_selo_pai      text;
  v_portal_pai    text;
  v_claim_pai     timestamptz;
  v_po_pai        text;
  v_proto_pai     text;
  v_itens_total   integer;
  v_total_chunks  integer;
  v_chunk_idx     integer;
  v_filho_id      bigint;
BEGIN
  IF auth.uid() IS NOT NULL THEN
    IF NOT public.has_role(auth.uid(), 'master'::app_role) THEN
      RAISE EXCEPTION 'Acesso negado: só o master divide pedido de compra' USING ERRCODE = '42501';
    END IF;
  END IF;
  IF p_chunk_size < 1 THEN
    RAISE EXCEPTION 'chunk_size deve ser >= 1';
  END IF;

  -- [TRAVA ÚNICA] a dos geradores, antes da linha (mesma ordem de quem reserva o envio): a recompra não nasce entre a pergunta e os lotes.
  PERFORM pg_advisory_xact_lock(hashtext('gerar_pedidos_sugeridos_ciclo:' || lower(p.empresa)))
     FROM public.pedido_compra_sugerido p WHERE p.id = p_pedido_id;
  SELECT status, split_parent_id, aprovacao_selo, COALESCE(status_envio_portal, 'nao_aplicavel'),
         disparo_claim_em,
         -- '0' também é "sem PO", como em reposicao_skus_em_envio
         COALESCE(NULLIF(NULLIF(btrim(omie_pedido_compra_numero), ''), '0'), NULLIF(NULLIF(btrim(omie_pedido_compra_id), ''), '0')),
         NULLIF(btrim(portal_protocolo), '')
    INTO v_status, v_split_parent, v_selo_pai, v_portal_pai, v_claim_pai, v_po_pai, v_proto_pai
    FROM public.pedido_compra_sugerido WHERE id = p_pedido_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Pedido % não encontrado', p_pedido_id;
  END IF;
  IF v_status <> 'aprovado_aguardando_disparo' THEN
    RAISE EXCEPTION 'Pedido % com status=% não pode ser dividido (esperado: aprovado_aguardando_disparo)', p_pedido_id, v_status;
  END IF;
  IF v_split_parent IS NOT NULL THEN
    RAISE EXCEPTION 'Pedido % já é filho de um split (parent=%)', p_pedido_id, v_split_parent;
  END IF;

  -- [COMPRA JÁ EXISTE] com PO no Omie ou protocolo na fábrica, os filhos (códigos AFI-<id> novos) seriam outra compra.
  IF v_po_pai IS NOT NULL OR v_proto_pai IS NOT NULL THEN
    RAISE EXCEPTION 'Pedido % já existe fora do app (PO % no Omie, protocolo % na fábrica): dividir compraria em dobro',
      p_pedido_id, COALESCE(v_po_pai, '-'), COALESCE(v_proto_pai, '-') USING ERRCODE = 'SA012';
  END IF;
  -- [DISPARO SEM DESFECHO] o Omie pode ter o PO com a resposta perdida. Só o código AFI-<id> do PAI não duplica. O claim
  -- grava nesta mesma linha: ou commitou antes do FOR UPDATE acima e aparece aqui, ou espera e já encontra split_em_filhos.
  IF v_claim_pai IS NOT NULL THEN
    RAISE EXCEPTION 'Pedido % tem disparo sem resposta do Omie desde %: dividir agora pode comprar em dobro',
      p_pedido_id, v_claim_pai USING ERRCODE = 'SA011';
  END IF;
  -- [RECOMPRA] os lotes nascem com id maior que o do pedido mais novo, e a trava da recompra não os veria: ou para aqui, ou não para.
  IF EXISTS (SELECT 1 FROM public.reposicao_falha_recomprada(ARRAY[p_pedido_id]) r WHERE r.bloqueado) THEN
    RAISE EXCEPTION 'Pedido % já foi recomprado em pedido mais novo: dividir compraria em dobro', p_pedido_id USING ERRCODE = 'SA013';
  END IF;

  -- P0-1 (challenge Codex): o lock do pai serializa as transações, mas sem LER o status do
  -- PORTAL o predicado fica incompleto. Sequência que duplicava pedido no fornecedor:
  --   claim marca `enviando_portal` (NÃO mexe no status principal) → a edge lê os itens em
  --   memória → o split pega o lock DEPOIS, vê só `aprovado_aguardando_disparo`, move os itens e
  --   cria filhos aprovados → a edge envia o PAI com o payload que tinha → os filhos também
  --   ficam elegíveis ⇒ PO do pai + POs dos filhos.
  -- Fail-closed: só divide quem NUNCA tocou o portal.
  IF v_portal_pai <> 'nao_aplicavel' THEN
    RAISE EXCEPTION 'Pedido % está em status_envio_portal=% — dividir agora pode duplicar o pedido no fornecedor',
      p_pedido_id, v_portal_pai USING ERRCODE = 'SA009';
  END IF;

  -- P1-3 (challenge Codex): `v_selo_pai IS NOT NULL` provava que o pai FOI selado um dia, não que
  -- ele continua íntegro. Como a M1 ainda não tem o trigger de trava, uma edição posterior pode
  -- ter invalidado o pai — e o split abençoaria o estado alterado gerando selos VÁLIDOS para os
  -- filhos. Reusar snapshot exige o selo do pai BATENDO agora.
  IF v_selo_pai IS NOT NULL AND v_selo_pai IS DISTINCT FROM public.reposicao_selo_itens(p_pedido_id) THEN
    RAISE EXCEPTION 'Pedido % foi alterado depois de aprovado (selo não confere) — cancele e aguarde o ciclo',
      p_pedido_id USING ERRCODE = 'SA010';
  END IF;

  SELECT count(*) INTO v_itens_total FROM public.pedido_compra_item WHERE pedido_id = p_pedido_id;
  IF v_itens_total <= p_chunk_size THEN
    RETURN;
  END IF;

  -- Mover item de pedido SELADO é escrita em coluna selada: o split é o único
  -- caminho legítimo. O GUC só é honrado para postgres/service_role (M2).
  PERFORM set_config('reposicao.selo_bypass', 'on', true);

  v_total_chunks := ceil(v_itens_total::numeric / p_chunk_size)::integer;
  FOR v_chunk_idx IN 1..v_total_chunks LOOP
    INSERT INTO public.pedido_compra_sugerido (
      empresa, fornecedor_nome, grupo_codigo, data_ciclo,
      horario_geracao, horario_corte_planejado,
      valor_total, num_skus,
      status,
      condicao_pagamento_codigo, condicao_pagamento_descricao,
      num_parcelas, dias_parcelas, condicao_origem,
      aprovado_em, aprovado_por,
      criado_em, atualizado_em,
      split_parent_id, split_lote, split_total
    )
    SELECT
      p.empresa, p.fornecedor_nome, p.grupo_codigo, p.data_ciclo,
      p.horario_geracao, p.horario_corte_planejado,
      0, 0,
      'pendente_aprovacao',
      p.condicao_pagamento_codigo, p.condicao_pagamento_descricao,
      p.num_parcelas, p.dias_parcelas, p.condicao_origem,
      p.aprovado_em, p.aprovado_por,
      now(), now(),
      p_pedido_id, v_chunk_idx, v_total_chunks
    FROM public.pedido_compra_sugerido p
    WHERE p.id = p_pedido_id
    RETURNING id INTO v_filho_id;

    WITH lote_ids AS (
      SELECT id FROM public.pedido_compra_item
       WHERE pedido_id = p_pedido_id
       ORDER BY id
       LIMIT p_chunk_size
    )
    UPDATE public.pedido_compra_item pci
       SET pedido_id = v_filho_id
      FROM lote_ids
     WHERE pci.id = lote_ids.id;

    UPDATE public.pedido_compra_sugerido f
       SET num_skus = (SELECT count(*) FROM public.pedido_compra_item WHERE pedido_id = f.id),
           valor_total = COALESCE(
             (SELECT sum(COALESCE(valor_linha, qtde_final * preco_unitario, 0))
                FROM public.pedido_compra_item WHERE pedido_id = f.id), 0)
     WHERE f.id = v_filho_id;

    PERFORM public.reposicao_selar_pedido(v_filho_id, v_selo_pai IS NOT NULL);

    UPDATE public.pedido_compra_sugerido
       SET status = 'aprovado_aguardando_disparo', atualizado_em = now()
     WHERE id = v_filho_id;

    filho_id := v_filho_id;
    lote := v_chunk_idx;
    total := v_total_chunks;
    RETURN NEXT;
  END LOOP;

  UPDATE public.pedido_compra_sugerido SET
    status = 'split_em_filhos',
    status_envio_portal = 'nao_aplicavel',
    split_total = v_total_chunks,
    atualizado_em = now()
  WHERE id = p_pedido_id;
END;
$function$;

-- Aprovado parado há mais de 7 dias sai da conta do motor e o item é recomprado: disparar o antigo compraria em dobro. A trava que
-- já valia para falha de envio passa a valer para ele (edge, reserva do portal e disparo perguntam por esta função).
CREATE OR REPLACE FUNCTION public.reposicao_falha_recomprada(p_pedido_ids bigint[])
 RETURNS TABLE(pedido_id bigint, bloqueado boolean, pedidos_novos bigint[], skus text[])
 LANGUAGE sql
 STABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
  SELECT f.id, COALESCE(cardinality(r.novos), 0) > 0, COALESCE(r.novos, '{}'::bigint[]), COALESCE(r.skus, '{}'::text[])
  FROM public.pedido_compra_sugerido f
  LEFT JOIN LATERAL (
    SELECT array_agg(DISTINCT n.id ORDER BY n.id) AS novos, array_agg(DISTINCT fi.sku_codigo_omie ORDER BY fi.sku_codigo_omie) AS skus
    FROM public.pedido_compra_item fi
    -- o código do item e, se ele foi substituído, o código novo: é por ele que o motor compra a demanda dos dois
    CROSS JOIN LATERAL (
      SELECT fi.sku_codigo_omie AS sku
      UNION
      SELECT s.sku_codigo_novo
      FROM public.sku_substituicao s
      WHERE s.empresa = f.empresa AND s.sku_codigo_antigo = fi.sku_codigo_omie
        AND s.status = 'aplicada' AND s.acao_parametros = 'consolidar_demanda'
    ) c
    JOIN public.pedido_compra_item ni
      ON ni.sku_codigo_omie = c.sku
      OR ni.sku_codigo_omie IN (
           SELECT par.sku_codigo_omie
           FROM public.sku_embalagem_equivalencia meu
           JOIN public.sku_embalagem_equivalencia par ON par.empresa = meu.empresa AND par.grupo_id = meu.grupo_id AND par.ativo
           WHERE meu.empresa = lower(f.empresa) AND meu.ativo AND meu.sku_codigo_omie = c.sku)
    JOIN public.pedido_compra_sugerido n ON n.id = ni.pedido_id
    WHERE fi.pedido_id = f.id
      AND n.empresa = f.empresa
      AND n.status IN ('pendente_aprovacao', 'bloqueado_guardrail', 'aprovado_aguardando_disparo', 'falha_envio',
                       'disparado', 'disparado_simulado', 'concluido_recebido')
      AND (f.split_parent_id IS NULL OR n.split_parent_id IS DISTINCT FROM f.split_parent_id)
      AND COALESCE(ni.qtde_final, ni.qtde_sugerida) > 0
      -- Aprovado parado: enquanto o motor o contava como a caminho, o pedido mais novo é só o que faltava. Passados os 7 dias
      -- da janela do motor (gerar_pedidos_sugeridos_ciclo), o mais novo nasceu sem contá-lo e já comprou os mesmos itens.
      -- O lote é comparado pelo pedido de origem: ele nasce depois, e o pedido mais novo pode ter id menor que o do lote.
      AND ((n.id > f.id AND (f.status = 'falha_envio' OR f.status_envio_portal = 'erro_nao_retentavel'))
           OR (n.id > COALESCE(f.split_parent_id, f.id) AND f.data_ciclo < n.data_ciclo - 7))
  ) r ON (f.status = 'falha_envio'
          -- aprovado: recusado em definitivo pelo portal, ou fora da janela em que o motor o contava (condição acima)
          OR f.status = 'aprovado_aguardando_disparo')
     AND NULLIF(btrim(f.portal_protocolo), '') IS NULL
     AND COALESCE(NULLIF(btrim(f.omie_pedido_compra_numero), ''), '0') = '0'
     AND COALESCE(NULLIF(btrim(f.omie_pedido_compra_id), ''), '0') = '0'   -- '0' também é sem PO
     AND COALESCE(f.status_envio_portal, 'nao_aplicavel') IN
         ('nao_aplicavel', 'pendente_envio_portal', 'erro_retentavel', 'erro_nao_retentavel', 'falha_envio_portal')
  WHERE f.id = ANY(p_pedido_ids)
$function$;

-- Saída do aprovado que a divisão passou a recusar: o Omie negou o PO, e a pendência pode ser encerrada sem esperar virar falha_envio.
-- As travas são as mesmas (15 min sem movimento, sem PO, sem protocolo, portal parado).
CREATE OR REPLACE FUNCTION public.reposicao_encerrar_disparo_sem_po(p_pedido_id bigint, p_pendente_desde timestamp with time zone, p_fault text)
 RETURNS boolean
 LANGUAGE plpgsql
 SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE v_n integer;
BEGIN
  IF NULLIF(btrim(p_fault), '') IS NULL OR p_pendente_desde IS NULL THEN
    RAISE EXCEPTION 'reposicao_encerrar_disparo_sem_po: falta a negativa do Omie ou o inicio da pendencia' USING ERRCODE = '22023';
  END IF;
  UPDATE public.pedido_compra_sugerido p
     SET disparo_claim_em = NULL,
         disparo_claim_por = NULL,
         resposta_canal = CASE WHEN jsonb_typeof(p.resposta_canal) = 'object' THEN p.resposta_canal ELSE '{}'::jsonb END
           || jsonb_build_object('disparo_encerrado_sem_po', jsonb_build_object(
                'pendente_desde', p.disparo_claim_em, 'por', p.disparo_claim_por, 'fault', left(p_fault, 2000), 'em', now()))
   WHERE p.id = p_pedido_id
     AND p.status IN ('falha_envio', 'aprovado_aguardando_disparo')
     AND p.disparo_claim_em = p_pendente_desde
     -- Nenhuma execucao em voo pode criar o PO depois da consulta: toda chamada ao Omie passa antes pelo claim, que carimba
     -- disparo_claim_ultimo_em, e a edge vive no maximo 400 s. Quem reivindicar depois daqui abre pendencia nova.
     AND p.disparo_claim_em < now() - interval '15 minutes'
     AND COALESCE(p.disparo_claim_ultimo_em, p.disparo_claim_em) < now() - interval '15 minutes'
     AND p.atualizado_em < now() - interval '15 minutes'
     -- Compra que ja apareceu no portal ou no Omie nao se encerra por aqui.
     AND NULLIF(btrim(p.portal_protocolo), '') IS NULL
     AND COALESCE(NULLIF(btrim(p.omie_pedido_compra_numero), ''), '0') = '0'
     AND COALESCE(NULLIF(btrim(p.omie_pedido_compra_id), ''), '0') = '0'
     AND COALESCE(p.status_envio_portal, 'nao_aplicavel') IN
         ('nao_aplicavel', 'pendente_envio_portal', 'erro_retentavel', 'erro_nao_retentavel', 'falha_envio_portal');
  GET DIAGNOSTICS v_n = ROW_COUNT;
  RETURN v_n = 1;
END;
$function$;

DO $pos$
DECLARE f regprocedure := to_regprocedure('public.pedido_compra_split(bigint, integer)'); v text;
BEGIN
  v := (SELECT md5(p.prosrc) FROM pg_catalog.pg_proc p WHERE p.oid = f);
  IF v IS DISTINCT FROM 'b77cdb5e6a395ac35439c42f0c56cc16' THEN RAISE EXCEPTION 'POS-1 FALHOU: pedido_compra_split ficou com md5 %', v; END IF;
  IF (SELECT p.prosecdef FROM pg_catalog.pg_proc p WHERE p.oid = f) IS NOT TRUE THEN
    RAISE EXCEPTION 'POS-2 FALHOU: pedido_compra_split deixou de ser SECURITY DEFINER';
  END IF;
  IF has_function_privilege('anon', f, 'EXECUTE') IS NOT FALSE
     OR has_function_privilege('service_role', f, 'EXECUTE') IS NOT TRUE THEN
    RAISE EXCEPTION 'POS-3 FALHOU: anon não executa e service_role executa pedido_compra_split';
  END IF;
  f := to_regprocedure('public.reposicao_encerrar_disparo_sem_po(bigint, timestamptz, text)');
  v := (SELECT md5(p.prosrc) FROM pg_catalog.pg_proc p WHERE p.oid = f);
  IF v IS DISTINCT FROM 'd675077d7b4a5407c13c3c3f3b21e861' THEN RAISE EXCEPTION 'POS-4 FALHOU: reposicao_encerrar_disparo_sem_po ficou com md5 %', v; END IF;
  IF has_function_privilege('anon', f, 'EXECUTE') IS NOT FALSE OR has_function_privilege('authenticated', f, 'EXECUTE') IS NOT FALSE
     OR has_function_privilege('service_role', f, 'EXECUTE') IS NOT TRUE THEN
    RAISE EXCEPTION 'POS-5 FALHOU: só service_role executa reposicao_encerrar_disparo_sem_po';
  END IF;
  v := (SELECT md5(p.prosrc) FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure('public.reposicao_falha_recomprada(bigint[])'));
  IF v IS DISTINCT FROM '311a63a66fb0e78da11ccbc6fc7ddb18' THEN RAISE EXCEPTION 'POS-6 FALHOU: reposicao_falha_recomprada ficou com md5 %', v; END IF;
END
$pos$;
