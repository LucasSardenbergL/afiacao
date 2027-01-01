-- ============================================================================================================
-- Duas compras em dobro que a trava de recompra ainda deixava passar.
--
-- 1. Pedido aprovado e parado; a mesma demanda é comprada à mão no portal e importada. A trava só via o pedido mais novo
--    depois de 7 dias, e o disparo do primeiro comprava de novo.
-- 2. Pedido bloqueado (bloqueado_guardrail) não conta como a caminho e não expira. O motor recomprava no dia seguinte, e o
--    bloqueado ainda podia ser aprovado e disparado.
--
-- reposicao_falha_recomprada passa a ver os dois, e com ela disparo, portal, divisão e reenvio. aprovar_pedido_sugerido
-- recusa na aprovação. Nenhuma quantidade do motor muda. Corpos = os vivos em prod (md5 na PRE) + os guards.
-- Prova: db/test-recompra-importado-e-bloqueado.sh
-- ============================================================================================================
DO $trava$
BEGIN
  -- ALTER sem mudança: segura a função até o COMMIT, para ninguém recriá-la entre a PRE e o CREATE.
  IF to_regprocedure('public.reposicao_falha_recomprada(bigint[])') IS NOT NULL THEN
    ALTER FUNCTION public.reposicao_falha_recomprada(bigint[]) STABLE;
  END IF;
  IF to_regprocedure('public.aprovar_pedido_sugerido(bigint, text, jsonb)') IS NOT NULL THEN
    ALTER FUNCTION public.aprovar_pedido_sugerido(bigint, text, jsonb) VOLATILE;
  END IF;
END
$trava$;
DO $pre$
DECLARE v text;
BEGIN
  v := (SELECT md5(p.prosrc) FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure('public.reposicao_falha_recomprada(bigint[])'));
  IF v IS NULL OR v NOT IN ('311a63a66fb0e78da11ccbc6fc7ddb18', 'acc67b335cff15a178bc4da26b380b63') THEN
    RAISE EXCEPTION 'PRE FALHOU: public.reposicao_falha_recomprada(bigint[]) viva (md5 %) não é a revisada nem esta — reconcilie antes de aplicar', v;
  END IF;
  v := (SELECT md5(p.prosrc) FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure('public.aprovar_pedido_sugerido(bigint, text, jsonb)'));
  IF v IS NULL OR v NOT IN ('54851968911e7df304d0f70655542b66', 'e3b9da3304ff006638ee330ce40bd99c') THEN
    RAISE EXCEPTION 'PRE FALHOU: public.aprovar_pedido_sugerido(bigint, text, jsonb) viva (md5 %) não é a revisada nem esta — reconcilie antes de aplicar', v;
  END IF;
END
$pre$;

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
      SELECT fi.sku_codigo_omie AS sku, false AS so_importado
      UNION
      SELECT s.sku_codigo_novo, false
      FROM public.sku_substituicao s
      WHERE s.empresa = f.empresa AND s.sku_codigo_antigo = fi.sku_codigo_omie
        AND s.status = 'aplicada' AND s.acao_parametros = 'consolidar_demanda'
      UNION
      -- o contrário (do item ou de outra embalagem dele) só na compra à mão: o motor não compra mais pelo código antigo,
      -- mas o portal ainda o vende
      SELECT s.sku_codigo_antigo, true
      FROM public.sku_substituicao s
      WHERE s.empresa = f.empresa
        AND (s.sku_codigo_novo = fi.sku_codigo_omie
             OR s.sku_codigo_novo IN (
                  SELECT par.sku_codigo_omie
                  FROM public.sku_embalagem_equivalencia meu
                  JOIN public.sku_embalagem_equivalencia par ON par.empresa = meu.empresa AND par.grupo_id = meu.grupo_id AND par.ativo
                  WHERE meu.empresa = lower(f.empresa) AND meu.ativo AND meu.sku_codigo_omie = fi.sku_codigo_omie))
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
    LEFT JOIN public.pedido_compra_sugerido o ON o.id = n.split_parent_id
    WHERE fi.pedido_id = f.id
      AND n.empresa = f.empresa
      AND (NOT c.so_importado OR n.importado_portal_em IS NOT NULL)
      AND n.status IN ('pendente_aprovacao', 'bloqueado_guardrail', 'aprovado_aguardando_disparo', 'falha_envio',
                       'disparado', 'disparado_simulado', 'concluido_recebido')
      AND (f.split_parent_id IS NULL OR n.split_parent_id IS DISTINCT FROM f.split_parent_id)
      AND COALESCE(ni.qtde_final, ni.qtde_sugerida) > 0
      -- Aprovado parado: enquanto o motor o contava como a caminho, o pedido mais novo é só o que faltava. Passados os 7 dias
      -- da janela do motor (gerar_pedidos_sugeridos_ciclo), o mais novo nasceu sem contá-lo e já comprou os mesmos itens.
      -- O lote é comparado pelo pedido de origem: ele nasce depois, e o pedido mais novo pode ter id menor que o do lote.
      -- Dentro dos 7 dias, o mais novo também comprou sem contá-lo em três casos:
      --   importado_portal_em: compra feita à mão no portal. Quem a fez não descontou o que o app já tinha.
      --   bloqueado: o motor nunca o conta, então qualquer pedido mais novo com o item já o recomprou.
      --   criado_em < aprovado_em: o motor só conta o aprovado, e este foi aprovado depois de o mais novo nascer. Só entre
      --   ciclos: no mesmo dia o motor refaz a sugestão, e o horário da rodada é o do começo dela.
      -- Aqui os dois lados são comparados pelo pedido de origem: lote de pedido mais velho não é recompra,
      -- e o lote de um mais novo nasceu quando o pedido dele nasceu.
      AND ((n.id > f.id AND (f.status = 'falha_envio' OR f.status_envio_portal = 'erro_nao_retentavel'))
           OR (COALESCE(n.split_parent_id, n.id) > COALESCE(f.split_parent_id, f.id)
               AND (f.data_ciclo < n.data_ciclo - 7
                    OR n.importado_portal_em IS NOT NULL
                    OR f.status = 'bloqueado_guardrail'
                    OR (f.data_ciclo < n.data_ciclo AND COALESCE(o.criado_em, n.criado_em) < f.aprovado_em))))
  ) r ON (f.status = 'falha_envio'
          -- aprovado: recusado em definitivo pelo portal, ou fora da janela em que o motor o contava (condição acima)
          OR f.status = 'aprovado_aguardando_disparo'
          -- ainda sem aprovação: quem pergunta é aprovar_pedido_sugerido
          OR f.status IN ('pendente_aprovacao', 'bloqueado_guardrail'))
     AND NULLIF(btrim(f.portal_protocolo), '') IS NULL
     AND COALESCE(NULLIF(btrim(f.omie_pedido_compra_numero), ''), '0') = '0'
     AND COALESCE(NULLIF(btrim(f.omie_pedido_compra_id), ''), '0') = '0'   -- '0' também é sem PO
     AND COALESCE(f.status_envio_portal, 'nao_aplicavel') IN
         ('nao_aplicavel', 'pendente_envio_portal', 'erro_retentavel', 'erro_nao_retentavel', 'falha_envio_portal')
  WHERE f.id = ANY(p_pedido_ids)
$function$;

CREATE OR REPLACE FUNCTION public.aprovar_pedido_sugerido(p_pedido_id bigint, p_usuario text, p_itens_vistos jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_pedido RECORD;
  v_div    integer;
  v_corte  timestamptz;
  v_novos  bigint[];
  v_livre  boolean := false;
BEGIN
  IF auth.uid() IS NOT NULL AND NOT private.cap_compras_ler(auth.uid()) THEN
    RAISE EXCEPTION 'Acesso negado: requer capacidade de compras' USING ERRCODE = '42501';
  END IF;
  SELECT * INTO v_pedido FROM public.pedido_compra_sugerido WHERE id = p_pedido_id FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('error', 'pedido não encontrado');
  END IF;
  IF v_pedido.status NOT IN ('pendente_aprovacao', 'bloqueado_guardrail') THEN
    RETURN jsonb_build_object('error', 'pedido já está no estado ' || v_pedido.status);
  END IF;

  -- [JÁ RECOMPRADO] Aprovar o que um pedido mais novo já comprou é comprar em dobro. O disparo também recusa
  -- (reposicao_claim_disparo); aqui a recusa vem antes, para o pedido não ficar aprovado e parado, contando como a caminho.
  -- O bloqueado de outro dia sobrevive à rodada do motor, que não o conta: espera a que estiver rodando, porque a compra
  -- dela só aparece no fim. Tenta por até 3 s em vez de entrar na fila: esta linha já está presa, e o motor pega a trava
  -- antes das linhas (40P01).
  IF v_pedido.status = 'bloqueado_guardrail' THEN
    FOR i IN 1..30 LOOP
      v_livre := pg_try_advisory_xact_lock(hashtext('gerar_pedidos_sugeridos_ciclo:' || lower(v_pedido.empresa)));
      EXIT WHEN v_livre;
      PERFORM pg_sleep(0.1);
    END LOOP;
    IF NOT v_livre THEN
      RETURN jsonb_build_object('error', 'o sistema está gerando pedidos agora: tente aprovar de novo em um minuto');
    END IF;
  END IF;
  SELECT r.pedidos_novos INTO v_novos FROM public.reposicao_falha_recomprada(ARRAY[p_pedido_id]) r WHERE r.bloqueado;
  IF v_novos IS NOT NULL THEN
    RETURN jsonb_build_object('error', 'itens deste pedido já estão no pedido mais novo #' || array_to_string(v_novos, ', #')
      || ': aprovar compraria em dobro. Cancele este; o que ainda faltar volta na próxima sugestão');
  END IF;

  -- Trava os itens ANTES de comparar o token: sem isto a comparação olharia um
  -- estado que outra aba pode trocar entre a conferência e o selo.
  PERFORM 1 FROM public.pedido_compra_item WHERE pedido_id = p_pedido_id ORDER BY id FOR UPDATE;

  -- Token de revisão. NULL = chamador legado (wrapper de 2 args). A M2 passa a
  -- exigir token de aprovação humana; aqui NULL ainda é aceito de propósito,
  -- senão a UI velha pararia de aprovar entre o apply da M1 e o Publish.
  IF p_itens_vistos IS NOT NULL THEN
    BEGIN
      -- `preco_unitario` entra no token a pedido da sessão do #2258 (selo de preço no disparo,
      -- "disparado = aprovado no OMIE"), e o motivo é bom: as 4 RPCs que geram/alteram itens
      -- (ciclo, oportunidade, promoções, remover_itens) são SECURITY INVOKER e executáveis por
      -- `authenticated`, então quando um humano roda o ciclo pela tela o `current_user` é
      -- indistinguível de um UPDATE cru dele — o trigger de procedência de lá NÃO separa os dois
      -- na fase pré-aprovação. Quem separa é ESTE token, que compara "o que você viu" com "o que
      -- está lá" no instante da aprovação.
      -- ⚠️ NÃO contradiz a §8.4 do spec (preço fora do SELO): o token é anti-TOCTOU de LEITURA,
      -- o selo é procedência. O selo segue sem preço.
      -- ⚠️ Fail-closed: token que omitir `preco_unitario` passa a divergir de um item com preço.
      -- É o lado seguro — não há chamador enviando token ainda (a UI é fatia posterior).
      WITH visto AS (
        SELECT (e->>'id')::bigint AS id,
               e->>'sku_codigo_omie' AS sku,
               trim_scale((e->>'qtde_final')::numeric)::text AS q,
               trim_scale((e->>'fator_embalagem_portal')::numeric)::text AS f,
               trim_scale((e->>'preco_unitario')::numeric)::text AS pr
          FROM jsonb_array_elements(p_itens_vistos) e
      ), atual AS (
        SELECT i.id, i.sku_codigo_omie AS sku,
               trim_scale(i.qtde_final)::text AS q,
               trim_scale(i.fator_embalagem_portal)::text AS f,
               trim_scale(i.preco_unitario)::text AS pr
          FROM public.pedido_compra_item i WHERE i.pedido_id = p_pedido_id
      )
      SELECT count(*) INTO v_div FROM (
        (SELECT * FROM visto EXCEPT SELECT * FROM atual)
        UNION ALL
        (SELECT * FROM atual EXCEPT SELECT * FROM visto)
      ) d;
    EXCEPTION WHEN invalid_text_representation OR invalid_parameter_value OR wrong_object_type THEN
      RETURN jsonb_build_object('error', 'itens_vistos inválido — recarregue a tela');
    END;
    IF v_div > 0 THEN
      RETURN jsonb_build_object('error', 'os itens mudaram desde que você abriu a tela — recarregue e confira antes de aprovar');
    END IF;
  END IF;

  BEGIN
    PERFORM public.reposicao_selar_pedido(p_pedido_id);
  EXCEPTION
    WHEN SQLSTATE 'SA003' OR SQLSTATE 'SA004' OR SQLSTATE 'SA005' OR SQLSTATE 'SA006' THEN
      RETURN jsonb_build_object('error', SQLERRM);
  END;

  -- O predicado de status vive DENTRO da escrita (padrão do 20260906151715, que fechou o
  -- TOCTOU desta RPC). Aqui ele é redundante com o FOR UPDATE acima — que é obrigatório, porque
  -- o selo precisa do lock segurado ATRAVÉS de várias instruções — mas redundância barata no
  -- money-path é defesa, e a falsificação F12 prova que este WHERE tem dente.
  UPDATE public.pedido_compra_sugerido
     SET status = 'aprovado_aguardando_disparo',
         aprovado_por = p_usuario,
         aprovado_em = NOW(),
         atualizado_em = NOW()
   WHERE id = p_pedido_id
     AND status IN ('pendente_aprovacao', 'bloqueado_guardrail')
  RETURNING horario_corte_planejado INTO v_corte;

  IF NOT FOUND THEN
    -- Impossível sob o FOR UPDATE (ninguém consegue mudar o status enquanto seguramos a linha).
    -- RAISE, não RETURN: precisa DESFAZER o selo já gravado nesta transação.
    RAISE EXCEPTION 'Pedido % mudou de estado durante a aprovação', p_pedido_id USING ERRCODE = 'SA008';
  END IF;

  RETURN jsonb_build_object('status', 'ok', 'pedido_id', p_pedido_id,
                            'sera_disparado_em', v_corte);
END;
$function$;

DO $pos$
DECLARE v text;
BEGIN
  v := (SELECT md5(p.prosrc) FROM pg_catalog.pg_proc p WHERE p.oid = 'public.reposicao_falha_recomprada(bigint[])'::regprocedure);
  IF v IS DISTINCT FROM 'acc67b335cff15a178bc4da26b380b63' THEN RAISE EXCEPTION 'POS-1 FALHOU: public.reposicao_falha_recomprada(bigint[]) ficou com md5 %', v; END IF;
  v := (SELECT md5(p.prosrc) FROM pg_catalog.pg_proc p WHERE p.oid = 'public.aprovar_pedido_sugerido(bigint, text, jsonb)'::regprocedure);
  IF v IS DISTINCT FROM 'e3b9da3304ff006638ee330ce40bd99c' THEN RAISE EXCEPTION 'POS-2 FALHOU: public.aprovar_pedido_sugerido(bigint, text, jsonb) ficou com md5 %', v; END IF;
  IF NOT (SELECT p.prosecdef FROM pg_catalog.pg_proc p WHERE p.oid = 'public.aprovar_pedido_sugerido(bigint, text, jsonb)'::regprocedure) THEN
    RAISE EXCEPTION 'POS-3 FALHOU: aprovar_pedido_sugerido deixou de ser SECURITY DEFINER';
  END IF;
  IF has_function_privilege('anon', 'public.aprovar_pedido_sugerido(bigint, text, jsonb)', 'EXECUTE') OR has_function_privilege('anon', 'public.reposicao_falha_recomprada(bigint[])', 'EXECUTE')
     OR NOT has_function_privilege('authenticated', 'public.aprovar_pedido_sugerido(bigint, text, jsonb)', 'EXECUTE') OR NOT has_function_privilege('authenticated', 'public.reposicao_falha_recomprada(bigint[])', 'EXECUTE')
     OR NOT has_function_privilege('service_role', 'public.aprovar_pedido_sugerido(bigint, text, jsonb)', 'EXECUTE') OR NOT has_function_privilege('service_role', 'public.reposicao_falha_recomprada(bigint[])', 'EXECUTE') THEN
    RAISE EXCEPTION 'POS-4 FALHOU: anon não executa; authenticated e service_role executam as duas';
  END IF;
END
$pos$;
